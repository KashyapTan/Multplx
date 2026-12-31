//! Approval grants belong to a single
//! reverse RPC on a single active session. They never create stored policy.
use super::*;
use crate::providers::policy::{McpPolicy, ReviewReason};
use crate::pull_requests::CreatedPull;
use std::collections::{BTreeMap, BTreeSet};

struct Tool {
    title: String,
    kind: String,
    locations: Vec<String>,
    active: bool,
    announced: bool,
    integration: Option<Integration>,
    reports_write: bool,
    gh_create: bool,
    images_blocked: bool,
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
    images: AcpImages,
    cancelled: bool,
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
            integration: None,
            reports_write: false,
            gh_create: false,
            images_blocked: false,
        });
        if !tool.active || (initial && tool.announced) {
            return Err(Error::Stale);
        }
        tool.announced |= initial;
        tool.reports_write |=
            McpPolicy::reports_write(call) || McpPolicy::reports_write(&call["_meta"]);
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
        if initial {
            tool.integration = Integration::cursor(update);
            tool.gh_create = tool.kind == "execute"
                && update["rawInput"]["command"]
                    .as_str()
                    .is_some_and(CreatedPull::gh_create);
        } else if (update.get("mcpServerName").is_some()
            || update["_meta"].get("mcpServerName").is_some())
            && tool.integration != Integration::cursor(update)
        {
            tool.integration = None;
        }
        match update["status"].as_str() {
            Some("completed" | "failed" | "cancelled") => tool.active = false,
            Some("pending" | "in_progress") => {}
            None if update["status"].is_null() => {}
            _ => return Err(Error::Protocol),
        }
        let mut activity = ToolActivity::cursor(&tool.kind, update["status"].as_str());
        activity.display = crate::providers::common::activity::display::describe(
            &tool.kind,
            &update["rawInput"],
            &update["content"],
        );
        if !tool.active
            && update["error"].is_null()
            && update["rawOutput"]["error"].is_null()
            && matches!(
                update["rawOutput"].get("isError"),
                None | Some(Value::Bool(false))
            )
        {
            let created = if tool.gh_create {
                CreatedPull::command(&update["content"])
            } else {
                tool.integration
                    .as_ref()
                    .and_then(|source| CreatedPull::integration(&source.tool, &update["rawOutput"]))
            };
            activity = activity
                .with_created_pull(created)
                .with_integration(tool.integration.take());
        }
        // ACP can report "completed" for a failed or denied operation.
        // A later sparse update must not resurrect images from that call.
        let raw = &update["rawOutput"];
        tool.images_blocked |= !update["error"].is_null()
            || !raw["error"].is_null()
            || !matches!(raw.get("isError"), None | Some(Value::Bool(false)))
            || !matches!(raw.get("rejected"), None | Some(Value::Bool(false)))
            || !matches!(raw.get("permissionDenied"), None | Some(Value::Bool(false)))
            || raw.get("exitCode").is_some_and(|code| code != 0);
        let eligible = tool.announced && !tool.images_blocked && tool.kind != "think";
        let name = tool.title.clone();
        let active = tool.active;
        self.images.observe(
            id,
            update,
            eligible && !self.cancelled,
            active,
            &mut activity,
        );
        Ok(Event::Tool {
            id: id.into(),
            name,
            active,
            activity,
        })
    }

    fn request(&mut self, id: &Value, params: &Value, policy: McpPolicy) -> Result<Event, Error> {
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
        if tool.reports_write && !policy.external_decision() {
            return Err(Error::Policy);
        }
        let external = matches!(tool.kind.as_str(), "other" | "fetch")
            || tool.integration.is_some()
            || call.get("mcpServerName").is_some()
            || call["_meta"].get("mcpServerName").is_some();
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
        let reason = policy
            .review(Some(ReviewReason::Provider))
            .ok_or(Error::Policy)?;
        let summary = format!(
            "{} · {}\n{}{} ({})\n{}\nAllow → {}\nDeny → {}",
            policy.label(),
            reason.summary("Cursor"),
            if external {
                policy.external_warning()
            } else {
                ""
            },
            tool.title,
            tool.kind,
            paths,
            grant,
            deny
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
        Ok(Event::Permission {
            id: key,
            summary,
            reason,
        })
    }

    pub(super) fn decide(&mut self, id: &str, allow: bool) -> Outputs {
        let permission = self.permissions.remove(id).ok_or(Error::Stale)?;
        let option = if allow {
            permission.allow
        } else {
            if let Some(tool) = self.tools.get_mut(&permission.tool) {
                tool.images_blocked = true;
            }
            permission.reject
        };
        Ok(vec![
            Output::Send(json!({"jsonrpc":"2.0","id":permission.rpc,
            "result":{"outcome":{"outcome":"selected","optionId":option}}})),
            Output::Event(Event::Resolved(id.into())),
        ])
    }

    pub(super) fn cancel(&mut self) -> Vec<Output> {
        self.cancelled = true;
        self.images = AcpImages::default();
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
        // ACP offers no authenticated distinction between a routine MCP
        // operation and mandatory provider consent. Keep its one-shot RPC.
        let policy = McpPolicy::for_config(&self.config);
        let permission = self.activity.request(id, params, policy)?;
        let mut out = self.started()?;
        out.push(Output::Event(permission));
        Ok(out)
    }
}

