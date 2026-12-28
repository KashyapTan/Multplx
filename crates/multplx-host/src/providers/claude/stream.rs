//! Claude emits complete content blocks as well as partial deltas. A result
//! alone is insufficient: cancellation can produce a success envelope.
use super::*;

// The CLI can emit several blocks for one charged message. Track the
// verified message.id, not a block UUID, tool ID or user command UUID.
#[derive(Default)]
pub(super) struct UsageMessages {
    ids: std::collections::BTreeSet<String>,
    overflow: bool,
}

impl UsageMessages {
    fn record(&mut self, frame: &Value, id: &str) {
        if self.overflow || frame["isReplay"] == true || frame["isSynthetic"] == true {
            return;
        }
        if self.ids.len() == 4096 && !self.ids.contains(id) {
            // A partial list cannot represent the scope of the full result.
            self.overflow = true;
            self.ids.clear();
            return;
        }
        self.ids.insert(id.to_owned());
    }

    fn take(&mut self) -> Vec<String> {
        std::mem::take(self).ids.into_iter().collect()
    }
}

#[derive(Default)]
pub(super) struct Blocks {
    message: String,
    text_item: Option<String>,
    finalized: bool,
}

impl Adapter {
    pub(super) fn live_images(&self, frame: &Value, role: &str) -> bool {
        self.result.is_none()
            && self.interrupt.is_none()
            && frame.get("turn_id").is_none_or(|id| id == &self.turn)
            && frame["message"].get("role").is_none_or(|r| r == role)
            && ["isReplay", "is_replay", "isSynthetic", "isMeta", "aborted"]
                .iter()
                .all(|flag| matches!(frame.get(flag), None | Some(Value::Bool(false))))
    }

    pub(super) fn frame(&mut self, v: Value) -> Reply {
        let kind = token(&v["type"])?;
        if kind == "prompt_suggestion" {
            self.hold_suggestion(&v);
            return Ok(vec![]);
        }
        if let Some(id) = v.get("session_id")
            && !self.config.probe
            && id != &self.session
        {
            return Err(Error::Stale);
        }
        if self.seen.len() >= 65536 {
            return Err(Error::Oversize);
        }
        match kind {
            "control_response" => return self.control_response(&v["response"]),
            "control_request" if self.compact.active() => return Err(Error::Policy),
            "control_request" | "control_cancel_request" => return self.control(&v),
            "keep_alive" => return Ok(vec![]),
            "auth_status" => return Err(Error::Auth),
            "result" if self.phase == Phase::Initializing && self.config.resume.is_some() => {
                return Err(Error::Resume);
            }
            _ => {}
        }
        if !self.config.probe && v["session_id"] != self.session {
            return Err(Error::Stale);
        }
        if !v["parent_tool_use_id"].is_null() || !v["agent_id"].is_null() {
            return Err(Error::Policy);
        }
        self.commands.correlate(&v)?;
        if let Some(id) = v.get("uuid")
            && !self.seen.insert(format!("frame:{}", token(id)?))
        {
            return Ok(vec![]);
        }
        if self.compact.active() {
            return self.compact_frame(kind, &v);
        }
        match kind {
            "system" => self.system(&v),
            "command_lifecycle" => self.lifecycle(&v),
            "user" if self.phase == Phase::Running && v["isReplay"] == true => self.user(&v),
            _ if self.phase != Phase::Running || !self.initialized => Err(Error::Stale),
            "user" => self.user(&v),
            "stream_event" => self.partial(&v),
            "assistant" => self.assistant(&v),
            "result" => self.result(&v),
            "tool_progress" => Ok(vec![event(Event::Progress("Running a tool".into()))]),
            "rate_limit_event" if v["rate_limit_info"]["status"] == "rejected" => Err(Error::Quota),
            "rate_limit_event" | "tool_use_summary" => Ok(vec![]),
            _ => Err(Error::Protocol),
        }
    }

