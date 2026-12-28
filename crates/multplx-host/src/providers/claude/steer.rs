//! Claude Code folds priority "next" messages between tool rounds. If a
//! response ends first, the CLI drains them itself in the same process.
//! Keep the original host turn until every submitted UUID is accounted for.
use super::*;
use crate::attachments::Attachment;
use std::time::{Duration, Instant};

pub(super) fn attached(text: String, attachments: Vec<Attachment>) -> Result<Value, Error> {
    let mut content = vec![json!({"type":"text","text":text})];
    let mut remaining = 512 * 1024usize;
    for file in attachments {
        remaining = remaining
            .checked_sub(file.bytes.len())
            .ok_or(Error::Oversize)?;
        let kind = match file.mime.as_str() {
            "image/png" | "image/jpeg" | "image/gif" | "image/webp" => "image",
            "application/pdf" => "document",
            "text/plain" => {
                let body = String::from_utf8(file.bytes).map_err(|_| Error::InvalidConfig)?;
                content.push(json!({"type":"text","text":format!("{}\n{}",file.name,body)}));
                continue;
            }
            _ => return Err(Error::Unsupported),
        };
        content.push(
            json!({"type":kind,"source":{"type":"base64","media_type":file.mime,
                        "data":crate::attachments::base64(&file.bytes)}}),
        );
    }
    Ok(Value::Array(content))
}

// SDKResultMessage.user_message_uuids is limited to 64 entries, including
// the original prompt. Never submit a message we could not correlate.
const MAX_MESSAGES: usize = 64;

struct Command {
    uuid: String,
    id: String,
    started: bool,
    end: Option<End>,
}

#[derive(Default)]
pub(super) struct Commands {
    pub(super) enabled: bool,
    sent: Vec<Command>,
    first: usize,
    primary: Option<usize>,
    deadline: Option<Instant>,
}

fn receipt(id: &str, turn: &str, status: SteerStatus) -> Output {
    event(Event::Steer {
        id: id.into(),
        turn: turn.into(),
        status,
    })
}

impl Commands {
    pub(super) fn submit(&mut self, uuid: &str, id: &str) {
        self.sent.push(Command {
            id: id.into(),
            uuid: uuid.into(),
            started: false,
            end: None,
        });
    }

    pub(super) fn has_steers(&self) -> bool {
        self.sent.len() > 1
    }

    pub(super) fn initialized(&mut self, turn: &str, capabilities: &[Value]) -> Reply {
        self.primary.ok_or(Error::Stale)?;
        self.deadline = None;
        self.enabled = capabilities
            .iter()
            .any(|c| c == "interrupt_cancel_queued_v1");
        if self.first == 0 {
            // Only publish the active turn after validating system/init,
            // including the capability needed to stop pending user input.
            return Ok(vec![event(Event::Started { turn: turn.into() })]);
        }
        if !self.enabled {
            return Err(Error::Unsupported);
        }
        Ok(self
            .current()
            .map(|c| receipt(&c.id, turn, SteerStatus::Accepted))
            .collect())
    }

    fn current(&self) -> impl Iterator<Item = &Command> {
        self.sent[self.first..].iter().filter(|c| c.started)
    }

    pub(super) fn expects_replay(&self, uuid: &Value) -> bool {
        self.sent[self.first..]
            .iter()
            .any(|c| uuid == &c.uuid && c.end.is_none())
    }

    pub(super) fn correlate(&self, frame: &Value) -> Result<(), Error> {
        if let Some(id) = frame.get("user_message_uuid")
            && self.primary.is_none_or(|i| id != &self.sent[i].uuid)
        {
            return Err(Error::Stale);
        }
        if let Some(ids) = frame.get("user_message_uuids") {
            let ids = ids.as_array().ok_or(Error::Stale)?;
            if ids.is_empty()
                || !ids
                    .iter()
                    .map(Value::as_str)
                    .eq(self.current().map(|c| Some(c.uuid.as_str())))
            {
                return Err(Error::Stale);
            }
        }
        Ok(())
    }

    pub(super) fn result_matches(&self, frame: &Value) -> bool {
        let pending = self
            .sent
            .iter()
            .filter(|c| !c.started && c.end.is_none())
            .count();
        frame["user_message_uuid"].is_string()
            && (!self.has_steers() || frame["user_message_uuids"].is_array())
            // A send can race a result already written to stdout.
            && frame["queued_turn_count"].as_u64().is_some_and(|n| n <= pending as u64)
    }

    pub(super) fn await_settlement(&mut self) {
        // A UserPromptSubmit hook may drop input without a result. Never
        // replay it or leave the session active indefinitely after a result.
        if self.has_steers() {
            self.deadline = Some(Instant::now() + Duration::from_secs(30));
        }
    }

    pub(super) fn check_deadline(&self, now: Instant) -> Result<(), Error> {
        if self.deadline.is_some_and(|deadline| now >= deadline) {
            return Err(Error::Uncertain);
        }
        Ok(())
    }
}