#[test]
fn pull_requests_from_cursor_only_follow_matched_completed_calls() {
    let url = "https://github.com/acme/project/pull/19";
    for (command, status, expected) in [
        ("gh pr create --fill", "completed", true),
        ("gh pr create --fill", "failed", false),
        ("cat PRIVATE", "completed", false),
    ] {
        let mut calls = Activity {
            writable: true,
            ..Default::default()
        };
        calls
            .observe(
                &json!({"toolCallId":"t","title":"PRIVATE","kind":"execute",
            "rawInput":{"command":command},"status":"in_progress"}),
                true,
            )
            .unwrap();
        let completed = json!({"toolCallId":"t","status":status,
            "content":[{"type":"content","content":{"type":"text","text":url}}]});
        let Event::Tool { activity, .. } = calls.observe(&completed, false).unwrap() else {
            panic!()
        };
        assert_eq!(
            activity.created_pull.map(CreatedPull::url).as_deref(),
            expected.then_some(url)
        );
    }
}

#[test]
fn observations_require_a_matching_completed_cursor_mcp_call() {
    let observe = |finish: Value| {
        let mut calls = Activity {
            cursor: true,
            ..Default::default()
        };
        let started = json!({
            "toolCallId":"test", "title":"PRIVATE", "kind":"other",
            "rawInput":{"arg":"PRIVATE"}, "status":"in_progress",
            "_meta":{"mcpServerName":"records","mcpToolName":"lookup"}
        });
        let Event::Tool { activity, .. } = calls.observe(&started, true).unwrap() else {
            panic!()
        };
        assert!(activity.integration.is_none());
        let Event::Tool { activity, .. } = calls.observe(&finish, false).unwrap() else {
            panic!()
        };
        activity.integration
    };
    let success =
        observe(json!({"toolCallId":"test","status":"completed","rawOutput":{"text":"PRIVATE"}}))
            .unwrap();
    assert_eq!(success.server, "records");
    assert_eq!(success.tool, "lookup");
    for finish in [
        json!({"toolCallId":"test","status":"cancelled"}),
        json!({"toolCallId":"test","status":"failed"}),
        json!({"toolCallId":"test","status":"completed","rawOutput":{"isError":true}}),
        json!({"toolCallId":"test","status":"completed","_meta":{"mcpServerName":"other","mcpToolName":"lookup"}}),
    ] {
        assert!(observe(finish).is_none());
    }
}

#[cfg(test)]
mod image_tests {
    use super::*;

    fn image(index: u8) -> Value {
        let bytes = [b"RIFF0000WEBP".as_slice(), &[index]].concat();
        json!({"type":"image","mimeType":"image/webp","data":crate::attachments::base64(&bytes)})
    }

