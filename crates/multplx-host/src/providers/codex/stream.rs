use super::*;
use crate::attachments::{Attachment, base64};

impl Adapter {
    pub(super) fn start(
        &mut self,
        id: String,
        text: String,
        attachments: Vec<Attachment>,
    ) -> Outputs {
        if self.config.verify_checkpoint {
            return Err(Error::Policy);
        }
        if self.phase != Phase::Ready {
            return Err(Error::Busy);
        }
        let input = self.user_input(&id, text, attachments)?;
        self.arm_suggestion(&id, &input);
        let mut p = json!({
            "threadId": self.session, "clientUserMessageId": id, "input": input,
            "model": self.model, "effort": self.config.effort
        });
        if let Some(tier) = self.config.options.get("serviceTier") {
            p["serviceTierForTurn"] = json!(tier);
        }
        if self.config.full_access {
            p["approvalPolicy"] = crate::providers::policy::approval(&self.config);
            p["approvalsReviewer"] = json!("user");
            p["sandboxPolicy"] = json!({"type":"dangerFullAccess"});
        }
        // After a verified resume, the next intentional turn carries the
        // current assignment even if its accepted brief changed on disk.
        if self.config.resume.is_some() && !self.config.instructions.is_empty() {
            p["additionalContext"] = json!({
                "multplx": {"kind": "application", "value": self.config.instructions}
            });
        }
        self.phase = Phase::Starting;
        Ok(vec![self.request(Rpc::Turn, p)])
    }

    // A suggested draft must never implicitly select a native skill.
    // Resolve it with exactly the same grammar and inventory as a send.
    pub(super) fn assigned_skill(&self, text: &str) -> Option<(&str, &str)> {
        let name = text.split_whitespace().next()?.strip_prefix('$')?;
        let (key, path) = self.skills.get_key_value(name)?;
        Some((key, path.as_deref()?))
    }

    fn user_input(
        &self,
        id: &str,
        text: String,
        attachments: Vec<Attachment>,
    ) -> Result<Vec<Value>> {
        if id.is_empty() || (text.is_empty() && attachments.is_empty()) {
            return Err(Error::InvalidConfig);
        }
        let mut input = vec![json!({"type":"text","text":text,"text_elements":[]})];
        if self.config.native_command_message.as_deref() == Some(id)
            && let Some((name, path)) = self.assigned_skill(&text)
        {
            input.push(json!({"type":"skill","name":name,"path":path}));
        }
        let mut size = 0;
        for file in attachments {
            size += file.bytes.len();
            if size > 512 * 1024 {
                return Err(Error::Oversize);
            }
            let content = match file.mime.as_str() {
                "text/plain" => {
                    let contents = String::from_utf8(file.bytes).map_err(|_| Error::Unsupported)?;
                    json!({"type":"text","text":format!("Attachment {}\n{}",json!(file.name),contents),"text_elements":[]})
                }
                "image/png" | "image/jpeg" | "image/gif" | "image/webp"
                    if self.images.contains(&self.model) =>
                {
                    json!({"type":"image","url":format!("data:{};base64,{}",file.mime,base64(&file.bytes))})
                }
                _ => return Err(Error::Unsupported),
            };
            input.push(content);
        }
        Ok(input)
    }

    pub(super) fn steer(
        &mut self,
        id: String,
        text: String,
        attachments: Vec<Attachment>,
    ) -> Outputs {
        let observation = |status| {
            event(Event::Steer {
                id: id.clone(),
                turn: self.turn.clone(),
                status,
            })
        };
        // turn/completed can already be in flight while the host still sees
        // a live turn. A failed input must not terminate that turn.
        // Codex may accept the same clientUserMessageId twice. A repeated
        // adapter command must not issue a second RPC or change the receipt.
        if self.steer_ids.contains(&id) {
            return Ok(vec![]);
        }
        if !self.can_steer() || self.steers.len() >= 4096 {
            return Ok(vec![observation(SteerStatus::Rejected)]);
        }
        let Ok(input) = self.user_input(&id, text, attachments) else {
            return Ok(vec![observation(SteerStatus::Rejected)]);
        };
        let params = json!({
            "threadId": self.session, "expectedTurnId": self.turn,
            "input": input, "clientUserMessageId": id,
        });
        if serde_json::to_vec(&params).map_or(true, |line| {
            line.len() + 128 > crate::protocol::MAX_FRAME_BYTES
        }) {
            return Ok(vec![observation(SteerStatus::Rejected)]);
        }
        let submitted = observation(SteerStatus::Submitted);
        let send = self.request(Rpc::Steer, params);
        self.steer_ids.insert(id.clone());
        self.steers.insert(self.next, Some(id));
        let mut out = vec![send, submitted];
        out.extend(self.retire_sample());
        Ok(out)
    }

