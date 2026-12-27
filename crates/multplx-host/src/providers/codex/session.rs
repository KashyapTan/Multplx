//! A resume is a mutating operation. Only the host can authorize it after
//! fencing the previous execution. Inspect saved state before and after,
//! without passing a path, workspace override or reconstructed transcript.
use super::*;
use std::path::Path;

// Keep the original full-turn budget (4,096 pages of eight turns), even
// when each page carries just one turn. Empty pages remain independently bounded.
const MAX_TURNS: usize = 4096 * 8;
const MAX_EMPTY_PAGES: usize = 4096;

#[derive(Default)]
pub(super) struct History {
    loaded: bool,
    before: Option<[u8; 32]>,
    digest: Sha256,
    cursors: BTreeSet<[u8; 32]>,
    empty_pages: usize,
    turns: BTreeSet<String>,
}

impl History {
    // Hash the original large page *as well as* the verified compact turns.
    // A change confined to a discarded binary or dataset still blocks resume.
    // A NUL domain separator cannot be supplied by a serialized JSON turn.
    pub(super) fn bind_payload(&mut self, original: &str) {
        self.digest.update([0]);
        self.digest.update(Sha256::digest(original.as_bytes()));
    }

    // 0.174.0 does not implement thread/items/list. Request the full item
    // representation, never summaries, with each page of turns instead.
    fn page(&mut self, v: &Value) -> Result<Option<String>> {
        let turns = v["data"].as_array().ok_or(Error::Resume)?;
        if self.turns.len() + turns.len() > MAX_TURNS {
            return Err(Error::Resume);
        }
        for turn in turns {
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
                    && (!turns.is_empty() || self.empty_pages < MAX_EMPTY_PAGES)
                    // The opaque cursor can itself be large. Retain only a
                    // fixed-size fingerprint to detect repeated cursors.
                    && self.cursors.insert(Sha256::digest(cursor.as_bytes()).into()) =>
            {
                self.empty_pages += usize::from(turns.is_empty());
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
        self.prepare_thread()
    }

    fn prepare_thread(&mut self) -> Outputs {
        Ok(vec![self.request(
            Rpc::Skills,
            json!({"cwds":[self.config.cwd],"forceReload":true}),
        )])
    }

    // Only the provider may supply a path. Ambiguous or incomplete metadata
    // falls back to the CLI's normal text handling, never a host file read.
    fn native_skills(&mut self, v: &Value) {
        let Some([entry]) = v["data"].as_array().map(Vec::as_slice) else {
            return;
        };
        if entry["cwd"] != json!(self.config.cwd)
            || !v["nextCursor"].is_null()
            || entry["errors"] != json!([])
        {
            return;
        }
        for skill in entry["skills"].as_array().into_iter().flatten() {
            let Some(name) = discovery::skill_mention(&skill["name"]) else {
                continue;
            };
            if skill["enabled"] != true {
                continue;
            }
            let path = skill["path"].as_str().filter(|path| {
                path.len() <= 4096
                    && !path.contains(char::is_control)
                    && Path::new(path).is_absolute()
                    && Path::new(path).ends_with("SKILL.md")
            });
            self.skills
                .entry(name.into())
                .and_modify(|p| *p = None)
                .or_insert_with(|| path.map(str::to_owned));
        }
    }

    // Hiding skill descriptions alone still lets a literal $name in user
    // text or an attachment inject a native skill. Suppress every discovered
    // path for this thread only, without rewriting text or the CLI profile.
    // Never override a managed skill or proceed with a partial inventory.
    fn load_thread(&mut self, v: &Value) -> Outputs {
        if self.config.existing_codex.is_some() {
            self.native_skills(v);
            return self.launch_thread(json!({}));
        }
        let error = Error::CodexSkillIsolation;
        let [inventory] = v["data"].as_array().ok_or(error)?.as_slice() else {
            return Err(error);
        };
        if inventory["cwd"] != json!(self.config.cwd)
            || inventory["errors"] != json!([])
            || !v["nextCursor"].is_null()
        {
            return Err(error);
        }
        let mut paths = BTreeSet::new();
        for skill in inventory["skills"].as_array().ok_or(error)? {
            let path = skill["path"].as_str().ok_or(error)?;
            if !Path::new(path).is_absolute()
                || path.contains(char::is_control)
                || !matches!(skill["scope"].as_str(), Some("user" | "repo" | "system"))
                || !skill["enabled"].is_boolean()
            {
                return Err(error);
            }
            paths.insert(path);
        }
        let mut config = json!({});
        if !paths.is_empty() {
            let disabled = paths
                .into_iter()
                .map(|path| json!({"path":path,"enabled":false}))
                .collect();
            config["skills"]["config"] = Value::Array(disabled);
        }
        self.launch_thread(config)
    }

    fn launch_thread(&mut self, mut config: Value) -> Outputs {
        if !self.mcp_current() {
            return self.mcp_changed();
        }
        if self.config.existing_codex.is_some() {
            for server in &self.config.mcp_servers {
                config["mcp_servers"][&server.name] = server.entry.clone();
            }
        }
        if let Some(effort) = &self.config.effort {
            config["model_reasoning_effort"] = json!(effort);
        }
        if self.config.resume.is_some() {
            return Ok(vec![self.resume_verified(config)]);
        }
        let mut p = json!({
            "cwd":self.config.cwd,"model":self.model,"modelProvider":self.provider,
            "allowProviderModelFallback":false,"developerInstructions":self.config.instructions,
            "dynamicTools":self.config.tools
        });
        self.thread_policy(&mut p);
        if config != json!({}) {
            p["config"] = config;
        }
        Ok(vec![self.request(Rpc::NewThread, p)])
    }

    pub(super) fn context(&self, t: &Value, expected: &str) -> Result<()> {
        if t["id"] != self.session
            || t["cwd"] != json!(self.config.cwd)
            || t["modelProvider"] != self.provider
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
        if v["model"] != self.model || v["modelProvider"] != self.provider {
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
        // A resumed thread can report a previous effort even when this
        // launch uses provider defaults. Never inherit Persistent after the
        // current account or model has lost that capability.
        if effort == "persistent"
            && !self
                .models
                .get(&self.model)
                .is_some_and(|levels| levels.iter().any(|level| level == "persistent"))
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
            || (self.config.existing_codex.is_none()
                && (v["reasoningEffort"] == "ultra" || v["effort"] == "ultra"))
        {
            return Err(Error::Policy);
        }
        Ok(())
    }

    fn verify(&mut self, v: &Value) -> Result<()> {
        self.context(&v["thread"], "idle")?;
        self.settings(v, "sandbox")?;
        self.registrations.thread_exclusions(v)?;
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

    fn resume_verified(&mut self, config: Value) -> Output {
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
        if config != json!({}) {
            params["config"] = config;
        }
        self.request(Rpc::Resume, params)
    }

    fn turns(&mut self, cursor: Option<String>) -> Output {
        // A page of otherwise valid screenshots can exceed the physical
        // transport ceiling. Read one complete turn at a time so each has
        // its own budget and no failed page or action ever needs replay.
        self.request(Rpc::History,json!({"threadId":self.session,"cursor":cursor,"limit":1,"sortDirection":"asc","itemsView":"full"}))
    }

    pub(super) fn session_response(&mut self, rpc: Rpc, v: &Value) -> Outputs {
        let settling = self.phase == Phase::Settling;
        let next = match rpc {
            Rpc::Skills => return self.load_thread(v),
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
                        self.history.empty_pages = 0;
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
                    return self.prepare_thread();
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
                if self.compaction.is_some() {
                    return self.compact_verified();
                }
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

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn full_history_capacity_does_not_allow_empty_or_repeating_cursor_loops() {
        let mut replay = History::default();
        let page = json!({"data":[],"nextCursor":"next"});
        assert_eq!(replay.page(&page), Ok(Some("next".into())));
        assert_eq!(replay.page(&page), Err(Error::Resume));
        replay.empty_pages = MAX_EMPTY_PAGES;
        assert_eq!(
            replay.page(&json!({"data":[],"nextCursor":"other"})),
            Err(Error::Resume)
        );

        let mut page = json!({"data":[{"id":"turn","status":"completed","itemsView":"full","items":[]}],"nextCursor":null});
        for n in 0..MAX_TURNS {
            page["data"][0]["id"] = Value::String(n.to_string());
            page["nextCursor"] = Value::String(n.to_string());
            assert_eq!(replay.page(&page), Ok(Some(n.to_string())));
        }
        page["data"][0]["id"] = json!("one-too-many");
        page["nextCursor"] = Value::Null;
        assert_eq!(replay.page(&page), Err(Error::Resume));
    }
}
