use super::*;
use crate::protocol::WorkDetail;

impl Chat {
    // These details belong to the local app only, outside the transcript
    // that can be handed to an agent. Bound both size and cardinality.
    pub(super) fn remember_work(&mut self, id: String, mut detail: WorkDetail, active: bool) {
        if id.len() > 1024 {
            return;
        }
        if let Some(previous) = self.work_log.get(&id) {
            detail.started = previous.started;
            if detail.input.is_none() {
                detail.input.clone_from(&previous.input);
            }
            if matches!(previous.name.as_str(), "peer" | "done") {
                detail.name.clone_from(&previous.name);
            }
        }
        if detail.started == 0 {
            detail.started = now();
        }
        detail.ended = (!active).then(now);
        self.work_log.insert(id, detail);
        let bytes = |k: &String, d: &WorkDetail| {
            k.len()
                + d.input.as_ref().map_or(0, String::len)
                + d.output.as_ref().map_or(0, String::len)
        };
        let mut size: usize = self.work_log.iter().map(|(k, d)| bytes(k, d)).sum();
        while self.work_log.len() > 256 || size > 96 * 1024 {
            let Some((k, d)) = self.work_log.iter().min_by_key(|(_, d)| d.started) else {
                break;
            };
            size -= bytes(k, d);
            self.work_log.remove(&k.clone());
        }
    }

    pub(super) fn work_note(
        &mut self,
        name: &str,
        label: &str,
        output: Option<String>,
        item: &str,
    ) {
        let id = format!(
            "{}:work:{name}:{:x}",
            self.agent.target.execution_id,
            Sha256::digest(item)
        );
        if !self.agent.messages.iter().rev().any(|m| m.id == id) {
            self.record_tool(id.clone(), false, label.to_owned(), "completed");
        }
        self.remember_work(
            id,
            WorkDetail {
                name: name.to_owned(),
                output,
                ..Default::default()
            },
            false,
        );
    }

    pub(super) fn finish_work(&mut self) {
        let prefix = format!("{}:", self.agent.target.execution_id);
        if let Some(message) = self
            .agent
            .messages
            .iter()
            .rev()
            .find(|m| m.id.starts_with(&prefix))
        {
            if let Some(info) = self.work_log.get_mut(&message.id) {
                info.ended = Some(now());
            } else if message.role == "assistant" {
                self.remember_work(
                    message.id.clone(),
                    WorkDetail {
                        name: "answer".into(),
                        started: message.timestamp_ms.unwrap_or_else(now),
                        ..Default::default()
                    },
                    false,
                );
            }
        }
    }
}

#[test]
fn work_details_persist_without_replacing_messages() {
    let (mut chat, mut stream) = super::markdown_fixture("codex");
    stream.record(
        &mut chat,
        AssistantText::DisplayOnly,
        "p",
        "Progress".into(),
    );
    chat.work_note("plan", "Updated plan", None, "plan");
    chat.work_note("plan", "Updated plan", None, "plan");
    let id = "run-1:tool:t".to_string();
    chat.remember_work(
        id.clone(),
        WorkDetail {
            name: "peer".into(),
            input: Some("Test".into()),
            started: 1,
            ..Default::default()
        },
        true,
    );
    chat.remember_work(
        id.clone(),
        WorkDetail {
            name: "mx_application".into(),
            ..Default::default()
        },
        false,
    );
    stream.record(&mut chat, AssistantText::Answer, "a", "Result".into());
    chat.finish_work();
    let restored: Chat = serde_json::from_slice(&serde_json::to_vec(&chat).unwrap()).unwrap();
    assert_eq!(restored.agent.messages.len(), 3);
    assert!(restored.agent.work_log.is_empty());
    assert_eq!(restored.work_log["run-1:p"].name, "commentary");
    assert!(restored.work_log["run-1:a"].ended.is_some());
    let call = &restored.work_log[&id];
    assert_eq!(call.name, "peer");
    assert_eq!(call.input.as_deref(), Some("Test"));
    assert_eq!(call.started, 1);
    assert!(call.ended.is_some());
}
