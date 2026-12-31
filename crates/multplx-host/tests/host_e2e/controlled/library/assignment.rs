//! One script through the real Codex, Claude and Cursor adapters. Both MCP
//! transports and the skill are disposable, with no live provider access.
use super::*;

#[path = "assignment/http.rs"]
mod http;

fn permissions(h: &mut Host) -> Vec<Value> {
    let state = h.read("snapshot");
    let reply = h.ask(json!({"op":"read_events","target":main_target(&state),
        "scoped":false,"category":"permission"}));
    assert!(reply["page"]["next_before"].is_null());
    reply["page"]["events"].as_array().unwrap().clone()
}

fn output(lab: &Lab, stage: &str) -> String {
    let id = nonce(lab);
    let key = format!("{stage}-codex-{id}");
    format!("{id}-lookup-codex/{key} {id}-remote/{key}-one {id}-remote/{key}-two")
}

fn restrictions(h: &mut Host) {
    h.queue("assignment review");
    for (tool, reason, explanation) in [
        ("confirm", "user", "approval rule"),
        ("classify", "source", "MCP source"),
    ] {
        let snapshot = h.until(|s| {
            s["questions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|q| q["status"] == "pending" && q["kind"] == "permission")
        });
        let question = snapshot["questions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|q| q["status"] == "pending")
            .unwrap();
        assert_eq!(&question["target"], main_target(&snapshot));
        let text = question["text"].as_str().unwrap();
        for part in ["Full Access", explanation, tool, "review-only"] {
            assert!(text.contains(part), "{question}");
        }
        let prompts = permissions(h);
        let event = prompts
            .iter()
            .find(|e| e["question_id"] == question["id"])
            .unwrap();
        assert_eq!(event["origin"], question["target"]);
        assert_eq!(event["permission_audit"]["reason"], reason);
        assert!(event["permission_audit"]["choice"].is_null());
        assert!(event["permission_audit"]["closed_at_ms"].is_null());
        decide(h, question, false);
    }
    answer(h, "main", "Both calls declined");
}

fn verify_trace(lab: &Lab, provider: &str, target: &Value) {
    let trace = lab.events();
    let resumed = if provider == "codex" {
        "thread/resume"
    } else {
        "resume"
    };
    assert!(
        trace
            .iter()
            .any(|e| e["session"] == target["session_id"] && e["event"] == resumed)
    );
    if provider == "claude" {
        let leaf = trace
            .iter()
            .filter(|e| e["session"] == target["session_id"]);
        let calls = leaf
            .clone()
            .filter(|e| e["event"] == "call")
            .map(|e| e["data"].as_str().unwrap())
            .collect::<Vec<_>>();
        for name in ["mx_record_evidence", "mx_report_status"] {
            assert!(calls.contains(&name));
        }
        let callbacks = leaf
            .filter(|e| e["event"] == "permission" && e["data"] == "allow")
            .count();
        assert_eq!(
            callbacks,
            calls.len(),
            "each SDK call must exercise its callback"
        );
    }
}

fn verify_audit(h: &mut Host) {
    let prompts = permissions(h);
    assert_eq!(prompts.len(), 2);
    for reason in ["user", "source"] {
        let prompt = prompts
            .iter()
            .find(|p| p["permission_audit"]["reason"] == reason)
            .unwrap();
        assert_eq!(prompt["status"], "resolved");
        let audit = &prompt["permission_audit"];
        assert_eq!(audit["choice"], "denied");
        assert!(audit["decided_at_ms"].is_number() && audit["closed_at_ms"].is_number());
        assert!(!prompt.to_string().contains("review-only"));
    }
}

fn matrix(provider: &str) {
    let lab = library_lab();
    seed(&lab);
    let calls = http::exercise(&lab, |url| {
        let profile = lab.path.join("home/.codex/config.toml");
        let mut config = fs::read_to_string(&profile).unwrap();
        config += &format!(
            r#"
[mcp_servers.remote]
url = "{url}"
default_tools_approval_mode = "auto"
tools.confirm.approval_mode = "prompt"
tools.classify.approval_mode = "writes"
"#
        );
        write(&profile, &config);
        let mut h = session(&lab, provider, false);
        let catalog = scan(&mut h);
        apply(&mut h, &[choice(item(&catalog, "remote"))]);
        h.queue("assignment start");
        let first = h.until(|s| {
            assert_eq!(s["questions"], json!([]), "{provider}");
            find(s, "leaf").is_some()
                && answered(s, "leaf", &output(&lab, "first"))
                && answered(s, "scope", "Delegated to leaf")
                && answered(s, "main", "Delegated to scope")
        });
        for (task, parent) in [("scope", "main"), ("leaf", "scope")] {
            let worker = agent(&first, task);
            assert_eq!(
                worker["parent_id"],
                agent(&first, parent)["target"]["conversation_id"]
            );
            assert_eq!(worker["provider"], provider);
            assert_eq!(worker["preferences"]["permission"], "full_access");
        }
        assert!(permissions(&mut h).is_empty());
        let target = &agent(&first, "leaf")["target"];
        assert!(target["session_id"].is_string());
        wait_for_restart(&mut h, &["main", "scope", "leaf"]);
        h.quit();
        lab.no_children();

        let mut h = lab.launch();
        h.read("hello");
        send(&mut h, "leaf", "assignment resumed");
        let done = h.until(|s| {
            assert_eq!(s["questions"], json!([]), "{provider}");
            let leaf = agent(s, "leaf");
            assert_ne!(leaf["state"], "failed", "{leaf}");
            leaf["state"] == "completed"
                && agent(s, "scope")["state"] == "idle"
                && agent(s, "scope")["queue"] == json!([])
        });
        let current = &agent(&done, "leaf")["target"];
        for field in ["conversation_id", "session_id", "attempt_id"] {
            assert_eq!(current[field], target[field]);
        }
        let evidence = &done["evidence"][0];
        assert_eq!(evidence["verified"], true);
        assert_eq!(
            evidence["target"]["conversation_id"],
            current["conversation_id"]
        );
        let artifact =
            h.ask(json!({"op":"read_evidence","target":current,"evidence_id":evidence["id"]}));
        assert_eq!(artifact["type"], "artifact");
        assert_eq!(
            artifact["text"],
            format!("Checked both transports\n\n{}", output(&lab, "resumed"))
        );
        assert!(
            permissions(&mut h).is_empty(),
            "unexpected discretionary review"
        );
        verify_trace(&lab, provider, target);
        restrictions(&mut h);
        wait_for_restart(&mut h, &["main"]);
        h.quit();
        lab.no_children();

        let mut h = lab.launch();
        h.read("hello");
        verify_audit(&mut h);
        h.quit();
        lab.no_children();
    });
    let mut expected = vec![];
    let mut local = vec![];
    for stage in ["first", "resumed"] {
        let key = format!("{stage}-codex-{}", nonce(&lab));
        expected.extend([format!("{key}-one"), format!("{key}-two")]);
        local.push(format!("lookup-codex call {key}"));
    }
    assert_eq!(calls, expected);
    let actual = events(&lab)
        .into_iter()
        .filter(|event| event.contains(" call "))
        .collect::<Vec<_>>();
    assert_eq!(actual, local);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn codex_nested_access() {
    matrix("codex");
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn claude_nested_access() {
    matrix("claude");
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn cursor_nested_access() {
    matrix("cursor");
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn read_only_parent_limits_new_workers_even_when_defaults_and_role_grants_allow_access() {
    for provider in PROVIDERS {
        let lab = library_lab();
        seed(&lab);
        let mut h = session(&lab, provider, false);
        let before = h.read("snapshot");
        assert_eq!(
            agent(&before, "main")["preferences"]["worker_permission"],
            "full_access"
        );
        h.accept(accounts::select(&before, provider));
        let restricted = h.read("snapshot");
        assert_eq!(
            agent(&restricted, "main")["preferences"]["worker_permission_limit"],
            "read_only"
        );
        h.queue("assignment limited");
        if provider == "claude" {
            accounts::decide(&mut h, "main", "mx_delegate", true);
            accounts::decide(&mut h, "limited", "mx_list_capabilities", true);
        }
        let result = h.until(|s| {
            find(s, "limited").is_some()
                && answered(
                    s,
                    "limited",
                    "Inventory [guide-claude,guide-codex,guide-cursor] []",
                )
        });
        assert_eq!(
            agent(&result, "limited")["preferences"]["permission"],
            "read_only"
        );
        assert!(events(&lab).is_empty());
        h.quit();
        lab.no_children();
    }
}
