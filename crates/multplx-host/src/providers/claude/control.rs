//! Permission decisions and MCP calls are distinct requests. Neither is chat.
use super::*;
use crate::providers::policy::{McpPolicy, ReviewReason};
use crate::tools::{McpEvent, SdkSubmission, mcp_result, sdk_submission};

pub(crate) const INTERACTIVE_REFUSAL: &str = "This tool requires an interactive approval that Multplx can’t display. Open Claude Code and retry the request there.";

pub(super) struct Tool {
    pub name: String,
    input: Value,
    decision: Option<bool>,
    called: bool,
    live: bool,
}

impl Tool {
    fn subject(&self, native: &native::Native) -> callback::Subject<'_> {
        let server = if self.name.starts_with("mcp__multplx__") {
            Some("mcp__multplx")
        } else {
            native
                .registration(&self.name)
                .and_then(|(key, _)| key.strip_suffix("__"))
        };
        callback::Subject {
            name: &self.name,
            server,
            input: &self.input,
        }
    }
}

fn response(id: &str, value: Value) -> Output {
    Output::Send(
        json!({"type":"control_response","response":{"subtype":"success","request_id":id,"response":value}}),
    )
}
fn denial(id: &str) -> Output {
    Output::Send(
        json!({"type":"control_response","response":{"subtype":"error","request_id":id,"error":"Unavailable operation"}}),
    )
}

// can_use_tool can identify the serving MCP registration. Only its exact
// verified name and source add no decision of their own. Hooks, challenges,
// blocked paths, policy suggestions and future request kinds retain review.
fn routine_check(r: &Value, verified_server: bool) -> bool {
    // Claude Code 2.1.332 reports our injected mcp__* ask rule explicitly.
    // Require all of its discriminators together with matching provenance.
    // Checks::review separately verifies the exact launch flags and preserves
    // any matching user, project, hook or organization rule.
    let host_rule = verified_server
        && r["mcp_server"].is_object()
        && r["decision_reason_type"] == "rule"
        && r["decision_reason_rule_source"] == "flagSettings"
        && r["server_policy_ask_only"] == false
        && r["display_name"].as_str().is_some_and(|label| {
            !label.trim().is_empty() && label.len() <= 512 && !label.chars().any(char::is_control)
        });
    r.as_object().is_some_and(|object| {
        object.iter().all(|(key, value)| match key.as_str() {
            "subtype" | "tool_name" | "tool_use_id" | "input" => true,
            "mcp_server" => verified_server && value.as_object().is_some_and(|v| v.len() == 2),
            "display_name"
            | "decision_reason_type"
            | "decision_reason_rule_source"
            | "server_policy_ask_only" => host_rule,
            // 2.1.358 adds this explanation to the same flagSettings rule.
            // Never infer a grant from this field without the verified rule above.
            "ask_only_false_cause" => host_rule && value == "other",
            _ if host_rule => false,
            "permission_suggestions" => value.is_null() || value == &json!([]),
            "blocked_path" | "decision_reason" | "agent_id" => value.is_null(),
            "auto_mode_unchecked" => value == false,
            _ => false,
        })
    })
}

fn native_tool(name: &str) -> bool {
    name == "Skill" || name.starts_with("mcp__") && !name.starts_with("mcp__multplx__")
}

// Native approval summaries are retained in the conversation. Check the
// decoded fields before producing any event, including nested header values.
// The shared detector recognizes placeholders and unexpanded references.
fn sensitive_input(key: &str, value: &Value) -> bool {
    use crate::library::skills::sensitive;
    match value {
        Value::Object(fields) => fields.iter().any(|(name, field)| {
            sensitive(name) || sensitive_input(&name.replace(['-', '_'], ""), field)
        }),
        Value::Array(items) => items.iter().any(|item| sensitive_input(key, item)),
        Value::String(text) => sensitive(text) || sensitive(&format!("{key}={text}")),
        Value::Null => false,
        other => sensitive(&format!("{key}={other}")),
    }
}

impl Adapter {
    pub(super) fn inventory_request(&mut self) -> Option<Output> {
        if !self.listed || self.phase != Phase::Listing {
            return None;
        }
        self.phase = Phase::Inventory(0);
        Some(rpc("inventory-0", json!({"subtype":"mcp_status"})))
    }