    pub(super) fn system(&mut self, v: &Value) -> Reply {
        let progress = match token(&v["subtype"])? {
            "init" if self.phase == Phase::Running && !self.initialized => {
                if v["model"] != self.model {
                    return Err(Error::Model);
                }
                if v["claude_code_version"] != self.config.version
                    || v["cwd"].as_str() != self.config.cwd.to_str()
                {
                    return Err(Error::Stale);
                }
                self.identity
                    .as_ref()
                    .ok_or(Error::Auth)?
                    .confirm_source(v)?;
                let capabilities = v["capabilities"].as_array().ok_or(Error::Unsupported)?;
                if !["interrupt_receipt_v1", "msg_lifecycle_v1"]
                    .iter()
                    .all(|c| capabilities.iter().any(|k| k == c))
                {
                    return Err(Error::Unsupported);
                }
                if v["permissionMode"] != self.permission_mode()
                    || !v["tools"].as_array().is_some_and(|tools| {
                        tools
                            .iter()
                            .all(|name| name.as_str().is_some_and(|n| self.permitted(n)))
                    })
                    || !v["mcp_servers"].as_array().is_some_and(|servers| {
                        let mut sdk = servers.iter().filter(|s| s["name"] == "multplx");
                        let valid = if self.config.tools.is_empty() {
                            sdk.next().is_none()
                        } else {
                            sdk.next()
                                .is_some_and(|s| s["source"] == "sdk" && s["status"] == "connected")
                                && sdk.next().is_none()
                        };
                        valid && servers.iter().all(|s| s["name"].is_string())
                    })
                {
                    return Err(Error::Policy);
                }
                self.native
                    .recheck(v["mcp_servers"].as_array().ok_or(Error::Policy)?)?;
                self.initialized = true;
                return self.commands.initialized(&self.turn, capabilities);
            }
            "status"
                if v.get("permissionMode")
                    .is_some_and(|s| !s.is_null() && s != self.permission_mode()) =>
            {
                return Err(Error::Policy);
            }
            "status" if v["status"] == "compacting" => "Compacting conversation",
            "status"
            | "ui_invalidate"
            | "compact_boundary"
            | "session_state_changed"
            | "hook_started"
            | "hook_progress"
            | "hook_response"
            | "mcp_server_status"
            | "mcp_server_status_changed" => {
                return Ok(vec![]);
            }
            "api_retry" => "Retrying the model request",
            "task_started" | "task_notification" | "background_tasks" | "session_writes_lost" => {
                return Err(Error::Uncertain);
            }
            "model_fallback" => return Err(Error::Model),
            _ => return Err(Error::Protocol),
        };
        Ok(vec![event(Event::Progress(progress.into()))])
    }

    fn partial(&mut self, v: &Value) -> Reply {
        let e = &v["event"];
        if e["type"] == "message_start" {
            let m = &e["message"];
            if m["model"] != self.model {
                return Err(Error::Model);
            }
            let mut out = vec![];
            if !self.stream.finalized
                && let Some(item) = self.stream.text_item.take()
            {
                out.push(event(Event::Final {
                    item,
                    text: String::new(),
                }));
            }
            let id = token(&m["id"])?;
            if self.result.is_none() && (v["api_message_id"].is_null() || v["api_message_id"] == id)
            {
                self.usage_messages.record(v, id);
            }
            self.stream = Blocks {
                message: id.into(),
                ..Blocks::default()
            };
            return Ok(out);
        }
        if v["api_message_id"] != self.stream.message {
            return Err(Error::Stale);
        }
        let kind = token(&e["type"])?;
        if kind == "content_block_start" && e["content_block"]["type"] == "text" {
            let index = e["index"].as_u64().ok_or(Error::Protocol)?;
            self.stream.text_item = Some(format!("{}-{index}", self.stream.message));
            self.stream.finalized = false;
        }
        if kind == "content_block_delta" && e["delta"]["type"] == "text_delta" {
            let index = e["index"].as_u64().ok_or(Error::Protocol)?;
            let item = format!("{}-{index}", self.stream.message);
            if self.stream.finalized || self.stream.text_item.as_ref() != Some(&item) {
                return Err(Error::Protocol);
            }
            let text = e["delta"]["text"].as_str().ok_or(Error::Protocol)?;
            return Ok(vec![event(Event::Delta {
                item,
                text: text.into(),
            })]);
        }
        Ok(vec![])
    }

