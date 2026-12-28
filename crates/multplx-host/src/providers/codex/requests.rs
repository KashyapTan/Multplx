//! Server RPC ids are connection-local and may be either strings or numbers.
//! A tool's callId, in contrast, is durable and scopes the host receipt.
use super::*;
use crate::providers::policy::{McpPolicy, ReviewReason};

mod approval;
mod interactive;
mod registrations;
pub(super) use approval::ActiveMcp;
pub(super) use registrations::Registrations;

pub(crate) const INTERACTIVE_REFUSAL: &str = "Codex requested input that Multplx cannot safely collect. Use the provider’s own interface for sign-in or verification. Ask for a plain, non-sensitive question for other input.";

#[derive(Default)]
pub(super) struct Requests {
    seen: BTreeSet<String>,
    prompts: BTreeMap<String, interactive::Prompt>,
    verifying: BTreeMap<u64, interactive::Verification>,
    calls: BTreeMap<String, Value>,
    permissions: BTreeMap<String, Pending>,
    files: BTreeMap<String, patch::Preview>,
    cancellations: BTreeMap<String, Cancellation>,
}

struct Cancellation {
    item: String,
    resolved: bool,
    declined: bool,
}

struct Pending {
    id: Value,
    negative: &'static str,
    file: Option<String>,
    command: Option<String>,
}

fn reply(id: &Value, result: Value) -> Output {
    Output::Send(json!({"id":id,"result":result}))
}
fn rpc_key(id: &Value) -> Result<String> {
    if id.is_i64() {
        Ok(format!("n{id}"))
    } else {
        Ok(format!("s{}", key(id)?))
    }
}

fn decline_file(id: &Value) -> Vec<Output> {
    vec![
        reply(id, json!({"decision":"decline"})),
        event(Event::Progress(patch::REFUSAL.into())),
    ]
}

impl Adapter {
    pub(super) fn file_change(&mut self, item: &str, changes: Option<&Value>) -> Vec<Output> {
        let next = changes.and_then(|value| patch::Preview::new(&self.config.cwd, value));
        let old = self.requests.files.remove(item);
        let changed = next != old;
        if let Some(preview) = next {
            self.requests.files.insert(item.into(), preview);
        }
        let mut out = vec![];
        if changed {
            self.requests.permissions.retain(|key, pending| {
                if pending.file.as_deref() != Some(item) {
                    return true;
                }
                if changes.is_some() {
                    out.extend(decline_file(&pending.id));
                }
                out.push(event(Event::Resolved(key.clone())));
                false
            });
        }
        out
    }

