//! Cursor extensions have no session id on this release. They are valid
//! only on the private pipe of one active session and one active prompt.
use super::*;
use std::collections::{BTreeMap, BTreeSet};

#[derive(Default)]
pub(super) struct Questions {
    pending: BTreeMap<String, Value>,
    seen: BTreeSet<String>,
}
impl Questions {
    pub(super) fn settled(&self) -> bool {
        self.pending.is_empty()
    }
}
fn answer(rpc: &Value, outcome: Value) -> Output {
    Output::Send(json!({"jsonrpc":"2.0","id":rpc,"result":{"outcome":outcome}}))
}
fn question_text(v: &Value) -> Result<&str, Error> {
    v.as_str()
        .filter(|s| !s.trim().is_empty() && s.len() <= 2048 && !s.chars().any(char::is_control))
        .ok_or(Error::Protocol)
}
impl Adapter {
    pub(super) fn extension(&mut self, rpc: &Value, method: &str, params: &Value) -> Outputs {
        if self.phase != Phase::Prompt
            || self.cancelling
            || params
                .get("sessionId")
                .is_some_and(|v| v.as_str() != self.session.as_deref())
        {
            return Ok(vec![answer(rpc, json!({"outcome":"cancelled"}))]);
        }
        match method {
            "cursor/ask_question" => self.ask(rpc, params),
            "cursor/task" | "cursor/update_todos" | "cursor/generate_image" => {
                let tool = field(params, "toolCallId")?;
                // A task observation is not a managed child identity or a
                // receipt of successful delegation. Never relay its prompt.
                let what = match method {
                    "cursor/task" => "Cursor task",
                    "cursor/update_todos" => "Cursor plan",
                    _ => "Cursor image",
                };
                let mut out = self.started()?;
                out.push(Output::Event(Event::Progress(format!("{what} · {tool}"))));
                out.push(Output::Send(json!({"jsonrpc":"2.0","id":rpc,"result":{}})));
                Ok(out)
            }
            "cursor/create_plan" => Ok(vec![answer(
                rpc,
                json!({"outcome":"rejected","reason":"Submit the plan for review in the conversation."}),
            )]),
            _ => Ok(vec![Output::Send(
                json!({"jsonrpc":"2.0","id":rpc,"error":{"code":-32601,"message":"Unsupported method"}}),
            )]),
        }
    }

    fn ask(&mut self, rpc: &Value, params: &Value) -> Outputs {
        let cancelled = || vec![answer(rpc, json!({"outcome":"cancelled"}))];
        if !self.config.tools.iter().any(|t| t["name"] == "mx_ask") {
            return Ok(cancelled());
        }
        let tool = field(params, "toolCallId")?;
        let questions = params["questions"].as_array().ok_or(Error::Protocol)?;
        if !(1..=6).contains(&questions.len()) {
            return Ok(cancelled());
        }
        let mut items = Vec::new();
        let mut choices: Vec<&str> = Vec::new();
        let mut ids = BTreeSet::new();
        for q in questions {
            if !ids.insert(field(q, "id")?) {
                return Err(Error::Protocol);
            }
            let text = question_text(&q["prompt"])?;
            let options = q["options"].as_array().ok_or(Error::Protocol)?;
            if options.len() > 12 {
                return Ok(cancelled());
            }
            let labels = options
                .iter()
                .map(|o| question_text(&o["label"]))
                .collect::<Result<Vec<_>, _>>()?;
            if questions.len() == 1
                && q["allowMultiple"] == false
                && (2..=6).contains(&labels.len())
                && labels.iter().all(|s| s.len() <= 128)
                && labels.iter().copied().collect::<BTreeSet<_>>().len() == labels.len()
            {
                choices.extend(labels.iter().copied());
                items.push(text.to_owned());
            } else if labels.is_empty() {
                items.push(text.to_owned());
            } else {
                items.push(format!("{text} ({})", labels.join(" / ")));
            }
        }
        let text = items.join(" ");
        if text.len() > 2048 {
            return Ok(cancelled());
        }
        let mut args = json!({"text":text});
        if !choices.is_empty() {
            args["choices"] = json!(choices);
        }
        let mut hash = Sha256::new();
        hash.update(self.session.as_deref().ok_or(Error::Stale)?);
        hash.update([0]);
        hash.update(tool);
        let id = format!("question.{:x}", hash.finalize());
        let queue = &mut self.agent.as_mut().ok_or(Error::Protocol)?.questions;
        if queue.pending.len() >= 16 || queue.seen.len() >= 4096 {
            return Err(Error::Oversize);
        }
        if queue.pending.values().any(|v| v == rpc) || !queue.seen.insert(id.clone()) {
            return Err(Error::Stale);
        }
        queue.pending.insert(id.clone(), rpc.clone());
        let mut out = self.started()?;
        out.push(Output::Event(Event::Call {
            id,
            name: "mx_ask".into(),
            args,
        }));
        Ok(out)
    }

    pub(super) fn answered(&mut self, id: &str, error: bool) -> Outputs {
        let queue = &mut self.agent.as_mut().ok_or(Error::Unsupported)?.questions;
        let rpc = queue.pending.remove(id).ok_or(Error::Stale)?;
        // mx_ask queues a durable human question. Acknowledging that write
        // is not a human answer or approval. The actual reply wakes the
        // same assignment in a later turn under the host's own correlation.
        let outcome = if error || self.cancelling {
            json!({"outcome":"cancelled"})
        } else {
            json!({"outcome":"skipped","reason":"The question is queued for the user. End this turn and wait for their reply."})
        };
        Ok(vec![answer(&rpc, outcome)])
    }
}
