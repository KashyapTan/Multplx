//! Separate our --settings callback from actual restrictions on this tool.
//! Keep only matchers and provenance, never hook bodies or account settings.
use crate::providers::policy::ReviewReason;
use serde_json::Value;

// Only the correlated get_hooks_listing response supplies activity. In
// particular, safe mode alone cannot switch off organization requirements.
// Unknown or conflicting evidence is never proof of inactivity.
pub(super) fn hooks_enabled(listing: &Value) -> Option<bool> {
    if !listing["policy"]["allDisabled"].as_bool()? {
        return Some(true);
    }
    let personal_only = listing["hooks"].as_array()?.iter().all(|hook| {
        matches!(
            hook["source"].as_str(),
            Some("userSettings" | "localSettings")
        ) && hook.get("enabled").is_none_or(|v| v == false)
            && hook.get("managed").is_none_or(|v| v == false)
    });
    (listing["policy"]["policyHookCount"].as_u64() == Some(0)
        && listing["safeMode"]["managedHooksStillApply"] == false
        && personal_only)
        .then_some(false)
}

// Identical event names have a single inventory row. Retain managed
// provenance for that row and for the first applicable hook requirement.
pub(super) fn hook_rows(hooks: &[Value]) -> impl Iterator<Item = &Value> {
    hooks
        .iter()
        .filter(|hook| hook["source"] == "policySettings")
        .chain(
            hooks
                .iter()
                .filter(|hook| hook["source"] != "policySettings"),
        )
}

#[derive(Default)]
pub(super) struct Checks {
    settings_verified: bool,
    hooks_verified: bool,
    malformed_deny: bool,
    rules: Vec<Rule>,
}

#[derive(Clone, Copy)]
pub(super) struct Subject<'a> {
    pub name: &'a str,
    pub server: Option<&'a str>,
    pub input: &'a Value,
}

struct Rule {
    matcher: String,
    review: ReviewReason,
    deny: bool,
    hook: Option<Hook>,
}

enum Hook {
    PersonalPreToolUse,
    Other,
}

impl Rule {
    fn applies(&self, subject: Subject<'_>) -> bool {
        let tool = subject.name;
        if self.hook.is_some() {
            // Only prove disjointness for literal tool alternatives. Complex
            // patterns, absent matchers and unknown syntax require review.
            return self.matcher.split('|').any(|part| {
                part.is_empty()
                    || !part
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
                    || part == tool
            });
        }
        let (name, argument) = match self.matcher.split_once('(') {
            Some((name, rest)) if rest.ends_with(')') => (name, Some(&rest[..rest.len() - 1])),
            _ => (self.matcher.as_str(), None),
        };
        if let Some(scope) = argument.filter(|value| *value != "*")
            && name == tool
        {
            // Claude owns path, glob and command semantics. A scoped file
            // rule is not a blanket ban. Mirror exact denials and retain
            // mandatory provider callbacks for all other file operations.
            match tool {
                "Read" | "Edit" | "Write" | "Glob" | "Grep" => {
                    return subject.input["file_path"] == scope || subject.input["path"] == scope;
                }
                "Bash" => return subject.input["command"] == scope,
                "Skill"
                    if scope
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || b"_-.:".contains(&c)) =>
                {
                    return subject.input["skill"] == scope;
                }
                _ => {}
            }
        }
        if name == "*" || name == tool || subject.server == Some(name) {
            return true;
        }
        if let Some(prefix) = name.strip_suffix('*')
            && !prefix.contains('*')
        {
            return tool.starts_with(prefix);
        }
        name.is_empty()
            || !name
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"_-".contains(&c))
    }
}

impl Checks {
    pub(super) fn settings(&mut self, settings: &Value, expected: &Value) {
        let ours = &expected["permissions"]["ask"];
        let mut flags = 0;
        let mut verified = true;
        // Always read effective denials, even without a source breakdown.
        for source in settings["sources"].as_array().into_iter().flatten() {
            let permissions = &source["settings"]["permissions"];
            let reason = match source["source"].as_str() {
                Some("flagSettings") => {
                    flags += 1;
                    verified &= &permissions["ask"] == ours;
                    ReviewReason::Provider
                }
                Some("policySettings") => ReviewReason::Organization,
                Some("userSettings" | "projectSettings" | "localSettings") => ReviewReason::User,
                _ => {
                    verified = false;
                    ReviewReason::Provider
                }
            };
            verified &= source["settings"].is_object();
            let skip = (source["source"] == "flagSettings").then_some(ours);
            verified &= self.permissions(permissions, reason, skip);
        }
        // Claude can deduplicate equal flag and organization/user rules. Only
        // subtract our callback from the flag source and merged projection.
        verified &= self.permissions(
            &settings["effective"]["permissions"],
            ReviewReason::Provider,
            Some(ours),
        );
        self.settings_verified = flags == 1 && verified;
    }

