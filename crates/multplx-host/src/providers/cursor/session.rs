//! Session negotiation, event attribution and the cancellation barrier.
use super::*;
use crate::attachments::{Attachment, base64};
use crate::protocol::MAX_ARTIFACT_BYTES;

pub(super) fn selector<'a>(
    source: &'a Value,
    category: &str,
) -> Result<Option<(&'a str, Vec<String>)>, Error> {
    let Some(options) = source.get("configOptions") else {
        return Ok(None);
    };
    let mut matches =
        options.as_array().ok_or(Error::Model)?.iter().filter(|o| {
            o["category"] == category || o["category"].is_null() && o["id"] == category
        });
    let Some(selected) = matches.next() else {
        return Ok(None);
    };
    if matches.next().is_some() || selected["type"] != "select" {
        return Err(Error::Model);
    }
    let current = field(selected, "currentValue")?;
    let mut available = std::collections::BTreeSet::new();
    for option in selected["options"].as_array().ok_or(Error::Model)? {
        let values = match option.get("group") {
            Some(_) => option["options"].as_array().ok_or(Error::Model)?.as_slice(),
            None => std::slice::from_ref(option),
        };
        for value in values {
            available.insert(field(value, "value")?.to_owned());
        }
    }
    if !available.contains(current) || available.len() > 4096 {
        return Err(Error::Model);
    }
    Ok(Some((current, available.into_iter().collect())))
}

impl Adapter {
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
        let mut selected = selector(source, "model")?;
        // Pre-configOptions ACP implementations report the legacy models
        // object. Never accept a conflict when both forms are present.
        if let Some(models) = source.get("models").filter(|v| !v.is_null()) {
            let current = field(models, "currentModelId")?;
            let ids = models["availableModels"]
                .as_array()
                .ok_or(Error::Model)?
                .iter()
                .map(|v| field(v, "modelId").map(String::from))
                .collect::<Result<Vec<_>, _>>()?;
            if !ids.iter().any(|id| id == current)
                || selected.as_ref().is_some_and(|(id, _)| *id != current)
            {
                return Err(Error::Model);
            }
            if selected.is_none() {
                selected = Some((current, ids));
            }
        }
        let (current, mut available) = selected.ok_or(Error::Model)?;
        if self.config.model.as_deref() != Some(current) {
            return Err(Error::Model);
        }
        available.retain(|m| explicit_model(m) || self.agent.is_some() && m == "auto");
        let mut events = vec![Output::Event(Event::Models(available))];
        match selector(source, "thought_level")? {
            Some((effort, efforts))
                if self.config.effort.as_deref().is_none_or(|e| e == effort) =>
            {
                events.push(Output::Event(Event::Efforts {
                    model: current.into(),
                    efforts,
                }));
            }
            None if self.config.effort.is_none() => {}
            _ => return Err(Error::Model),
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
        let current_mode = selector(source, "mode")?.ok_or(Error::Policy)?.0;
        let current_model = selector(source, "model")?.ok_or(Error::Model)?.0;
        if source
            .pointer("/modes/currentModeId")
            .is_some_and(|id| id != current_mode)
            || source
                .pointer("/models/currentModelId")
                .is_some_and(|id| id != current_model)
        {
            return Err(Error::Protocol);
        }
        let model = self.config.model.clone().ok_or(Error::Model)?;
        let effort = self.config.effort.clone();
        for (category, expected) in [
            ("mode", Some(self.mode())),
            ("model", Some(model.as_str())),
            ("thought_level", effort.as_deref()),
        ] {
            let Some(expected) = expected else {
                continue;
            };
            let (current, available) = selector(source, category)?.ok_or(Error::Model)?;
            if current == expected {
                continue;
            }
            // A deliberate turn may select an advertised mode/model. Never
            // mutate preferences for a no-turn recovery verification.
            let error = if category == "mode" {
                Error::Policy
            } else {
                Error::Model
            };
            if (self.config.resume.is_some() && !self.config.apply_preferences)
                || !available.iter().any(|v| v == expected)
                || !self
                    .agent
                    .as_mut()
                    .ok_or(Error::Protocol)?
                    .changes
                    .insert(category.to_owned())
            {
                return Err(error);
            }
            let selected = source["configOptions"]
                .as_array()
                .ok_or(error)?
                .iter()
                .find(|o| {
                    o["category"] == category || o["category"].is_null() && o["id"] == category
                })
                .ok_or(error)?;
            let id = field(selected, "id")?;
            let params = json!({"sessionId":self.session,"configId":id,"value":expected});
            return Ok(vec![self.request(
                Phase::Configuring,
                "session/set_config_option",
                params,
            )]);
        }
        self.ready(source)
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
                    if self.capabilities["promptCapabilities"]["image"] == true =>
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
        Ok(vec![Output::Event(Event::Started {
            turn: self.turn.clone().ok_or(Error::Stale)?,
        })])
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
            "current_mode_update"
                if self.agent.is_some() && update["currentModeId"] == self.mode() =>
            {
                return Ok(vec![]);
            }
            "config_option_update" => {
                if self.agent.is_some()
                    && selector(update, "mode")?.is_none_or(|(m, _)| m != self.mode())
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
                if block["type"] != "text" {
                    return Err(Error::Unsupported);
                }
                let text = block["text"].as_str().ok_or(Error::Protocol)?;
                let item = if update["messageId"].is_null() {
                    self.turn.clone().ok_or(Error::Stale)?
                } else {
                    field(update, "messageId")?.to_owned()
                };
                Some(Event::Delta {
                    item,
                    text: text.to_owned(),
                })
            }
            "tool_call" | "tool_call_update" => {
                Some(self.activity.observe(update, kind == "tool_call")?)
            }
            "agent_thought_chunk" => None, // Never persist internal reasoning.
            "plan" | "plan_update" => Some(Event::Progress("Updating plan".into())),
            "usage_update" => return Ok(vec![]), // Context size is not billed token usage.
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
        if let (Some(input), Some(output)) = (
            reply["usage"]["inputTokens"].as_u64(),
            reply["usage"]["outputTokens"].as_u64(),
        ) {
            out.push(Output::Event(Event::Usage { input, output }));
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
        Ok(vec![Output::Event(Event::Ended {
            turn: self.turn.clone().ok_or(Error::Stale)?,
            status,
        })])
    }
}
