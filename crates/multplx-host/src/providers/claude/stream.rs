//! Claude emits complete content blocks as well as partial deltas. A result
//! alone is insufficient: cancellation can produce a success envelope.
use super::*;

#[derive(Default)]
pub(super) struct Blocks {
    message: String,
    text_item: Option<String>,
    finalized: bool,
}

impl Adapter {
    pub(super) fn frame(&mut self, v: Value) -> Reply {
        let kind = token(&v["type"])?;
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
        if v.get("user_message_uuid")
            .is_some_and(|id| id != &self.turn)
            || v.get("user_message_uuids")
                .is_some_and(|ids| *ids != json!([self.turn]))
        {
            return Err(Error::Stale);
        }
        if let Some(id) = v.get("uuid")
            && !self.seen.insert(format!("frame:{}", token(id)?))
        {
            return Ok(vec![]);
        }
        match kind {
            "system" => self.system(&v),
            "command_lifecycle" => self.lifecycle(&v),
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

    fn lifecycle(&mut self, v: &Value) -> Reply {
        if self.turn.is_empty() || v["command_uuid"] != self.turn {
            return Err(Error::Stale);
        }
        match token(&v["state"])? {
            "queued" if self.phase == Phase::Sent => Ok(vec![]),
            "started" if self.phase == Phase::Sent => {
                self.phase = Phase::Running;
                Ok(vec![event(Event::Started {
                    turn: self.turn.clone(),
                })])
            }
            state if self.phase == Phase::Running && self.lifecycle.is_none() => {
                self.lifecycle = Some(match state {
                    "completed" => End::Completed,
                    "cancelled" => End::Interrupted,
                    "failed" => End::Failed,
                    _ => return Err(Error::Protocol),
                });
                self.finish()
            }
            _ => Err(Error::Protocol),
        }
    }

    fn system(&mut self, v: &Value) -> Reply {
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
                self.initialized = true;
                return Ok(vec![]);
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
            self.stream = Blocks {
                message: token(&m["id"])?.into(),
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
        for (i, b) in m["content"]
            .as_array()
            .ok_or(Error::Protocol)?
            .iter()
            .enumerate()
        {
            match token(&b["type"])? {
                "text" => {
                    let item = if self.stream.message == id && !self.stream.finalized {
                        self.stream.finalized = true;
                        self.stream.text_item.clone()
                    } else {
                        None
                    }
                    .unwrap_or_else(|| format!("{}-{i}", token(&v["uuid"]).unwrap_or(id)));
                    let text = b["text"].as_str().ok_or(Error::Protocol)?;
                    out.push(event(Event::Final {
                        item,
                        text: text.into(),
                    }));
                }
                "tool_use" => out.push(self.begin_tool(b)?),
                "thinking" | "redacted_thinking" => {}
                _ => return Err(Error::Policy),
            }
        }
        Ok(out)
    }

    fn result(&mut self, v: &Value) -> Reply {
        if self.result.is_some()
            || v["user_message_uuid"] != self.turn
            || v["queued_turn_count"] != 0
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
        let usage = &v["usage"];
        let mut out = vec![event(Event::Usage {
            input: usage["input_tokens"].as_u64().ok_or(Error::Protocol)?,
            output: usage["output_tokens"].as_u64().ok_or(Error::Protocol)?,
        })];
        out.extend(self.finish()?);
        Ok(out)
    }

    pub(super) fn finish(&mut self) -> Reply {
        let (Some(status), Some(lifecycle)) = (self.result, self.lifecycle) else {
            return Ok(vec![]);
        };
        if self.interrupt.is_some() && !self.interrupt_confirmed {
            return Ok(vec![]);
        }
        if !self.calls.is_empty()
            || !self.tools.is_empty()
            || !self.pending.is_empty()
            || (status != lifecycle && !(status == End::Failed && lifecycle == End::Completed))
        {
            return Err(Error::Uncertain);
        }
        self.phase = Phase::Finished;
        Ok(vec![event(Event::Ended {
            turn: self.turn.clone(),
            status,
        })])
    }
}
