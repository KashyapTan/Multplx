//! Approval grants belong to a single
//! reverse RPC on a single active session. They never create stored policy.
use super::*;
use std::collections::{BTreeMap, BTreeSet};

struct Tool {
    title: String,
    kind: String,
    locations: Vec<String>,
    active: bool,
    announced: bool,
}
struct Pending {
    rpc: Value,
    tool: String,
    allow: String,
    reject: String,
}
#[derive(Default)]
pub(super) struct Activity {
    pub(super) cursor: bool,
    pub(super) writable: bool,
    tools: BTreeMap<String, Tool>,
    permissions: BTreeMap<String, Pending>,
    seen: BTreeSet<String>,
}

fn label(value: &Value) -> Result<&str, Error> {
    value
        .as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 512 && !s.chars().any(char::is_control))
        .ok_or(Error::Protocol)
}

pub(crate) fn permission_id(id: &Value) -> String {
    if let Some(s) = id.as_str() {
        format!("str-{s}")
    } else {
        format!("num-{id}")
    }
}

impl Activity {
    pub(super) fn settled(&self) -> bool {
        // Cursor also asks standalone decisions without announcing a tool.
        // The decision reply settles these. Announced tools still need
        // their own terminal update, including after interrupt.
        self.permissions.is_empty()
            && self
                .tools
                .values()
                .all(|t| !t.active || self.cursor && !t.announced)
    }

    fn record(&mut self, call: &Value, initial: bool) -> Result<&mut Tool, Error> {
        let id = field(call, "toolCallId")?;
        if self.tools.len() >= 4096 && !self.tools.contains_key(id) {
            return Err(Error::Oversize);
        }
        let tool = self.tools.entry(id.into()).or_insert_with(|| Tool {
            title: String::new(),
            kind: String::new(),
            locations: vec![],
            active: true,
            announced: false,
        });
        if !tool.active || (initial && tool.announced) {
            return Err(Error::Stale);
        }
        tool.announced |= initial;
        if let Some(kind) = call.get("kind").filter(|v| !v.is_null()) {
            let name = label(kind)?;
            let allowed = matches!(name, "read" | "search")
                || self.cursor && matches!(name, "other" | "think" | "fetch")
                || self.writable && matches!(name, "edit" | "move" | "delete" | "execute");
            if !allowed || !tool.kind.is_empty() && name != tool.kind {
                return Err(Error::Policy);
            }
            tool.kind = name.to_owned();
        }
        if let Some(title) = call.get("title").filter(|v| !v.is_null()) {
            tool.title = label(title)?.to_owned();
        }
        if let Some(locations) = call.get("locations").filter(|v| !v.is_null()) {
            let locations = locations.as_array().ok_or(Error::Protocol)?;
            if locations.len() > 16 {
                return Err(Error::Oversize);
            }
            tool.locations = locations
                .iter()
                .map(|l| label(&l["path"]).map(String::from))
                .collect::<Result<_, _>>()?;
        }
        if tool.title.is_empty() || tool.kind.is_empty() {
            return Err(Error::Policy);
        }
        Ok(tool)
    }

    pub(super) fn observe(&mut self, update: &Value, initial: bool) -> Result<Event, Error> {
        let id = field(update, "toolCallId")?;
        // Don't let an outstanding grant silently change its scope.
        if self.permissions.values().any(|p| p.tool == id) {
            return Err(Error::Uncertain);
        }
        let tool = self.record(update, initial)?;
        match update["status"].as_str() {
            Some("completed" | "failed" | "cancelled") => tool.active = false,
            Some("pending" | "in_progress") => {}
            None if update["status"].is_null() => {}
            _ => return Err(Error::Protocol),
        }
        Ok(Event::Tool {
            id: id.into(),
            name: tool.title.clone(),
            active: tool.active,
            activity: ToolActivity::cursor(&tool.kind, update["status"].as_str()),
        })
    }