    fn inventory(&mut self, r: &Value, attempt: u8) -> Reply {
        if self.config.discovery {
            if let Some(servers) = r["mcpServers"].as_array() {
                self.native.servers(servers, &[]);
            } else {
                self.native.partial = true;
            }
            return Ok(self.probed());
        }
        let servers = r["mcpServers"].as_array().ok_or(Error::ClaudeInventory)?;
        if self.config.tools.is_empty() {
            self.native
                .servers(servers, &self.config.native_capabilities);
            return Ok(self.ready());
        }
        // Native servers may already be present while the SDK server connects.
        let sdk: Vec<_> = servers
            .iter()
            .filter(|server| server["name"] == "multplx")
            .collect();
        if (servers.is_empty() || sdk.is_empty() && servers.iter().all(|s| s["source"] != "sdk"))
            && attempt < 3
        {
            self.phase = Phase::Inventory(attempt + 1);
            return Ok(vec![rpc(
                &format!("inventory-{}", attempt + 1),
                json!({"subtype":"mcp_status"}),
            )]);
        }
        let [server] = sdk.as_slice() else {
            return Err(Error::ClaudeInventory);
        };
        let tools = server["tools"].as_array().ok_or(Error::ClaudeInventory)?;
        let names: HashSet<_> = tools
            .iter()
            .filter_map(|tool| tool["name"].as_str())
            .collect();
        if server["name"] != "multplx"
            || server["source"] != "sdk"
            || server["transport"] != "sdk"
            || server["status"] != "connected"
            || server.get("enabled").is_some_and(|v| v != true)
            || server.get("restricted").is_some_and(|v| v != false)
            || tools.iter().any(|tool| {
                tool.get("enabled").is_some_and(|v| v != true)
                    || tool.get("restricted").is_some_and(|v| v != false)
            })
            || names.len() != tools.len()
            || names.len() != self.config.tools.len()
            || self
                .config
                .tools
                .iter()
                .any(|tool| !tool["name"].as_str().is_some_and(|n| names.contains(n)))
        {
            return Err(Error::ClaudeInventory);
        }
        self.native
            .servers(servers, &self.config.native_capabilities);
        Ok(self.ready())
    }

    pub(super) fn control_response(&mut self, v: &Value) -> Reply {
        let id = token(&v["request_id"])?;
        // --replay-user-messages also echoes our own control responses.
        if self.seen.contains(&format!("rpc:{id}")) {
            return Ok(vec![]);
        }
        if [
            "pending_permission_requests",
            "pending_user_dialog_requests",
        ]
        .iter()
        .any(|k| v[k].as_array().is_some_and(|a| !a.is_empty()))
        {
            return Err(Error::Uncertain);
        }
        if v["subtype"] == "error" {
            let message = v["error"].as_str().unwrap_or_default();
            let error = super::super::driver::environment::failure(message);
            if id == "usage" && self.phase == Phase::Usage {
                if matches!(
                    message,
                    "rate_limit" | "spend_limit_reached" | "billing_error" | "account_on_hold"
                ) {
                    return self.usage(v);
                }
                if !matches!(error, Some(Error::InvalidAuth | Error::OrganizationPolicy)) {
                    return self.usage(&Value::Null);
                }
            }
            if self.config.probe && id == "settings" && self.phase == Phase::Checking {
                self.native.partial = true;
                return self.settings(&Value::Null);
            }
            if id == "hooks" && self.phase == Phase::Hooks {
                self.native.partial = true;
                return self.hooks(&Value::Null);
            }
            if self.config.discovery && id == "inventory-0" && self.phase == Phase::Inventory(0) {
                self.native.partial = true;
                return Ok(self.probed());
            }
            return Err(error.unwrap_or(Error::Protocol));
        }
        if v["subtype"] != "success" {
            return Err(Error::Protocol);
        }
        let r = &v["response"];
        if let Phase::Inventory(attempt) = self.phase
            && id == format!("inventory-{attempt}")
        {
            return self.inventory(r, attempt);
        }
        match id {
            "init" if self.phase == Phase::Initializing => self.initialized(r),
            "settings" if self.phase == Phase::Checking => self.settings(r),
            "hooks" if self.phase == Phase::Hooks => self.hooks(r),
            "usage" if self.phase == Phase::Usage => self.usage(r),
            _ if self.interrupt.as_deref() == Some(id) && !self.interrupt_confirmed => {
                if r["still_queued"] != json!([]) {
                    return Err(Error::Uncertain);
                }
                self.interrupt_confirmed = true;
                self.finish()
            }
            _ => Err(Error::Stale),
        }
    }

