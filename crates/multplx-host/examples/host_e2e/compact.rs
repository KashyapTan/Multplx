use super::*;

impl Peer {
    pub(super) fn measure_context(&self, used: u64) {
        notify(
            "thread/tokenUsage/updated",
            json!({
                "threadId":self.session, "turnId":self.turn,
                "tokenUsage":{"total":{"inputTokens":150000,"outputTokens":14},
                    "last":{"inputTokens":used - 1,"outputTokens":1,"totalTokens":used},
                    "modelContextWindow":258400}
            }),
        );
    }

    pub(super) fn compact(&mut self, id: &Value, params: &Value) {
        assert!(self.loaded && !self.history.is_empty() && self.text.is_empty());
        assert_eq!(params, &json!({"threadId": self.session}));
        reply(id, json!({}));
        notify(
            "thread/status/changed",
            json!({"threadId":self.session,"status":{"type":"active"}}),
        );
        notify(
            "turn/started",
            json!({"threadId":self.session,"turn":{"id":self.turn,"status":"inProgress"}}),
        );
        notify("item/started", self.compaction_item());
        self.record("compact-started", Value::Null);
        if self.controls.join("lose-compact").exists() {
            process::exit(1);
        }
        self.waiting = Some("hold-compact");
    }

    fn compaction_item(&self) -> Value {
        json!({"threadId":self.session,"turnId":self.turn,"item":{"id":format!("compact-{}", self.turn),"type":"contextCompaction"}})
    }

    pub(super) fn finish_compact(&mut self) {
        let (status, items) = if self.controls.join("fail-compact").exists() {
            notify(
                "thread/status/changed",
                json!({"threadId":self.session,"status":{"type":"systemError"}}),
            );
            notify(
                "error",
                json!({"threadId":self.session,"turnId":self.turn,"willRetry":false,"error":{"message":"private trace"}}),
            );
            ("failed", vec![])
        } else {
            // Codex can publish a final context estimate with unchanged
            // cumulative usage. It must not disappear under usage dedupe.
            self.measure_context(122);
            self.measure_context(244);
            self.measure_context(6420);
            let event = self.compaction_item();
            notify("item/completed", event.clone());
            notify(
                "thread/status/changed",
                json!({"threadId":self.session,"status":{"type":"idle"}}),
            );
            ("completed", vec![event["item"].clone()])
        };
        self.history.insert(
            0,
            json!({"id":self.turn,"status":status,"itemsView":"full","items":items}),
        );
        fs::write(
            self.history_path(),
            serde_json::to_vec(&self.history).unwrap(),
        )
        .unwrap();
        self.record("compact-terminal", json!(status));
        notify(
            "turn/completed",
            json!({"threadId":self.session,"turn":{"id":self.turn,"status":status,"itemsView":"notLoaded","items":[]}}),
        );
    }
}
