use super::{Error, Event, Value};
use crate::protocol::MAX_FRAME_BYTES;
use sha2::{Digest, Sha256};
use std::{
    collections::{HashMap, HashSet},
    time::{Duration, Instant},
};

struct Request {
    rpc: Value,
    name: String,
    args: Value,
    intent: [u8; 32],
    bytes: usize,
    received: Instant,
}

#[derive(Default)]
pub(super) struct Calls {
    // ACP notifications and the private stream can arrive in either order.
    observed: HashMap<String, [u8; 32]>,
    permissions: HashMap<String, String>,
    denied: HashSet<String>,
    waiting: Vec<Request>,
    replies: HashMap<String, Value>,
    routed: HashSet<String>,
    rpc_seen: HashSet<Value>,
}

fn intent(name: &str, mut args: Value) -> Result<[u8; 32], Error> {
    if !args.is_object() {
        return Err(Error::Protocol);
    }
    args.sort_all_objects();
    let data = serde_json::to_vec(&(name, args)).map_err(|_| Error::Protocol)?;
    Ok(Sha256::digest(data).into())
}

impl Calls {
    // ACP permission decisions are independent of the MCP stream. A
    // matching tool_call observation must never override a user's refusal.
    pub(super) fn decide(&mut self, id: &str, allow: bool) -> Result<(), Error> {
        let tool = self.permissions.remove(id).ok_or(Error::Stale)?;
        if !allow {
            self.denied.insert(tool);
        }
        Ok(())
    }

    pub(super) fn observe(&mut self, frame: &Value) -> Result<(), Error> {
        if let Some(rpc) = frame.get("id")
            && frame["method"] == "session/request_permission"
        {
            let id = frame["params"]["toolCall"]["toolCallId"]
                .as_str()
                .ok_or(Error::Protocol)?;
            let key = crate::providers::cursor::permission_id(rpc);
            let tool = format!("mcp.{id}");
            if self.routed.contains(&tool) || self.permissions.insert(key, tool).is_some() {
                return Err(Error::Stale);
            }
            return Ok(());
        }
        let update = &frame["params"]["update"];
        if frame.get("id").is_some()
            || frame["method"] != "session/update"
            || !matches!(
                update["sessionUpdate"].as_str(),
                Some("tool_call" | "tool_call_update")
            )
        {
            return Ok(());
        }
        let id = update["toolCallId"].as_str().ok_or(Error::Protocol)?;
        let id = format!("mcp.{id}");
        if matches!(
            update["status"].as_str(),
            Some("completed" | "failed" | "cancelled")
        ) {
            self.observed.remove(&id);
            if self.replies.contains_key(&id) {
                return Err(Error::Uncertain);
            }
            return Ok(());
        }
        let raw = &update["rawInput"];
        if raw.is_null() {
            return Ok(());
        }
        if raw["providerIdentifier"] != "multplx" {
            return if self.observed.contains_key(&id) {
                Err(Error::Policy)
            } else {
                Ok(())
            };
        }
        if (update["sessionUpdate"] == "tool_call" || !update["kind"].is_null())
            && update["kind"] != "other"
        {
            return Err(Error::Policy);
        }
        let name = raw["toolName"].as_str().ok_or(Error::Protocol)?;
        let args = match &raw["args"] {
            Value::String(value) => serde_json::from_str(value).map_err(|_| Error::Protocol)?,
            other => other.clone(),
        };
        let key = intent(name, args)?;
        if self.observed.insert(id, key).is_some_and(|old| old != key) {
            return Err(Error::Policy);
        }
        if self.observed.len() > 128 {
            return Err(Error::Oversize);
        }
        Ok(())
    }

    pub(super) fn receive(
        &mut self,
        rpc: Value,
        name: String,
        args: Value,
        bytes: usize,
    ) -> Result<(), Error> {
        if self.waiting.len() + self.replies.len() >= 128
            || self.rpc_seen.len() >= 4096
            || self.waiting.iter().map(|r| r.bytes).sum::<usize>() + bytes > MAX_FRAME_BYTES
        {
            return Err(Error::Oversize);
        }
        if !self.rpc_seen.insert(rpc.clone()) {
            return Err(Error::Stale);
        }
        self.waiting.push(Request {
            rpc,
            intent: intent(&name, args.clone())?,
            name,
            args,
            bytes,
            received: Instant::now(),
        });
        Ok(())
    }

    pub(super) fn next(&mut self, active: bool) -> Result<Option<Event>, Error> {
        for (index, request) in self.waiting.iter().enumerate() {
            if request.received.elapsed() > Duration::from_secs(5) {
                return Err(Error::Protocol);
            }
            if !active {
                continue;
            }
            let mut matches = self
                .observed
                .iter()
                .filter(|(id, key)| **key == request.intent && !self.routed.contains(*id));
            let Some((id, _)) = matches.next() else {
                continue;
            };
            if self.denied.contains(id) {
                return Err(Error::Policy);
            }
            if self.permissions.values().any(|pending| pending == id) {
                continue;
            }
            // Identical concurrent actions lack an unambiguous reply route.
            if matches.next().is_some() {
                return Err(Error::Uncertain);
            }
            let request = self.waiting.remove(index);
            self.routed.insert(id.clone());
            self.replies.insert(id.clone(), request.rpc);
            return Ok(Some(Event::Call {
                id: id.clone(),
                name: request.name,
                args: request.args,
            }));
        }
        Ok(None)
    }

    pub(super) fn reply(&mut self, id: &str) -> Result<Value, Error> {
        self.replies.remove(id).ok_or(Error::Stale)
    }
}