    // Require both RPC acceptance and a matching live start notification.
    pub(super) fn started(&mut self, turn: &Value, notification: bool) -> Outputs {
        let id = key(&turn["id"])?;
        if self.phase != Phase::Starting
            || turn["status"] != "inProgress"
            || self.history.contains(&id)
        {
            return Err(Error::Uncertain);
        }
        let evidence = if notification {
            &mut self.observed_start
        } else {
            &mut self.accepted_start
        };
        if evidence.replace(id.clone()).is_some() {
            return Err(Error::Stale);
        }
        if self.observed_start.is_none() || self.accepted_start.is_none() {
            return Ok(vec![]);
        }
        if self.observed_start != self.accepted_start {
            return Err(Error::Uncertain);
        }
        self.turn = id.clone();
        self.phase = Phase::Active;
        Ok(vec![event(Event::Started { turn: id })])
    }

    fn complete(&mut self, t: &Value) -> Outputs {
        if !matches!(self.phase, Phase::Active | Phase::Stopping) || t["id"] != self.turn {
            return Err(Error::Stale);
        }
        self.end = Some(match text(&t["status"])? {
            "completed" => End::Completed,
            "interrupted"
                if self.phase == Phase::Active
                    && t["error"].is_null()
                    && self.denial_confirmed() =>
            {
                End::PermissionDenied
            }
            "interrupted" => End::Interrupted,
            "failed" => End::Failed,
            _ => return Err(Error::Uncertain),
        });
        // During approval cancellation, serverRequest/resolved may follow
        // turn/completed. Check for outstanding effects *after* verification.
        // A completed message can still be followed by more tools and
        // answers. Only sample the provider's terminal, successful turn.
        let mut out = vec![];
        if self.end == Some(End::Completed) && t["error"].is_null() && self.suggestion.has_answer {
            out.extend(self.sample());
        }
        self.phase = Phase::Settling;
        if self.end == Some(End::Failed)
            && let Some(failure) = provider_error(&t["error"])
        {
            out.push(event(Event::Progress(failure.to_string())));
        }
        // Clean completion can race a sample response. Verification and
        // delivery never wait for it; only the bounded reader can trail.
        if self.end != Some(End::Completed) || !t["error"].is_null() {
            out.extend(self.retire_sample());
        }
        out.push(self.check_thread(Rpc::Read));
        Ok(out)
    }

