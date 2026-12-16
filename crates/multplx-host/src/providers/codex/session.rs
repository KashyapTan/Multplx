//! A resume is a mutating operation. Only the host can authorize it after
//! fencing the previous execution. Inspect saved state before and after,
//! without passing a path, workspace override or reconstructed transcript.
use super::*;
use std::path::Path;

#[derive(Default)]
pub(super) struct History {
    loaded: bool,
    before: Option<[u8; 32]>,
    digest: Sha256,
    cursors: BTreeSet<String>,
    turns: BTreeSet<String>,
}

impl History {
    // 0.174.0 does not implement thread/items/list. Request the full item
    // representation, never summaries, with each page of turns instead.
    fn page(&mut self, v: &Value) -> Result<Option<String>> {
        for turn in v["data"].as_array().ok_or(Error::Resume)? {
            if turn["itemsView"] != "full"
                || turn.get("completedAt") == Some(&Value::Null)
                || !matches!(
                    turn["status"].as_str(),
                    Some("completed" | "interrupted" | "failed")
                )
                || !self.turns.insert(key(&turn["id"])?)
            {
                return Err(Error::Resume);
            }
            for item in turn["items"].as_array().ok_or(Error::Resume)? {
                match text(&item["type"])? {
                    "commandExecution" | "fileChange" | "dynamicToolCall" | "mcpToolCall"
                        if !matches!(
                            item["status"].as_str(),
                            Some("completed" | "failed" | "declined")
                        ) =>
                    {
                        return Err(Error::Resume);
                    }
                    "collabAgentToolCall" | "subAgentActivity" | "hookPrompt" => {
                        return Err(Error::Resume);
                    }
                    _ => {}
                }
            }
            self.digest.update(turn.to_string());
        }
        match v.get("nextCursor") {
            Some(Value::Null) if !self.turns.is_empty() => Ok(None),
            Some(Value::String(cursor))
                if !cursor.is_empty()
                    && self.cursors.len() < 4096
                    && self.cursors.insert(cursor.clone()) =>
            {
                Ok(Some(cursor.clone()))
            }
            _ => Err(Error::Resume),
        }
    }
    pub(super) fn contains(&self, turn: &str) -> bool {
        self.turns.contains(turn)
    }
}

fn empty(v: &Value) -> Result<()> {
    // Both reads are ordered and start at page one. A nonempty page or
    // continuation proves we cannot attest an empty inventory.
    if v.get("nextCursor") == Some(&Value::Null) && v["data"] == json!([]) {
        Ok(())
    } else {
        Err(Error::Uncertain)
    }
}

impl Adapter {
    fn thread_policy(&self, params: &mut Value) {
        params["approvalPolicy"] = crate::providers::policy::approval(&self.config);
        params["approvalsReviewer"] = json!("user");
        if self.config.full_access {
            params["sandbox"] = json!("danger-full-access");
        } else {
            params["permissions"] = json!(crate::providers::policy::profile(&self.config));
        }
    }

    pub(super) fn open_thread(&mut self) -> Outputs {
        if self.config.resume.is_some() {
            self.phase = Phase::Resuming;
            return Ok(vec![self.request(Rpc::Inventory, json!({}))]);
        }
        if !self.mcp_current() {
            return self.mcp_changed();
        }
        let mut p = json!({
            "cwd":self.config.cwd,"model":self.model,"modelProvider":"openai",
            "allowProviderModelFallback":false,"developerInstructions":self.config.instructions,
            "dynamicTools":self.config.tools
        });
        self.thread_policy(&mut p);
        if let Some(effort) = &self.config.effort {
            p["config"] = json!({"model_reasoning_effort":effort})
        }
        Ok(vec![self.request(Rpc::NewThread, p)])
    }

    pub(super) fn context(&self, t: &Value, expected: &str) -> Result<()> {
        if t["id"] != self.session
            || t["cwd"] != json!(self.config.cwd)
            || t["modelProvider"] != "openai"
            || t["status"]["type"] != expected
            || t["ephemeral"] == true
            || !t["parentThreadId"].is_null()
            || t["canAcceptDirectInput"] == false
        {
            return Err(Error::Resume);
        }
        Ok(())
    }