impl Adapter {
    pub(super) fn steer(
        &mut self,
        id: String,
        text: String,
        attachments: Vec<Attachment>,
        session: String,
        turn: String,
    ) -> Reply {
        let rejected = || Ok(vec![receipt(&id, &turn, SteerStatus::Rejected)]);
        if !self.can_steer()
            || self.session != session
            || self.turn != turn
            || id.is_empty()
            || (text.is_empty() && attachments.is_empty())
            || self.commands.sent.len() >= MAX_MESSAGES
            || self.commands.sent.iter().any(|c| c.id == id)
            || self
                .commands
                .primary
                .is_none_or(|i| self.commands.sent[i].end.is_some())
        {
            return rejected();
        }
        let content = if attachments.is_empty() {
            json!(text)
        } else if let Ok(content) = attached(text, attachments) {
            content
        } else {
            return rejected();
        };
        let uuid = uuid(&Sha256::digest(format!("{session}\0{id}")), 8);
        let mut frame = json!({"type":"user", "session_id":session, "uuid":uuid,
            "client_composed":true,"parent_tool_use_id":null,
            "priority":"next","message":{"role":"user","content":content}});
        // As for ordinary start frames, a quoted host route does not
        // represent a human. The peer namespace is reserved at intake.
        if !id.starts_with("peer-in-") {
            frame["origin"] = json!({"kind":"human"});
        }
        if serde_json::to_vec(&frame).map_or(true, |bytes| {
            bytes.len() >= crate::protocol::MAX_FRAME_BYTES
        }) {
            return rejected();
        }
        self.commands.submit(&uuid, &id);
        Ok(vec![
            Output::Send(frame),
            receipt(&id, &turn, SteerStatus::Submitted),
        ])
    }

    pub(super) fn lifecycle(&mut self, v: &Value) -> Reply {
        let state = token(&v["state"])?;
        let commands = &mut self.commands;
        let index = commands
            .sent
            .iter()
            .position(|c| v["command_uuid"] == c.uuid)
            .filter(|i| *i >= commands.first)
            .ok_or(Error::Stale)?;
        let command = &mut commands.sent[index];
        if command.end.is_some() {
            return Err(Error::Stale);
        }
        match state {
            "queued" if !command.started => Ok(vec![]),
            "started" if !command.started && self.result.is_none() => {
                command.started = true;
                self.phase = Phase::Running;
                if !self.initialized {
                    // Claude may batch pending sends. The last started UUID
                    // before system/init identifies the batch on its result.
                    commands.primary = Some(index);
                    return Ok(vec![]);
                }
                // This UUID was folded into the active turn. Neither the
                // earlier queue notification nor a replay proves pickup.
                Ok(vec![receipt(
                    &command.id,
                    &self.turn,
                    SteerStatus::Accepted,
                )])
            }
            "cancelled" | "failed" if !command.started && index > 0 => {
                command.end = Some(End::Interrupted);
                let mut out = vec![receipt(&command.id, &self.turn, SteerStatus::Rejected)];
                out.extend(self.finish()?);
                Ok(out)
            }
            _ if command.started => {
                command.end = Some(match state {
                    "completed" => End::Completed,
                    "cancelled" => End::Interrupted,
                    "failed" => End::Failed,
                    _ => return Err(Error::Protocol),
                });
                if commands.primary == Some(index) && self.result.is_none() {
                    commands.await_settlement();
                }
                self.finish()
            }
            _ => Err(Error::Protocol),
        }
    }

    pub(super) fn finish(&mut self) -> Reply {
        if self.interrupt.is_some() && !self.interrupt_confirmed {
            return Ok(vec![]);
        }
        let commands = &mut self.commands;
        let status = match self.result {
            Some(status) => status,
            // The previous response completed before the CLI declined
            // all remaining sends. A declined send gets no result of its own.
            None if commands.first > 0
                && commands.primary.is_none()
                && commands.sent.iter().all(|c| c.end.is_some()) =>
            {
                if self.interrupt_confirmed {
                    End::Interrupted
                } else {
                    End::Completed
                }
            }
            None => return Ok(vec![]),
        };
        if commands.current().any(|c| c.end.is_none()) {
            return Ok(vec![]);
        }
        if !self.calls.is_empty()
            || !self.tools.is_empty()
            || !self.pending.is_empty()
            || commands.current().any(|c| {
                c.end != Some(status) && !(status == End::Failed && c.end == Some(End::Completed))
            })
        {
            return Err(Error::Uncertain);
        }
        if let Some(first) = commands.sent.iter().position(|c| c.end.is_none()) {
            if status != End::Completed {
                return Err(Error::Uncertain);
            }
            // The CLI has already taken custody of the remaining UUIDs.
            // Revalidate its next init without opening a second host turn.
            commands.first = first;
            commands.primary = None;
            self.result = None;
            self.initialized = false;
            self.stream = stream::Blocks::default();
            return Ok(vec![]);
        }
        commands.deadline = None;
        self.phase = Phase::Finished;
        if self.compact.active() {
            return self.compact_finished(status);
        }
        let mut out = Vec::new();
        if let Some(candidate) = self.complete_suggestion(status) {
            out.push(candidate);
        }
        out.push(event(Event::Ended {
            turn: self.turn.clone(),
            status,
        }));
        Ok(out)
    }
}
