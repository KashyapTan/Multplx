//! Delegation through a direct conversation, using the provider wire rather
//! than user batch commands. No user prompt or notification should reach main.
use super::peers::{idle, inputs};
use super::*;

pub(super) fn independent(host: &mut Host, id: &str) -> String {
    let session = host.read("snapshot")["workspace_session_id"].clone();
    let receipt = host.main(json!({"op":"create_worker_thread","id":id,
        "expected_workspace_session_id":session}));
    receipt["message"].as_str().unwrap().to_string()
}

pub(super) fn send(host: &mut Host, task: &str, text: &str) {
    let before = host.read("snapshot");
    host.accept(json!({"op":"send","target":agent(&before,task)["target"],
        "mode":"queue","text":text}));
}

pub(super) fn check_owner(s: &Value, task: &str, child: &str) {
    let parent = agent(s, task);
    assert_eq!(parent["role"], "worker");
    assert!(parent["parent_id"].is_null());
    assert_eq!(
        agent(s, child)["parent_id"],
        parent["target"]["conversation_id"]
    );
    assert!(main_target(s)["session_id"].is_null());
    assert_eq!(agent(s, "main")["queue"], json!([]));
    assert_eq!(agent(s, "main")["messages"], json!([]));
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled provider"]
fn verify_interrupted_thread_releases_its_own_pin_but_respects_other_readers() {
    let lab = Lab::new();
    let source = project(&lab);
    let mut h = lab.connected();
    h.main(json!({"op":"add_project","path":source}));
    let s = h.read("snapshot");
    let receipt = h.main(json!({"op":"create_worker_thread","id":"owner",
        "expected_workspace_session_id":s["workspace_session_id"],"project_id":s["projects"][0]["id"]}));
    let owner = receipt["message"].as_str().unwrap();
    lab.mark("observe-side-checkout");
    send(&mut h, owner, "controlled held tool");
    let active = h.until(|s| {
        agent(s, owner)["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|row| {
                row["id"].as_str().unwrap().ends_with(":tool:lost-call") && row["status"] == "sent"
            })
    });
    let working = &agent(&active, owner)["target"];
    let event = lab
        .events()
        .into_iter()
        .find(|e| e["event"] == "checkout")
        .unwrap();
    let cwd = PathBuf::from(event["data"].as_str().unwrap());
    assert_ne!(cwd, source);
    let reader = fs::File::open(&cwd).unwrap();
    send(&mut h, owner, "keep this draft");
    lab.mark("drop-active");
    let exited = h.until(|s| agent(s, owner)["turn_verification"] == "exited_unconfirmed");
    lab.no_children();
    assert_eq!(agent(&exited, owner)["target"], *working);
    h.reject(json!({"op":"reconcile","target":working}));
    drop(reader);
    h.accept(json!({"op":"reconcile","target":working}));
    let recovered = h.read("snapshot");
    let worker = agent(&recovered, owner);
    assert_eq!(worker["state"], "interrupted");
    assert_eq!(worker["paused"], true);
    assert_eq!(worker["queue"], agent(&exited, owner)["queue"]);
    assert_eq!(worker["queue"][0]["text"], "keep this draft");
    assert_eq!(lab.inputs(), ["controlled held tool"]);
    assert_eq!(agent(&recovered, "main")["messages"], json!([]));
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled provider"]
fn a_busy_thread_receives_its_own_verified_result_once_even_when_hidden() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let owner = independent(&mut host, "owner");
    let sibling = independent(&mut host, "sibling");
    lab.mark("deliver-leaf");
    // The fixture holds the parent turn while the leaf records evidence.
    send(&mut host, &owner, "coordinate");
    let active =
        host.until(|s| find(s, "leaf").is_some_and(|a| a["target"]["turn_id"].is_string()));
    check_owner(&active, &owner, "leaf");
    assert_eq!(agent(&active, &owner)["state"], "busy");
    lab.mark("finish-leaf");
    let pending = host.until(|s| {
        agent(s, "leaf")["state"] == "completed"
            && agent(s, &owner)["queue"][0]["text"]
                .as_str()
                .is_some_and(|t| t.contains("Research complete"))
    });
    check_owner(&pending, &owner, "leaf");
    assert_eq!(pending["evidence"][0]["verified"], true);
    assert_eq!(
        agent(&pending, &owner)["queue"].as_array().unwrap().len(),
        1
    );
    assert_eq!(lab.inputs(), ["coordinate", "investigate"]);
    let notice = agent(&pending, &owner)["queue"][0]["text"]
        .as_str()
        .unwrap();

    sessions::create(&mut host, &pending);
    lab.mark("finish-scope");
    let other = host.until(|_| lab.events().iter().any(|e| e["event"] == "delivery"));
    assert_eq!(other["evidence"], json!([]));
    assert!(main_target(&other)["session_id"].is_null());
    sessions::select(&mut host, &pending);
    let done = host.until(|s| idle(s, &owner));
    check_owner(&done, &owner, "leaf");
    assert_eq!(agent(&done, "leaf")["parent_delivered"], true);
    assert_eq!(inputs(&lab, agent(&done, &owner)), ["coordinate", notice]);
    assert_eq!(lab.inputs(), ["coordinate", "investigate", notice]);
    assert!(agent(&done, &sibling)["target"]["session_id"].is_null());
    host.quit();
    lab.no_children();

    let mut next = lab.launch();
    let reopened = next.read("hello");
    check_owner(&reopened, &owner, "leaf");
    assert_eq!(agent(&reopened, "leaf")["parent_delivered"], true);
    assert!(idle(&reopened, &owner));
    assert!(agent(&reopened, &sibling)["target"]["session_id"].is_null());
    next.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["coordinate", "investigate", notice]);
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled provider"]
fn one_slot_reaches_the_child_and_restores_a_question_and_dormant_parent() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(json!({"op":"settings","action":{"kind":"save_concurrency",
        "expected":multplx_host::protocol::DEFAULT_ACTIVE_TURNS,"limit":1}}));
    let owner = independent(&mut host, "owner");
    let sibling = independent(&mut host, "sibling");
    let text = "Ask Researcher to ask about the release date.";
    fs::write(
        lab.controls.join("delegations"),
        json!({
            text:[{"id":"researcher","name":"Researcher","role":"researcher","text":"question"}]
        })
        .to_string(),
    )
    .unwrap();
    send(&mut host, &owner, text);
    let pending = host.until(|s| {
        s["questions"][0]["status"] == "pending"
            && agent(s, "researcher")["target"]["turn_id"].is_null()
            && idle(s, &owner)
    });
    check_owner(&pending, &owner, "researcher");
    let question = &pending["questions"][0];
    lab.mark("event-only-wait");
    lab.mark("finish-wait");
    send(&mut host, &owner, "wait");
    host.until(|s| idle(s, &owner) && lab.events().iter().any(|e| e["event"] == "wait-registered"));
    host.quit();
    lab.no_children();

    let mut next = lab.launch();
    let restored = next.read("hello");
    check_owner(&restored, &owner, "researcher");
    let current = &restored["questions"][0];
    assert_eq!(current["id"], question["id"]);
    assert_ne!(
        current["target"]["owner_id"],
        question["target"]["owner_id"]
    );
    for wrong in [
        &question["target"],
        main_target(&restored),
        &agent(&restored, &sibling)["target"],
        &agent(&restored, &owner)["target"],
    ] {
        next.reject(
            json!({"op":"answer","target":wrong,"question_id":current["id"],"text":"wrong"}),
        );
    }
    let answer = json!({"op":"answer","target":current["target"],"id":"answer-once",
        "question_id":current["id"],"text":"Monday"});
    let saved = next.accept(answer.clone());
    let replied = next.until(|s| {
        s["questions"][0]["status"] == "answered"
            && agent(s, "researcher")["target"]["turn_id"].is_null()
    });
    assert_eq!(next.accept(answer), saved);
    check_owner(&replied, &owner, "researcher");
    assert_eq!(inputs(&lab, agent(&replied, &owner)), [text, "wait"]);
    let child = inputs(&lab, agent(&replied, "researcher"));
    assert_eq!(child.len(), 2);
    assert!(child[1].ends_with("Monday"));
    next.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
}