    pub(super) fn settings(&self, v: &Value, field: &str) -> Result<()> {
        if v["model"] != self.model || v["modelProvider"] != "openai" {
            return Err(Error::Model);
        }
        let effort = if field == "sandbox" {
            &v["reasoningEffort"]
        } else {
            &v["effort"]
        };
        if self
            .config
            .effort
            .as_ref()
            .is_some_and(|e| effort != e.as_str())
        {
            return Err(Error::Model);
        }
        let s = &v[field];
        let valid = crate::providers::policy::active(&self.config, v, field);
        if !valid
            || (!self.config.full_access && s["networkAccess"] != false)
            || v["cwd"] != json!(self.config.cwd)
            || v["approvalPolicy"] != crate::providers::policy::approval(&self.config)
            || v["approvalsReviewer"] != "user"
            || v["multiAgentMode"] == "proactive"
            || v["reasoningEffort"] == "ultra"
            || v["effort"] == "ultra"
        {
            return Err(Error::Policy);
        }
        Ok(())
    }

    fn verify(&self, v: &Value) -> Result<()> {
        self.context(&v["thread"], "idle")?;
        self.settings(v, "sandbox")?;
        if v["runtimeWorkspaceRoots"] != json!([self.config.cwd]) {
            return Err(Error::Policy);
        }
        for source in v["instructionSources"].as_array().ok_or(Error::Policy)? {
            let p = Path::new(text(source)?);
            if p.components().any(|c| c == std::path::Component::ParentDir)
                || (!p.starts_with(&self.config.cwd)
                    && !crate::providers::personal::reported(&self.config, p))
            {
                return Err(Error::Policy);
            }
        }
        Ok(())
    }

    pub(super) fn check_thread(&mut self, rpc: Rpc) -> Output {
        self.request(rpc, json!({"threadId":self.session}))
    }

    fn resume_verified(&mut self) -> Output {
        // A saved thread can retain a prior profile, model and effort despite
        // launch defaults. Only the reviewed conversation may override those
        // settings. Never accept a caller-supplied path, cwd or history.
        // The same complete history is verified in bounded pages before and
        // after resume. Both supported releases otherwise repeat every turn
        // in this one response, exceeding the pipe frame limit on long chats.
        let mut params = json!({"threadId":self.session,"excludeTurns":true});
        if !self.config.verify_checkpoint
            && (self.config.full_access || self.config.apply_preferences)
        {
            self.thread_policy(&mut params);
        }
        if self.config.apply_preferences {
            params["model"] = json!(self.model);
        }
        if let Some(effort) = &self.config.effort {
            params["config"] = json!({"model_reasoning_effort":effort});
        }
        self.request(Rpc::Resume, params)
    }

    fn turns(&mut self, cursor: Option<String>) -> Output {
        self.request(Rpc::History,json!({"threadId":self.session,"cursor":cursor,"limit":8,"sortDirection":"asc","itemsView":"full"}))
    }

    pub(super) fn session_response(&mut self, rpc: Rpc, v: &Value) -> Outputs {
        let settling = self.phase == Phase::Settling;
        let next = match rpc {
            Rpc::NewThread => {
                self.session = key(&v["thread"]["id"])?;
                self.verify(v)?;
                if v["thread"]["turns"] != json!([]) {
                    return Err(Error::Uncertain);
                }
                return self.inventory();
            }
            Rpc::Inventory => {
                empty(v)?;
                self.check_thread(Rpc::Read)
            }
            Rpc::Read => {
                self.context(
                    &v["thread"],
                    if settling || self.history.loaded {
                        "idle"
                    } else {
                        "notLoaded"
                    },
                )?;
                if settling {
                    self.check_thread(Rpc::Queue)
                } else {
                    self.turns(None)
                }
            }
            Rpc::History => {
                if let Some(cursor) = self.history.page(v)? {
                    self.turns(Some(cursor))
                } else {
                    let digest: [u8; 32] = self.history.digest.finalize_reset().into();
                    if self.history.loaded {
                        if self.history.before != Some(digest) {
                            return Err(Error::Resume);
                        }
                    } else {
                        self.history.before = Some(digest);
                        self.history.cursors.clear();
                        self.history.turns.clear();
                    }
                    self.check_thread(Rpc::Queue)
                }
            }
            Rpc::Queue => {
                empty(v)?;
                if settling || self.history.loaded {
                    self.check_thread(Rpc::Background)
                } else {
                    if !self.mcp_current() {
                        return self.mcp_changed();
                    }
                    self.resume_verified()
                }
            }
            Rpc::Resume => {
                self.verify(v)?;
                self.history.loaded = true;
                self.check_thread(Rpc::Read)
            }
            Rpc::Background => {
                empty(v)?;
                if !settling {
                    return self.inventory();
                }
                if !self.settled() {
                    return Err(Error::Uncertain);
                }
                self.phase = Phase::Done;
                return Ok(vec![event(Event::Ended {
                    turn: self.turn.clone(),
                    status: self.end.ok_or(Error::Uncertain)?,
                })]);
            }
            _ => return Err(Error::Protocol),
        };
        Ok(vec![next])
    }
}
