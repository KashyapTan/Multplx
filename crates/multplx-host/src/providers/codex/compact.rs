//! thread/compact/start returns {}. Neither that reply, a changed token count,
//! nor a historical compaction item proves a successful manual compaction.
use super::*;

#[derive(Default)]
pub(super) struct Progress {
    accepted: bool,
    item: Option<String>,
    completed: bool,
    failed: bool,
}

impl Adapter {
    pub(super) fn compact(&mut self, session: &str) -> Outputs {
        if self.phase != Phase::Ready {
            return Err(Error::Busy);
        }
        if self.config.verify_checkpoint
            || self.config.resume.as_deref() != Some(session)
            || session != self.session
            || session.is_empty()
        {
            return Err(Error::Stale);
        }
        self.phase = Phase::Starting;
        self.compaction = Some(Progress::default());
        Ok(vec![self.check_thread(Rpc::Compact)])
    }

    pub(super) fn compact_reply(&mut self, frame: &Value) -> Outputs {
        if frame.get("params").is_some() || self.phase != Phase::Starting {
            return Err(Error::Uncertain);
        }
        match (frame.get("result"), frame.get("error")) {
            (Some(result), None) if result == &json!({}) => {
                self.compaction.as_mut().ok_or(Error::Stale)?.accepted = true;
                Ok(vec![])
            }
            (None, Some(error)) if error["code"].is_i64() && error["message"].is_string() => {
                self.phase = Phase::Done;
                Ok(vec![event(Event::Blocked(if error["code"] == -32601 {
                    Error::Unsupported
                } else {
                    provider_error(error).unwrap_or(Error::Compaction)
                }))])
            }
            _ => Err(Error::Uncertain),
        }
    }

    pub(super) fn compact_notification(&mut self, method: &str, p: &Value) -> Option<Outputs> {
        match method {
            "turn/started" | "turn/completed" | "item/started" | "item/completed" | "error" => {
                Some(self.compact_progress(method, p))
            }
            "thread/status/changed" if p["status"]["type"] == "systemError" => {
                Some(self.compact_progress(method, p))
            }
            _ => None,
        }
    }

    fn compact_progress(&mut self, method: &str, p: &Value) -> Outputs {
        let state = self.compaction.as_mut().ok_or(Error::Stale)?;
        if p["threadId"] != self.session || !state.accepted {
            return Err(Error::Stale);
        }
        if method == "turn/started" {
            let turn = &p["turn"];
            let id = key(&turn["id"])?;
            if self.phase != Phase::Starting
                || turn["status"] != "inProgress"
                || self.history.contains(&id)
            {
                return Err(Error::Stale);
            }
            self.turn = id;
            self.phase = Phase::Active;
            return Ok(vec![]);
        }
        if self.phase != Phase::Active {
            return Err(Error::Stale);
        }
        if method == "thread/status/changed" {
            state.failed = true;
            return Ok(vec![]);
        }
        if method == "turn/completed" {
            let turn = &p["turn"];
            if turn["id"] != self.turn {
                return Err(Error::Stale);
            }
            match text(&turn["status"])? {
                "failed" | "interrupted" => {
                    self.phase = Phase::Done;
                    return Ok(vec![event(Event::Blocked(Error::Compaction))]);
                }
                "completed" if state.completed && !state.failed && turn["error"].is_null() => {
                    self.phase = Phase::Settling;
                    return Ok(vec![self.check_thread(Rpc::Read)]);
                }
                _ => return Err(Error::Uncertain),
            }
        }
        if p["turnId"] != self.turn {
            return Err(Error::Stale);
        }
        if method == "error" {
            state.failed |= p["willRetry"] != true;
            return Ok(vec![]);
        }
        let item = &p["item"];
        if item["type"] != "contextCompaction" {
            return Err(Error::Uncertain);
        }
        let id = key(&item["id"])?;
        match method {
            "item/started" if state.item.is_none() => state.item = Some(id),
            "item/completed" if state.item.as_ref() == Some(&id) && !state.completed => {
                state.completed = true
            }
            _ => return Err(Error::Stale),
        }
        Ok(vec![])
    }

    // This is reached only after thread/read confirms idle, with empty
    // thread queue, background terminals and outstanding requests.
    pub(super) fn compact_verified(&self) -> Outputs {
        if !self
            .compaction
            .as_ref()
            .is_some_and(|c| c.accepted && c.completed && !c.failed)
        {
            return Err(Error::Uncertain);
        }
        Ok(vec![event(Event::Compacted {
            session: self.session.clone(),
        })])
    }
}