fn attempt(lab: &Lab, host: &mut Host, task: &str, text: &str, success: bool) -> Value {
    let start = lab.events().len();
    send(host, task, text);
    let done = host.until(|s| idle(s, task));
    let events = lab.events();
    let session = &agent(&done, task)["target"]["session_id"];
    let result = &events[start..]
        .iter()
        .find(|e| e["event"] == "tool-result" && &e["session"] == session)
        .unwrap()["data"];
    assert_eq!(result["success"], success, "{result}");
    serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap()
}

#[test]
#[ignore = "run host_e2e.sh to pin the controlled provider"]
fn a_real_child_binding_is_usable_only_by_the_thread_that_delegated() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let owner = independent(&mut host, "owner");
    let sibling = independent(&mut host, "sibling");
    let text = "Ask Writer to write a memo.";
    fs::write(
        lab.controls.join("delegations"),
        json!({
            text:[{"id":"writer","name":"Writer","role":"researcher","text":"private note"}]
        })
        .to_string(),
    )
    .unwrap();
    send(&mut host, &owner, "Plan the launch");
    host.until(|s| idle(s, &owner));
    send(&mut host, &owner, text);
    let ready = host.until(|s| idle(s, "writer") && idle(s, &owner));
    check_owner(&ready, &owner, "writer");
    assert_eq!(
        inputs(&lab, agent(&ready, &owner)),
        ["Plan the launch", text]
    );
    assert_eq!(inputs(&lab, agent(&ready, "writer")), ["private note"]);

    let inspect = "thread fixture inspect";
    let view = attempt(&lab, &mut host, &owner, inspect, true);
    let writer = view["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["task"] == "writer")
        .unwrap();
    let binding = writer["binding"].as_str().unwrap();
    let command = format!("thread fixture direct {binding}");
    let outside = attempt(&lab, &mut host, &sibling, inspect, true);
    assert!(!outside["agents"].to_string().contains("writer"));
    attempt(&lab, &mut host, &sibling, &command, false);
    assert_eq!(inputs(&lab, agent(&ready, "writer")), ["private note"]);
    // The same live binding still works for its owner.
    attempt(&lab, &mut host, &owner, &command, true);
    let done = host.until(|s| idle(s, "writer") && inputs(&lab, agent(s, "writer")).len() == 2);
    check_owner(&done, &owner, "writer");
    assert_eq!(
        inputs(&lab, agent(&done, "writer")),
        ["private note", "Check details"]
    );
    host.quit();
    lab.no_children();
}
