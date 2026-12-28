//! Synthetic native plugin with no server registration in config/read.
//! The CLI attests to this exact server and tool only on the active thread.
use super::*;

const PLUGIN: &str = "generic@local";
const SERVER: &str = "fixture-service";
const TOOL: &str = "search";

impl Peer {
    pub(super) fn native_config(&self, config: &mut Value) {
        if self.controls.join("native-plugin").exists() {
            assert!(config["mcp_servers"].get(SERVER).is_none());
            config["plugins"][PLUGIN] = json!({"enabled":true});
        }
    }

    fn native_status(&self, params: &Value) -> Value {
        assert_eq!(params["threadId"], self.session);
        assert_eq!(params["serverName"], SERVER);
        assert_eq!(params["environmentId"], "local");
        assert_eq!(params["detail"], "toolsAndAuthOnly");
        assert!(params["cursor"].is_null());
        self.record("native-status", json!(PLUGIN));
        json!({"data":[{"name":SERVER,"environmentId":"local","pluginId":PLUGIN,
            "runtimeStatus":"connected","authStatus":"unsupported","toolsError":null,
            "tools":{(TOOL):{"name":TOOL}}}],"nextCursor":null})
    }

    fn native_allowed(&self, item: &Value) -> bool {
        let id = format!("confirm-{}", item["id"].as_str().unwrap());
        let mut meta = json!({"codex_approval_kind":"mcp_tool_call","tool_name":TOOL,
            "persist":["session","always"],"tool_params":item["arguments"],
            "tool_annotations":{"readOnlyHint":false,"destructiveHint":false}});
        if self.text == "controlled native consent" {
            meta["codex_requires_user_input"] = json!(true);
        }
        println!(
            "{}",
            json!({"method":"mcpServer/elicitation/request","id":id,
            "params":{"threadId":self.session,"turnId":self.turn,"serverName":SERVER,
            "environmentId":"local","mode":"form","message":"Allow the sample lookup?",
            "requestedSchema":{"type":"object","properties":{}},"_meta":meta}})
        );
        let mut response = self.incoming.recv().unwrap();
        if response["method"] == "mcpServerStatus/list" {
            reply(&response["id"], self.native_status(&response["params"]));
            response = self.incoming.recv().unwrap();
        }
        assert_eq!(response["id"], id);
        let decision = &response["result"];
        let accepted = decision["action"] == "accept";
        if accepted {
            // Scope was offered by the provider. Never persist the grant.
            assert_eq!(decision, &json!({"action":"accept","content":{}}));
        } else {
            assert_eq!(decision, &json!({"action":"decline"}));
        }
        self.record("native-decision", decision["action"].clone());
        notify(
            "serverRequest/resolved",
            json!({"threadId":self.session,"requestId":id}),
        );
        accepted
    }

    fn begin_native(&self, id: &str) -> Value {
        let item = json!({"id":id,"type":"mcpToolCall","server":SERVER,"tool":TOOL,
            "status":"inProgress","environmentId":"local","pluginId":PLUGIN,
            "arguments":{"term":format!("private-{id}")}});
        notify(
            "item/started",
            json!({"threadId":self.session,"turnId":self.turn,"item":item}),
        );
        item
    }

    pub(super) fn native_results(&self) {
        let mut calls = library::images::results(&self.text, |name, data| self.record(name, data));
        if matches!(
            self.text.as_str(),
            "controlled native lookup" | "controlled native consent"
        ) {
            assert!(self.controls.join("native-plugin").exists());
            calls.push(("lookup", vec![json!({"type":"text","text":"sample"})]));
        }
        for (id, content) in calls {
            let mut item = self.begin_native(id);
            if self.controls.join("native-plugin").exists() && !self.native_allowed(&item) {
                item["status"] = json!("declined");
            } else {
                item["status"] = json!("completed");
                item["result"] = json!({"content":content,"isError":false});
            }
            notify(
                "item/completed",
                json!({"threadId":self.session,"turnId":self.turn,"item":item}),
            );
        }
    }

    // Never follow a path supplied in a message or write to a real checkout.
    pub(super) fn local_images(&mut self) {
        use sha2::{Digest, Sha256};
        use std::os::unix::fs::OpenOptionsExt;
        assert!(self.full && self.controls.join("local-images").is_file());
        let root = self
            .controls
            .parent()
            .unwrap()
            .join("Workspace/artifacts/scratch");
        assert_eq!(self.cwd, self.cwd.canonicalize().unwrap());
        assert_eq!(self.cwd.parent(), Some(root.as_path()));
        for (name, tint) in [
            ("sample.png", [10, 20, 60]),
            ("render.png", [40, 60, 0]),
            ("context.png", [75, 10, 20]),
        ] {
            let bytes = library::images::png(128, 96, tint);
            OpenOptions::new()
                .create_new(true)
                .write(true)
                .mode(0o600)
                .open(self.cwd.join(name))
                .unwrap()
                .write_all(&bytes)
                .unwrap();
            self.record(
                "local-image",
                json!(format!("{:x}", Sha256::digest(&bytes))),
            );
        }
        self.tool(
            "mx_images",
            json!({"action":"show","images":[{"path":"sample.png"}]}),
        );
    }

    pub(super) fn lost_tool(&self) {
        self.begin_native("lost-call");
        self.record("tool-pending", json!("lost-call"));
    }
}
