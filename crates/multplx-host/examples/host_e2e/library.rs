//! Scripted decisions shared by the three synthetic providers. This module
//! has no access to fixture files, the catalog or the external MCP process.
//! All identifiers, reference paths and answers must arrive over the wire.
use serde_json::{Value, json};

pub fn check_tools(tools: &Value) {
    for expected in [
        "mx_list_capabilities",
        "mx_read_skill",
        "mx_list_mcp_tools",
        "mx_call_mcp",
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
}

fn named<'a>(items: &'a Value, name: &str) -> &'a Value {
    items
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["name"] == name)
        .unwrap_or_else(|| panic!("no {name} in {items}"))
}

pub fn run(text: &str, mut rpc: impl FnMut(&str, Value) -> (bool, Value)) -> Option<String> {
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
    let view = call("mx_list_capabilities", json!({}));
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
    } else {
        &["codex", "claude", "cursor"]
    };
    for origin in origins {
        let skill = named(&view["skills"], &format!("guide-{origin}"));
        let body = call("mx_read_skill", json!({"id":skill["id"]}));
        let path = body["references"][0].as_str().unwrap();
        assert!(body["text"].as_str().unwrap().contains(path));
        let reference = call("mx_read_skill", json!({"id":skill["id"],"reference":path}));
        let token = reference["text"].as_str().unwrap().trim();
        if replay.is_some() {
            return Some(format!("{answer} {token}"));
        }
        let server = named(&view["servers"], &format!("lookup-{origin}"));
        let listing = call("mx_list_mcp_tools", json!({"id":server["id"]}));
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