    fn permissions(
        &mut self,
        permissions: &Value,
        reason: ReviewReason,
        skip: Option<&Value>,
    ) -> bool {
        let mut valid = permissions.is_null() || permissions.is_object();
        for (key, deny) in [("ask", false), ("deny", true)] {
            let values = &permissions[key];
            if values.is_null() {
                // Claude also represents an unset source list as null.
                continue;
            }
            let Some(items) = values.as_array() else {
                self.malformed_deny |= deny;
                valid = false;
                continue;
            };
            for item in items {
                if !deny
                    && skip
                        .and_then(Value::as_array)
                        .is_some_and(|list| list.contains(item))
                {
                    continue;
                }
                let Some(matcher) = item.as_str() else {
                    self.malformed_deny |= deny;
                    valid = false;
                    continue;
                };
                self.rules.push(Rule {
                    matcher: matcher.into(),
                    review: reason,
                    deny,
                    hook: None,
                });
            }
        }
        valid
    }

    pub(super) fn hooks(&mut self, listing: &Value) {
        let Some(hooks) = listing["hooks"].as_array() else {
            return;
        };
        let enabled = hooks_enabled(listing);
        let mut managed = 0;
        for hook in hook_rows(hooks) {
            let reason = if hook["source"] == "policySettings" {
                managed += 1;
                ReviewReason::Organization
            } else {
                ReviewReason::Provider
            };
            match hook["event"].as_str() {
                Some("PreToolUse" | "PermissionRequest") if enabled == Some(false) => {}
                Some("PreToolUse" | "PermissionRequest") => self.rules.push(Rule {
                    matcher: hook["matcher"].as_str().unwrap_or_default().into(),
                    review: reason,
                    deny: false,
                    hook: Some(
                        if hook["event"] == "PreToolUse"
                            && hook["source"] == "userSettings"
                            && hook["type"] == "command"
                            && hook.get("managed").is_none_or(|v| v == false)
                            && enabled == Some(true)
                        {
                            Hook::PersonalPreToolUse
                        } else {
                            Hook::Other
                        },
                    ),
                }),
                Some(
                    "PostToolUse" | "PostToolUseFailure" | "SessionStart" | "SessionEnd"
                    | "PreCompact" | "PostCompact" | "UserPromptSubmit" | "Stop" | "StopFailure"
                    | "SubagentStart" | "SubagentStop" | "Notification" | "TaskCompleted"
                    | "TeammateIdle" | "WorktreeCreate" | "WorktreeRemove" | "ConfigChange"
                    | "PreModelSwitch" | "PostModelSwitch" | "InstructionsLoaded" | "CwdChanged"
                    | "FileChanged",
                ) => {}
                _ => return,
            }
        }
        self.hooks_verified = listing["policy"]["policyHookCount"].as_u64() == Some(managed);
    }

    pub(super) fn denied(&self, tool: Subject<'_>) -> bool {
        self.malformed_deny
            || self
                .rules
                .iter()
                .any(|rule| rule.deny && rule.applies(tool))
    }

    pub(super) fn review(&self, tool: Subject<'_>) -> Option<ReviewReason> {
        self.review_callback(tool, false)
    }

    pub(super) fn review_callback(
        &self,
        tool: Subject<'_>,
        attested_mcp: bool,
    ) -> Option<ReviewReason> {
        self.rules
            .iter()
            .filter(|rule| !(attested_mcp && matches!(rule.hook, Some(Hook::PersonalPreToolUse))))
            .find(|rule| rule.applies(tool))
            .map(|rule| rule.review)
            .or_else(|| {
                (!(self.settings_verified && self.hooks_verified)).then_some(ReviewReason::Provider)
            })
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    fn mcp(name: &str) -> Subject<'_> {
        Subject {
            name,
            server: name.rsplit_once("__").map(|(s, _)| s),
            input: &Value::Null,
        }
    }

    fn policy(sources: Vec<Value>, hooks: Value) -> Checks {
        let ours = json!({"permissions":{"ask":["mcp__*"]}});
        let mut settings =
            json!({"effective":ours,"sources":[{"source":"flagSettings","settings":ours}]});
        settings["sources"].as_array_mut().unwrap().extend(sources);
        let mut checks = Checks::default();
        checks.settings(&settings, &ours);
        checks.hooks(&hooks);
        checks
    }

