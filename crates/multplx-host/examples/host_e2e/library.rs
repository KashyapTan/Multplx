//! Scripted decisions shared by the three synthetic providers. Identifiers,
//! reference paths, staged helper locations and tool results arrive only over
//! the wire. The peers have no need for the source profiles or the catalog.
use serde_json::{Value, json};

#[path = "assignment.rs"]
mod assignment;

#[path = "peers.rs"]
mod peers;

#[path = "widgets.rs"]
mod widgets;

#[path = "images.rs"]
pub mod images;

pub fn check_environment(controls: &std::path::Path, provider: &str) {
    use std::env;
    let user = env::var("USER").unwrap();
    assert!(!user.is_empty() && env::var("LOGNAME").unwrap() == user);
    assert_eq!(
        std::path::PathBuf::from(env::var_os("HOME").unwrap()),
        controls
            .parent()
            .unwrap()
            .join("Workspace/artifacts/providers")
            .join(provider)
            .join("cli-profile")
    );
    for key in [
        "MX_UNRELATED_SECRET",
        "OPENAI_API_KEY",
        "ANTHROPIC_API_KEY",
        "CURSOR_API_KEY",
        "NODE_TLS_REJECT_UNAUTHORIZED",
    ] {
        assert!(env::var_os(key).is_none());
    }
    if controls.join("network").exists() {
        assert_eq!(
            env::var_os("NODE_EXTRA_CA_CERTS").unwrap(),
            controls.join("fixture.pem")
        );
        assert_eq!(env::var("HTTPS_PROXY").unwrap(), "https://proxy.invalid");
    }
}

// Side Chat exposes just the source reader. Report which inventory arrived
// so the host tests can check it against the actual session, independently
// of the prompt or of any claims made in the snapshot.
pub fn side_inventory(tools: &Value) -> bool {
    if let [only] = tools.as_array().unwrap().as_slice() {
        assert_eq!(only["name"], "mx_application");
        return true;
    }
    for expected in [
        "mx_list_capabilities",
        "mx_read_skill",
        "mx_list_mcp_tools",
        "mx_call_mcp",
        "mx_images",
    ] {
        assert!(
            tools
                .as_array()
                .unwrap()
                .iter()
                .any(|t| t["name"] == expected),
            "missing {expected} in provider inventory"
        );
    }
    false
}

fn named<'a>(items: &'a Value, name: &str) -> &'a Value {
    items
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["name"] == name)
        .unwrap_or_else(|| panic!("no {name} in {items}"))
}

// These cases select full access in the controlled lab. Run the fixture from
// its delivered directory just as a provider could on an approved turn.
fn helper(body: &Value, stage: &str, query: &str) -> String {
    let dir = std::path::Path::new(body["skill_directory"].as_str().unwrap());
    assert!(
        dir.is_absolute()
            && dir
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("mx-skill-")
    );
    assert_eq!(body["executables"], json!(["scripts/run.sh"]));
    assert!(std::env::var_os("LAB_KEY").is_none());
    let result = std::process::Command::new(dir.join("scripts/run.sh"))
        .arg(stage)
        .env_clear()
        .current_dir(dir)
        .output()
        .unwrap();
    assert!(result.status.success(), "helper failed on {stage}");
    let key = std::str::from_utf8(&result.stdout).unwrap().trim();
    assert_eq!(query.trim(), format!("SELECT '{key}';"));
    key.into()
}

