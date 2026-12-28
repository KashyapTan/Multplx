//! Resolve missing native registrations on the same live connection. Only
//! the original matching form can consume the result. Never cache it for
//! a later item, even one invoking the same plugin with identical arguments.
use super::*;
use crate::providers::codex::requests::registrations::Lookup;
use std::time::{Duration, Instant};

pub(super) const MAX_PENDING: usize = 32;

pub(in crate::providers::codex::requests) struct Verification {
    pub(super) prompt: Prompt,
    deadline: Instant,
}

impl Verification {
    pub(super) fn new(prompt: Prompt) -> Self {
        Self {
            prompt,
            deadline: Instant::now() + Duration::from_secs(4),
        }
    }
}

enum Decision {
    AllowOnce,
    Review,
    Require(ReviewReason),
    Decline,
}

impl Lookup {
    pub(super) fn query(
        &self,
        thread: &str,
        (server, environment): &(String, Value),
    ) -> (Rpc, Value) {
        match self {
            Self::Plugin { .. } => {
                // Both selectors are required. Unscoped inventory requests
                // can start new connections, including unrelated servers.
                let mut params = json!({
                    "threadId":thread, "serverName":server, "detail":"toolsAndAuthOnly"
                });
                if !environment.is_null() {
                    params["environmentId"] = environment.clone();
                }
                (Rpc::NativeServer, params)
            }
            Self::App(_) => (
                Rpc::NativeApps,
                json!({"threadId":thread, "forceRefresh":false}),
            ),
        }
    }

    fn verify(&self, (server, environment): &(String, Value), result: &Value) -> Decision {
        match self {
            Self::Plugin { id, tool } => {
                let Some([row]) = result["data"].as_array().map(Vec::as_slice) else {
                    return Decision::Review;
                };
                if row["name"] != *server
                    || row["pluginId"] != *id
                    || row["environmentId"] != *environment
                    || row["authStatus"] == "notLoggedIn"
                    || denied(row)
                    || denied(&row["tools"][tool])
                    || matches!(
                        row["runtimeStatus"].as_str(),
                        Some(
                            "authenticationRequired"
                                | "disabled"
                                | "restricted"
                                | "blocked"
                                | "notStarted"
                                | "starting"
                                | "failed"
                                | "cancelled"
                        )
                    )
                {
                    return Decision::Decline;
                }
                let descriptor = &row["tools"][tool];
                if row["requiredHumanApproval"] == true
                    || descriptor["requiredHumanApproval"] == true
                {
                    return Decision::Require(ReviewReason::Provider);
                }
                if !ActiveMcp::auto_possible(&descriptor["annotations"])
                    || restricted(row)
                    || descriptor.is_object() && restricted(descriptor)
                {
                    return Decision::Require(ReviewReason::Source);
                }
                if result.get("nextCursor") != Some(&Value::Null)
                    || row["runtimeStatus"] != "connected"
                    || row.get("toolsError") != Some(&Value::Null)
                    || !matches!(
                        row["authStatus"].as_str(),
                        Some("unsupported" | "bearerToken" | "oAuth")
                    )
                    || descriptor["name"] != *tool
                    || !row["source"].is_null() && row["source"] != "plugin"
                    || !row["connectorId"].is_null()
                {
                    return Decision::Review;
                }
            }
            Self::App(id) => {
                // app/installed is Codex's committed runtime snapshot, not
                // its directory. The exact tool and account link were bound
                // by the reserved router and active appContext at intake.
                let Some(rows) = result["apps"].as_array() else {
                    return Decision::Review;
                };
                let mut matching = rows.iter().filter(|row| row["id"] == *id);
                let Some(row) = matching.next() else {
                    return Decision::Review;
                };
                if denied(row) || row["callable"] == false {
                    return Decision::Decline;
                }
                if row["requiredHumanApproval"] == true {
                    return Decision::Require(ReviewReason::Provider);
                }
                if matching.next().is_some()
                    || row["enabled"] != true
                    || row["callable"] != true
                    || restricted(row)
                {
                    return Decision::Review;
                }
            }
        }
        Decision::AllowOnce
    }
}

