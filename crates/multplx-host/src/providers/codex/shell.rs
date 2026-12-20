//! Preserve shell restrictions without importing environment values from
//! the CLI. Codex merges tables, so overriding "set" with {} cannot clear
//! user entries. Its legacy include_only filter runs *after* set. The new
//! filters map runs before set and cannot be combined with include_only.
use super::*;
use serde::{Deserialize, Serialize};

const POLICY: Error = Error::CodexPreference("shell_environment_policy in config.toml");
const INJECTION: Error = Error::CodexPreference(
    "shell_environment_policy.set in config.toml (cannot isolate these values with the selected environment filters)",
);

// Names the host supplies to the provider, never names copied from a profile.
// A restricted CLI may already exclude any of these. Do not re-add them.
const HOST_ENV: &[&str] = &[
    "HOME",
    "PATH",
    "GIT_CONFIG_NOSYSTEM",
    "GIT_CONFIG_GLOBAL",
    "GIT_CONFIG_COUNT",
    "GIT_CONFIG_KEY_0",
    "GIT_CONFIG_VALUE_0",
    "GIT_CONFIG_KEY_1",
    "GIT_CONFIG_VALUE_1",
    "GIT_AUTHOR_NAME",
    "GIT_AUTHOR_EMAIL",
    "GIT_COMMITTER_NAME",
    "GIT_COMMITTER_EMAIL",
];

#[derive(Default, PartialEq, Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Policy {
    inherit: Option<String>,
    ignore_default_excludes: Option<bool>,
    exclude: Option<Vec<String>>,
    include_only: Option<Vec<String>>,
    filters: Option<BTreeMap<String, String>>,
    experimental_use_profile: Option<bool>,
    #[serde(skip_serializing)]
    set: Option<BTreeMap<String, String>>,
}

/// Ephemeral launch constraint. No shell names, values or patterns from the
/// user's profile are stored in the account, the launch arguments or logs.
#[derive(Debug, PartialEq, Clone)]
pub struct ShellPolicy {
    digest: [u8; 32],
    include_only: Vec<&'static str>,
}

impl ShellPolicy {
    pub fn read(value: &Value) -> Result<Self> {
        let mut policy = Policy::deserialize(value).map_err(|_| POLICY)?;
        if !matches!(
            policy.inherit.as_deref(),
            None | Some("all" | "none" | "core")
        ) || policy.filters.as_ref().is_some_and(|filters| {
            policy.exclude.is_some()
                || policy.include_only.is_some()
                || filters
                    .values()
                    .any(|rule| !matches!(rule.as_str(), "include" | "exclude"))
        }) {
            return Err(POLICY);
        }
        if policy.experimental_use_profile == Some(true) {
            return Err(Error::CodexPreference(
                "shell_environment_policy.experimental_use_profile in config.toml (shell startup files)",
            ));
        }
        let mut include_only = Vec::new();
        if let Some(set) = policy.set.as_ref().filter(|s| !s.is_empty()) {
            if policy.filters.is_some()
                || set.keys().any(|key| {
                    !key.is_ascii()
                        || key.contains(['=', '\0'])
                        || HOST_ENV.iter().any(|name| key.eq_ignore_ascii_case(name))
                })
            {
                return Err(INJECTION);
            }
            // Only narrow existing restrictions. Intermediate wildcards are
            // ambiguous across releases, so leave those to Codex when there
            // is no custom value to suppress.
            let permitted = policy.include_only.as_deref().unwrap_or_default();
            if permitted
                .iter()
                .any(|name| name != "*" && name.contains(['*', '?', '[', ']']))
            {
                return Err(INJECTION);
            }
            include_only.extend(HOST_ENV.iter().copied().filter(|key| {
                permitted.is_empty()
                    || permitted
                        .iter()
                        .any(|p| p == "*" || p.eq_ignore_ascii_case(key))
            }));
            // An empty list is *unrestricted* in Codex.
            if include_only.is_empty() {
                return Err(INJECTION);
            }
            policy.include_only = Some(include_only.iter().map(|name| name.to_string()).collect());
        }
        let digest = Sha256::digest(serde_json::to_vec(&policy).map_err(|_| POLICY)?).into();
        Ok(Self {
            digest,
            include_only,
        })
    }

    pub(super) fn args(&self, args: &mut Vec<String>) {
        if !self.include_only.is_empty() {
            args.extend([
                "-c".into(),
                format!(
                    "shell_environment_policy.include_only={}",
                    json!(self.include_only)
                ),
            ]);
        }
    }
}

// Catch effective changes even when the source profile had no shell section.
// Only a host-selected helper path may appear in that case.
pub(super) fn verify(c: &Config, effective: &Value) -> Result<()> {
    if let Some(expected) = &c.codex_shell {
        if (!expected.include_only.is_empty()
            && effective["include_only"] != json!(expected.include_only))
            || &ShellPolicy::read(effective)? != expected
        {
            return Err(POLICY);
        }
    } else if !effective.is_null() {
        let mut policy = Policy::deserialize(effective).map_err(|_| POLICY)?;
        if let Some(set) = policy.set.take().filter(|s| !s.is_empty())
            && (set.len() != 1
                || !set.get("PATH").is_some_and(|value| {
                    Some(value) == crate::providers::policy::shell_path(c).as_ref()
                }))
        {
            return Err(INJECTION);
        }
        if policy != Policy::default() {
            return Err(POLICY);
        }
    }
    Ok(())
}
