//! Session negotiation, event attribution and the cancellation barrier.
use super::*;
use crate::attachments::{Attachment, base64};
use crate::protocol::MAX_ARTIFACT_BYTES;

use super::controls::selector;

impl Adapter {
    pub(super) fn supports_images(&self) -> bool {
        self.capabilities["promptCapabilities"]["image"] == true
    }

    fn system_append(&self) -> bool {
        self.capabilities["sessionCapabilities"]["systemPrompt"]["modes"]
            .as_array()
            .is_some_and(|m| m.iter().any(|mode| mode == "append"))
    }

    pub(super) fn open_session(&mut self) -> Result<Output, Error> {
        if self.agent.is_some() {
            // The checkout may have changed during status or session/list.
            check_cli_launch(&self.config)?;
        }
        let servers = if self.agent.is_some() && !self.config.tools.is_empty() {
            crate::providers::cursor_bridge::mcp_servers(&self.config)?
        } else {
            vec![]
        };
        let mut params = json!({"cwd":self.config.cwd,"mcpServers":servers});
        if self.system_append() && !self.config.instructions.is_empty() {
            params["systemPrompt"] = json!({"mode":"append","content":[{"type":"text","text":self.config.instructions}]});
        }
        let method = if let Some(id) = &self.config.resume {
            params["sessionId"] = json!(id);
            if self.capabilities["sessionCapabilities"]["resume"].is_object() {
                "session/resume"
            } else if self.capabilities["loadSession"] == true {
                "session/load"
            } else {
                return Err(Error::Resume);
            }
        } else {
            "session/new"
        };
        Ok(self.request(Phase::Opening, method, params))
    }

    fn verify_model(&self, source: &Value) -> Outputs {
        let mut selected =
            selector(source, "model")?.map(|control| (control.current, control.values));
        // Pre-configOptions ACP implementations report the legacy models
        // object. Never accept a conflict when both forms are present.
        if let Some(models) = source.get("models").filter(|v| !v.is_null()) {
            let current = field(models, "currentModelId")?.to_owned();
            let ids = models["availableModels"]
                .as_array()
                .ok_or(Error::Model)?
                .iter()
                .filter_map(|v| field(v, "modelId").ok().map(String::from))
                .collect::<Vec<_>>();
            if !ids.contains(&current) || selected.as_ref().is_some_and(|(id, _)| *id != current) {
                return Err(Error::Model);
            }
            if selected.is_none() {
                selected = Some((current, ids));
            }
        }
        let (current, mut available) = selected.ok_or(Error::Model)?;
        if self.config.model.as_deref() != Some(current.as_str()) {
            return Err(Error::Model);
        }
        available.retain(|m| explicit_model(m) || self.agent.is_some() && m == "auto");
        let mut events = vec![Output::Event(Event::Models(available))];

        if let Some(effort) = selector(source, "effort")
            .ok()
            .flatten()
            .filter(|s| s.values.len() <= 128)
        {
            if self
                .config
                .effort
                .as_ref()
                .is_some_and(|value| *value != effort.current)
            {
                return Err(Error::Model);
            }
            events.push(Output::Event(Event::Efforts {
                model: current,
                efforts: effort.values,
            }));
        } else if self.config.effort.is_some() {
            return Err(Error::Model);
        }
        controls::validate_options(source, &self.config)?;
        for (id, expected) in &self.config.options {
            if selector(source, id)?.is_none_or(|option| &option.current != expected) {
                return Err(Error::Model);
            }
        }
        Ok(events)
    }