    pub(super) fn notify(&mut self, method: &str, p: &Value) -> Outputs {
        // App-server can report a global marketplace refresh warning before
        // thread/start or while resuming. It has no owner and grants no rights.
        // Never forward the message (which may contain local paths).
        if method == "warning"
            && p.get("threadId") == Some(&Value::Null)
            && p["message"].is_string()
            && p.as_object().is_some_and(|fields| fields.len() == 2)
        {
            return Ok(vec![]);
        }
        if p.get("threadId").is_some() && p["threadId"] != self.session {
            return Err(Error::Stale);
        }
        // Both pins can finish initial routing discovery after account/read
        // or thread/start. This exact notification is for the same owner.
        // It grants no authority and cannot replace our account checks.
        if self.compaction.is_some()
            && let Some(result) = self.compact_notification(method, p)
        {
            return result;
        }
        if method == "account/updated"
            && p["reason"] == "workspaceRoutingReady"
            && p["authMode"] == "chatgpt"
            && p.as_object().is_some_and(|fields| {
                fields
                    .keys()
                    .all(|k| matches!(k.as_str(), "reason" | "authMode" | "planType"))
            })
        {
            return Ok(vec![]);
        }
        let running = matches!(self.phase, Phase::Active | Phase::Stopping);
        match method {
            "hook/started" | "hook/completed" => self.hooks.observe(&p["run"])?,

            "remoteControl/status/changed"
                if self.config.existing_codex.is_some() && p["status"] != "disabled" =>
            {
                return Err(Error::Policy);
            }
            "account/login/completed" => return self.login_completed(p),
            "app/list/updated" if self.config.discovery && !self.config.installed_only => {
                self.discovery.apps(&p["data"], false)
            }
            "account/updated"
                if self.phase == Phase::LoggingOut
                    || (self.phase == Phase::Login && self.config.native_login) => {}
            // The browser completion and its account update can arrive in
            // either order. A late notification invalidates the pending
            // read. It cannot itself supply an identity or authorize work.
            "account/updated"
                if matches!(self.login_check, Some(LoginCheck::Initial))
                    && p["authMode"] == "chatgpt"
                    && (p["planType"].is_null() || p["planType"].is_string())
                    && (p["reason"].is_null() || p["reason"] == "login")
                    && p.as_object().is_some_and(|fields| {
                        fields
                            .keys()
                            .all(|k| matches!(k.as_str(), "reason" | "authMode" | "planType"))
                    }) =>
            {
                self.login_check = Some(LoginCheck::Invalidated);
            }
            "account/updated" => {
                if self.config.existing_codex.is_some()
                    || !matches!(
                        self.phase,
                        Phase::Login | Phase::Cancel | Phase::Opening | Phase::SignedOut
                    )
                    || self
                        .waiting
                        .values()
                        .any(|r| matches!(r, Rpc::Models | Rpc::Sessions))
                    || !self.models.is_empty()
                {
                    return Err(Error::Auth);
                }
            }
            "account/rateLimits/updated" => {
                setup::quota(p)?;
                if running
                    && self.compaction.is_none()
                    && self.config.existing_codex.is_some()
                    && p["rateLimits"]["limitId"] == "codex"
                {
                    let (mut sample, _) = self.identity.usage(p)?;
                    if let Event::AccountUsage {
                        primary,
                        secondary,
                        allowed,
                        ..
                    } = &mut sample
                        && (primary.is_some() || secondary.is_some())
                    {
                        // A notification can update the meter, never grant billing.
                        *allowed = None;
                        return Ok(vec![event(sample)]);
                    }
                }
            }
            "model/rerouted" => return Err(Error::Model),
            "thread/started" => self.context(&p["thread"], "idle")?,
            "thread/settings/updated" => {
                self.settings(&p["threadSettings"], "sandboxPolicy")?;
                self.registrations.thread_exclusions(&p["threadSettings"])?;
                return self.revoke_mcp(method, p);
            }
            "thread/status/changed" => match text(&p["status"]["type"])? {
                "idle" => {}
                "active" if running || self.phase == Phase::Starting => {}
                _ => return Err(Error::Uncertain),
            },
            "thread/goal/updated"
            | "thread/queue/changed"
            | "thread/closed"
            | "thread/archived"
            | "thread/deleted"
            | "thread/reverted" => return Err(Error::Uncertain),
            "serverRequest/resolved" => return self.resolved(p),
            "mcpServer/startupStatus/updated" | "thread/environment/disconnected" if running => {
                return self.revoke_mcp(method, p);
            }
            "app/list/updated" if !self.config.discovery => {
                self.registrations.app_updates(&p["data"]);
                return self.revoke_mcp(method, p);
            }
            "turn/started" | "turn/completed" => {
                if p["threadId"] != self.session {
                    return Err(Error::Stale);
                }
                return if method == "turn/started" {
                    self.started(&p["turn"], true)
                } else {
                    self.complete(&p["turn"])
                };
            }
            // Codex re-emits historical token totals just after resume.
            "thread/tokenUsage/updated" if !running => {}
            "thread/tokenUsage/updated"
            | "error"
            | "turn/diff/updated"
            | "turn/plan/updated"
            | "item/started"
            | "item/completed"
            | "item/agentMessage/delta"
            | "item/mcpToolCall/progress"
            | "item/fileChange/patchUpdated"
            | "item/plan/delta" => {
                if !running || p["threadId"] != self.session || p["turnId"] != self.turn {
                    return Err(Error::Stale);
                }
                return self.progress(method, p);
            }
            // Never forward raw logs, reasoning, command output or unknown
            // notifications to the transcript or treat them as completion.
            _ => {}
        }
        Ok(vec![])
    }