    #[test]
    fn hook_rules_cannot_leak_across_tools_or_override_denials() {
        let checks = policy(
            vec![
                json!({"source":"userSettings","settings":{"permissions":{
                    "ask":["mcp__A"],"deny":["mcp__B__write"]
                }}}),
                json!({"source":"localSettings","settings":{"permissions":{"ask":null,"deny":null}}}),
            ],
            json!({"policy":{"policyHookCount":1},"hooks":[
                {"source":"policySettings","event":"PreToolUse","matcher":"mcp__C__read|Bash"},
                {"event":"SessionStart"}
            ]}),
        );
        assert_eq!(checks.review(mcp("mcp__A__read")), Some(ReviewReason::User));
        assert_eq!(
            checks.review(mcp("mcp__C__read")),
            Some(ReviewReason::Organization)
        );
        assert_eq!(checks.review(mcp("mcp__C__write")), None);
        assert_eq!(checks.review(mcp("mcp__AB__read")), None);
        assert!(checks.denied(mcp("mcp__B__write")));
        assert!(!checks.denied(mcp("mcp__B__read")));
    }

    #[test]
    fn scoped_rules_apply_to_the_subject_and_the_resolved_server() {
        let checks = policy(
            vec![json!({"source":"policySettings","settings":{"permissions":{
                "deny":["Read(private)", "Skill(private)", "mcp__A"]
            }}})],
            json!({"policy":{"policyHookCount":0},"hooks":[]}),
        );
        for (name, field) in [("Read", "file_path"), ("Skill", "skill")] {
            for target in ["private", "public"] {
                let input = json!({(field):target});
                let subject = Subject {
                    name,
                    server: None,
                    input: &input,
                };
                assert_eq!(checks.denied(subject), target == "private");
            }
        }
        let tool = Subject {
            name: "mcp__A__B__read",
            server: Some("mcp__A"),
            input: &Value::Null,
        };
        assert!(checks.denied(tool));
        assert!(!checks.denied(Subject {
            server: Some("mcp__A__B"),
            ..tool
        }));
    }

    #[test]
    fn effective_denials_are_binding_even_without_source_details() {
        for denied in [json!(["mcp__A__lookup"]), json!(true), json!([null])] {
            let mut checks = Checks::default();
            checks.settings(
                &json!({"effective":{"permissions":{"deny":denied}}}),
                &json!({}),
            );
            assert!(checks.denied(mcp("mcp__A__lookup")));
            assert!(checks.review(mcp("mcp__A__lookup")).is_some());
        }
    }

    #[test]
    fn only_an_explicitly_disabled_personal_listing_is_inactive() {
        let listing = json!({
            "policy":{"allDisabled":true,"policyHookCount":0},
            "safeMode":{"managedHooksStillApply":false},
            "hooks":[{"source":"userSettings","event":"PreToolUse"},
                     {"source":"localSettings","event":"PermissionRequest"}]
        });
        let request = mcp("mcp__A__lookup");
        assert_eq!(hooks_enabled(&listing), Some(false));
        assert_eq!(policy(vec![], listing.clone()).review(request), None);
        for (path, value) in [
            ("/policy/allDisabled", json!(false)),
            ("/policy/allDisabled", Value::Null),
            ("/safeMode/managedHooksStillApply", json!(true)),
            ("/safeMode/managedHooksStillApply", Value::Null),
            ("/policy/policyHookCount", json!(1)),
            ("/policy/policyHookCount", Value::Null),
            ("/hooks/0/source", json!("policySettings")),
            ("/hooks/0/source", json!("plugin")),
            ("/hooks/0/source", json!("projectSettings")),
            ("/hooks/0/source", Value::Null),
        ] {
            let mut uncertain = listing.clone();
            *uncertain.pointer_mut(path).unwrap() = value;
            assert_ne!(hooks_enabled(&uncertain), Some(false));
            assert!(policy(vec![], uncertain).review(request).is_some());
        }
    }

    #[test]
    fn missing_or_uncertain_controls_never_establish_a_routine_callback() {
        for hooks in [
            Value::Null,
            json!({"policy":{"policyHookCount":1},"hooks":[]}),
            json!({"policy":{"policyHookCount":0},"hooks":[{"event":"FutureHook"}]}),
            json!({"policy":{"policyHookCount":0},"hooks":[{"event":"PermissionRequest","matcher":"^mcp__.*"}]}),
        ] {
            assert!(policy(vec![], hooks).review(mcp("mcp__A__read")).is_some());
        }
        for source in [
            json!({"source":"futureSettings","settings":{}}),
            json!({"source":"userSettings","settings":{"permissions":{"ask":true}}}),
            json!({"source":"userSettings","settings":{"permissions":{"deny":[{}]}}}),
            json!({"source":"flagSettings","settings":{"permissions":{"ask":["mcp__*"]}}}),
        ] {
            let hooks = json!({"policy":{"policyHookCount":0},"hooks":[]});
            assert!(
                policy(vec![source], hooks)
                    .review(mcp("mcp__A__read"))
                    .is_some()
            );
        }
    }
}
