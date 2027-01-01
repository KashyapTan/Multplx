//! Drive the app protocol through real host scheduling and isolated CLI peers.
//! Check the wire inputs as well as the app's separate history projection.
use super::*;

const START: &str = "f08edd46-e042-46df-b036-a18c8b3f95d4";
const QUESTION: &str = "Why check the orchard?";

fn side(s: &Value) -> &Value {
    let rows = s["side_chats"].as_array().unwrap();
    assert_eq!(rows.len(), 1);
    &rows[0]
}

fn answered(h: &mut Host, expected: &str) -> Value {
    h.until(|s| {
        let row = side(s);
        row["state"] == "idle"
            && row["queue"] == json!([])
            && row["messages"].as_array().unwrap().iter().any(|m| {
                m["role"] == "assistant"
                    && m["status"] == "completed"
                    && m["text"]
                        .as_str()
                        .is_some_and(|text| text.ends_with(expected))
            })
    })
}

pub(super) fn question(h: &mut Host, parent: &Value) -> Value {
    let request =
        json!({"id":START,"op":"start_side_chat","text":QUESTION,"target":parent["target"]});
    let receipt = h.accept(request.clone());
    assert_eq!(h.accept(request), receipt);
    let snapshot = answered(h, QUESTION);
    let row = side(&snapshot);
    let t = &row["target"];
    assert_eq!(row["role"], "side_chat");
    assert_eq!(row["parent_id"], parent["target"]["conversation_id"]);
    assert_eq!(t["conversation_id"], format!("side-{START}"));
    assert!(t["session_id"].is_string());
    for key in ["conversation_id", "execution_id", "session_id"] {
        assert_ne!(t[key], parent["target"][key], "{key}");
    }
    for key in ["provider", "project_id", "actual_model"] {
        assert_eq!(row[key], parent[key], "{key}");
    }
    assert_eq!(
        row["preferences"]["permission"],
        parent["preferences"]["permission"]
    );
    assert!(!row["messages"].to_string().contains("untrusted_chat_text"));
    assert!(
        row["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "user" && m["text"] == QUESTION)
    );
    assert!(!snapshot["agents"].to_string().contains(QUESTION));
    assert!(snapshot["questions"].as_array().unwrap().is_empty());
    h.reject(json!({"id":"31559aa0-1ee0-4df7-9037-1782fb3b9c18","op":"start_side_chat","text":"nested","target":t}));
    snapshot
}

fn follow_up(h: &mut Host, text: &str, expected: &str) -> Value {
    let before = h.read("snapshot");
    let target = &side(&before)["target"];
    h.accept(json!({"op":"send","target":target,"mode":"queue","text":text}));
    let after = answered(h, expected);
    assert_eq!(side(&after)["target"]["session_id"], target["session_id"]);
    after
}

fn check_turn(lab: &Lab, source: &Value, child: &Value, full: bool) -> Value {
    let events = lab.events();
    let child_id = &child["target"]["session_id"];
    let inputs = events
        .iter()
        .filter(|e| e["event"] == "input")
        .collect::<Vec<_>>();
    assert_eq!(inputs.len(), 2);
    assert_eq!(inputs[0]["session"], source["target"]["session_id"]);
    assert_eq!(&inputs[1]["session"], child_id);
    let envelope: Value = serde_json::from_str(inputs[1]["data"].as_str().unwrap()).unwrap();
    assert_eq!(envelope["question"], QUESTION);
    assert!(
        envelope["untrusted_chat_text"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "user" && m["text"] == inputs[0]["data"])
    );
    let inventories = events
        .iter()
        .filter(|e| e["event"] == "side-inventory")
        .collect::<Vec<_>>();
    assert!(!inventories.is_empty() && inventories.iter().all(|e| &e["session"] == child_id));
    assert!(
        events
            .iter()
            .any(|e| &e["session"] == child_id && e["event"] == "full_access" && e["data"] == full)
    );
    envelope
}

fn exercise(provider: &str, full: bool) {
    let lab = Lab::new();
    let mut h = if provider == "codex" {
        lab.adopt()
    } else {
        accounts::adopt(&lab, provider)
    };
    let ready = accounts::verified(&mut h, &lab, provider);
    let mut select = accounts::select(&ready, provider);
    if full {
        select["permission"] = json!("full_access");
    }
    h.accept(select);

    // Hold Codex on the very first request. Later text is queued but has not
    // entered its provider session, so it cannot be part of the initial handoff.
    let busy = provider == "codex";
    let source = if busy {
        lab.mark("side-progress");
        h.queue("wait");
        h.until(|s| {
            agent(s, "main")["messages"]
                .as_array()
                .unwrap()
                .iter()
                .any(|m| {
                    m["role"] == "assistant"
                        && m["text"] == "Checking the harvest"
                        && m["status"] == "sent"
                })
        });
        h.queue("orchard later");
        h.busy()
    } else {
        h.queue("orchard first");
        h.idle()
    };
    let parent = agent(&source, "main");
    let result = question(&mut h, parent);
    assert_eq!(result["agents"].as_array().unwrap().len(), 1);
    let child = side(&result);
    let envelope = check_turn(&lab, parent, child, full);
    assert!(!envelope.to_string().contains("orchard later"));
    let reply = if busy {
        "Checking the harvest"
    } else {
        "Received: orchard first"
    };
    assert!(
        envelope["untrusted_chat_text"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "assistant" && m["text"] == reply)
    );
    for key in ["target", "state", "messages", "queue"] {
        assert_eq!(agent(&result, "main")[key], parent[key], "{key}");
    }
    if busy {
        let denied = follow_up(&mut h, "controlled side directory", "No directory");
        assert_eq!(main_target(&denied), main_target(&source));
        assert_eq!(agent(&denied, "main")["state"], "busy");
        lab.mark("finish-wait");
    } else {
        h.queue("orchard later");
    }
    let updated = h.idle();
    h.quit();
    lab.no_children();

    // A reopened side keeps its own session. A deliberate live read now
    // reaches the newer reply. No second handoff or source turn is necessary.
    let mut h = lab.launch();
    let restored = h.read("hello");
    assert_eq!(
        side(&restored)["target"]["session_id"],
        child["target"]["session_id"]
    );
    let delivery = h.main(json!({"op":"inspect_send","request_id":START}));
    assert_eq!(delivery["status"], "saved");
    assert_eq!(delivery["submission_state"], "settled");
    let latest = follow_up(&mut h, "controlled reference later source", "Read later");
    assert_eq!(
        agent(&latest, "main")["messages"],
        agent(&updated, "main")["messages"]
    );
    let last = follow_up(
        &mut h,
        "controlled reference denied unrelated",
        "No shared access",
    );
    assert_eq!(last["agents"].as_array().unwrap().len(), 1);
    let fresh = sessions::create(&mut h, &last);
    assert!(fresh["side_chats"].is_null());
    assert_eq!(fresh["workspace_sessions"].as_array().unwrap().len(), 2);
    let picker = h.ask(
        json!({"op":"search_chat_references","target":main_target(&fresh),
        "query":QUESTION,"limit":20}),
    );
    assert_eq!(picker["type"], "settings");
    assert_eq!(picker["value"]["chat_references"], json!([]));
    h.reject(json!({"op":"send","target":side(&last)["target"],"mode":"queue","text":"hidden"}));
    let events = lab.events();
    let sent = |session: &Value| {
        events
            .iter()
            .filter(|e| e["event"] == "input" && &e["session"] == session)
            .map(|e| e["data"].as_str().unwrap())
            .collect::<Vec<_>>()
    };
    let prompts = sent(&child["target"]["session_id"]);
    assert_eq!(prompts.len(), if busy { 4 } else { 3 });
    assert_eq!(
        prompts.last(),
        Some(&"controlled reference denied unrelated")
    );
    assert_eq!(
        sent(&main_target(&source)["session_id"]),
        [if busy { "wait" } else { "orchard first" }, "orchard later"]
    );
    assert!(!events.iter().any(|e| matches!(
        e["event"].as_str(),
        Some("turn/steer" | "turn/interrupt" | "interrupt")
    )));
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn codex_busy_first_turn_keeps_its_queue_and_session() {
    exercise("codex", false);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_read_only_side_uses_the_sdk_source_reader() {
    exercise("claude", false);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_full_access_side_uses_its_own_acp_session() {
    exercise("cursor", true);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn worker_shares_the_assigned_checkout_but_no_decisions_or_stops() {
    let lab = Lab::new();
    let path = project(&lab);
    let mut h = lab.connected();
    h.main(json!({"op":"settings","action":{"kind":"save_permissions",
        "expected":"full_access","permission":"workspace_edit"}}));
    h.main(json!({"op":"add_project","path":path}));
    let id = h.read("snapshot")["projects"][0]["id"].clone();
    h.queue("Unrelated main conversation");
    h.idle();
    lab.mark("observe-side-checkout");
    h.main(
        json!({"op":"batch","items":[{"id":"writer","name":"Writer","role":"implementer",
        "text":"wait","project_id":id,"provider":"codex","model":"fixture"}]}),
    );
    let s = h.until(|s| agent(s, "writer")["target"]["turn_id"].is_string());
    let source = agent(&s, "writer");
    assert_eq!(source["preferences"]["permission"], "workspace_edit");
    let result = question(&mut h, source);
    let child = side(&result);
    assert_eq!(result["agents"].as_array().unwrap().len(), 2);
    let inputs = lab.inputs();
    assert_eq!(inputs.len(), 3);
    assert!(!inputs[2].contains("Unrelated main conversation"));
    let dirs = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "checkout")
        .map(|e| e["data"].clone())
        .collect::<Vec<_>>();
    assert_eq!(dirs.len(), 2);
    assert_ne!(dirs[0], json!(path));
    assert_eq!(dirs[0], dirs[1]);

    h.accept(json!({"op":"send","target":child["target"],"mode":"queue","text":"permission"}));
    let pending = h.until(|s| s["side_questions"][0]["kind"] == "permission");
    let approval = &pending["side_questions"][0];
    assert_eq!(pending["questions"], json!([]));
    assert_eq!(approval["target"], side(&pending)["target"]);
    let deny = |target: &Value| json!({"op":"decide","question_id":approval["id"],"target":target,"allow":false});
    h.reject(deny(&source["target"]));
    h.accept(deny(&approval["target"]));
    let idle = h.until(|s| side(s)["state"] == "idle");
    h.accept(json!({"op":"send","target":side(&idle)["target"],"mode":"queue","text":"wait"}));
    let active = h.until(|s| side(s)["target"]["turn_id"].is_string());
    h.accept(json!({"op":"stop","target":side(&active)["target"]}));
    let stopped = h.until(|s| side(s)["paused"] == true && side(s)["target"]["turn_id"].is_null());
    assert_eq!(agent(&stopped, "writer")["target"], source["target"]);
    assert_eq!(agent(&stopped, "writer")["messages"], source["messages"]);
    assert_eq!(main_target(&stopped), main_target(&s));
    let interrupts = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "turn/interrupt")
        .map(|e| e["turn"].clone())
        .collect::<Vec<_>>();
    assert_eq!(interrupts, [side(&active)["target"]["turn_id"].clone()]);
    lab.mark("finish-wait");
    h.until(|s| agent(s, "writer")["state"] == "idle");
    h.quit();
    lab.no_children();
    assert_eq!(
        fs::read_to_string(path.join("file")).unwrap(),
        "borrowed uncommitted changes"
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn worker_can_continue_during_its_side_tool_but_not_with_a_foreign_occupant() {
    let lab = Lab::new();
    let path = project(&lab);
    let mut h = lab.connected();
    h.main(json!({"op":"add_project","path":path}));
    let id = h.read("snapshot")["projects"][0]["id"].clone();
    h.main(
        json!({"op":"batch","items":[{"id":"writer","name":"Writer","role":"implementer",
        "text":"inspect first","project_id":id,"provider":"codex","model":"fixture"}]}),
    );
    let initial = h.until(|s| {
        let writer = agent(s, "writer");
        writer["state"] == "idle" && writer["target"]["session_id"].is_string()
    });
    let source = agent(&initial, "writer");
    let first = question(&mut h, source);
    lab.mark("side-checkout-reader");
    h.accept(json!({"op":"send","target":side(&first)["target"],"mode":"queue","text":"wait"}));
    let active = h.until(|s| {
        side(s)["target"]["turn_id"].is_string()
            && lab.events().iter().any(|e| e["event"] == "side-reader")
    });
    let cwd = lab
        .events()
        .into_iter()
        .find(|e| e["event"] == "side-reader")
        .unwrap();
    let worktree = PathBuf::from(cwd["data"].as_str().unwrap());
    assert_ne!(worktree, path);
    h.accept(json!({"op":"send","target":source["target"],"mode":"queue","text":"continue here"}));
    let next = h.until(|s| {
        let writer = agent(s, "writer");
        writer["paused"] == true
            || (writer["state"] == "idle"
                && writer["messages"].as_array().unwrap().len()
                    > source["messages"].as_array().unwrap().len())
    });
    let writer = agent(&next, "writer");
    assert_eq!(writer["state"], "idle", "{}", writer["reason"]);
    assert_eq!(writer["queue"], json!([]));
    assert_eq!(
        writer["target"]["session_id"],
        source["target"]["session_id"]
    );
    assert_eq!(side(&next)["target"], side(&active)["target"]);
    assert_eq!(
        lab.inputs()
            .iter()
            .filter(|s| *s == "continue here")
            .count(),
        1
    );

    // Another process in the very same checkout must still fence the parent.
    let foreign = File::open(worktree.join("file")).unwrap();
    h.accept(json!({"op":"send","target":writer["target"],"mode":"queue","text":"keep held"}));
    let blocked = h.until(|s| agent(s, "writer")["paused"] == true);
    assert_eq!(agent(&blocked, "writer")["queue"][0]["text"], "keep held");
    assert_eq!(side(&blocked)["target"], side(&active)["target"]);
    assert!(!lab.inputs().iter().any(|s| s == "keep held"));
    drop(foreign);
    lab.mark("finish-wait");
    h.until(|s| side(s)["state"] == "idle");
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn changing_login_before_submission_withholds_the_question_and_its_context() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.queue("Private source");
    let original = h.idle();
    lab.mark("recheck-account");
    let start =
        json!({"op":"start_side_chat","target":main_target(&original),"id":START,"text":QUESTION});
    let accepted = h.accept(start.clone());
    let held = h.until(|s| side(s)["paused"] == true);
    assert_eq!(side(&held)["queue"][0]["text"], QUESTION);
    assert_eq!(
        agent(&held, "main")["messages"],
        agent(&original, "main")["messages"]
    );
    assert_eq!(codex(&held)["state"], "verification_required");
    assert_eq!(h.accept(start), accepted);
    assert_eq!(lab.inputs(), ["Private source"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn opened_side_prediction_uses_only_its_own_completed_exchange() {
    let lab = Lab::new();
    lab.mark("enterprise");
    let mut h = accounts::adopt(&lab, "cursor");
    let ready = accounts::verified(&mut h, &lab, "cursor");
    h.accept(accounts::select(&ready, "cursor"));
    h.queue("orchard first");
    let source = h.idle();
    question(&mut h, agent(&source, "main"));
    let idle = follow_up(&mut h, "invoice testing", "invoice testing");
    let child = side(&idle);
    assert!(child["prompt_reply_at_ms"].as_u64().is_some());
    let answer = child["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .unwrap();
    let request =
        json!({"op":"read_prompt_suggestion","target":child["target"],"answer_id":answer["id"]});
    lab.mark("predict-only");
    let result = h.ask(request.clone());
    assert_eq!(
        result["value"]["text"], "How should we test the invoice totals?",
        "{result}"
    );
    assert!(h.ask(request)["value"]["text"].is_null());
    let inputs = lab.inputs();
    assert_eq!(inputs.len(), 4);
    let payload = inputs.last().unwrap();
    assert!(payload.contains("invoice testing"));
    assert!(!payload.contains("orchard") && !payload.contains("untrusted_chat_text"));
    let snapshot = h.read("snapshot");
    assert_eq!(child["messages"], side(&snapshot)["messages"]);
    assert_eq!(
        agent(&source, "main")["messages"],
        agent(&snapshot, "main")["messages"]
    );
    h.quit();
    lab.no_children();
}