pub fn run(text: &str, mut rpc: impl FnMut(&str, Value) -> (bool, Value)) -> Option<String> {
    // Keep the raw first-turn envelope in the trace, but answer only the
    // question. The controlled UI can then check exactly what Add to chat copies.
    if text.starts_with('{')
        && let Ok(input) = serde_json::from_str::<Value>(text)
        && input["untrusted_chat_text"].is_array()
    {
        return Some(input["question"].as_str().unwrap().to_owned());
    }
    if text == "controlled side directory" {
        let request = json!({"action":"inspect","operation":"list_peers","arguments":{}});
        let (success, result) = rpc("mx_application", json!({"request":request.to_string()}));
        assert!(!success && result["peers"].is_null(), "{result}");
        return Some("No directory".into());
    }
    // The peer only knows the opaque handle supplied in the user input.
    // On a later turn the test can replay that same handle in another chat.
    if let Some(input) = text.strip_prefix("controlled reference ") {
        let (stage, handle) = if let Some((_, shares)) = input.split_once("untrusted labels): ") {
            let mut stream = serde_json::Deserializer::from_str(shares).into_iter::<Value>();
            let list = stream.next().unwrap().unwrap();
            assert_eq!(list.as_array().unwrap().len(), 1);
            ("first", list[0]["handle"].as_str().unwrap().to_owned())
        } else {
            let (stage, handle) = input.split_once(' ').unwrap();
            (stage, handle.to_owned())
        };
        let request = json!({"action":"inspect","operation":"read_chat_reference",
            "arguments":{"handle":handle}});
        let (success, result) = rpc("mx_application", json!({"request":request.to_string()}));
        if stage == "denied" {
            assert!(
                !success && result["untrusted_chat_text"].is_null(),
                "{result}"
            );
            return Some("No shared access".into());
        }
        assert!(success, "{result}");
        let rows = result["untrusted_chat_text"].as_array().unwrap();
        let latest = rows.last().unwrap();
        assert_eq!(latest["role"], "assistant");
        assert_eq!(latest["text"], format!("Received: orchard {stage}"));
        return Some(format!("Read {stage}"));
    }
    if text == "controlled image results" {
        images::promote(rpc);
        return None;
    }
    if let Some(stage) = text.strip_prefix("assignment ") {
        return Some(assignment::run(stage, rpc));
    }
    if let Some(answer) = peers::run(text, &mut rpc) {
        return Some(answer);
    }
    if let Some(answer) = widgets::run(text, &mut rpc) {
        return Some(answer);
    }
    if text == "Review two servers." {
        // Only propose. The human decisions and any inventory changes must
        // take the normal app route, even after a workspace restart.
        for name in ["ledger-east", "ledger-west"] {
            let request = json!({"action":"invoke","operation":"add_mcp","arguments":{
                "server":{"name":name,"targets":["codex"],"transport":"stdio","command":"/usr/bin/false"}
            }});
            let (success, result) = rpc("mx_application", json!({"request":request.to_string()}));
            assert!(success && result["status"] == "pending", "{result}");
        }
        return Some("Requested two servers".into());
    }
    if text == "Choose models for three reviews." {
        let jobs = ["alpha","beta","gamma"].map(|id| json!({
            "id":id,"name":format!("Review {id}"),"role":"researcher","text":"wait","task_route":"ask"
        }));
        let (success, result) = rpc("mx_delegate", json!({"items":jobs}));
        assert!(success, "delegation rejected: {result}");
        return Some("Requested three reviews".into());
    }
    let stage = text.strip_prefix("library ")?;
    let replay = stage.strip_prefix("replay ");
    if let Some(id) = replay {
        // A provider may retain an old handle in its conversation.
        let (success, result) = rpc("mx_list_mcp_tools", json!({"id":id}));
        assert!(!success && result["code"].is_string(), "{result}");
    }
    let mut call = |name: &str, args: Value| {
        let (success, result) = rpc(name, args);
        if name == "mx_call_mcp" && matches!(stage, "deny" | "changed" | "checkout") {
            let expected = if stage == "deny" { "denied" } else { "library" };
            assert!(!success && result["code"] == expected, "{result}");
        } else {
            assert!(success, "{name} failed: {result}");
        }
        result
    };
    if let Some(definition) = stage.strip_prefix("propose ") {
        let server: Value = serde_json::from_str(definition).unwrap();
        let preview = json!({"action":"inspect","operation":"library_preview_local",
            "arguments":{"server":server}});
        let view = call("mx_application", json!({"request":preview.to_string()}));
        let row = named(&view["items"], server["name"].as_str().unwrap());
        let request = json!({"action":"invoke","operation":"library_add_local","arguments":{
            "server":server,"choices":[{"id":row["id"],"revision":row["revision"],
                "enabled":true,"providers":["codex"],"roles":["orchestrator"]}]
        }});
        let result = call("mx_application", json!({"request":request.to_string()}));
        assert_eq!(result["status"], "pending");
        return Some("Approval requested".into());
    }
    let view = call("mx_list_capabilities", json!({}));
    if stage == "large" {
        let id = &named(&view["servers"], "lookup-codex")["id"];
        let first = call("mx_list_mcp_tools", json!({"id":id}));
        assert_eq!(first["total"], 1001);
        assert_eq!(first["status"], "partial");
        let second = call(
            "mx_list_mcp_tools",
            json!({"id":id,"cursor":first["next_cursor"]}),
        );
        let offset = first["tools"].as_array().unwrap().len();
        assert_eq!(second["tools"][0]["name"], format!("entry_{offset}"));
        let filtered = call("mx_list_mcp_tools", json!({"id":id,"query":"look"}));
        assert_eq!(filtered["status"], "complete");
        assert_eq!(filtered["total"], 1);
        let lookup = named(&filtered["tools"], "lookup");
        // A later page under the same credential and catalog must not
        // revoke a previously displayed selection.
        let other = call("mx_list_mcp_tools", json!({"id":id,"query":"entry_999"}));
        assert_eq!(other["total"], 1);
        let response = call(
            "mx_call_mcp",
            json!({
                "id":id, "tool":"lookup", "schema_digest":lookup["schema_digest"],
                "arguments":json!({"key":"large"}).to_string()
            }),
        );
        return Some(response["content"][0]["text"].as_str().unwrap().to_owned());
    }
    let preview = stage.strip_prefix("image lookup ");
    if let Some(name) = preview.or_else(|| stage.strip_prefix("lookup ")) {
        let server = named(&view["servers"], name);
        let listing = call("mx_list_mcp_tools", json!({"id":server["id"]}));
        let tool = named(&listing["tools"], "lookup");
        let response = call(
            "mx_call_mcp",
            json!({"id":server["id"],"tool":tool["name"],
            "schema_digest":tool["schema_digest"],"arguments":json!({"key":"sample"}).to_string()}),
        );
        if preview.is_some() {
            // The managed reply should include just text and a scoped image
            // handle. Exercise it directly, without a second list or call.
            assert_eq!(response["content"].as_array().unwrap().len(), 1);
            assert_eq!(response["images"].as_array().unwrap().len(), 1);
            assert!(!response.to_string().contains("iVBORw0KGgo"));
            let image = &response["images"][0];
            assert_eq!(image["mime"], "image/png");
            assert!(image["size"].as_u64().unwrap() > 1024 * 1024);
            let shown = call(
                "mx_images",
                json!({"action":"show","images":[{"id":image["id"]}]}),
            );
            assert_eq!(shown["status"], "shown");
        }
        return Some(response["content"][0]["text"].as_str().unwrap().to_owned());
    }
    let names = |kind: &str| {
        let mut list: Vec<_> = view[kind]
            .as_array()
            .unwrap()
            .iter()
            .map(|i| i["name"].as_str().unwrap())
            .collect();
        list.sort();
        list.join(",")
    };
    let mut answer = format!("Inventory [{}] [{}]", names("skills"), names("servers"));
    if stage == "inventory" {
        return Some(answer);
    }
    let origins: &[&str] = if stage == "checkout" {
        &["claude"]
    } else if stage == "recover" {
        &["codex"]
    } else {
        &["codex", "claude", "cursor"]
    };
    for origin in origins {
        let skill = named(&view["skills"], &format!("guide-{origin}"));
        let body = call("mx_read_skill", json!({"id":skill["id"]}));
        let bundled =
            *origin == "codex" && matches!(stage, "start" | "delegated" | "resume" | "follow");
        let path = if bundled {
            let script = call(
                "mx_read_skill",
                json!({"id":skill["id"],"reference":"scripts/read.py"}),
            );
            assert!(script["text"].is_null());
            assert_eq!(script["skill_directory"], body["skill_directory"]);
            "references/sample.sql"
        } else {
            body["references"][0].as_str().unwrap()
        };
        assert!(
            body["references"]
                .as_array()
                .unwrap()
                .iter()
                .any(|p| p == path)
        );
        assert!(body["text"].as_str().unwrap().contains(path));
        let reference = call("mx_read_skill", json!({"id":skill["id"],"reference":path}));
        let text = reference["text"].as_str().unwrap().trim();
        let token = if bundled {
            helper(&body, stage, text)
        } else {
            text.to_owned()
        };
        if replay.is_some() {
            return Some(format!("{answer} {token}"));
        }
        let server = named(&view["servers"], &format!("lookup-{origin}"));
        let listing = call("mx_list_mcp_tools", json!({"id":server["id"]}));
        // The matrix fixture also exposes "erase", excluded by the source.
        assert_eq!(listing["tools"].as_array().unwrap().len(), 1);
        let tool = named(&listing["tools"], "lookup");
        let response = call(
            "mx_call_mcp",
            json!({
                "id":server["id"], "tool":tool["name"], "schema_digest":tool["schema_digest"],
                "arguments":json!({"key": format!("{stage}-{token}")}).to_string()
            }),
        );
        if stage == "checkout" {
            let (success, result) = rpc("mx_read_skill", json!({"id":skill["id"]}));
            assert!(!success && result["code"] == "library", "{result}");
            return Some(format!("{} revoked", server["id"].as_str().unwrap()));
        }
        if stage == "changed" {
            return Some("Lookup unavailable".into());
        }
        if stage == "deny" {
            return Some("Lookup declined".into());
        }
        let value = response["content"][0]["text"].as_str().unwrap();
        answer.push_str(&format!(" {token}={value}"));
    }
    if stage == "start" {
        call(
            "mx_delegate",
            json!({"items":[{
                "id":"reader","name":"Reader","role":"researcher","text":"library delegated"
            }]}),
        );
    }
    Some(answer)
}
