//! Runtime MCP decisions use the effective session grant. Role, conversation,
//! provider, project, account and tool assignments remain independent gates.
use super::{Config, ReviewReason};
use crate::protocol::FileAccess;
use serde_json::Value;
use std::collections::BTreeMap;

#[derive(Clone, Copy)]
pub(crate) struct McpPolicy(FileAccess);

impl ReviewReason {
    pub(crate) fn summary(self, provider: &str) -> String {
        match self {
            Self::Multplx => "Multplx requires review outside the current grant.".into(),
            Self::User => "Your tool approval rule requires a separate decision.".into(),
            Self::Provider => {
                format!("{provider} requires one-time confirmation for this operation.")
            }
            Self::Organization => {
                "Your organization requires separate approval for this operation.".into()
            }
            Self::Source => "The MCP source requires a separate decision for this tool.".into(),
            Self::Authentication => {
                format!("{provider} requires separate authorization to connect.")
            }
            Self::Input => format!("{provider} requires your input before it can continue."),
        }
    }
}

/// Only use trusted registration values. A server's own readOnlyHint is
/// never proof that it cannot write. A default "auto" follows the grant.
/// A per-tool choice or a requirement to classify writes retains review.
#[derive(Clone, Default)]
pub(crate) struct SourceApprovals {
    default: Option<ReviewReason>,
    tools: BTreeMap<String, Option<ReviewReason>>,
}

impl SourceApprovals {
    pub(crate) fn from_entry(entry: &Value) -> Self {
        let rule = |mode: &Value, inherited| match mode.as_str() {
            Some("approve") => None,
            Some("auto") if inherited => None,
            Some("prompt") => Some(ReviewReason::User),
            _ => Some(ReviewReason::Source),
        };
        Self {
            default: entry
                .get("default_tools_approval_mode")
                .filter(|m| !m.is_null())
                .and_then(|m| rule(m, true)),
            tools: entry["tools"]
                .as_object()
                .into_iter()
                .flatten()
                // Enabling a tool is independent of requiring approval.
                // Only a declared mode can override the source default.
                .filter_map(|(name, settings)| {
                    settings
                        .get("approval_mode")
                        .map(|mode| (name.clone(), rule(mode, false)))
                })
                .collect(),
        }
    }

    pub(crate) fn requirement(&self, name: &str) -> Option<ReviewReason> {
        self.tools.get(name).copied().unwrap_or(self.default)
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
        // Claude's SDK projects MCP annotation names without the Hint
        // suffix. A restrictive value wins if both forms are present.
        let annotations = &tool["annotations"];
        annotations["destructive"] == true
            || annotations["readOnly"] == false
            || [tool, annotations]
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

    /// After checking the live assignment, account, transport, tool and
    /// request identity, an adapter may identify a discretionary callback
    /// with None. Never let a role, tool hint or full grant waive an
    /// independent review. Denials must be enforced before asking.
    pub(crate) fn review(self, requirement: Option<ReviewReason>) -> Option<ReviewReason> {
        requirement.or_else(|| (!self.full()).then_some(ReviewReason::Multplx))
    }

    pub(crate) fn shared_review(
        self,
        rules: &SourceApprovals,
        tool: &str,
    ) -> Result<Option<ReviewReason>, &'static str> {
        if !self.external_decision() {
            return Err("Read Only cannot verify that this service prevents changes.");
        }
        Ok(self.review(rules.requirement(tool)))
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
    fn inherited_auto_follows_the_effective_grant_but_tool_restrictions_survive() {
        let rules = SourceApprovals::from_entry(&json!({
            "default_tools_approval_mode":"auto",
            "tools":{"confirm":{"approval_mode":"prompt"}, "write":{"approval_mode":"writes"},
                     "classify":{"approval_mode":"auto"}, "unknown":{"approval_mode":"future"}}
        }));
        let full = McpPolicy::new(FileAccess::FullAccess);
        assert_eq!(full.shared_review(&rules, "search"), Ok(None));
        assert_eq!(
            full.shared_review(&rules, "confirm"),
            Ok(Some(ReviewReason::User))
        );
        for tool in ["write", "classify", "unknown"] {
            assert_eq!(
                full.shared_review(&rules, tool),
                Ok(Some(ReviewReason::Source))
            );
        }
        assert_eq!(
            McpPolicy::new(FileAccess::WorkspaceEdit).shared_review(&rules, "search"),
            Ok(Some(ReviewReason::Multplx))
        );
        assert!(
            McpPolicy::new(FileAccess::ReadOnly)
                .shared_review(&rules, "search")
                .is_err()
        );
    }

    #[test]
    fn enabled_only_tool_inherits_its_source_rule() {
        for (mode, expected) in [
            ("auto", None),
            ("prompt", Some(ReviewReason::User)),
            ("writes", Some(ReviewReason::Source)),
        ] {
            let rules = SourceApprovals::from_entry(&json!({
                "default_tools_approval_mode": mode,
                "tools": {"search": {"enabled": true}, "unknown": {"approval_mode": "future"}}
            }));
            assert_eq!(rules.requirement("search"), expected);
            assert_eq!(rules.requirement("unknown"), Some(ReviewReason::Source));
        }
    }

    #[test]
    fn every_independent_gate_survives_full_access() {
        for mode in [
            FileAccess::FullAccess,
            FileAccess::WorkspaceEdit,
            FileAccess::ReadOnly,
        ] {
            let policy = McpPolicy::new(mode);
            for reason in [
                ReviewReason::Provider,
                ReviewReason::Organization,
                ReviewReason::Authentication,
                ReviewReason::Source,
                ReviewReason::User,
                ReviewReason::Input,
                ReviewReason::Multplx,
            ] {
                assert_eq!(policy.review(Some(reason)), Some(reason));
                assert!(!reason.summary("Adapter").is_empty());
            }
        }
    }

    #[test]
    fn source_rules_only_restrict_shared_access() {
        for mode in ["prompt", "writes"] {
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