    fn progress(&mut self, method: &str, p: &Value) -> Outputs {
        let update = match method {
            "thread/tokenUsage/updated" => {
                // App-server v2 reports context on the last model call.
                // The total includes prior calls, even across a compaction.
                let usage = &p["tokenUsage"];
                let window = crate::protocol::ContextWindow::measured(
                    &usage["last"]["totalTokens"],
                    &usage["modelContextWindow"],
                );
                let total = &usage["total"];
                return Ok(vec![
                    event(Event::ContextWindow(window)),
                    event(UsageDetail::codex(total)?),
                ]);
            }
            "item/agentMessage/delta" => {
                let item = key(&p["itemId"])?;
                if self.finals.contains(&item) {
                    return Err(Error::Stale);
                }
                Event::Delta {
                    item,
                    text: text(&p["delta"])?.into(),
                }
            }
            "item/started" | "item/completed" => {
                return self.item(&p["item"], method == "item/started");
            }
            "item/mcpToolCall/progress" => {
                if let Some(call) = p["itemId"]
                    .as_str()
                    .and_then(|id| self.mcp_sources.get_mut(id))
                {
                    call.progress();
                } else {
                    // Older peers can report unscoped progress. Keep the
                    // update but no longer assume any call is pre-execution.
                    for call in self.mcp_sources.values_mut() {
                        call.progress();
                    }
                }
                Event::Progress("Running a tool".into())
            }
            "item/fileChange/patchUpdated" => {
                let item = key(&p["itemId"])?;
                if self
                    .tools
                    .get(&item)
                    .is_none_or(|kind| kind != "fileChange")
                {
                    return Err(Error::Stale);
                }
                return Ok(self.file_change(&item, Some(&p["changes"])));
            }
            "turn/diff/updated" => Event::Progress("Updated changes".into()),
            "turn/plan/updated" | "item/plan/delta" => Event::Progress("Updated plan".into()),
            "error" if p["willRetry"] == true => Event::Progress("Codex is retrying".into()),
            "error" => Event::Progress(
                provider_error(&p["error"])
                    .map_or_else(|| "Codex reported a turn error".into(), |e| e.to_string()),
            ),
            _ => Event::Progress("Running a tool".into()),
        };
        Ok(vec![event(update)])
    }

