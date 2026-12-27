//! Leave a genuine MCP tool outstanding, then close the adopted peer without
//! acknowledging its outcome. Verify receipt replay separately from delivery.
use super::*;

fn lost_rows(snapshot: &Value, execution: &str) {
    let target = main_target(snapshot);
    assert!(target["session_id"].is_null() && target["turn_id"].is_null());
    assert_ne!(target["execution_id"], execution);
    let rows = messages(snapshot);
    for (id, role) in [
        ("original".to_owned(), "user"),
        (format!("{execution}:tool:lost-call"), "system"),
        (
            format!("recovery:{}", target["execution_id"].as_str().unwrap()),
            "system",
        ),
    ] {
        let mut matches = rows.iter().filter(|row| row["id"] == id);
        let row = matches
            .next()
            .unwrap_or_else(|| panic!("missing {id}: {rows:?}"));
        assert!(matches.next().is_none(), "duplicate row {id}");
        assert_eq!(row["role"], role);
        assert_eq!(row["status"], "uncertain");
        assert!(
            !row["text"]
                .as_str()
                .unwrap()
                .to_lowercase()
                .contains("screenshot")
        );
    }
    assert_eq!(snapshot["questions"], json!([]));
}

fn deliveries(lab: &Lab, provider: &str, prompts: [&str; 2], tools: &[&str]) {
    assert_eq!(lab.inputs(), prompts);
    assert_eq!(events(lab, "peer-loss"), [Value::Null]);
    assert_eq!(events(lab, "tool-pending"), tools);
    if provider == "codex" {
        assert_eq!(events(lab, "terminal"), ["completed"]);
    } else {
        assert_eq!(events(lab, "terminal"), [false]);
        assert!(events(lab, "resume").is_empty());
    }
    let threads: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "input")
        .map(|e| e["session"].clone())
        .collect();
    assert!(
        threads
            .iter()
            .all(|s| s.as_str().is_some_and(|s| !s.is_empty()))
    );
    assert_ne!(threads[0], threads[1]);
    assert!(events(lab, "thread/resume").is_empty());
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn verified_exit_unlocks_the_chat_without_resubmission() {
    lost_tool("codex");
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn verified_exit_claude_starts_fresh_without_resubmission() {
    lost_tool("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn verified_exit_cursor_starts_fresh_without_resubmission() {
    lost_tool("cursor");
}

fn lost_tool(provider: &str) {
    let lab = Lab::new();
    let mut host = if provider == "codex" {
        lab.connected()
    } else {
        session(&lab, provider, "full_access")
    };
    let start = host.read("snapshot");
    let request = json!({"op":"send","target":main_target(&start),"id":"original",
        "mode":"queue","text":"controlled lost tool"});
    let receipt = host.accept(request.clone());
    let ready = host.until(|s| {
        agent(s, "main")["state"] == "idle"
            && messages(s)
                .iter()
                .any(|row| row["id"] == "original" && row["status"] == "uncertain")
    });
    let lost = messages(&ready)
        .iter()
        .find_map(|row| row["id"].as_str()?.strip_suffix(":tool:lost-call"))
        .expect("a submitted tool must remain visible");
    lost_rows(&ready, lost);
    assert_eq!(agent(&ready, "main")["paused"], false);
    assert_eq!(agent(&ready, "main")["queue"], json!([]));
    for key in ["owner_id", "epoch", "conversation_id", "task_id"] {
        assert_eq!(main_target(&ready)[key], main_target(&start)[key]);
    }
    assert_eq!(host.accept(request.clone()), receipt);
    assert_eq!(lab.inputs(), ["controlled lost tool"]);
    let done = reply(&mut host, "after recovery");
    assert!(messages(&done).starts_with(messages(&ready)));
    host.quit();
    lab.no_children();

    let mut host = lab.launch();
    let reopened = host.read("hello");
    assert_eq!(messages(&reopened), messages(&done));
    assert_eq!(host.accept(request), receipt);
    host.quit();
    lab.no_children();
    deliveries(
        &lab,
        provider,
        ["controlled lost tool", "after recovery"],
        &["lost-call"],
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn verified_exit_with_a_held_edit_requires_review() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(json!({"op":"send","id":"original","mode":"queue","text":"controlled held tool"}));
    let active = host.until(|s| {
        messages(s).iter().any(|row| {
            row["id"].as_str().unwrap().ends_with(":tool:lost-call") && row["status"] == "sent"
        })
    });
    tool(&active, "lost-call", "sent");
    let old = main_target(&active);
    // A stale tool row alone cannot prove the process has stopped.
    host.reject(json!({"op":"reconcile","target":old}));
    host.queue("keep pending");
    let pending = host.read("snapshot");
    let queued = &agent(&pending, "main")["queue"][0];
    host.main(json!({"op":"hold","item_id":queued["id"]}));
    let editing = host.read("snapshot");
    let held = &agent(&editing, "main")["queue"];
    assert_eq!(held[0]["held"], true);
    lab.mark("drop-active");

    let blocked = host.until(|s| agent(s, "main")["turn_verification"] == "exited_unconfirmed");
    lab.no_children();
    assert_eq!(agent(&blocked, "main")["state"], "uncertain");
    assert_eq!(main_target(&blocked), old);
    assert_eq!(agent(&blocked, "main")["queue"], *held);
    assert_eq!(lab.inputs(), ["controlled held tool"]);
    host.reject(json!({"op":"resume","target":old}));
    let request = json!({"op":"reconcile","target":old,"id":"isolate-once"});
    let accepted = host.accept(request.clone());
    assert_eq!(host.accept(request), accepted);
    let reviewed = host.read("snapshot");
    lost_rows(&reviewed, old["execution_id"].as_str().unwrap());
    assert_eq!(agent(&reviewed, "main")["state"], "interrupted");
    assert_eq!(agent(&reviewed, "main")["paused"], true);
    assert_eq!(agent(&reviewed, "main")["queue"], *held);
    assert_ne!(main_target(&reviewed)["attempt_id"], old["attempt_id"]);
    host.reject(json!({"op":"reconcile","target":old}));
    stale_actions(&mut host, old);
    host.main(json!({"op":"edit","item_id":held[0]["id"],"text":"confirmed edit"}));
    assert_eq!(lab.inputs(), ["controlled held tool"]);
    host.main(json!({"op":"resume","account":codex(&reviewed)["account"]}));
    let done = host.idle();
    assert!(messages(&done).contains(&messages(&reviewed)[0]));
    assert!(
        messages(&done)
            .iter()
            .any(|row| row["role"] == "assistant" && row["text"] == "Received: confirmed edit")
    );
    host.quit();
    lab.no_children();
    deliveries(
        &lab,
        "codex",
        ["controlled held tool", "confirmed edit"],
        &["lost-call"],
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled providers"]
fn verified_exit_before_turn_acknowledgement_never_replays_the_input() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let start = host.read("snapshot");
    let send = json!({"op":"send","id":"before-ack","mode":"queue",
        "target":main_target(&start),"text":"controlled lost ack"});
    let receipt = host.accept(send.clone());
    let blocked = host.until(|s| agent(s, "main")["turn_verification"] == "exited_before_ack");
    let old = main_target(&blocked);
    assert_eq!(agent(&blocked, "main")["state"], "uncertain");
    assert!(old["session_id"].is_string() && old["turn_id"].is_null());
    assert_eq!(lab.inputs(), ["controlled lost ack"]);
    host.reject(json!({"op":"resume","target":old}));
    host.main(json!({"op":"reconcile"}));
    let review = host.read("snapshot");
    let current = agent(&review, "main");
    assert_eq!(current["state"], "interrupted");
    assert_eq!(current["paused"], true);
    assert_eq!(current["queue"], json!([]));
    assert!(current["target"]["session_id"].is_null());
    assert_ne!(current["target"]["execution_id"], old["execution_id"]);
    assert!(messages(&review).iter().any(|row| row["role"] == "user"
        && row["id"] == "before-ack"
        && row["status"] == "uncertain"));
    assert_eq!(host.accept(send), receipt);
    host.reject(json!({"op":"reconcile","target":old}));
    host.main(json!({"op":"resume","account":codex(&review)["account"]}));
    reply(&mut host, "new message");
    host.quit();
    lab.no_children();
    deliveries(&lab, "codex", ["controlled lost ack", "new message"], &[]);
}