fn restricted(value: &Value) -> bool {
    value.get("enabled").is_some_and(|v| v != true)
        || value.get("restricted").is_some_and(|v| v != false)
        || value
            .get("requiredHumanApproval")
            .is_some_and(|v| v != false)
        || value.as_object().is_none_or(|fields| {
            fields.keys().any(|k| {
                let name = k.to_ascii_lowercase();
                k != "requiredHumanApproval"
                    && (name.contains("permission")
                        || name.contains("approval")
                        || name.contains("policy"))
            })
        })
}

fn denied(value: &Value) -> bool {
    value["enabled"] == false
        || value["restricted"] == true
        || value["disabled"] == true
        || value["available"] == false
}

impl Adapter {
    fn retire_verification(&mut self, id: u64) -> Option<Verification> {
        let pending = self.requests.verifying.remove(&id)?;
        if let Some(rpc) = self.waiting.remove(&id) {
            self.discovery.expired.insert(id, rpc);
        }
        Some(pending)
    }

    pub(in crate::providers::codex::requests) fn resolve_verification(
        &mut self,
        rpc: &Value,
    ) -> bool {
        let Some(id) = self
            .requests
            .verifying
            .iter()
            .find_map(|(&id, pending)| (pending.prompt.rpc == *rpc).then_some(id))
        else {
            return false;
        };
        if let Some(pending) = self.retire_verification(id) {
            self.declined_prompt(&pending.prompt);
        }
        true
    }

    pub(super) fn finish_verification(&mut self, item: &str) -> Vec<Output> {
        let Some(id) = self.requests.verifying.iter().find_map(|(&id, pending)| {
            pending
                .prompt
                .source
                .as_ref()
                .is_some_and(|s| s.item == item)
                .then_some(id)
        }) else {
            return vec![];
        };
        self.retire_verification(id)
            .map(|pending| reply(&pending.prompt.rpc, decline(true)))
            .into_iter()
            .collect()
    }

    pub(in crate::providers::codex) fn expire_verifications(
        &mut self,
        now: Instant,
    ) -> Vec<Output> {
        let expired: Vec<_> = self
            .requests
            .verifying
            .iter()
            .filter_map(|(&id, v)| (now >= v.deadline).then_some(id))
            .collect();
        expired
            .into_iter()
            .filter_map(|id| {
                let pending = self.retire_verification(id)?;
                Some(self.finish_lookup(pending.prompt, Err("unavailable")))
            })
            .collect()
    }

    pub(in crate::providers::codex) fn verification_reply(
        &mut self,
        id: u64,
        result: std::result::Result<&Value, &'static str>,
    ) -> Outputs {
        let pending = self.retire_verification(id).ok_or(Error::Stale)?;
        let result = if Instant::now() >= pending.deadline {
            Err("unavailable")
        } else {
            result
        };
        Ok(vec![self.finish_lookup(pending.prompt, result)])
    }

    fn finish_lookup(
        &mut self,
        mut prompt: Prompt,
        result: std::result::Result<&Value, &'static str>,
    ) -> Output {
        let source = prompt
            .source
            .as_ref()
            .expect("only MCP forms have a lookup");
        let active = self.mcp_sources.get(&source.item).filter(|call| {
            self.phase == Phase::Active
                && self.live_source(&prompt)
                && McpPolicy::for_config(&self.config).full()
                && !call.declined
                && call.requests == 1
                && self
                    .mcp_sources
                    .values()
                    .filter(|other| other.identity == source.identity)
                    .count()
                    == 1
        });
        let decision = match (active.and_then(|call| call.lookup.as_ref()), result) {
            (None, _) | (_, Err("auth_required")) => Decision::Decline,
            (_, Err(_)) => Decision::Review,
            (Some(lookup), Ok(result)) => lookup.verify(&source.identity, result),
        };
        match decision {
            Decision::AllowOnce => reply(&prompt.rpc, prompt.result()),
            Decision::Review => self.prompt(prompt, false),
            Decision::Require(reason) => {
                prompt.review = Some(reason);
                self.prompt(prompt, false)
            }
            Decision::Decline => {
                self.declined_prompt(&prompt);
                reply(&prompt.rpc, decline(true))
            }
        }
    }
}