    fn assistant(&mut self, v: &Value) -> Reply {
        if let Some(err) = v["error"].as_str() {
            return Err(match err {
                "oauth_org_not_allowed" => Error::OrganizationPolicy,
                "authentication_failed" | "verification_required" => Error::Auth,
                "billing_error" | "account_on_hold" => Error::Billing,
                "rate_limit" => Error::Quota,
                "model_not_found" => Error::Model,
                _ => Error::Transport,
            });
        }
        let m = &v["message"];
        if m["model"] != self.model {
            return Err(Error::Model);
        }
        let id = token(&m["id"])?;
        let mut out = vec![];
        let blocks = m["content"].as_array().ok_or(Error::Protocol)?;
        let mut images_seen = false;
        // A replay may still explain the conversation, but neither its
        // native blocks nor its Markdown may offer files from this turn.
        let live = self.live_images(v, "assistant");
        for (i, b) in blocks.iter().enumerate() {
            match token(&b["type"])? {
                "text" => {
                    let item = if self.stream.message == id && !self.stream.finalized {
                        self.stream.finalized = true;
                        self.stream.text_item.clone()
                    } else {
                        None
                    }
                    .unwrap_or_else(|| format!("{}-{i}", token(&v["uuid"]).unwrap_or(id)));
                    let text = b["text"].as_str().ok_or(Error::Protocol)?.to_owned();
                    out.push(event(if live {
                        Event::Final { item, text }
                    } else {
                        Event::DisplayOnly { item, text }
                    }));
                }
                "image" => {
                    if !images_seen && live {
                        let item = format!("{}-{i}", token(&v["uuid"]).unwrap_or(id));
                        out.extend(Event::assistant_images(item, blocks).map(event));
                        images_seen = true;
                    }
                }
                "tool_use" => out.push(self.begin_tool(b, live)?),
                "thinking" | "redacted_thinking" => {}
                _ => return Err(Error::Policy),
            }
        }
        if self.result.is_none() {
            self.usage_messages.record(v, id);
        }
        Ok(out)
    }

    fn result(&mut self, v: &Value) -> Reply {
        if self.result.is_some()
            || !self.commands.result_matches(v)
            || v["subagent_stats"]["spawned"]
                .as_u64()
                .is_some_and(|n| n > 0)
        {
            return Err(Error::Uncertain);
        }
        let status = match token(&v["terminal_reason"])? {
            "aborted_streaming" | "aborted_tools" => End::Interrupted,
            "completed"
                if v["subtype"] == "success"
                    && v["is_error"] == false
                    && v["stop_reason"] == "end_turn" =>
            {
                End::Completed
            }
            "background_requested" | "tool_deferred" => return Err(Error::Uncertain),
            _ => End::Failed,
        };
        self.result = Some(status);
        self.commands.await_settlement();
        let first = !self.usage_reported && self.config.resume.is_none();
        let mut usage = UsageDetail::claude(v, &self.model, first)?;
        if let Event::Usage { detail, .. } = &mut usage {
            detail.message_ids = self.usage_messages.take();
        }
        let mut out = vec![event(usage)];
        self.usage_reported = true;
        out.extend(self.finish()?);
        Ok(out)
    }
}

#[test]
fn usage_detail_overflow_cannot_produce_a_partial_claim_or_leak_into_the_next_result() {
    let mut ids = UsageMessages::default();
    for i in 0..4096 {
        ids.record(&Value::Null, &i.to_string());
    }
    ids.record(&Value::Null, "0");
    assert_eq!(ids.ids.len(), 4096);
    ids.record(&Value::Null, "over-limit");
    ids.record(&Value::Null, "extra");
    assert!(ids.take().is_empty());
    ids.record(&json!({"isSynthetic":true}), "synthetic");
    ids.record(&Value::Null, "new");
    assert_eq!(ids.take(), ["new"]);
}