    fn request(&mut self, id: &Value, params: &Value) -> Result<Event, Error> {
        let key = permission_id(id);
        let call = &params["toolCall"];
        let tool_id = field(call, "toolCallId")?;
        if self.permissions.len() >= 48 || self.seen.len() >= 4096 {
            return Err(Error::Oversize);
        }
        if !self.seen.insert(key.clone()) || self.permissions.values().any(|p| p.tool == tool_id) {
            return Err(Error::Stale);
        }
        let tool = self.record(call, false)?;
        let options = params["options"].as_array().ok_or(Error::Protocol)?;
        let mut seen = BTreeSet::new();
        let mut allow = None;
        let mut reject = None;
        for option in options {
            let id = field(option, "optionId")?;
            if !seen.insert(id) {
                return Err(Error::Protocol);
            }
            let pair = (id.to_owned(), label(&option["name"])?);
            match option["kind"].as_str() {
                Some("allow_once") if allow.is_none() => allow = Some(pair),
                Some("reject_once") if reject.is_none() => reject = Some(pair),
                Some("allow_always" | "reject_always") => {}
                _ => return Err(Error::Policy),
            }
        }
        let (yes, grant) = allow.ok_or(Error::Policy)?;
        let (no, deny) = reject.ok_or(Error::Policy)?;
        let mut paths = tool.locations.join("\n");
        if let Some(content) = call.get("content").filter(|v| !v.is_null()) {
            for part in content.as_array().ok_or(Error::Protocol)? {
                let text = match part["type"].as_str() {
                    Some("content") if part["content"]["type"] == "text" => part["content"]["text"]
                        .as_str()
                        .ok_or(Error::Protocol)?
                        .to_owned(),
                    Some("diff") if tool.kind == "edit" => {
                        let path = label(&part["path"])?;
                        let before = if part["oldText"].is_null() {
                            ""
                        } else {
                            part["oldText"].as_str().ok_or(Error::Protocol)?
                        };
                        let after = part["newText"].as_str().ok_or(Error::Protocol)?;
                        format!("{path}\nBefore\n{before}\nAfter\n{after}")
                    }
                    _ => return Err(Error::Policy),
                };
                if text
                    .chars()
                    .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
                    || paths.len() + text.len() > 3600
                {
                    return Err(Error::Oversize);
                }
                paths.push('\n');
                paths.push_str(&text);
            }
        }
        let summary = format!(
            "{} ({})\n{}\nAllow → {}\nDeny → {}",
            tool.title, tool.kind, paths, grant, deny
        );
        if summary.len() > 4096 {
            return Err(Error::Oversize);
        }
        self.permissions.insert(
            key.clone(),
            Pending {
                rpc: id.clone(),
                tool: tool_id.into(),
                allow: yes,
                reject: no,
            },
        );
        Ok(Event::Permission { id: key, summary })
    }

    pub(super) fn decide(&mut self, id: &str, allow: bool) -> Outputs {
        let permission = self.permissions.remove(id).ok_or(Error::Stale)?;
        let option = if allow {
            permission.allow
        } else {
            permission.reject
        };
        Ok(vec![
            Output::Send(json!({"jsonrpc":"2.0","id":permission.rpc,
            "result":{"outcome":{"outcome":"selected","optionId":option}}})),
            Output::Event(Event::Resolved(id.into())),
        ])
    }

    pub(super) fn cancel(&mut self) -> Vec<Output> {
        std::mem::take(&mut self.permissions)
            .into_iter()
            .flat_map(|(key, p)| [cancelled(&p.rpc), Output::Event(Event::Resolved(key))])
            .collect()
    }
}

fn cancelled(id: &Value) -> Output {
    Output::Send(json!({"jsonrpc":"2.0","id":id,"result":{"outcome":{"outcome":"cancelled"}}}))
}

impl Adapter {
    pub(super) fn permission(&mut self, id: &Value, params: &Value) -> Outputs {
        if self.phase != Phase::Prompt
            || self.cancelling
            || params["sessionId"].as_str() != self.session.as_deref()
        {
            return Ok(vec![cancelled(id)]);
        }
        let permission = self.activity.request(id, params)?;
        let mut out = self.started()?;
        out.push(Output::Event(permission));
        Ok(out)
    }
}
