//! Runtime MCP decisions use the effective session grant. Role, conversation,
//! provider, project, account and tool assignments remain independent gates.
use super::Config;
use crate::protocol::FileAccess;
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Clone, Copy)]
pub(crate) struct McpPolicy(FileAccess);

/// Source restrictions are read from the verified live registration. A
/// server's own readOnlyHint is not proof of confinement. When the source
/// asks the provider to classify writes or risk, the bridge must ask.
#[derive(Clone, Default)]
pub(crate) struct SourceApprovals {
    ask: bool,
    tools: BTreeMap<String, bool>,
}

impl SourceApprovals {
    pub(crate) fn from_entry(entry: &Value) -> Self {
        Self {
            ask: entry
                .get("default_tools_approval_mode")
                .is_some_and(|mode| mode != "approve"),
            tools: entry["tools"]
                .as_object()
                .into_iter()
                .flatten()
                .map(|(name, rule)| (name.clone(), rule["approval_mode"] != "approve"))
                .collect(),
        }
    }

    fn asks(&self, name: &str) -> bool {
        self.tools.get(name).copied().unwrap_or(self.ask)
    }
}

impl McpPolicy {
    pub(crate) fn new(permission: FileAccess) -> Self {
        Self(permission)
    }

    pub(crate) fn for_config(config: &Config) -> Self {
        Self(if config.probe || config.verify_checkpoint {
            FileAccess::ReadOnly
        } else if config.full_access {
            FileAccess::FullAccess
        } else if config.writable {
            FileAccess::WorkspaceEdit
        } else {
            FileAccess::ReadOnly
        })
    }

    pub(crate) fn label(self) -> &'static str {
        match self.0 {
            FileAccess::FullAccess => "Full Access",
            FileAccess::WorkspaceEdit => "Workspace Edit",
            FileAccess::ReadOnly => "Read Only",
        }
    }

    pub(crate) fn full(self) -> bool {
        self.0 == FileAccess::FullAccess
    }

    pub(crate) fn external_decision(self) -> bool {
        self.0 != FileAccess::ReadOnly
    }

    /// Untrusted tool annotations can restrict a decision, never allow it.
    pub(crate) fn reports_write(tool: &Value) -> bool {
        [tool, &tool["annotations"]]
            .into_iter()
            .any(|hints| hints["destructiveHint"] == true || hints["readOnlyHint"] == false)
    }

    pub(crate) fn external_warning(self) -> &'static str {
        if self.external_decision() {
            ""
        } else {
            "This one-time approval lets the service act outside local file limits. It may change remote data.\n"
        }
    }

    pub(crate) fn shared_allowed(self, stdio: bool) -> bool {
        self.full() || !stdio && self.external_decision()
    }

    /// Only consulted after the transport and exact tool grant were checked.
    pub(crate) fn shared_review(
        self,
        rules: &SourceApprovals,
        tool: &str,
    ) -> Result<Option<&'static str>, &'static str> {
        match self.0 {
            FileAccess::ReadOnly => {
                Err("Read Only cannot verify that this service prevents changes.")
            }
            FileAccess::WorkspaceEdit => {
                Ok(Some("This service can act outside the assigned checkout."))
            }
            FileAccess::FullAccess if rules.asks(tool) => Ok(Some(
                "The source has an approval rule for this tool. Multplx cannot waive that check.",
            )),
            FileAccess::FullAccess => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn role_never_elevates_or_narrows_the_effective_grant() {
        for role in [
            "orchestrator",
            "coordinator",
            "sub-orchestrator",
            "researcher",
            "implementer",
            "reviewer",
        ] {
            for (full_access, writable) in [(true, false), (false, true), (false, false)] {
                let mut config = Config {
                    role: role.into(),
                    full_access,
                    writable,
                    ..Default::default()
                };
                let policy = McpPolicy::for_config(&config);
                assert_eq!(policy.shared_allowed(true), full_access);
                assert_eq!(policy.shared_allowed(false), full_access || writable);
                for _ in 0..2 {
                    let review = policy.shared_review(&SourceApprovals::default(), "lookup");
                    assert_eq!(review.is_err(), !full_access && !writable);
                    assert_eq!(review == Ok(None), full_access);
                }
                config.verify_checkpoint = true;
                assert!(!McpPolicy::for_config(&config).full());
                config.verify_checkpoint = false;
                config.probe = true;
                assert!(!McpPolicy::for_config(&config).full());
            }
        }
    }

    #[test]
    fn source_rules_only_restrict_shared_access() {
        for mode in ["prompt", "auto", "writes"] {
            let rules = SourceApprovals::from_entry(&json!({
                "default_tools_approval_mode":mode,
                "tools":{"lookup":{"approval_mode":"approve"}}
            }));
            let full = McpPolicy::new(FileAccess::FullAccess);
            assert_eq!(full.shared_review(&rules, "lookup"), Ok(None));
            assert!(full.shared_review(&rules, "lookup2").unwrap().is_some());
            assert!(
                McpPolicy::new(FileAccess::WorkspaceEdit)
                    .shared_review(&rules, "lookup")
                    .unwrap()
                    .is_some()
            );
            assert!(
                McpPolicy::new(FileAccess::ReadOnly)
                    .shared_review(&rules, "lookup")
                    .is_err()
            );
        }
    }
}