    pub(super) fn server_request(&mut self, id: &Value, method: &str, p: &Value) -> Outputs {
        // A replayed approval, elicitation or tool RPC during recovery is
        // evidence of unfinished work, even when the thread looked idle.
        if matches!(self.phase, Phase::Resuming | Phase::Settling) {
            return Err(Error::Uncertain);
        }
        let request = rpc_key(id)?;
        if self.requests.seen.len() >= 8192 {
            return Err(Error::Oversize);
        }
        if !self.requests.seen.insert(request.clone()) {
            return Err(Error::Stale);
        }
        if self.phase != Phase::Active || p["threadId"] != self.session || p["turnId"] != self.turn
        {
            return Ok(vec![Output::Send(
                json!({"id":id,"error":{"code":-32600,"message":"No matching active turn"}}),
            )]);
        }
        let output = match method {
            "item/tool/call" => {
                let call = key(&p["callId"])?;
                let name = key(&p["tool"])?;
                if !p["namespace"].is_null()
                    || !p["arguments"].is_object()
                    || !self.config.tools.iter().any(|spec| spec["name"] == name)
                {
                    return Ok(vec![reply(id, json!({"success":false,"contentItems":[]}))]);
                }
                if self
                    .requests
                    .calls
                    .insert(call.clone(), id.clone())
                    .is_some()
                {
                    return Err(Error::Stale);
                }
                event(Event::Call {
                    id: call,
                    name,
                    args: p["arguments"].clone(),
                })
            }
            "item/commandExecution/requestApproval" | "item/fileChange/requestApproval" => {
                let command = method.starts_with("item/commandExecution/");
                let item = match key(&p["itemId"]) {
                    Ok(item) => item,
                    Err(_) if !command => return Ok(decline_file(id)),
                    Err(err) => return Err(err),
                };
                let decisions = p["availableDecisions"].as_array();
                if !p["availableDecisions"].is_null() && decisions.is_none() {
                    return Err(Error::Policy);
                }
                let allows = |value: &str| decisions.is_none_or(|ds| ds.iter().any(|d| d == value));
                // Never grant a session, network rule, expanded writable root
                // or other permission hidden behind a binary user decision.
                let read_only = !(self.config.writable || self.config.full_access);
                if read_only
                    || !interactive::safe_command(&item)
                    || !allows("accept")
                    || (!allows("decline") && !allows("cancel"))
                    || !p["grantRoot"].is_null()
                    || !p["networkApprovalContext"].is_null()
                    || !p["additionalPermissions"].is_null()
                    || (command
                        && (p["cwd"] != json!(self.config.cwd)
                            || !matches!(p.get("kind"), None | Some(Value::String(_)))
                            || p["kind"]
                                .as_str()
                                .is_some_and(|s| !matches!(s, "command" | "humanCommand"))
                            || (!p["environmentId"].is_null() && p["environmentId"] != "local")
                            || p["command"].as_str().is_none_or(|s| {
                                s.trim().is_empty() || !interactive::safe_command(s)
                            })))
                {
                    if !allows("decline") && !allows("cancel") {
                        return Err(Error::Policy);
                    }
                    if !command && allows("decline") {
                        return Ok(decline_file(id));
                    }
                    let mut outputs = vec![reply(
                        id,
                        json!({"decision":if allows("decline"){"decline"}else{"cancel"}}),
                    )];
                    if command {
                        // The driver sends the exact negative response first.
                        // This is not confirmation of a terminal turn outcome.
                        outputs.push(event(Event::CommandRefused(if read_only {
                            CommandRefusal::ReadOnly
                        } else {
                            CommandRefusal::UnsupportedScope
                        })));
                    }
                    return Ok(outputs);
                }
                let action = if command {
                    text(&p["command"])?
                } else if let Some(preview) = self.requests.files.get(&item)
                    && preview.matches(&self.config.cwd, p)
                    && !self
                        .requests
                        .permissions
                        .values()
                        .any(|pending| pending.file.as_deref() == Some(&item))
                {
                    &preview.text
                } else {
                    return Ok(decline_file(id));
                };
                if action.len() > 4096 || action.contains(['\0', '\r']) {
                    return Err(Error::Policy);
                }
                let policy = McpPolicy::for_config(&self.config);
                let reason = policy
                    .review(Some(ReviewReason::Provider))
                    .ok_or(Error::Policy)?;
                // Keep the exact path header used by CodexPermissionReview
                // for safe path copying and a verbatim command/patch preview.
                let summary = format!(
                    "Allow once in {} (item {item})?\n{action}",
                    self.config.cwd.display()
                );
                self.requests.permissions.insert(
                    request.clone(),
                    Pending {
                        id: id.clone(),
                        negative: if allows("decline") {
                            "decline"
                        } else {
                            "cancel"
                        },
                        command: command.then(|| item.clone()),
                        file: (!command).then_some(item),
                    },
                );
                event(Event::Permission {
                    reason,
                    id: request,
                    summary,
                })
            }
            "item/permissions/requestApproval" => {
                reply(id, json!({"permissions":{},"scope":"turn"}))
            }
            "mcpServer/elicitation/request" => return self.interactive(id, p, true),
            "item/tool/requestUserInput" => return self.interactive(id, p, false),
            _ => Output::Send(
                json!({"id":id,"error":{"code":-32601,"message":"Unsupported request"}}),
            ),
        };
        Ok(vec![output])
    }
    pub(super) fn tool_reply(&mut self, call: &str, result: Value, error: bool) -> Outputs {
        if !matches!(self.phase, Phase::Active | Phase::Stopping) {
            return Err(Error::Stale);
        }
        let id = self.requests.calls.remove(call).ok_or(Error::Stale)?;
        Ok(vec![reply(
            &id,
            json!({"success":!error,"contentItems":[{"type":"inputText","text":result.to_string()}]}),
        )])
    }
    pub(super) fn decide(&mut self, permission: &str, allow: bool) -> Outputs {
        if self.requests.prompts.contains_key(permission) {
            return self.decide_prompt(permission, allow);
        }
        let pending = self
            .requests
            .permissions
            .remove(permission)
            .ok_or(Error::Stale)?;
        // Both supported pins can offer cancel as the only negative
        // response. The choice alone is not proof that Codex declined it.
        if !allow
            && pending.negative == "cancel"
            && let Some(item) = pending.command
            && self
                .tools
                .get(&item)
                .is_some_and(|kind| kind == "commandExecution")
        {
            self.requests.cancellations.insert(
                permission.into(),
                Cancellation {
                    item,
                    resolved: false,
                    declined: false,
                },
            );
        }
        if allow
            && let Some(file) = pending.file
            && !self
                .requests
                .files
                .get(&file)
                .is_some_and(|p| p.matches(&self.config.cwd, &Value::Null))
        {
            let mut out = decline_file(&pending.id);
            out.push(event(Event::Resolved(permission.into())));
            return Ok(out);
        }
        Ok(vec![
            reply(
                &pending.id,
                json!({"decision":if allow{"accept"}else{pending.negative}}),
            ),
            event(Event::Resolved(permission.into())),
        ])
    }
    pub(super) fn resolved(&mut self, p: &Value) -> Outputs {
        if p["threadId"] != self.session {
            return Err(Error::Stale);
        }
        let id = rpc_key(&p["requestId"])?;
        if self.resolve_verification(&p["requestId"]) {
            return Ok(vec![]);
        }
        if let Some(cancel) = self.requests.cancellations.get_mut(&id) {
            cancel.resolved = true;
        }
        if let Some(key) = self
            .requests
            .prompts
            .iter()
            .find_map(|(key, prompt)| (prompt.rpc == p["requestId"]).then(|| key.clone()))
        {
            if let Some(prompt) = self.requests.prompts.remove(&key) {
                self.declined_prompt(&prompt);
            }
            return Ok(vec![event(Event::Resolved(key))]);
        }
        if self.requests.permissions.remove(&id).is_some() {
            return Ok(vec![event(Event::Resolved(id))]);
        }
        if self.requests.calls.values().any(|r| r == &p["requestId"]) {
            return Err(Error::Uncertain);
        }
        Ok(vec![])
    }
    pub(super) fn command_declined(&mut self, item: &str) {
        for cancel in self
            .requests
            .cancellations
            .values_mut()
            .filter(|c| c.item == item)
        {
            cancel.declined = true;
        }
    }
    pub(super) fn denial_confirmed(&self) -> bool {
        self.requests
            .cancellations
            .values()
            .any(|c| c.resolved && c.declined)
    }
    pub(super) fn settled(&self) -> bool {
        self.requests.calls.is_empty()
            && self.requests.permissions.is_empty()
            && self.requests.prompts.is_empty()
            && self.requests.verifying.is_empty()
            && self.tools.is_empty()
    }
}
