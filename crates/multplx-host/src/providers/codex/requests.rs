//! Server RPC ids are connection-local and may be either strings or numbers.
//! A tool's callId, in contrast, is durable and scopes the host receipt.
use super::*;

#[derive(Default)]
pub(super) struct Requests {
    seen: BTreeSet<String>,
    calls: BTreeMap<String, Value>,
    permissions: BTreeMap<String, (Value, &'static str)>,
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

impl Adapter {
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
                let item = key(&p["itemId"])?;
                let decisions = p["availableDecisions"].as_array();
                let allows = |value: &str| decisions.is_none_or(|ds| ds.iter().any(|d| d == value));
                // Never grant a session, network rule, expanded writable root
                // or other permission hidden behind a binary user decision.
                if !self.config.writable
                    || !allows("accept")
                    || (!allows("decline") && !allows("cancel"))
                    || !p["grantRoot"].is_null()
                    || !p["networkApprovalContext"].is_null()
                    || !p["additionalPermissions"].is_null()
                    || (command
                        && (p["cwd"] != json!(self.config.cwd) || p["kind"] == "writeStdin"))
                {
                    if !allows("decline") && !allows("cancel") {
                        return Err(Error::Policy);
                    }
                    return Ok(vec![reply(
                        id,
                        json!({"decision":if allows("decline"){"decline"}else{"cancel"}}),
                    )]);
                }
                let action = if command {
                    text(&p["command"])?
                } else {
                    text(&p["reason"]).unwrap_or("Apply the proposed file changes")
                };
                if action.len() > 4096 || action.contains(['\0', '\r']) {
                    return Err(Error::Policy);
                }
                let summary = format!(
                    "Allow once in {} (item {item})?\n{action}",
                    self.config.cwd.display()
                );
                self.requests.permissions.insert(
                    request.clone(),
                    (
                        id.clone(),
                        if allows("decline") {
                            "decline"
                        } else {
                            "cancel"
                        },
                    ),
                );
                event(Event::Permission {
                    id: request,
                    summary,
                })
            }
            "item/permissions/requestApproval" => {
                reply(id, json!({"permissions":{},"scope":"turn"}))
            }
            "mcpServer/elicitation/request" => reply(id, json!({"action":"decline"})),
            "item/tool/requestUserInput" => reply(id, json!({"answers":{}})),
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
        let (id, negative) = self
            .requests
            .permissions
            .remove(permission)
            .ok_or(Error::Stale)?;
        Ok(vec![
            reply(&id, json!({"decision":if allow{"accept"}else{negative}})),
            event(Event::Resolved(permission.into())),
        ])
    }
    pub(super) fn resolved(&mut self, p: &Value) -> Outputs {
        if p["threadId"] != self.session {
            return Err(Error::Stale);
        }
        let id = rpc_key(&p["requestId"])?;
        if self.requests.permissions.remove(&id).is_some() {
            return Ok(vec![event(Event::Resolved(id))]);
        }
        if self.requests.calls.values().any(|r| r == &p["requestId"]) {
            return Err(Error::Uncertain);
        }
        Ok(vec![])
    }
    pub(super) fn settled(&self) -> bool {
        self.requests.calls.is_empty()
            && self.requests.permissions.is_empty()
            && self.tools.is_empty()
    }
}
