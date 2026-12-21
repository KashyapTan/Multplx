//! Scripted decisions shared by the three synthetic providers. Identifiers,
//! reference paths, staged helper locations and tool results arrive only over
//! the wire. The peers have no need for the source profiles or the catalog.
use serde_json::{Value, json};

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