    fn item(&mut self, v: &Value, active: bool) -> Outputs {
        let kind = text(&v["type"])?;
        let id = key(&v["id"])?;
        match kind {
            "collabAgentToolCall" | "subAgentActivity" | "hookPrompt" => Err(Error::Policy),
            "userMessage" if !active => Ok(self.confirm_message(v).into_iter().collect()),
            "contextCompaction" => {
                let mut out = vec![event(Event::ContextWindow(None))];
                out.extend(self.retire_sample());
                Ok(out)
            }
            "reasoning" if !active => {
                let summary = v["summary"]
                    .as_array()
                    .into_iter()
                    .flatten()
                    .filter_map(Value::as_str)
                    .take(8)
                    .collect::<Vec<_>>()
                    .join("\n");
                Ok(
                    crate::providers::common::activity::display::excerpt(&summary)
                        .map(|text| event(Event::WorkSummary { item: id, text }))
                        .into_iter()
                        .collect(),
                )
            }
            "agentMessage" if !active => {
                if !self.finals.insert(id.clone()) {
                    return Err(Error::Stale);
                }
                let text: String = v["text"].as_str().ok_or(Error::Protocol)?.into();
                let nonempty = !text.trim().is_empty();
                let answer = if v["phase"] == "final_answer" {
                    Event::FinalAnswer { item: id, text }
                } else if v["phase"].is_null() {
                    Event::Final { item: id, text }
                } else {
                    Event::DisplayOnly { item: id, text }
                };
                // Commentary often precedes a host tool. It must not spend
                // the sole request. Older peers omit the phase on answers.
                let has_answer =
                    nonempty && matches!(answer, Event::FinalAnswer { .. } | Event::Final { .. });
                self.suggestion.has_answer |= has_answer;
                Ok(vec![event(answer)])
            }
            "commandExecution" | "fileChange" | "dynamicToolCall" | "mcpToolCall" | "webSearch"
            | "imageGeneration" => {
                let mut declined = false;
                let name = if kind == "mcpToolCall" {
                    let name = self.mcp_tool(v)?;
                    if active {
                        let call = requests::ActiveMcp::new(v, self)?;
                        self.mcp_sources.insert(id.clone(), call);
                    } else {
                        let call = self.mcp_sources.remove(&id).ok_or(Error::Uncertain)?;
                        if call.identity != (key(&v["server"])?, v["environmentId"].clone()) {
                            return Err(Error::Uncertain);
                        }
                        declined = call.declined;
                    }
                    name
                } else if kind == "dynamicToolCall" {
                    key(&v["tool"])?
                } else {
                    kind.into()
                };
                // Dynamic names are chosen by the tool provider. Neither a
                // builtin name nor an MCP server/tool pair proves the same
                // source. key() forbids spaces, so these identities cannot
                // alias one another, even with a namespaced dynamic tool.
                let identity = if kind == "dynamicToolCall" {
                    let namespace = if v["namespace"].is_null() {
                        String::new()
                    } else {
                        key(&v["namespace"])?
                    };
                    format!("{kind} {namespace} {name}")
                } else {
                    name.clone()
                };
                if active {
                    if self.tools.insert(id.clone(), identity).is_some() {
                        return Err(Error::Stale);
                    }
                } else if self.tools.remove(&id).as_ref() != Some(&identity)
                    || (matches!(
                        kind,
                        "commandExecution" | "fileChange" | "dynamicToolCall" | "mcpToolCall"
                    ) && !matches!(
                        v["status"].as_str(),
                        Some("completed" | "failed" | "declined")
                    ))
                {
                    return Err(Error::Uncertain);
                }
                if !active
                    && kind == "commandExecution"
                    && v["status"] == "declined"
                    && v["processId"].is_null()
                    && v["exitCode"].is_null()
                {
                    self.command_declined(&id);
                }
                let mut out = if kind == "fileChange" {
                    self.file_change(&id, active.then_some(&v["changes"]))
                } else if !active && kind == "mcpToolCall" {
                    self.finish_mcp_prompts(&id)
                } else {
                    Vec::new()
                };
                let mut activity = ToolActivity::codex(kind, v);
                if kind == "mcpToolCall" {
                    if active {
                        if let Some(source) = Integration::codex(v) {
                            self.mcp_integrations.insert(id.clone(), source);
                        }
                    } else if let Some(source) = self.mcp_integrations.remove(&id)
                        && Integration::codex(v).as_ref() == Some(&source)
                        && matches!(v["result"].get("isError"), None | Some(Value::Bool(false)))
                    {
                        activity = activity.with_integration(Some(source));
                    }
                }
                // A result cannot override an explicit decline, or a
                // pending form that completion just forced us to decline.
                if !active && self.phase == Phase::Active && !declined && out.is_empty() {
                    activity.codex_images(kind, v);
                }
                out.push(event(Event::Tool {
                    id,
                    name,
                    active,
                    activity,
                }));
                Ok(out)
            }
            _ => Ok(vec![]),
        }
    }
}

#[cfg(test)]
mod image_tests {
    use super::*;

    #[test]
    fn work_summary_uses_only_the_public_summary() {
        let mut adapter = active();
        let mut item = json!({"id":"r","type":"reasoning","summary":["Public"],"content":["PRIVATE"],"encrypted_content":"PRIVATE"});
        assert!(adapter.item(&item, true).unwrap().is_empty());
        let output = adapter.item(&item, false).unwrap();
        assert!(
            matches!(&output[..], [Output::Event(Event::WorkSummary{text,..})] if text=="Public")
        );
        item["summary"] = Value::Null;
        assert!(adapter.item(&item, false).unwrap().is_empty());
    }

    fn active() -> Adapter {
        let mut adapter = new(&Config {
            provider: "codex".into(),
            version: "0.174.0".into(),
            cwd: "/checkout".into(),
            home: "/provider".into(),
            ..Default::default()
        })
        .unwrap();
        adapter.phase = Phase::Active;
        adapter.session = "thread".into();
        adapter.turn = "turn".into();
        adapter.mcp.push(McpStatus {
            name: "reports".into(),
            revision: "revision".into(),
            status: "active".into(),
            tools: vec!["chart".into()],
        });
        adapter
    }