    pub(super) fn control(&mut self, v: &Value) -> Reply {
        let id = token(&v["request_id"])?;
        if v["type"] == "control_cancel_request" {
            if self.pending.remove(id).is_some() {
                return Ok(vec![event(Event::Resolved(id.into()))]);
            }
            if self.calls.values().any(|(r, _)| r == id) {
                return Err(Error::Uncertain);
            }
            return Ok(vec![]);
        }
        if matches!(id, "init" | "settings" | "hooks" | "usage")
            || id.starts_with("inventory-")
            || id.starts_with("stop-")
            || !self.seen.insert(format!("rpc:{id}"))
        {
            return Err(Error::Protocol);
        }
        let r = &v["request"];
        let can_call = self.phase == Phase::Running
            && self.initialized
            && self.result.is_none()
            && self.interrupt.is_none();
        match r["subtype"].as_str() {
            Some("can_use_tool") if can_call => {
                let tool_id = token(&r["tool_use_id"])?;
                let requested = self.required_asks();
                let tool = self.tools.get_mut(tool_id).ok_or(Error::Stale)?;
                if tool.decision.is_some()
                    || tool.called
                    || tool.name != r["tool_name"]
                    || tool.input != r["input"]
                {
                    return Err(Error::Policy);
                }
                // A real prompt always supersedes native permission. Pending,
                // cancelled, oversized or declined prompts cannot authorize MCP.
                tool.decision = Some(false);
                if native_tool(&tool.name) && !self.native.authorized(&tool.name, &tool.input) {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"This native capability is not assigned to this conversation"}),
                    )]);
                }
                if native_tool(&tool.name) && sensitive_input("", &tool.input) {
                    return Ok(vec![response(
                        id,
                        json!({
                            "behavior":"deny",
                            "message":"Remove credential values and use provider-managed authentication or a credential reference."
                        }),
                    )]);
                }
                let policy = McpPolicy::for_config(&self.config);
                let external = native_tool(&tool.name) && tool.name.starts_with("mcp__");
                if external && !policy.external_decision() && self.native.reports_write(&tool.name)
                {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"Read Only blocks tools marked as potentially changing data."}),
                    )]);
                }
                let sdk = tool.name.strip_prefix("mcp__multplx__");
                // A normalized tool prefix is not a server identity. Check
                // provider-supplied provenance against the live assignment,
                // or against the exact SDK inventory verified at startup.
                let server = if sdk.is_some() {
                    Some(("multplx", "sdk"))
                } else {
                    self.native.provenance(&tool.name)
                };
                if let (Some((name, source)), Some(reported)) = (server, r.get("mcp_server"))
                    && (reported["name"] != name || reported["source"] != source)
                {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"The MCP server no longer matches this assignment."}),
                    )]);
                }
                let subject = tool.subject(&self.native);
                if self.checks.denied(subject)
                    || r["decision_reason"] == "deny"
                    || r["decision_reason"]["behavior"] == "deny"
                    || r["decision_reason"]["decision"] == "deny"
                    || r["decision_reason"]["permissionDecision"] == "deny"
                {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"A permission rule blocks this operation."}),
                    )]);
                }
                // The exact SDK inventory was verified before starting this turn.
                // Never treat a registration on another connection as internal.
                let mut conversation = false;
                let host_check = if let Some(operation) = sdk {
                    let submission = sdk_submission(&self.config.role, operation, &tool.input);
                    if !self.listed || self.mcp != Mcp::Ready || submission.is_none() {
                        return Ok(vec![response(
                            id,
                            json!({"behavior":"deny","message":"Invalid assignment operation or arguments."}),
                        )]);
                    }
                    conversation = matches!(submission, Some(SdkSubmission::Conversation));
                    true
                } else {
                    // Restricted modes explicitly request each available file
                    // tool. Full Access does not, so an unexpected file prompt
                    // there is a provider check. Match literal names only.
                    requested.contains(&tool.name.as_str())
                        || external && self.native.confirmed_tool(&tool.name)
                };
                // This flag means the interaction itself, or its disclosure,
                // must be shown in the native client. A generic one-tap
                // decision must not stand in for that missing surface.
                if (external || sdk.is_some()) && r["requires_user_interaction"] == true {
                    return Ok(vec![
                        response(id, json!({"behavior":"deny","message":INTERACTIVE_REFUSAL})),
                        event(Event::Progress(INTERACTIVE_REFUSAL.into())),
                    ]);
                }
                let routine = host_check && routine_check(r, server.is_some());
                // Claude has already run PreToolUse. In the attributed callback
                // shape a hook decision adds hook_asked / hook_ask_reason,
                // both rejected by routine_check. A listener alone is not an ask.
                let attested_mcp = policy.full() && routine && r["ask_only_false_cause"] == "other";
                let requirement = self
                    .checks
                    .review_callback(subject, attested_mcp)
                    .or_else(|| (!routine).then_some(ReviewReason::Provider));
                // Only the file-grant default is inapplicable to a verified
                // chat operation. Keep every independent review and denial.
                let review = if conversation {
                    requirement
                } else {
                    policy.review(requirement)
                };
                if sdk.is_some()
                    && (review.is_some() || !policy.full())
                    && sensitive_input("", &tool.input)
                {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"Remove sensitive values before requesting review."}),
                    )]);
                }
                let Some(reason) = review else {
                    // Allow submission only. The owner rechecks the live target,
                    // direct child, evidence and resource policy before dispatch.
                    tool.decision = Some(true);
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"allow","updatedInput":tool.input}),
                    )]);
                };
                // Do not show a truncated operation and then approve the hidden remainder.
                let summary = format!(
                    "{} · {}\n{}Allow {} once?\n{}",
                    policy.label(),
                    reason.summary("Claude Code"),
                    if external {
                        policy.external_warning()
                    } else {
                        ""
                    },
                    tool.name,
                    tool.input
                );
                if summary.len() > 8192 {
                    return Ok(vec![response(
                        id,
                        json!({"behavior":"deny","message":"Request too large for review"}),
                    )]);
                }
                self.pending.insert(id.into(), tool_id.into());
                Ok(vec![event(Event::Permission {
                    reason,
                    id: id.into(),
                    summary,
                })])
            }
            Some("mcp_message")
                if r["server_name"] == "multplx"
                    && !self.config.tools.is_empty()
                    && !self.config.probe =>
            {
                let msg = &r["message"];
                match self
                    .mcp
                    .receive(msg.clone(), &self.config.tools)
                    .map_err(|_| Error::Protocol)?
                {
                    McpEvent::Reply(reply) => {
                        let mut out = vec![response(id, json!({"mcp_response":reply}))];
                        if msg["method"] == "tools/list" && reply["result"]["tools"].is_array() {
                            self.listed = true;
                            out.extend(self.inventory_request());
                        }
                        Ok(out)
                    }
                    McpEvent::Notification => Ok(vec![response(id, json!({}))]),
                    McpEvent::Call {
                        id: rpc_id,
                        name,
                        args,
                    } if can_call => {
                        let tool_id = token(&msg["params"]["_meta"]["claudecode/toolUseId"])?;
                        let full_access = self.full_access();
                        let tool = self.tools.get_mut(tool_id).ok_or(Error::Stale)?;
                        // Some builds skip our callback when permission is
                        // already granted. Recheck all local restrictions on
                        // this path too. A pending/declined decision wins.
                        if !tool.decision.unwrap_or_else(|| {
                            full_access
                                && self.checks.review(tool.subject(&self.native)).is_none()
                                && sdk_submission(&self.config.role, &name, &args).is_some()
                        }) || tool.called
                            || tool.input != args
                            || tool.name != format!("mcp__multplx__{name}")
                        {
                            return Err(Error::Policy);
                        }
                        tool.called = true;
                        self.calls.insert(tool_id.into(), (id.into(), rpc_id));
                        Ok(vec![event(Event::Call {
                            id: tool_id.into(),
                            name,
                            args,
                        })])
                    }
                    McpEvent::Call { .. } => Ok(vec![denial(id)]),
                }
            }
            _ => Ok(vec![denial(id)]),
        }
    }

    pub(super) fn decision(&mut self, id: String, allow: bool) -> Reply {
        if self.interrupt.is_some() || self.result.is_some() {
            return Err(Error::Stale);
        }
        let key = self.pending.remove(&id).ok_or(Error::Stale)?;
        let tool = self.tools.get_mut(&key).ok_or(Error::Stale)?;
        tool.decision = Some(allow);
        let body = if allow {
            json!({"behavior":"allow","updatedInput":tool.input})
        } else {
            json!({"behavior":"deny","message":"User declined"})
        };
        Ok(vec![response(&id, body), event(Event::Resolved(id))])
    }

    pub(super) fn tool_result(&mut self, id: String, result: Value, error: bool) -> Reply {
        let (request, rpc_id) = self.calls.remove(&id).ok_or(Error::Stale)?;
        Ok(vec![response(
            &request,
            json!({"mcp_response":mcp_result(rpc_id,result,error)}),
        )])
    }

    pub(super) fn begin_tool(&mut self, block: &Value, live: bool) -> Result<Output, Error> {
        let id = token(&block["id"])?;
        let name = token(&block["name"])?;
        let input = &block["input"];
        if !self.permitted(name)
            || native_tool(name) && crate::library::skills::sensitive(name)
            || !input.is_object()
            || !self.seen.insert(format!("tool:{id}"))
        {
            return Err(Error::Policy);
        }
        self.tools.insert(
            id.into(),
            Tool {
                name: name.into(),
                input: input.clone(),
                decision: None,
                called: false,
                live,
            },
        );
        Ok(event(Event::Tool {
            id: id.into(),
            name: name.into(),
            active: true,
            activity: {
                let mut activity = ToolActivity::claude(name, None);
                if live {
                    activity.display = crate::providers::common::activity::display::describe(
                        name,
                        input,
                        &Value::Null,
                    );
                }
                activity
            },
        }))
    }

    pub(super) fn permitted(&self, name: &str) -> bool {
        self.file_tools().contains(&name)
            || (name == "Skill" && self.skills_selected())
            || (native_tool(name) && name.starts_with("mcp__"))
            || name == "ToolSearch"
            || name
                .strip_prefix("mcp__multplx__")
                .is_some_and(|n| self.config.tools.iter().any(|s| s["name"] == n))
    }

    pub(super) fn user(&mut self, v: &Value) -> Reply {
        if v["isReplay"] == true {
            if !self.commands.expects_replay(&v["uuid"]) {
                return Err(Error::Stale);
            }
            return Ok(vec![]);
        }
        let mut out = vec![];
        for block in v["message"]["content"].as_array().ok_or(Error::Protocol)? {
            if block["type"] != "tool_result" {
                continue;
            }
            let id = token(&block["tool_use_id"])?;
            if self.calls.contains_key(id) || self.pending.values().any(|p| p == id) {
                return Err(Error::Uncertain);
            }
            let tool = self.tools.remove(id).ok_or(Error::Stale)?;
            if block["is_error"] != true
                && (native_tool(&tool.name) && tool.decision != Some(true)
                    || tool.name.starts_with("mcp__multplx__") && !tool.called)
            {
                return Err(Error::Policy);
            }
            use crate::pull_requests::CreatedPull;
            let created = if block["is_error"] != false {
                None
            } else if tool.name == "Bash"
                && tool.input["command"]
                    .as_str()
                    .is_some_and(CreatedPull::gh_create)
            {
                CreatedPull::command(&block["content"])
            } else {
                CreatedPull::integration(&tool.name, &block["content"])
            };
            let mut activity = ToolActivity::claude(&tool.name, block["is_error"].as_bool())
                .with_created_pull(created)
                .with_integration(self.native.integration(&tool.name));
            // A missing check for a restricted file tool cannot produce
            // a visible attachment. Full Access may skip that callback.
            let approved = tool.decision.unwrap_or_else(|| {
                tool.called || self.full_access() && self.file_tools().contains(&tool.name.as_str())
            });
            // Both ends must be live. A replayed tool_use can otherwise
            // lend its ID to a later, apparently current tool_result.
            if approved && tool.live && self.live_images(v, "user") {
                activity.display = crate::providers::common::activity::display::describe(
                    &tool.name,
                    &tool.input,
                    &block["content"],
                );
                activity.claude_images(block);
            }
            out.push(event(Event::Tool {
                id: id.into(),
                activity,
                name: tool.name,
                active: false,
            }));
        }
        Ok(out)
    }
}
