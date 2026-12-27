//! Claude Code runs its built-in compact command through SDK stream-json.
//! A successful local command may be a no-op. Only the manual boundary,
//! matching local result and lifecycle completion together prove compaction.
use super::*;
use crate::protocol::ContextWindow;

#[derive(Default, PartialEq)]
pub(super) enum State {
    #[default]
    Unsupported,
    Available,
    Requested,
    Boundary(Option<u64>),
    Confirmed(Option<ContextWindow>),
}

impl State {
    pub(super) fn from_init(init: &Value) -> Self {
        // A user skill of the same name can replace the built-in.
        let mut matches = ["commands", "skills"].into_iter().flat_map(|key| {
            init[key]
                .as_array()
                .into_iter()
                .flatten()
                .filter(|c| c["name"] == "compact" || *c == "compact")
                .map(move |c| (key, c))
        });
        if let Some(("commands", c)) = matches.next()
            && c["builtin"] == true
            && c.get("enabled").is_none_or(|v| v == true)
            && c.get("restricted").is_none_or(|v| v == false)
            && c.get("accessible").is_none_or(|v| v == true)
            && matches.next().is_none()
        {
            Self::Available
        } else {
            Self::Unsupported
        }
    }

    pub(super) fn active(&self) -> bool {
        matches!(
            self,
            Self::Requested | Self::Boundary(_) | Self::Confirmed(_)
        )
    }
}

impl Adapter {
    pub(super) fn compact(&mut self, session: &str) -> Reply {
        if self.phase != Phase::Ready || self.session != session {
            return Err(Error::Stale);
        }
        if self.config.resume.as_deref() != Some(session) || self.config.verify_checkpoint {
            return Err(Error::Policy);
        }
        if self.compact != State::Available {
            self.phase = Phase::Finished;
            return Ok(vec![event(Event::Blocked(Error::Unsupported))]);
        }
        // The SDK command has a fresh correlation UUID, never a host message ID.
        self.turn = session_id(None)?;
        self.commands.submit(&self.turn, "compact");
        self.compact = State::Requested;
        self.phase = Phase::Sent;
        Ok(vec![Output::Send(
            json!({"type":"user","session_id":session,
            "uuid":self.turn,"client_composed":false,"parent_tool_use_id":null,
            "message":{"role":"user","content":"/compact"}}),
        )])
    }

    pub(super) fn compact_frame(&mut self, kind: &str, v: &Value) -> Reply {
        match kind {
            "command_lifecycle" => self.lifecycle(v),
            "system" if v["subtype"] == "compact_boundary" => {
                let metadata = &v["compact_metadata"];
                if !self.initialized
                    || self.compact != State::Requested
                    || v["isReplay"] == true
                    || metadata["trigger"] != "manual"
                    || metadata["pre_tokens"].as_u64().is_none()
                {
                    return Err(Error::Uncertain);
                }
                self.compact = State::Boundary(metadata["post_tokens"].as_u64());
                Ok(vec![])
            }
            "system" => {
                // Status arrives before system/init. Enforce the same account,
                // launch and permission checks without publishing a host turn.
                // The shared stream correlator already checked every supplied UUID.
                if v["subtype"] == "init" && !v["user_message_uuids"].is_array() {
                    return Err(Error::Stale);
                }
                self.system(v)?;
                if v.get("compact_result").is_some_and(|r| r != "success") {
                    return Err(Error::Uncertain);
                }
                Ok(vec![])
            }
            // Keep the summary and local command replay in the CLI transcript.
            "user"
                if self.initialized
                    && (v["isSynthetic"] == true || v["isReplay"] == true)
                    && v["message"]["role"] == "user"
                    && v["message"]["content"].is_string() =>
            {
                Ok(vec![])
            }
            "assistant"
                if self.initialized
                    && v["local_command_run"]["command"] == "compact"
                    && v["local_command_outcome"]["kind"] == "failed" =>
            {
                self.compact_refused()
            }
            "result" if self.initialized => {
                if self.result.is_some()
                    || !self.commands.result_matches(v)
                    || v["local_command"] != "compact"
                    || v["num_turns"] != 0
                    || !v["stop_reason"].is_null()
                    || !v["terminal_reason"].is_null()
                    || !v["deferred_tool_use"].is_null()
                    || !v["api_error_status"].is_null()
                    || v.get("permission_denials")
                        .is_some_and(|d| d.as_array().is_none_or(|a| !a.is_empty()))
                    || v["subagent_stats"]["spawned"]
                        .as_u64()
                        .is_some_and(|n| n > 0)
                {
                    return Err(Error::Uncertain);
                }
                if v["is_error"] == true {
                    return self.compact_refused();
                }
                let State::Boundary(used) = self.compact else {
                    return Err(Error::Uncertain);
                };
                if v["subtype"] != "success" || v["is_error"] != false {
                    return Err(Error::Uncertain);
                }
                let capacity = &v["model_usage_since_last_result"][&self.model]["contextWindow"];
                let mut out = vec![event(UsageDetail::claude(v, &self.model, false)?)];
                self.compact = State::Confirmed(ContextWindow::measured(&json!(used), capacity));
                self.result = Some(End::Completed);
                out.extend(self.finish()?);
                Ok(out)
            }
            "rate_limit_event" if v["rate_limit_info"]["status"] == "rejected" => Err(Error::Quota),
            "rate_limit_event" => Ok(vec![]),
            _ => Err(Error::Uncertain),
        }
    }

    fn compact_refused(&mut self) -> Reply {
        self.phase = Phase::Finished;
        Ok(vec![event(Event::Blocked(Error::Compaction))])
    }

    pub(super) fn compact_finished(&self, status: End) -> Reply {
        let State::Confirmed(window) = self.compact else {
            return Err(Error::Uncertain);
        };
        if status != End::Completed {
            return Err(Error::Uncertain);
        }
        Ok(vec![
            event(Event::ContextWindow(window)),
            event(Event::Compacted {
                session: self.session.clone(),
            }),
        ])
    }
}