    #[test]
    fn images_require_the_matched_turn_and_successful_mcp_completion() {
        let mut adapter = active();
        let mut params = json!({"threadId":"thread","turnId":"turn","item":{
            "type":"mcpToolCall","id":"t","status":"inProgress","server":"reports","tool":"chart",
            "arguments":{},"result":{"content":[{"type":"image","mimeType":"image/png","data":"iVBORw0KGgo="}]}
        }});
        let events = adapter.notify("item/started", &params).unwrap();
        assert!(
            matches!(&events[..], [Output::Event(Event::Tool{active:true, activity, ..})] if activity.images.is_empty())
        );
        params["item"]["status"] = json!("completed");
        params["turnId"] = json!("other");
        assert_eq!(
            adapter.notify("item/completed", &params).err(),
            Some(Error::Stale)
        );
        params["turnId"] = json!("turn");
        let events = adapter.notify("item/completed", &params).unwrap();
        assert!(
            matches!(&events[..], [Output::Event(Event::Tool{active:false, activity, ..})] if activity.images.len()==1)
        );
        assert_eq!(
            adapter.notify("item/completed", &params).err(),
            Some(Error::Uncertain)
        );

        for declined in [false, true] {
            let mut adapter = active();
            params["item"]["status"] = json!("inProgress");
            adapter.notify("item/started", &params).unwrap();
            adapter.mcp_sources.get_mut("t").unwrap().declined = declined;
            params["item"]["status"] = json!("completed");
            params["item"]["result"]["isError"] = json!(!declined);
            let events = adapter.notify("item/completed", &params).unwrap();
            assert!(
                matches!(&events[..], [Output::Event(Event::Tool{active:false, activity, ..})] if activity.images.is_empty())
            );
        }
    }

    #[test]
    fn images_require_the_same_kind_and_namespace_that_started_the_tool() {
        for (mut started, tool) in [
            (
                json!({"type":"mcpToolCall","server":"reports","tool":"chart","arguments":{}}),
                "reports/chart",
            ),
            (json!({"type":"imageGeneration"}), "imageGeneration"),
            (
                json!({"type":"dynamicToolCall","tool":"render","namespace":"other"}),
                "render",
            ),
        ] {
            let mut adapter = active();
            started["id"] = json!("t");
            started["status"] = json!("inProgress");
            adapter.item(&started, true).unwrap();
            let completion = json!({"type":"dynamicToolCall","id":"t","tool":tool,
                "status":"completed","success":true,
                "contentItems":[{"type":"inputImage","imageUrl":"data:image/png;base64,iVBORw0KGgo="}]
            });
            assert_eq!(
                adapter.item(&completion, false).err(),
                Some(Error::Uncertain)
            );
        }
    }

    #[test]
    fn images_from_generation_and_dynamic_outputs_remain_private_tool_results() {
        for (mut item, count) in [
            (json!({"type":"imageGeneration","result":"iVBORw0KGgo="}), 1),
            (
                json!({"type":"imageGeneration","fileId":"unverified","savedPath":"/outside"}),
                0,
            ),
            (
                json!({"type":"imageGeneration","result":"iVBORw0KGgo=","failure":{}}),
                0,
            ),
            (
                json!({"type":"dynamicToolCall","tool":"render","success":true,"contentItems":[
                    {"type":"inputImage","imageUrl":"data:image/png;base64,iVBORw0KGgo="},
                    {"type":"inputImage","imageUrl":"file:///outside"},
                    {"type":"inputImage","imageUrl":"https://example.invalid/private"}
                ]}),
                1,
            ),
            (
                json!({"type":"dynamicToolCall","tool":"render","success":false,"contentItems":[
                    {"type":"inputImage","imageUrl":"data:image/png;base64,iVBORw0KGgo="}
                ]}),
                0,
            ),
        ] {
            let mut adapter = active();
            item["id"] = json!("t");
            item["status"] = json!("inProgress");
            adapter.item(&item, true).unwrap();
            item["status"] = json!("completed");
            let events = adapter.item(&item, false).unwrap();
            assert!(
                matches!(&events[..], [Output::Event(Event::Tool{activity,active:false,..})] if activity.images.len()==count)
            );
        }
    }
}
