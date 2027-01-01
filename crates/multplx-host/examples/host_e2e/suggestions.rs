//! Controlled peer only. Record the operation and target, never sample text.
use super::*;
use std::time::Instant;

pub(super) struct Sample {
    since: Instant,
    request: Option<Value>,
    replied: bool,
}

impl Peer {
    pub(super) fn stream_answer(&mut self, item: &Value) -> bool {
        let id = &item["id"];
        let text = item["text"].as_str().unwrap();
        notify(
            "item/started",
            json!({"threadId":self.session,"turnId":self.turn,
            "item":{"id":id,"type":"agentMessage","text":""}}),
        );
        if !self.stream(id, text) {
            return false;
        }
        notify(
            "item/completed",
            json!({"threadId":self.session,"turnId":self.turn,"item":item}),
        );
        true
    }

    pub(super) fn offer_sample(&mut self, p: &Value) {
        let item = json!({"id":format!("user-{}",self.turn),"type":"userMessage",
            "clientId":p["clientUserMessageId"], "content":p["input"]});
        for method in ["item/started", "item/completed"] {
            notify(
                method,
                json!({"threadId":self.session,"turnId":self.turn,"item":item}),
            );
        }
        self.sample = Some(Sample {
            since: Instant::now(),
            request: None,
            replied: false,
        });
        let item = self.answer();
        self.stream_answer(&item);
    }

    pub(super) fn sample_request(&mut self, id: &Value, p: &Value) {
        assert_eq!(p["threadId"], self.session);
        if id == "multplx-hint" {
            self.turn = self.history[0]["id"].as_str().unwrap().to_owned();
        }
        assert_eq!(p["expectedTurnId"], self.turn);
        assert_eq!(p["allowInProgressTurn"], false);
        assert_eq!(p["disableMcp"], true);
        assert_eq!(p["turnTrigger"], "automation");
        assert_eq!(p["effort"], "low");
        let prompt = p["prompt"].as_str().unwrap();
        assert!(!prompt.trim().is_empty());
        if id == "multplx-hint" {
            assert_eq!(
                prompt,
                "Predict the human user's next message in their own words, under 20 words. Never mimic automatic notifications. If there's no clear follow-up, reply with nothing. Output only the message. Do not use tools."
            );
        }
        let hint = "Which checks should I run next?";
        self.sample_text = Some(if prompt.contains("\"title\"") {
            let mut fields = json!({"title":"Suggestion workflow"});
            if prompt.contains("\"suggestion\"") {
                fields["suggestion"] = json!(hint);
            }
            fields.to_string()
        } else {
            hint.to_owned()
        });
        assert_eq!(self.history[0]["status"], "completed");
        let sample = self.sample.get_or_insert_with(|| Sample {
            since: Instant::now(),
            request: None,
            replied: false,
        });
        assert!(
            sample.request.replace(id.clone()).is_none(),
            "duplicate sample"
        );
    }

    pub(super) fn sample_reply(&self, id: &Value) {
        reply(
            id,
            json!({"sourceTurnId":self.turn,"responseId":format!("sample-{}",self.turn),
                    "text":self.sample_text.as_deref().unwrap(),"inputTokens":220,"cachedInputTokens":50,"outputTokens":24}),
        );
        self.record("sample-replied", Value::Null);
    }

    pub(super) fn sample_progress(&mut self) {
        let sample = self.sample.as_mut().unwrap();
        if let Some(id) = &sample.request {
            if !sample.replied {
                if self.controls.join("hold-suggestion").exists()
                    && sample.since.elapsed() < Duration::from_secs(8)
                {
                    return;
                }
                let id = id.clone();
                if self.controls.join("omit-suggestion").exists() {
                    self.sample = None;
                    return;
                }
                let measured = self.controls.join("measured-suggestion").exists();
                if measured || self.controls.join("late-suggestion").exists() {
                    let delay = Duration::from_millis(if measured { 2828 } else { 120 });
                    self.late_sample = Some((Instant::now() + delay, id));
                    self.sample = None;
                    return;
                }
                sample.replied = true;
                self.sample_reply(&id);
            }
            self.sample = None;
        } else if !self.controls.join("hold-suggestion-end").exists() {
            self.finish("completed");
        }
    }
}