    pub(super) fn opened(&mut self, source: &Value) -> Outputs {
        let session = match &self.config.resume {
            Some(expected) => {
                // ACP load/resume responds to the exact opaque ID requested.
                // Unlike new, the response need not repeat that ID.
                if source.get("sessionId").is_some_and(|s| s != expected) {
                    return Err(Error::Resume);
                }
                expected.clone()
            }
            None => field(source, "sessionId")?.to_owned(),
        };
        if source
            .get("cwd")
            .is_some_and(|cwd| cwd.as_str() != self.config.cwd.to_str())
        {
            return Err(Error::Resume);
        }
        self.session = Some(session);
        if self.agent.is_some() {
            return self.configured(source);
        }
        self.ready(source)
    }
    pub(super) fn mode(&self) -> &'static str {
        if self.config.writable || self.config.full_access {
            "agent"
        } else {
            "ask"
        }
    }
    pub(super) fn configured(&mut self, source: &Value) -> Outputs {
        let mode = selector(source, "mode")?.ok_or(Error::Policy)?;
        let model = selector(source, "model")?.ok_or(Error::Model)?;
        if source
            .pointer("/modes/currentModeId")
            .is_some_and(|id| id != &mode.current)
            || source
                .pointer("/models/currentModelId")
                .is_some_and(|id| id != &model.current)
        {
            return Err(Error::Protocol);
        }
        let target = self.config.model.clone().ok_or(Error::Model)?;
        if mode.current != self.mode() {
            return self.change(mode, self.mode(), Error::Policy);
        }
        if model.current != target {
            return self.change(model, &target, Error::Model);
        }
        // Each reply replaces the whole list. Apply provider parameters in
        // declared order and re-read dependent choices after every change.
        let effort = selector(source, "effort").ok().flatten();
        for raw in source["configOptions"].as_array().ok_or(Error::Model)? {
            let Some(id) = raw["id"].as_str() else {
                continue;
            };
            let desired = if effort.as_ref().is_some_and(|c| c.id == id) {
                self.config.effort.clone()
            } else {
                self.config.options.get(id).cloned()
            };
            let Some(expected) = desired else {
                continue;
            };
            let option = selector(source, id)?.ok_or(Error::Model)?;
            if option.current != expected {
                return self.change(option, &expected, Error::Model);
            }
        }
        self.ready(source)
    }

    fn change(&mut self, option: controls::Selector, expected: &str, error: Error) -> Outputs {
        if self.config.verify_checkpoint
            || (self.config.resume.is_some() && !self.config.apply_preferences)
            || !option.values.iter().any(|v| v == expected)
            || !self
                .agent
                .as_mut()
                .ok_or(Error::Protocol)?
                .changes
                .insert(option.id.clone())
        {
            return Err(error);
        }
        let mut params =
            json!({"sessionId":self.session,"configId":option.id,"value":option.value(expected)});
        if params["value"].is_boolean() {
            params["type"] = json!("boolean");
        }
        Ok(vec![self.request(
            Phase::Configuring,
            "session/set_config_option",
            params,
        )])
    }

    fn ready(&mut self, source: &Value) -> Outputs {
        let session = self.session.clone().ok_or(Error::Stale)?;
        let mut out = self.verify_model(source)?;
        self.phase = Phase::Ready;
        out.push(Output::Event(Event::Ready {
            session,
            model: self.config.model.clone().ok_or(Error::Model)?,
        }));
        Ok(out)
    }

    pub(super) fn prompt(&mut self, id: String, text: String, files: &[Attachment]) -> Outputs {
        if self.config.verify_checkpoint {
            return Err(Error::Policy);
        }
        if self.phase != Phase::Ready {
            return Err(Error::Busy);
        }
        if self.agent.is_some() {
            check_cli_launch(&self.config)?;
        }
        if !identifier(&id) || text.is_empty() && files.is_empty() {
            return Err(Error::InvalidConfig);
        }
        if files.len() > 128
            || files.iter().map(|f| f.bytes.len()).sum::<usize>() > MAX_ARTIFACT_BYTES
        {
            return Err(Error::Oversize);
        }
        let mut prompt = Vec::new();
        if !self.system_append() && !self.config.instructions.is_empty() {
            prompt.push(json!({"type":"text","text":self.config.instructions}));
        }
        if !text.is_empty() {
            prompt.push(json!({"type":"text","text":text}));
        }
        for file in files {
            let block = match file.mime.as_str() {
                "image/png" | "image/jpeg" | "image/webp" | "image/gif"
                    if self.supports_images() =>
                {
                    json!({"type":"image","mimeType":file.mime,"data":base64(&file.bytes)})
                }
                "text/plain" => {
                    let body = std::str::from_utf8(&file.bytes).map_err(|_| Error::Unsupported)?;
                    json!({"type":"text","text":format!("Attached text file {}\n{}",file.name,body)})
                }
                _ => return Err(Error::Unsupported),
            };
            prompt.push(block);
        }
        // ACP binds this turn to its prompt RPC, not a separate vendor turn ID.
        // A write alone does not establish activity. Wait for an attributed
        // event or the matching terminal reply before publishing Started.
        let request = json!({"jsonrpc":"2.0","id":id,"method":"session/prompt",
            "params":{"sessionId":self.session,"prompt":prompt}});
        self.turn = Some(id);
        self.phase = Phase::Prompt;
        Ok(vec![Output::Send(request)])
    }

    pub(super) fn started(&mut self) -> Outputs {
        if self.started {
            return Ok(vec![]);
        }
        self.started = true;
        let mut out = vec![Output::Event(Event::Started {
            turn: self.turn.clone().ok_or(Error::Stale)?,
        })];
        if let Some(window) = self.pending_context.take() {
            out.push(Output::Event(Event::ContextWindow(Some(window))));
        }
        Ok(out)
    }

    pub(super) fn interrupt(&mut self, session: &str, turn: &str) -> Outputs {
        if self.phase != Phase::Prompt
            || !self.started
            || self.cancelling
            || self.session.as_deref() != Some(session)
            || self.turn.as_deref() != Some(turn)
        {
            return Err(Error::Stale);
        }
        self.cancelling = true;
        let mut out = vec![Output::Send(
            json!({"jsonrpc":"2.0","method":"session/cancel","params":{"sessionId":session}}),
        )];
        out.extend(self.activity.cancel());
        Ok(out)
    }

    pub(super) fn update(&mut self, params: &Value) -> Outputs {
        let session = field(params, "sessionId")?;
        if self.phase == Phase::Opening
            && self.config.resume.as_deref() == Some(session)
            && !self.capabilities["sessionCapabilities"]["resume"].is_object()
        {
            // History from session/load is never a fresh action or output.
            return Ok(vec![]);
        }
        if self.session.as_deref() != Some(session) {
            return Err(Error::Stale);
        }
        let update = &params["update"];
        let kind = field(update, "sessionUpdate")?;
        match kind {
            "prompt_suggestions_update" => {
                // One prompt per process. Never project a replay, a partial
                // answer, or a suggestion from a failed or cancelled turn.
                if self.config.prompt_suggestions
                    && !self.config.prediction_only
                    && !self.cancelling
                    && matches!(self.phase, Phase::Prompt | Phase::Closing(End::Completed))
                {
                    self.suggestion = acp_suggestion(update);
                    self.suggestion_withdrawn =
                        update["suggestions"].as_array().is_some_and(Vec::is_empty);
                }
                return Ok(vec![]);
            }
            "current_mode_update"
                if self.agent.is_some() && update["currentModeId"] == self.mode() =>
            {
                return Ok(vec![]);
            }
            "config_option_update" => {
                if self.phase == Phase::Configuring {
                    // An unsolicited snapshot can precede the RPC reply. It
                    // cannot authorize a prompt or settle a pending change.
                    return Ok(vec![]);
                }
                if self.agent.is_some()
                    && selector(update, "mode")?.is_none_or(|mode| mode.current != self.mode())
                {
                    return Err(Error::Policy);
                }
                self.verify_model(update)?;
                return Ok(vec![]);
            }
            "available_commands_update" | "session_info_update" => return Ok(vec![]),
            "subagent_update" | "session_message" | "current_mode_update" => {
                return Err(Error::Policy);
            }
            _ => {}
        }
        if self.phase != Phase::Prompt {
            return Err(Error::Stale);
        }
        let observed = match kind {
            "agent_message_chunk" => {
                let block = &update["content"];
                let item = if update["messageId"].is_null() {
                    self.turn.clone().ok_or(Error::Stale)?
                } else {
                    field(update, "messageId")?.to_owned()
                };
                match block["type"].as_str() {
                    Some("text") => Some(Event::Delta {
                        item,
                        text: block["text"].as_str().ok_or(Error::Protocol)?.to_owned(),
                    }),
                    Some("image" | "resource" | "resource_link") if !self.cancelling => {
                        // A single ACP block yields an image or a warning.
                        Event::assistant_images(item, std::slice::from_ref(block)).next()
                    }
                    Some("image" | "resource" | "resource_link") => None,
                    _ => return Err(Error::Unsupported),
                }
            }
            "tool_call" | "tool_call_update" => {
                Some(self.activity.observe(update, kind == "tool_call")?)
            }
            "agent_thought_chunk" => None, // Never persist internal reasoning.
            "plan" | "plan_update" => Some(Event::Progress("Updating plan".into())),
            "usage_update" => {
                // ACP v1 session/update. A session measurement alone cannot
                // establish that this prompt was accepted by the provider.
                let window =
                    crate::protocol::ContextWindow::measured(&update["used"], &update["size"]);
                if !self.started {
                    self.pending_context = window;
                    return Ok(vec![]);
                }
                Some(Event::ContextWindow(window))
            }
            _ => return Ok(vec![]),
        };
        let mut out = self.started()?;
        out.extend(observed.map(Output::Event));
        Ok(out)
    }

    pub(super) fn finished(&mut self, reply: &Value) -> Outputs {
        if !self.activity.settled() || self.agent.as_ref().is_some_and(|a| !a.questions.settled()) {
            return Err(Error::Uncertain);
        }
        let status = match reply["stopReason"].as_str() {
            Some("cancelled") => End::Interrupted,
            _ if self.cancelling => return Err(Error::Uncertain),
            Some("end_turn") => End::Completed,
            Some("max_tokens" | "max_turn_requests" | "refusal") => End::Failed,
            _ => return Err(Error::Protocol),
        };
        let mut out = self.started()?;
        if let Some(usage) = UsageDetail::cursor(&reply["usage"]) {
            out.push(Output::Event(usage));
        }
        if self.capabilities["sessionCapabilities"]["close"].is_object() {
            out.push(self.request(
                Phase::Closing(status),
                "session/close",
                json!({"sessionId":self.session}),
            ));
        } else {
            out.extend(self.ended(status)?);
        }
        Ok(out)
    }

    pub(super) fn ended(&mut self, status: End) -> Outputs {
        self.phase = Phase::Done;
        let turn = self.turn.clone().ok_or(Error::Stale)?;
        let mut out = Vec::new();
        if status == End::Completed
            && !self.cancelling
            && let Some(text) = self.suggestion.take()
        {
            if !plan_notice(&text) {
                out.extend(prompt_suggestion(&turn, &text));
            }
        } else if status == End::Completed && !self.cancelling && self.suggestion_withdrawn {
            out.push(Output::Event(Event::SuggestionHandled {
                turn: turn.clone(),
            }));
        }
        out.push(Output::Event(Event::Ended { turn, status }));
        Ok(out)
    }
}

// Free accounts can receive an entitlement notice with stopReason=end_turn.
// A normal answer discussing a plan is still valid.
pub(crate) fn plan_notice(text: &str) -> bool {
    text.trim()
        .trim_end_matches('.')
        .eq_ignore_ascii_case("Upgrade your plan to continue")
}

// ACP updates replace the entire list, including empty lists. Like T3's
// ACP adapter, offer only the first text-only candidate, never a resource.
fn acp_suggestion(update: &Value) -> Option<String> {
    let blocks = update["suggestions"].as_array()?.iter().find_map(|entry| {
        let blocks = entry["prompt"].as_array()?;
        (!blocks.is_empty() && blocks.iter().all(|b| b["type"] == "text")).then_some(blocks)
    })?;
    let mut text = String::new();
    for block in blocks {
        let part = block["text"].as_str()?;
        if text.len() + part.len() > 1024 {
            return None;
        }
        text.push_str(part);
    }
    Some(text)
}