    fn observe(calls: &mut Activity, event: &Value, initial: bool) -> usize {
        let Event::Tool { activity, .. } = calls.observe(event, initial).unwrap() else {
            panic!("expected one tool observation");
        };
        activity.images.len()
    }

    #[test]
    fn images_follow_sparse_updates_only_after_success_and_do_not_survive_rejection() {
        let start = json!({"toolCallId":"t","kind":"read","title":"chart","status":"in_progress",
            "rawInput":{"images":[image(9)]}});
        let patch = json!({"toolCallId":"t","content":[{"type":"content","content":image(1)}]});
        let result = json!({"toolCallId":"t","rawOutput":{"content":[image(1),image(2)]}});
        let completed = json!({"toolCallId":"t","status":"completed"});
        for (replacement, count) in [
            (json!({}), 2),
            (json!({"content":[]}), 2),
            (json!({"rawOutput":{}}), 1),
            (json!({"content":[],"rawOutput":{}}), 0),
            (json!({"status":"failed"}), 0),
            (json!({"status":"cancelled"}), 0),
            (json!({"rawOutput":{"isError":true}}), 0),
            (json!({"rawOutput":{"permissionDenied":true}}), 0),
            (json!({"rawOutput":{"exitCode":1}}), 0),
        ] {
            let mut calls = Activity::default();
            assert_eq!(observe(&mut calls, &start, true), 0);
            assert_eq!(observe(&mut calls, &patch, false), 0);
            assert_eq!(observe(&mut calls, &result, false), 0);
            let mut finish = completed.clone();
            finish
                .as_object_mut()
                .unwrap()
                .extend(replacement.as_object().unwrap().clone());
            assert_eq!(observe(&mut calls, &finish, false), count);
            assert!(calls.settled());
            assert_eq!(calls.observe(&finish, false).err(), Some(Error::Stale));
        }
        let mut calls = Activity::default();
        observe(&mut calls, &start, true);
        calls.permissions.insert(
            "p".into(),
            Pending {
                rpc: json!(1),
                tool: "t".into(),
                allow: "yes".into(),
                reject: "no".into(),
            },
        );
        assert_eq!(calls.observe(&patch, false).err(), Some(Error::Uncertain));
        calls.decide("p", false).unwrap();
        observe(&mut calls, &patch, false);
        assert_eq!(observe(&mut calls, &completed, false), 0);
        let mut calls = Activity::default();
        observe(&mut calls, &start, true);
        observe(&mut calls, &patch, false);
        calls.cancel();
        assert_eq!(observe(&mut calls, &completed, false), 0);
    }

    #[test]
    fn images_in_assistant_chunks_bind_to_live_session_and_do_not_capture_thoughts() {
        let mut adapter = new(&Config {
            provider: "cursor".into(),
            version: "2.0.1".into(),
            model: Some("fixture".into()),
            cwd: "/checkout".into(),
            home: "/provider".into(),
            ..Default::default()
        })
        .unwrap();
        adapter.phase = Phase::Prompt;
        adapter.session = Some("active".into());
        adapter.turn = Some("turn1".into());
        let mut params = json!({"sessionId":"other","update":{
            "sessionUpdate":"agent_message_chunk","messageId":"reply","content":image(1)
        }});
        assert_eq!(adapter.update(&params).err(), Some(Error::Stale));
        params["sessionId"] = json!("active");
        let events = adapter.update(&params).unwrap();
        assert!(
            matches!(&events[..],[Output::Event(Event::Started{turn}),Output::Event(Event::Images{item,images})]
            if turn=="turn1" && item=="reply" && images.len()==1)
        );
        params["update"]["content"]["data"] = json!("");
        let events = adapter.update(&params).unwrap();
        assert!(
            matches!(&events[..],[Output::Event(Event::Images{images,..})] if images.is_empty())
        );
        params["update"]["content"] =
            json!({"type":"resource","resource":{"mimeType":"text/plain","text":"data"}});
        assert!(adapter.update(&params).unwrap().is_empty());
        params["update"]["sessionUpdate"] = json!("agent_thought_chunk");
        params["update"]["content"] = image(2);
        assert!(adapter.update(&params).unwrap().is_empty());
    }
}
