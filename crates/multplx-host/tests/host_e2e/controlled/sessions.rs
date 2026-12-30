//! Drive session changes over the public host wire and verify actual peer inputs.
//! Switches neither stop a background turn nor authorize a new submission.
use super::*;

pub(super) fn create(host: &mut Host, before: &Value) -> Value {
    let receipt = host.accept(json!({
        "op":"create_workspace_session","target":main_target(before),
        "expected_workspace_session_id":before["workspace_session_id"]
    }));
    let fresh = host.read("snapshot");
    assert_eq!(fresh["workspace_session_id"], receipt["message"]);
    assert_ne!(
        fresh["workspace_session_id"],
        before["workspace_session_id"]
    );
    assert_eq!(main_target(&fresh)["conversation_id"], receipt["message"]);
    assert_eq!(fresh["home_id"], before["home_id"]);
    assert_eq!(fresh["agents"].as_array().unwrap().len(), 1);
    let root = agent(&fresh, "main");
    assert!(root["target"]["session_id"].is_null());
    assert_eq!(root["messages"], json!([]));
    assert_eq!(root["queue"], json!([]));
    assert_eq!(fresh["questions"], json!([]));
    assert_eq!(fresh["evidence"], json!([]));
    fresh
}

pub(super) fn select(host: &mut Host, destination: &Value) -> Value {
    let from = host.read("snapshot");
    let id = &destination["workspace_session_id"];
    let receipt = host.accept(json!({
        "op":"select_workspace_session","target":main_target(&from),
        "expected_workspace_session_id":from["workspace_session_id"],
        "workspace_session_id":id
    }));
    assert_eq!(&receipt["message"], id);
    let selected = host.read("snapshot");
    assert_eq!(&selected["workspace_session_id"], id);
    assert_eq!(&main_target(&selected)["conversation_id"], id);
    selected
}

fn inputs_for(lab: &Lab, thread: &Value) -> Vec<String> {
    assert!(thread.is_string());
    lab.events()
        .iter()
        .filter(|e| e["event"] == "input" && &e["session"] == thread)
        .map(|e| e["data"].as_str().unwrap().to_owned())
        .collect()
}