#[cfg(test)]
mod image_tests {
    use super::*;

    fn image() -> Value {
        json!({"type":"image","source":{"type":"base64","media_type":"image/gif","data":"R0lGODlh"}})
    }

    #[test]
    fn images_from_matched_tool_results_are_separate_from_assistant_images() {
        let mut adapter = Adapter {
            model: "fixture".into(),
            ..Default::default()
        };
        for (index, metadata, count) in [
            (0, json!({}), 1),
            (1, json!({"is_error":false}), 1),
            (2, json!({"is_error":true}), 0),
            (3, json!({"status":"failed"}), 0),
            (4, json!({}), 0), // declined
            (5, json!({}), 0), // no consent in a restricted session
            (6, json!({}), 0), // contradictory role
            (7, json!({}), 0), // replayed tool_use
        ] {
            let id = format!("tool-{index}");
            adapter
                .assistant(&json!({
                    "type":"assistant","isReplay":index == 7,
                    "message":{"role":"assistant","id":"start","model":"fixture","content":[
                        {"type":"tool_use","name":"Read","id":id,"input":{}}
                    ]}
                }))
                .unwrap();
            if index != 5 {
                adapter.pending.insert("question".into(), id.clone());
                adapter.decision("question".into(), index != 4).unwrap();
            }
            let mut block = metadata;
            block["type"] = json!("tool_result");
            block["tool_use_id"] = json!(id);
            block["content"] = json!([image()]);
            let mut message = json!({"type":"user","message":{"content":[block,image()]}});
            if index == 6 {
                message["message"]["role"] = json!("assistant");
            }
            let events = adapter.user(&message).unwrap();
            assert!(
                matches!(&events[..],[Output::Event(Event::Tool{active:false, activity,..})]
                if activity.images.len()==count && (count == 0 || activity.status=="completed"))
            );
            assert_eq!(adapter.user(&message).err(), Some(Error::Stale));
        }
        let message = json!({"uuid":"reply","message":{"id":"message","model":"fixture","content":[
            {"type":"text","text":"Result"},image(),{"type":"image","source":{"type":"base64","media_type":"image/png","data":"iVBORw0KGgo="}}
        ]}});
        let events = adapter.assistant(&message).unwrap();
        assert!(
            matches!(&events[..],[Output::Event(Event::Final{..}),Output::Event(Event::Images{item,images})]
            if item=="reply-1" && images.len()==2)
        );
    }

    #[test]
    fn replay_or_mismatched_frames_show_text_but_cannot_offer_images() {
        let mut adapter = Adapter {
            model: "fixture".into(),
            turn: "active".into(),
            ..Default::default()
        };
        let markdown = "![old](chart.png)";
        let live = json!({"type":"assistant","uuid":"reply","turn_id":"active","message":{
            "role":"assistant","id":"msg","model":"fixture","content":[
                {"type":"text","text":markdown}, image()
            ]
        }});
        assert!(matches!(
            &adapter.assistant(&live).unwrap()[..],
            [
                Output::Event(Event::Final { .. }),
                Output::Event(Event::Images { .. })
            ]
        ));
        for flag in [
            "isSynthetic",
            "isReplay",
            "is_replay",
            "isMeta",
            "aborted",
            "turn_id",
            "role",
        ] {
            let mut frame = live.clone();
            match flag {
                "role" => frame["message"]["role"] = json!("user"),
                "turn_id" => frame[flag] = json!("previous"),
                _ => frame[flag] = json!(true),
            }
            assert!(
                matches!(&adapter.assistant(&frame).unwrap()[..], [
                Output::Event(Event::DisplayOnly{item, text})
            ] if item=="reply-0" && text==markdown),
                "{flag}"
            );
        }
    }
}