fn prompts(snapshot: &Value) -> Vec<&str> {
    agent(snapshot, "main")["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|m| m["role"] == "user")
        .map(|m| m["text"].as_str().unwrap())
        .collect()
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn hidden_queue_runs_once_and_held_edit_remains_with_its_original_thread() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("wait");
    let first = host.busy();
    let original = main_target(&first);
    let send = json!({"op":"send","mode":"queue","target":original,
        "id":"old-queued","text":"old follow-up"});
    let saved = host.accept(send.clone());
    host.queue("keep editing");
    let pending = host.read("snapshot");
    host.main(json!({"op":"hold","item_id":agent(&pending,"main")["queue"][1]["id"]}));
    let editing = host.read("snapshot");
    let held = &agent(&editing, "main")["queue"][1];
    assert_eq!(held["held"], true);
    let fresh = create(&mut host, &editing);
    assert_eq!(host.accept(send.clone()), saved);
    assert_eq!(
        host.reject(json!({"op":"inspect_send","target":main_target(&fresh),
        "request_id":send["id"]}))["code"],
        "conflict"
    );
    assert_eq!(
        host.reject(json!({"op":"edit","target":original,"item_id":held["id"],
        "text":"late edit"}))["code"],
        "stale_target"
    );

    host.queue("capacity-stall-new");
    let second = host.busy();
    let old_thread = &original["session_id"];
    let new_thread = &main_target(&second)["session_id"];
    assert_ne!(new_thread, old_thread);
    lab.mark("finish-wait");
    // Observe the old follow-up at the peer *before* returning to that graph.
    host.until(|_| inputs_for(&lab, old_thread).len() == 2);
    let new_done = host.idle();
    assert_eq!(prompts(&new_done), ["capacity-stall-new"]);
    assert_eq!(agent(&new_done, "main")["queue"], json!([]));

    select(&mut host, &first);
    let restored = host.until(|s| agent(s, "main")["state"] == "idle");
    assert_eq!(prompts(&restored), ["wait", "old follow-up"]);
    assert_eq!(agent(&restored, "main")["queue"], json!([held]));
    assert!(
        restored["workspace_sessions"]
            .as_array()
            .unwrap()
            .iter()
            .all(|session| session["active_count"] == 0),
        "a held edit must not count as active work"
    );
    host.main(json!({"op":"edit","item_id":held["id"],"text":"edited once"}));
    let completed = host.idle();
    assert_eq!(
        prompts(&completed),
        ["wait", "old follow-up", "edited once"]
    );
    select(&mut host, &second);
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let next = host.read("hello");
    assert_ne!(next["owner_id"], second["owner_id"]);
    assert_eq!(next["workspace_session_id"], second["workspace_session_id"]);
    assert_eq!(prompts(&next), prompts(&new_done));
    assert_eq!(host.accept(send), saved);
    let old = select(&mut host, &first);
    assert_eq!(prompts(&old), prompts(&completed));
    assert_eq!(
        host.main(json!({"op":"inspect_send","request_id":"old-queued"}))["submission_state"],
        "settled"
    );
    select(&mut host, &second);
    host.quit();
    lab.no_children();
    assert_eq!(
        inputs_for(&lab, old_thread),
        ["wait", "old follow-up", "edited once"]
    );
    assert_eq!(inputs_for(&lab, new_thread), ["capacity-stall-new"]);
    assert_eq!(lab.inputs().len(), 4);
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn session_pulls_capture_only_a_successful_creation_before_any_assistant_reply() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("fixture-pr-created");
    let first = host.until(|s| s["session_pull_request_count"] == 1);
    let rows = json!([{"url":"https://github.com/team/project/pull/43", "conversation_id":"main"}]);
    assert_eq!(first["session_pull_requests"], rows);
    let transcript = &agent(&first, "main")["messages"];
    assert!(
        transcript
            .as_array()
            .unwrap()
            .iter()
            .all(|m| m["role"] != "assistant")
    );
    assert!(!transcript.to_string().contains("github.com"));
    assert!(!first.to_string().contains("PRIVATE"));
    let next = create(&mut host, &first);
    assert!(next["session_pull_requests"].is_null());
    lab.mark("finish-wait");
    select(&mut host, &first);
    assert_eq!(host.idle()["session_pull_requests"], rows);
    host.quit();
    lab.no_children();
    let mut host = lab.launch();
    let restored = host.read("hello");
    assert_eq!(restored["session_pull_requests"], rows);
    assert!(!restored.to_string().contains("PRIVATE"));
    host.quit();
}

fn assert_one_worker(host: &mut Host, snapshot: &Value) {
    let response = host.ask(json!({"op":"settings","target":main_target(snapshot),
        "action":{"kind":"concurrency"}}));
    assert_eq!(response["value"]["limit"], 1, "{response}");
    assert_eq!(response["value"]["active"], 1, "{response}");
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn one_worker_slot_spans_both_graphs_and_releases_to_a_hidden_namesake() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(json!({"op":"settings","action":{"kind":"save_concurrency",
        "expected":multplx_host::protocol::DEFAULT_ACTIVE_TURNS,"limit":1}}));
    host.main(batch("investigate"));
    host.until(|s| agent(s, "leaf")["target"]["turn_id"].is_string());
    host.queue("wait");
    let first = host.busy();
    let old_leaf = &agent(&first, "leaf")["target"];
    assert_one_worker(&mut host, &first);

    create(&mut host, &first);
    host.main(batch("question"));
    host.queue("capacity-stall-second");
    let second = host.busy();
    let waiting = agent(&second, "leaf");
    assert_ne!(
        waiting["target"]["conversation_id"],
        old_leaf["conversation_id"]
    );
    assert_eq!(waiting["parent_id"], second["workspace_session_id"]);
    assert_eq!(waiting["queue"][0]["text"], "question");
    assert_one_worker(&mut host, &second);
    assert_eq!(
        host.reject(json!({"op":"stop","target":old_leaf}))["code"],
        "stale_target"
    );
    assert_eq!(
        lab.inputs(),
        ["investigate", "wait", "capacity-stall-second"]
    );

    let active = select(&mut host, &first);
    assert_eq!(&agent(&active, "leaf")["target"], old_leaf);
    lab.mark("finish-leaf");
    let released = host.until(|s| {
        agent(s, "leaf")["state"] == "completed"
            && s["workspace_sessions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|r| r["id"] == second["workspace_session_id"] && r["pending_count"] == 1)
    });
    assert_eq!(released["questions"], json!([]));
    assert_eq!(released["inbox_counts"]["questions"], 0);
    assert_eq!(released["evidence"].as_array().unwrap().len(), 1);
    assert_eq!(
        lab.inputs(),
        ["investigate", "wait", "capacity-stall-second", "question"]
    );
    lab.mark("finish-wait");
    host.idle();
    select(&mut host, &second);
    let pending = host.until(|s| {
        agent(s, "leaf")["target"]["turn_id"].is_null()
            && agent(s, "main")["state"] == "idle"
            && s["questions"][0]["status"] == "pending"
    });
    assert_eq!(pending["evidence"], json!([]));
    let question = &pending["questions"][0];
    assert_eq!(
        question["target"]["conversation_id"],
        waiting["target"]["conversation_id"]
    );
    let answer = json!({"op":"answer","id":"reply-once","target":question["target"],
        "question_id":question["id"],"text":"Monday"});
    select(&mut host, &first);
    assert_eq!(host.reject(answer.clone())["code"], "stale_target");
    select(&mut host, &second);
    let receipt = host.accept(answer.clone());
    host.until(|s| {
        s["questions"][0]["status"] == "answered" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    let old = select(&mut host, &first);
    assert_eq!(host.accept(answer), receipt);
    assert_eq!(old["questions"], json!([]));
    host.quit();
    lab.no_children();
    let parent = inputs_for(&lab, &main_target(&first)["session_id"]);
    assert_eq!(parent.len(), 2);
    assert_eq!(parent[0], "wait");
    assert!(parent[1].contains(released["evidence"][0]["id"].as_str().unwrap()));
    assert_eq!(
        inputs_for(&lab, &main_target(&second)["session_id"]),
        ["capacity-stall-second"]
    );
    let replies = inputs_for(&lab, &question["target"]["session_id"]);
    assert_eq!(replies.len(), 2);
    assert_eq!(replies[0], "question");
    assert!(replies[1].ends_with("Monday"));
    assert_eq!(inputs_for(&lab, &old_leaf["session_id"]), ["investigate"]);
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn interrupted_shutdown_keeps_hidden_uncertain_root_reachable_for_reconciliation() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let original = host.read("snapshot");
    create(&mut host, &original);
    host.queue("wait");
    host.busy();
    host.queue("hold until reviewed");
    lab.mark("drop-active");
    let lost = host.until(|s| agent(s, "main")["state"] == "uncertain");
    let queued = &agent(&lost, "main")["queue"];
    assert_eq!(queued[0]["text"], "hold until reviewed");
    let current = select(&mut host, &original);
    let quit = host.accept(json!({"op":"quit","target":main_target(&current)}));
    assert_eq!(quit["status"], "uncertain");
    assert!(host.exit().success());
    lab.no_children();

    // The only target that can resolve the prior shutdown is outside the
    // selected graph. The new owner must allow navigation before recovery.
    let mut host = lab.launch();
    let next = host.read("hello");
    assert_eq!(
        next["workspace_session_id"],
        original["workspace_session_id"]
    );
    assert_eq!(agent(&next, "main")["messages"], json!([]));
    let restored = select(&mut host, &lost);
    assert_eq!(agent(&restored, "main")["state"], "uncertain");
    assert_eq!(&agent(&restored, "main")["queue"], queued);
    assert_ne!(restored["owner_id"], lost["owner_id"]);
    host.reject(json!({"op":"reconcile","target":main_target(&lost)}));
    host.main(json!({"op":"reconcile"}));
    let recovered = host.read("snapshot");
    assert_ne!(
        main_target(&recovered)["attempt_id"],
        main_target(&lost)["attempt_id"]
    );
    assert_eq!(agent(&recovered, "main")["paused"], true);
    assert_eq!(&agent(&recovered, "main")["queue"], queued);
    create(&mut host, &recovered);
    host.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["wait"]);
}

// Real search, delivery and provider reads across session boundaries. The
// scripted peer receives no state or transcript through the test harness.
fn chat_reference(provider: &str) {
    let lab = Lab::new();
    let mut host = if provider == "codex" {
        lab.connected()
    } else {
        let mut host = accounts::adopt(&lab, provider);
        let ready = accounts::verified(&mut host, &lab, provider);
        host.accept(accounts::select(&ready, provider));
        host
    };
    host.queue("orchard first");
    let source = host.idle();
    assert_eq!(
        source["workspace_sessions"][0]["title"],
        "Orchard discussion"
    );
    assert_eq!(
        agent(&source, "main")["chat_reference"]["session_title"],
        "Orchard discussion"
    );
    let fresh = create(&mut host, &source);
    assert_eq!(agent(&fresh, "main")["provider"], provider);
    let target = main_target(&fresh);
    let picker = host.ask(json!({"op":"search_chat_references","target":target,
        "query":"Orchard","limit":20}));
    assert_eq!(picker["type"], "settings", "{picker}");
    let selected = &picker["value"]["chat_references"][0];
    assert_eq!(selected["current_session"], false, "{picker}");
    let id = selected["id"].as_str().unwrap();
    assert_eq!(lab.inputs(), ["orchard first"]);
    let text = "controlled reference read";
    let request = json!({"op":"send","mode":"queue","target":target,
        "id":"share","text":text,"chat_reference_ids":[id]});
    let receipt = host.accept(request.clone());
    let read = host.idle();
    assert_eq!(host.accept(request), receipt);
    assert_eq!(prompts(&read), [text]);
    assert_eq!(
        agent(&read, "main")["chat_references"]["share"][0]["id"],
        id
    );
    let answered = |snapshot: &Value, expected: &str| {
        let messages = &agent(snapshot, "main")["messages"];
        assert!(
            messages
                .as_array()
                .unwrap()
                .iter()
                .any(|row| row["role"] == "assistant"
                    && row["status"] == "completed"
                    && row["text"].as_str().is_some_and(|s| s.ends_with(expected))),
            "{messages}"
        );
        assert!(!messages.to_string().contains("orchard"));
    };
    answered(&read, "Read first");
    let inputs = lab.inputs();
    assert_eq!(inputs.len(), 2);
    assert!(inputs[1].starts_with(text) && inputs[1].contains("read_chat_reference"));
    assert!(!inputs[1].contains("orchard") && !inputs[1].contains(id));

    if provider == "codex" {
        // Replaying a handle as plain text should only work in its original
        // recipient. The source changes after the first tool call.
        let handle = inputs[1]
            .split_once("\"handle\":\"")
            .unwrap()
            .1
            .split('"')
            .next()
            .unwrap();
        select(&mut host, &source);
        host.queue("orchard later");
        host.idle();
        select(&mut host, &read);
        host.queue(&format!("controlled reference later {handle}"));
        let updated = host.idle();
        answered(&updated, "Read later");
        create(&mut host, &updated);
        host.queue(&format!("controlled reference denied {handle}"));
        answered(&host.idle(), "No shared access");
        assert_eq!(lab.inputs().len(), 5);
    }
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn codex_chat_reference_is_live_and_scoped_to_the_recipient() {
    chat_reference("codex");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_chat_reference_uses_the_sdk_tool() {
    chat_reference("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_chat_reference_uses_the_private_bridge() {
    chat_reference("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn read_only_workers_can_read_a_user_shared_chat_reference_without_settings_access() {
    for (provider, model) in [
        ("codex", "fixture"),
        ("cursor", "test-model"),
        ("claude", "claude-sonnet-4-6"),
    ] {
        let lab = Lab::new();
        let mut host = lab.connected();
        if provider != "codex" {
            let path =
                std::env::var(format!("MULTPLX_TEST_{}_PEER", provider.to_uppercase())).unwrap();
            host.main(json!({"op":"adopt_provider","provider":provider,"path":path}));
            accounts::verified(&mut host, &lab, provider);
        }
        host.main(json!({"op":"settings","action":{"kind":"save_permissions",
            "expected":"full_access","permission":"read_only"}}));
        host.queue("orchard first");
        host.idle();
        host.main(json!({"op":"batch","items":[{
            "id":"reader","name":"Reader","role":"researcher","provider":provider,
            "model":model,"text":"Check a shared conversation"}]}));
        let ready = host.until(|s| agent(s, "reader")["state"] == "idle");
        let worker = agent(&ready, "reader");
        assert_eq!(worker["preferences"]["permission"], "read_only");
        let picker = host.ask(
            json!({"op":"search_chat_references","target":worker["target"],
            "query":"Orchard","limit":20}),
        );
        let id = &picker["value"]["chat_references"][0]["id"];
        assert!(id.is_string(), "{picker}");
        host.accept(json!({"op":"send","mode":"queue","target":worker["target"],
            "text":"controlled reference read","chat_reference_ids":[id]}));
        host.until(|s| {
            assert_eq!(s["questions"], json!([]), "{provider}: {}", s["questions"]);
            let reader = agent(s, "reader");
            reader["state"] == "idle"
                && reader["messages"].as_array().unwrap().iter().any(|m| {
                    m["role"] == "assistant"
                        && m["text"]
                            .as_str()
                            .is_some_and(|t| t.ends_with("Read first"))
                })
        });
        host.quit();
        lab.no_children();
    }
}
