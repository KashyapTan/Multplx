use super::*;
use std::fs::File;

#[path = "controlled/accounts.rs"]
mod accounts;

#[path = "controlled/cursor_follow_up.rs"]
mod cursor_follow_up;

#[path = "controlled/claude_compact.rs"]
mod claude_compact;

#[path = "controlled/compact.rs"]
mod compact;

#[path = "controlled/prompt_suggestions.rs"]
mod prompt_suggestions;

#[path = "controlled/widgets.rs"]
mod widgets;

#[path = "controlled/workflow.rs"]
mod workflow;

#[path = "controlled/library.rs"]
mod library;

#[path = "controlled/cli.rs"]
mod cli;

#[path = "controlled/peers.rs"]
mod peers;

#[path = "controlled/individual.rs"]
mod individual;

#[path = "controlled/personal.rs"]
mod personal;

#[path = "controlled/continuity.rs"]
mod continuity;

#[path = "controlled/handoff.rs"]
mod handoff;

#[path = "controlled/results.rs"]
mod results;

#[path = "controlled/history.rs"]
mod history;

#[path = "controlled/side_chat.rs"]
mod side_chat;

#[path = "controlled/sessions.rs"]
mod sessions;

#[path = "controlled/deferred.rs"]
mod deferred;

fn find<'a>(snapshot: &'a Value, task: &str) -> Option<&'a Value> {
    snapshot["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|item| item["target"]["task_id"] == task)
}

fn agent<'a>(snapshot: &'a Value, task: &str) -> &'a Value {
    find(snapshot, task).unwrap_or_else(|| panic!("missing {task} in {snapshot}"))
}

#[path = "capacity.rs"]
mod capacity;

fn codex(snapshot: &Value) -> &Value {
    snapshot["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "codex")
        .unwrap()
}

#[path = "controlled/extensions.rs"]
mod extensions;

#[path = "controlled/preferences.rs"]
mod preferences;

#[path = "controlled/usage.rs"]
mod usage;

impl Lab {
    fn mark(&self, name: &str) {
        fs::write(self.controls.join(name), []).unwrap()
    }

    fn events(&self) -> Vec<Value> {
        let Ok(file) = File::open(self.controls.join("events")) else {
            return vec![];
        };
        file.lock_shared().unwrap();
        BufReader::new(file)
            .lines()
            .map(|line| serde_json::from_str(&line.unwrap()).unwrap())
            .collect()
    }

    fn inputs(&self) -> Vec<String> {
        self.events()
            .iter()
            .filter(|e| e["event"] == "input")
            .map(|e| e["data"].as_str().unwrap().to_owned())
            .collect()
    }

    fn no_children(&self) {
        let start = Instant::now();
        for entry in self.controls.read_dir().unwrap() {
            let path = entry.unwrap().path();
            if path
                .file_name()
                .unwrap()
                .to_str()
                .unwrap()
                .starts_with("live-")
            {
                let file = File::open(&path).unwrap();
                while file.try_lock().is_err() {
                    assert!(start.elapsed() < LIMIT, "owned peer leaked {path:?}");
                    thread::sleep(STEP);
                }
            }
        }
    }

    fn adopt(&self) -> Host {
        let peer = std::env::var("MULTPLX_TEST_CODEX_PEER").expect("run host_e2e.sh");
        let mut host = self.launch();
        let snapshot = host.read("hello");
        let target = main_target(&snapshot);
        let bad = self.controls.join("wrong-build");
        fs::copy(&peer, &bad).unwrap();
        fs::OpenOptions::new()
            .append(true)
            .open(&bad)
            .unwrap()
            .write_all(b"wrong digest")
            .unwrap();
        host.reject(json!({"op":"adopt_provider","provider":"codex","path":bad,"target":target}));
        let adopted = host
            .accept(json!({"op":"adopt_provider","provider":"codex","path":peer,"target":target}));
        assert_ne!(adopted["status"], "pending");
        assert_ne!(codex(&host.read("snapshot"))["state"], "connected");
        assert!(self.events().is_empty(), "adoption started a provider");
        host
    }

    fn connected(&self) -> Host {
        let mut host = self.adopt();
        host.main(json!({"op":"connect","provider":"codex"}));
        host.select_model();
        assert!(self.inputs().is_empty(), "implicit startup turn");
        host
    }
}

impl Host {
    fn until(&mut self, condition: impl Fn(&Value) -> bool) -> Value {
        let start = Instant::now();
        loop {
            let snapshot = self.read("snapshot");
            if condition(&snapshot) {
                return snapshot;
            }
            assert!(
                start.elapsed() < LIMIT,
                "condition not satisfied, last snapshot: {snapshot}"
            );
            thread::sleep(STEP);
        }
    }

    fn main(&mut self, mut request: Value) -> Value {
        request["target"] = main_target(&self.read("snapshot")).clone();
        self.accept(request)
    }

    fn select_model(&mut self) {
        let snapshot = self.until(|s| codex(s)["state"] == "connected");
        assert_eq!(codex(&snapshot)["models"], json!(["fixture"]));
        self.main(json!({"op":"set_model","provider":"codex","model":"fixture"}));
    }

    fn queue(&mut self, text: &str) {
        self.main(json!({"op":"send","mode":"queue","text":text}));
    }

    fn busy(&mut self) -> Value {
        self.until(|s| agent(s, "main")["state"] == "busy" && main_target(s)["turn_id"].is_string())
    }

    fn idle(&mut self) -> Value {
        // An optional sample can leave the composer ready for input while
        // the underlying turn and its transcript await verification.
        self.until(|s| {
            agent(s, "main")["state"] == "idle"
                && agent(s, "main")["queue"] == json!([])
                && main_target(s)["turn_id"].is_null()
        })
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_login_cancel_and_retry_without_startup_message() {
    let lab = Lab::new();
    lab.mark("signed-out");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","id":"first"}));
    let prompt = host.until(|s| codex(s)["login_url"].is_string());
    assert_eq!(codex(&prompt)["connect_id"], "first");
    host.reject(json!({"op":"cancel_login","target":main_target(&prompt),"provider":"codex","connect_id":"stale"}));
    host.reject(json!({"op":"cancel_login","target":main_target(&prompt),"provider":"cursor","connect_id":"first"}));
    assert_eq!(
        codex(&host.read("snapshot"))["login_url"],
        codex(&prompt)["login_url"]
    );
    let cancel = json!({"op":"cancel_login","id":"cancel","target":main_target(&prompt),"provider":"codex","connect_id":"first"});
    let reply = host.accept(cancel.clone());
    assert_eq!(reply["status"], "saved");
    host.until(|s| codex(s)["login_url"].is_null() && codex(s)["connect_id"].is_null());
    let events = lab.events();
    let first = events
        .iter()
        .find(|e| e["event"] == "account/login/start")
        .unwrap();
    assert!(
        events
            .iter()
            .any(|e| e["event"] == "cancel-matched" && e["pid"] == first["pid"])
    );
    host.main(json!({"op":"connect","provider":"codex","id":"second"}));
    host.until(|s| codex(s)["login_url"].is_string() && codex(s)["connect_id"] == "second");
    assert_eq!(host.accept(cancel), reply);
    host.reject(json!({"op":"cancel_login","target":main_target(&prompt),"provider":"codex","connect_id":"first"}));
    lab.mark("finish-login");
    host.select_model();
    assert!(lab.inputs().is_empty());
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "account/login/cancel")
            .count(),
        1
    );
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "account/login/start")
            .count(),
        2
    );
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_login_cancel_before_auth_does_not_start_or_cancel_a_provider_login() {
    let lab = Lab::new();
    lab.mark("signed-out");
    lab.mark("hold-account-read");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","id":"early"}));
    host.until(|_| lab.events().iter().any(|e| e["event"] == "account/read"));
    let saved = host.main(json!({"op":"cancel_login","provider":"codex","connect_id":"early"}));
    assert_eq!(saved["status"], "saved");
    assert!(codex(&host.read("snapshot"))["connect_id"].is_null());
    host.quit();
    lab.no_children();
    assert!(
        !lab.events()
            .iter()
            .any(|e| e["event"] == "account/login/start" || e["event"] == "account/login/cancel")
    );
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_login_cancellation_requires_ack_and_never_adopts_a_racing_login() {
    let lab = Lab::new();
    lab.mark("signed-out");
    let mut host = lab.adopt();
    for marker in [
        "hold-login-id",
        "hold-cancel-ack",
        "cancel-not-found",
        "race-cancel",
    ] {
        lab.mark(marker);
        host.main(json!({"op":"connect","provider":"codex","id":marker}));
        let current = if marker == "hold-login-id" {
            host.until(|_| {
                lab.events()
                    .iter()
                    .any(|e| e["event"] == "account/login/start")
            })
        } else {
            host.until(|s| codex(s)["login_url"].is_string())
        };
        let cancel = json!({"op":"cancel_login","id":format!("stop-{marker}"),"target":main_target(&current),"provider":"codex","connect_id":marker});
        let failure = host.reject(cancel.clone());
        assert_eq!(failure["code"], "invalid_state", "{marker}: {failure}");
        assert_eq!(host.reject(cancel), failure);
        let snapshot = host.read("snapshot");
        assert_eq!(codex(&snapshot)["state"], "failed");
        for field in ["connect_id", "login_url", "account"] {
            assert!(codex(&snapshot)[field].is_null(), "{marker} {field}");
        }
        lab.no_children();
        fs::remove_file(lab.controls.join(marker)).unwrap();
    }
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "cancel-matched")
            .count(),
        3
    );
    host.main(json!({"op":"connect","provider":"codex","id":"retry"}));
    host.until(|s| codex(s)["login_url"].is_string());
    lab.mark("finish-login");
    host.select_model();
    assert!(lab.inputs().is_empty());
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn resume_chat_requires_a_confirmed_empty_stop_and_never_sends_a_message() {
    let lab = Lab::new();
    let mut host = lab.connected();
    for round in 1..=2 {
        host.queue("wait");
        let live = host.busy();
        host.main(json!({"op":"stop"}));
        let stopped = host.until(|s| agent(s, "main")["state"] == "interrupted");
        let main = agent(&stopped, "main");
        assert_eq!(main["paused"], true);
        assert_eq!(main["queue"], json!([]));
        assert_eq!(main["can_resume_chat"], true);
        assert_eq!(
            main_target(&stopped)["session_id"],
            main_target(&live)["session_id"]
        );
        let mut resume = json!({"op":"resume_chat","target":main_target(&stopped),
            "account":codex(&stopped)["account"],"id":format!("resume-{round}")});
        if round == 1 {
            let mut wrong = resume.clone();
            wrong["account"] = json!("other");
            wrong["id"] = json!("wrong-account");
            host.reject(wrong);
            let saved = host.accept(resume.clone());
            assert_eq!(host.accept(resume), saved);
            let idle = host.idle();
            assert_eq!(agent(&idle, "main")["paused"], false);
            assert_ne!(agent(&idle, "main")["can_resume_chat"], true);
            assert_eq!(lab.inputs(), ["wait"]);
        } else {
            // A later send to the same stopped target invalidates the empty
            // action even if that item is removed before the click arrives.
            host.queue("keep this");
            let queued = host.read("snapshot");
            assert_eq!(main_target(&queued), main_target(&stopped));
            assert_ne!(agent(&queued, "main")["can_resume_chat"], true);
            assert_eq!(host.reject(resume.clone())["code"], "stale_target");
            host.main(json!({"op":"delete","item_id":agent(&queued,"main")["queue"][0]["id"]}));
            resume["id"] = json!("after-delete");
            host.reject(resume);
            let held = host.read("snapshot");
            assert_eq!(agent(&held, "main")["paused"], true);
            assert_eq!(agent(&held, "main")["queue"], json!([]));
        }
    }
    host.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["wait", "wait"]);
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn refused_handshakes_keep_the_original_input_without_binding_the_new_session() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let original = host.read("snapshot");
    let target = main_target(&original);
    assert!(target["session_id"].is_null());
    let request = json!({"op":"send","id":"original","mode":"queue","target":target,"text":"keep this exact input"});
    lab.mark("observe-shutdown");

    // A substituted model is rejected by the adapter before it can emit Ready.
    lab.mark("substitute-model");
    let saved = host.accept(request.clone());
    let rejected = host.until(|s| agent(s, "main")["state"] == "failed");
    assert_eq!(
        agent(&rejected, "main")["reason"],
        "The requested model is unavailable"
    );
    lab.no_children();

    // On explicit retry, withhold the valid thread response until the host
    // has saved Stop. Ready now carries a new transport session; the host
    // must shut down that pipe without binding it into the assignment.
    fs::remove_file(lab.controls.join("substitute-model")).unwrap();
    lab.mark("hold-ready");
    host.main(json!({"op":"resume"}));
    let pending = host.until(|_| lab.events().iter().any(|e| e["event"] == "ready-held"));
    let reserving = agent(&pending, "main");
    assert_eq!(reserving["state"], "starting");
    assert_eq!(reserving["queue"], json!([]));
    let row = reserving["messages"].as_array().unwrap().last().unwrap();
    assert_eq!(row["role"], "user");
    assert_eq!(row["status"], "starting");
    assert_eq!(row["id"], request["id"]);
    assert_eq!(row["text"], request["text"]);
    let active = host.accept(
        json!({"op":"inspect_send","target":main_target(&pending),"request_id":request["id"]}),
    );
    assert_eq!(active["status"], "saved");
    assert_eq!(active["submission_state"], "active");
    host.main(json!({"op":"send","mode":"queue","id":"second","text":"next input"}));
    host.accept(json!({"op":"stop","target":main_target(&pending)}));
    assert_eq!(agent(&host.read("snapshot"), "main")["state"], "stopping");
    host.reject(json!({"op":"resume","target":main_target(&pending)}));
    lab.mark("release-ready");
    let stopped = host.until(|s| agent(s, "main")["state"] != "stopping");
    let paused = agent(&stopped, "main");
    assert_eq!(paused["state"], "interrupted", "{}", paused["reason"]);
    assert_eq!(
        paused["reason"],
        "Stopped before sending. Review the queue before resuming."
    );
    assert!(paused["context_window"].is_null());
    assert_ne!(paused["can_resume_chat"], true);
    assert_eq!(paused["queue"][1]["client_message_id"], "second");
    assert_eq!(paused["queue"][1]["text"], "next input");
    for id in ["original", "second"] {
        let saved = host.main(json!({"op":"inspect_send","request_id":id}));
        assert_eq!(saved["status"], "saved");
        assert_eq!(saved["submission_state"], "queued");
    }
    assert_eq!(main_target(&stopped), main_target(&pending));
    for (snapshot, count) in [(&rejected, 1), (&stopped, 2)] {
        let main = agent(snapshot, "main");
        let mut expected = target.clone();
        expected["execution_id"] = main["target"]["execution_id"].clone();
        assert_eq!(main["target"], expected);
        assert_eq!(main["paused"], true);
        assert_eq!(main["queue"].as_array().unwrap().len(), count);
        assert_eq!(main["queue"][0]["text"], request["text"]);
        assert_eq!(main["queue"][0]["client_message_id"], request["id"]);
        assert_eq!(main["messages"], agent(&original, "main")["messages"]);
        assert!(main["actual_model"].is_null());
    }
    assert_eq!(host.accept(request), saved);
    host.quit();
    lab.no_children();
    let events = lab.events();
    let sessions = |name: &str| {
        events
            .iter()
            .filter(|e| e["event"] == name)
            .map(|e| e["session"].clone())
            .collect::<Vec<_>>()
    };
    let opened = sessions("thread/start");
    assert_eq!(opened.len(), 2);
    assert_ne!(opened[0], opened[1]);
    assert_eq!(sessions("stdin-closed"), opened);
    assert!(sessions("turn/start").is_empty());
    assert!(lab.inputs().is_empty());

    // Restart alone must not send either prompt. One explicit Resume sends
    // both saved inputs once, in order, on a fresh provider thread.
    let mut next = lab.launch();
    let restored = next.read("hello");
    let main = agent(&restored, "main");
    assert_eq!(main["state"], "interrupted");
    assert_eq!(main["queue"], paused["queue"]);
    assert_eq!(main["paused"], true);
    assert!(lab.inputs().is_empty());
    next.main(json!({"op":"resume"}));
    let done = next.idle();
    let session = &main_target(&done)["session_id"];
    assert!(session.is_string() && !opened.contains(session));
    assert_eq!(lab.inputs(), ["keep this exact input", "next input"]);
    assert!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "input")
            .all(|e| e["session"] == *session)
    );
    next.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn crash_after_input_before_ack_holds_pending_work_and_never_replays() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let before = host.read("snapshot");
    let request = json!({"id":"persistent","op":"send","text":"no-ack","mode":"queue","target":main_target(&before)});
    let saved = host.accept(request.clone());
    let starting = host.until(|_| lab.inputs() == ["no-ack"]);
    let pending = main_target(&starting);
    assert!(pending["turn_id"].is_null());
    host.queue("keep me");
    host.child.kill().unwrap();
    assert!(!host.exit().success());
    lab.no_children();

    let mut next = lab.launch();
    let recovered = next.read("hello");
    assert_ne!(main_target(&recovered)["owner_id"], pending["owner_id"]);
    assert_eq!(agent(&recovered, "main")["state"], "uncertain");
    assert_eq!(agent(&recovered, "main")["queue"][0]["text"], "keep me");
    let inspected = next.main(json!({"op":"inspect_send","request_id":request["id"]}));
    assert_eq!(inspected["status"], "saved");
    assert_eq!(inspected["submission_state"], "uncertain");
    assert_eq!(next.accept(request.clone()), saved);
    let mut conflict = request;
    conflict["text"] = json!("different");
    next.reject(conflict);
    stale_actions(&mut next, pending);
    next.reject(json!({"op":"resume","target":main_target(&recovered)}));
    assert_eq!(agent(&next.read("snapshot"), "main")["state"], "uncertain");
    assert_eq!(lab.inputs(), ["no-ack"]);
    next.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn lost_interrupt_after_live_steer_holds_only_the_queue() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("ignore-stop");
    host.busy();
    host.queue("pending");
    let guidance = host.main(json!({"op":"send","mode":"steer","text":"guidance"}));
    host.until(|s| steer_status(s, &guidance, "steer_accepted"));
    host.main(json!({"op":"stop"}));
    let held = host.until(|s| agent(s, "main")["state"] == "uncertain");
    let row = agent(&held, "main");
    assert_eq!(row["queue"].as_array().unwrap().len(), 1);
    assert_eq!(row["queue"][0]["text"], "pending");
    assert!(steer_status(&held, &guidance, "steer_accepted"));
    assert!(row["reason"].is_string());
    assert_eq!(lab.inputs(), ["ignore-stop"]);
    // Failure can precede the driver's separate, matching exit receipt.
    let ready = host.until(|s| agent(s, "main")["turn_verification"] == "exited_unconfirmed");
    let old = main_target(&ready).clone();
    assert_eq!(old, *main_target(&held));
    host.main(json!({"op":"reconcile"}));
    let recovered = host.read("snapshot");
    let next = main_target(&recovered);
    assert_eq!(next["owner_id"], old["owner_id"]);
    assert_eq!(next["epoch"], old["epoch"]);
    assert_ne!(next["attempt_id"], old["attempt_id"]);
    assert!(next["session_id"].is_null() && next["turn_id"].is_null());
    let current = agent(&recovered, "main");
    assert_eq!(current["state"], "interrupted");
    assert_eq!(current["paused"], true);
    assert_eq!(current["queue"], row["queue"]);
    host.reject(json!({"op":"reconcile","target":old}));
    assert_eq!(lab.inputs(), ["ignore-stop"]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn live_steer_preserves_exact_turn_and_edit_blocks_fifo_until_saved() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("wait");
    let before = host.busy();
    let original = main_target(&before);
    host.queue("old");
    host.queue("last");
    let queue = agent(&host.read("snapshot"), "main")["queue"].clone();
    host.main(json!({"op":"hold","item_id":queue[0]["id"]}));
    host.reject(json!({"op":"edit","target":original,"item_id":queue[0]["id"],"text":"stale"}));
    assert_eq!(agent(&before, "main")["can_steer"], true);
    assert_ne!(agent(&before, "main")["can_interrupt_and_follow_up"], true);
    host.reject(json!({"op":"send", "mode":"interrupt_and_follow_up", "target":original, "text":"wrong mode"}));
    let request = json!({"op":"send","target":original,"id":"guide-once","mode":"steer","text":"Use short names"});
    let steer = host.accept(request.clone());
    assert_eq!(host.accept(request.clone()), steer);
    let running = host.until(|s| steer_status(s, &steer, "steer_accepted"));
    assert_eq!(main_target(&running), original);
    assert_eq!(agent(&running, "main")["state"], "busy");
    assert_eq!(agent(&running, "main")["queue"][0]["held"], true);
    assert_eq!(lab.inputs(), ["wait"]);
    lab.mark("finish-wait");
    let editing = host.until(|s| {
        let main = agent(s, "main");
        main["state"] == "idle"
            && main_target(s)["turn_id"].is_null()
            && main["queue"][0]["held"] == true
            && main["messages"].as_array().unwrap().iter().any(|m| {
                m["role"] == "user" && m["id"] == steer["id"] && m["status"] == "steer_accepted"
            })
    });
    let held = &agent(&editing, "main")["queue"][0];
    assert_eq!(held["text"], "old");
    assert_eq!(host.accept(request), steer);
    assert_eq!(lab.inputs(), ["wait"]);
    stale_actions(&mut host, original);
    host.accept(
        json!({"op":"edit","target":main_target(&editing),"item_id":held["id"],"text":"revised"}),
    );
    let completed = host.idle();
    assert!(
        agent(&completed, "main")["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "assistant" && m["text"] == "Received: last")
    );
    assert_eq!(lab.inputs(), ["wait", "revised", "last"]);
    let trace = lab.events();
    let inputs: Vec<_> = trace.iter().filter(|e| e["event"] == "input").collect();
    assert_eq!(inputs[0]["turn"], original["turn_id"]);
    assert!(
        inputs
            .iter()
            .all(|e| e["session"] == original["session_id"])
    );
    assert_ne!(inputs[0]["turn"], inputs[1]["turn"]);
    let actions: Vec<_> = trace
        .iter()
        .filter_map(|e| e["event"].as_str())
        .filter(|name| {
            matches!(
                *name,
                "turn/interrupt" | "input" | "terminal" | "turn/steer"
            )
        })
        .collect();
    assert_eq!(
        actions,
        [
            "input",
            "turn/steer",
            "terminal",
            "input",
            "terminal",
            "input",
            "terminal"
        ]
    );
    assert!(
        trace
            .iter()
            .any(|e| e["turn"] == original["turn_id"] && e["data"] == "completed")
    );
    host.quit();
    lab.no_children();
}

fn steer_status(snapshot: &Value, receipt: &Value, status: &str) -> bool {
    agent(snapshot, "main")["messages"]
        .as_array()
        .unwrap()
        .iter()
        .any(|m| m["role"] == "user" && m["id"] == receipt["id"] && m["status"] == status)
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn steer_rejection_and_lost_reply_never_interrupt_or_retry_as_a_new_turn() {
    for (flag, active, settled) in [
        ("lose-steer-reply", "steer_submitted", "steer_unconfirmed"),
        ("reject-steer", "steer_rejected", "steer_rejected"),
    ] {
        let lab = Lab::new();
        lab.mark(flag);
        let mut host = lab.connected();
        host.queue("wait");
        let running = host.busy();
        let target = main_target(&running);
        let request =
            json!({"id":"once", "target":target, "op":"send","mode":"steer","text":"guidance"});
        let receipt = host.accept(request.clone());
        let unchanged = host.until(|s| steer_status(s, &receipt, active));
        assert_eq!(target, main_target(&unchanged));
        assert_eq!(agent(&unchanged, "main")["queue"], json!([]));
        lab.mark("finish-wait");
        let ended = host.idle();
        assert!(steer_status(&ended, &receipt, settled));
        assert_eq!(host.accept(request), receipt);
        host.reject(json!({"op":"send","target":target,"mode":"steer","text":"late"}));
        host.reject(json!({"op":"send","target":main_target(&ended),"mode":"steer","text":"idle"}));
        let inspection = host.main(json!({"op":"inspect_send","request_id":"once"}));
        assert_eq!(
            inspection["submission_state"],
            if settled == "steer_rejected" {
                "settled"
            } else {
                "uncertain"
            }
        );
        host.quit();
        lab.no_children();
        assert_eq!(lab.inputs(), ["wait"]);
        let events = lab.events();
        assert_eq!(
            events.iter().filter(|e| e["event"] == "turn/steer").count(),
            1
        );
        assert!(!events.iter().any(|e| e["event"] == "turn/interrupt"));
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn crash_after_steer_submission_keeps_guidance_unconfirmed_without_replay() {
    let lab = Lab::new();
    lab.mark("lose-steer-reply");
    let mut host = lab.connected();
    host.queue("wait");
    let active = host.busy();
    let request = json!({"id":"guidance", "op":"send", "mode":"steer", "target":main_target(&active), "text":"look here"});
    let receipt = host.accept(request.clone());
    host.until(|s| {
        steer_status(s, &receipt, "steer_submitted")
            && lab.events().iter().any(|e| e["event"] == "turn/steer")
    });
    host.queue("keep me");
    host.child.kill().unwrap();
    assert!(!host.exit().success());
    lab.no_children();
    let mut next = lab.launch();
    let recovered = next.read("hello");
    let main = agent(&recovered, "main");
    assert_ne!(main["can_steer"], true);
    assert_eq!(main["state"], "uncertain");
    assert_eq!(main["queue"].as_array().unwrap().len(), 1);
    assert_eq!(main["queue"][0]["text"], "keep me");
    assert!(steer_status(&recovered, &receipt, "steer_unconfirmed"));
    assert_eq!(next.accept(request), receipt);
    let inspected = next.main(json!({"op":"inspect_send","request_id":"guidance"}));
    assert_eq!(inspected["submission_state"], "uncertain");
    next.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["wait"]);
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "turn/steer")
            .count(),
        1
    );
}

fn assert_descendants(snapshot: &Value, original: &Value) {
    for id in ["scope", "leaf"] {
        let child = agent(snapshot, id);
        assert_eq!(child["state"], "busy");
        assert_eq!(child["target"], agent(original, id)["target"]);
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn stopping_and_steering_main_leave_nested_children_running_until_their_own_outcome() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("delegate");
    let active = host.until(|s| {
        ["main", "scope", "leaf"].iter().all(|task| {
            find(s, task)
                .is_some_and(|a| a["state"] == "busy" && a["target"]["turn_id"].is_string())
        })
    });
    let scope = agent(&active, "scope");
    let leaf = agent(&active, "leaf");
    assert_eq!(scope["parent_id"], main_target(&active)["conversation_id"]);
    assert_eq!(leaf["parent_id"], scope["target"]["conversation_id"]);
    assert_ne!(leaf["target"]["home_id"], scope["target"]["home_id"]);
    assert_eq!(lab.inputs(), ["delegate", "coordinate", "investigate"]);
    host.main(json!({"op":"stop"}));
    let stopped = host.until(|s| {
        agent(s, "main")["paused"] == true
            && main_target(s)["turn_id"].is_null()
            && agent(s, "main")["state"] != "stopping"
    });
    assert_descendants(&stopped, &active);
    assert_ne!(agent(&stopped, "main")["can_resume_chat"], true);
    assert_eq!(lab.inputs().len(), 3, "Stop submitted a turn");
    host.main(json!({"op":"resume"}));
    host.queue("wait");
    let waiting = host.busy();
    assert_descendants(&waiting, &active);
    assert_eq!(
        main_target(&waiting)["session_id"],
        main_target(&active)["session_id"]
    );
    assert_ne!(
        main_target(&waiting)["turn_id"],
        main_target(&active)["turn_id"]
    );
    let steer = host.main(json!({"op":"send","mode":"steer","text":"new guidance"}));
    let guided = host.until(|s| steer_status(s, &steer, "steer_accepted"));
    assert_eq!(main_target(&guided), main_target(&waiting));
    assert_descendants(&guided, &active);
    lab.mark("finish-wait");
    let completed = host.idle();
    assert_descendants(&completed, &active);
    // The steer updates "wait" in place. Only turn/start records an input.
    let before_outcome = ["delegate", "coordinate", "investigate", "wait"];
    assert_eq!(lab.inputs(), before_outcome);
    let events = lab.events();
    let interrupted: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "turn/interrupt")
        .map(|e| &e["turn"])
        .collect();
    assert_eq!(interrupted, [&main_target(&active)["turn_id"]]);
    let steered: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "turn/steer")
        .map(|e| &e["turn"])
        .collect();
    assert_eq!(steered, [&main_target(&waiting)["turn_id"]]);
    lab.mark("finish-leaf");
    let outcome = host.until(|s| {
        agent(s, "leaf")["state"] == "completed"
            && agent(s, "scope")["queue"][0]["text"]
                .as_str()
                .is_some_and(|t| t.contains("Research complete"))
    });
    let evidence = &outcome["evidence"][0];
    assert_eq!(evidence["verified"], true);
    assert_eq!(
        evidence["target"]["conversation_id"],
        leaf["target"]["conversation_id"]
    );
    let report=host.ask(json!({"op":"read_evidence","target":agent(&outcome,"leaf")["target"],"evidence_id":evidence["id"]}));
    assert_eq!(report["type"], "artifact");
    assert_eq!(report["truncated"], false);
    assert_eq!(
        report["text"], "Research complete\n\nVerified leaf report",
        "{report}"
    );
    let busy = agent(&outcome, "scope");
    assert_eq!(busy["state"], "busy");
    assert_eq!(busy["target"], scope["target"]);
    assert_eq!(busy["queue"].as_array().unwrap().len(), 1);
    let notice = busy["queue"][0]["text"].as_str().unwrap();
    assert_eq!(
        lab.inputs(),
        before_outcome,
        "outcome injected into a busy coordinator"
    );
    lab.mark("finish-scope");
    let settled = host.until(|s| {
        let coordinator = agent(s, "scope");
        coordinator["state"] == "idle" && coordinator["queue"] == json!([])
    });
    assert_eq!(agent(&settled, "leaf")["state"], "completed");
    assert_eq!(agent(&settled, "main")["queue"], json!([]));
    let mut expected = before_outcome.to_vec();
    expected.push(notice);
    assert_eq!(
        lab.inputs(),
        expected,
        "expected one delivery of the queued outcome"
    );
    let events = lab.events();
    let delivered = events.iter().rfind(|e| e["event"] == "input").unwrap();
    assert_eq!(delivered["session"], scope["target"]["session_id"]);
    assert_ne!(delivered["turn"], scope["target"]["turn_id"]);
    host.quit();
    lab.no_children();
}

fn batch(text: &str) -> Value {
    json!({"op":"batch","items":[{"id":"leaf","name":"leaf","role":"researcher",
        "text":text,"provider":"codex","model":"fixture"}]})
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn failed_target_cannot_control_a_real_worker_reusing_its_short_name() {
    let first = Lab::new();
    let mut a = first.connected();
    a.main(batch("fail"));
    let failed = a.until(|s| find(s, "leaf").is_some_and(|agent| agent["state"] == "failed"));
    let old = &agent(&failed, "leaf")["target"];
    a.quit();
    first.no_children();

    let second = Lab::new();
    let mut b = second.connected();
    b.main(batch("wait"));
    let live = b.until(|s| find(s, "leaf").is_some_and(|agent| agent["state"] == "busy"));
    // Intentional negative control: the unsafe short-name resolver above
    // selects a live recipient for the failed attempt.
    let collision = &agent(&live, old["task_id"].as_str().unwrap())["target"];
    assert_ne!(old["home_id"], collision["home_id"]);
    stale_actions(&mut b, old);
    for field in [
        "home_id",
        "owner_id",
        "execution_id",
        "turn_id",
        "session_id",
        "attempt_id",
        "epoch",
        "generation",
        "revision",
    ] {
        let mut stale = collision.clone();
        stale[field] = match stale[field].as_u64() {
            Some(n) => json!(n + 1),
            None => json!("other"),
        };
        stale_actions(&mut b, &stale);
    }
    let current = b.read("snapshot");
    assert_eq!(agent(&current, "leaf")["target"], *collision);
    assert_eq!(agent(&current, "leaf")["state"], "busy");
    assert_eq!(second.inputs(), ["wait"]);
    assert!(
        !second
            .events()
            .iter()
            .any(|e| e["event"] == "turn/interrupt")
    );
    second.mark("finish-wait");
    b.until(|s| agent(s, "leaf")["state"] == "idle");
    b.quit();
    second.no_children();
}

fn project(lab: &Lab) -> PathBuf {
    // Linux worktree admission looks up lsof by name. Expose only the real
    // occupancy probe, never the runner's PATH or a simulated empty result.
    #[cfg(target_os = "linux")]
    if !lab.tool_dir().exists() {
        let lsof = std::path::Path::new("/usr/bin/lsof");
        assert!(lsof.is_file(), "project tests require /usr/bin/lsof");
        fs::DirBuilder::new()
            .mode(0o700)
            .create(lab.tool_dir())
            .unwrap();
        std::os::unix::fs::symlink(lsof, lab.tool_dir().join("lsof")).unwrap();
    }
    let path = lab.path.join("Sample");
    fs::create_dir(&path).unwrap();
    let git = |args: &[&str]| {
        let result = Command::new("git")
            .env_clear()
            .env("HOME", lab.path.join("home"))
            .env("PATH", "/usr/bin:/bin")
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .current_dir(&path)
            .args(args)
            .output()
            .unwrap();
        assert!(result.status.success(), "{result:?}");
    };
    git(&["init", "-b", "main"]);
    fs::write(path.join("file"), "initial").unwrap();
    git(&["add", "file"]);
    git(&[
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.invalid",
        "commit",
        "-m",
        "Initial",
    ]);
    fs::write(path.join("file"), "borrowed uncommitted changes").unwrap();
    path
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn permissions_require_a_current_writable_target_and_a_scoped_decision() {
    let lab = Lab::new();
    let path = project(&lab);
    let mut host = lab.connected();
    host.main(json!({"op":"settings","action":{"kind":"save_permissions","expected":"full_access","permission":"workspace_edit"}}));
    let before = host.read("snapshot");
    let fresh = sessions::create(&mut host, &before);
    assert_eq!(
        agent(&fresh, "main")["preferences"]["permission"],
        "read_only"
    );
    host.queue("permission");
    host.idle();
    let decisions = || {
        lab.events()
            .into_iter()
            .filter(|e| e["event"] == "permission")
            .map(|e| e["data"].clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(decisions(), [json!("decline")], "main cannot grant writes");
    host.main(json!({"op":"add_project","path":path}));
    let id = host.read("snapshot")["projects"][0]["id"].clone();
    assert!(id.is_string());
    for (index, allow) in [false, true].into_iter().enumerate() {
        let task = format!("writer-{index}");
        host.main(
            json!({"op":"batch","items":[{"id":task,"name":task,"role":"implementer",
            "text":"permission","project_id":id,"provider":"codex","model":"fixture"}]}),
        );
        let waiting = host.until(|s| {
            let writer = agent(s, &task);
            assert_ne!(
                writer["state"], "failed",
                "writer failed before permission: {writer}"
            );
            s["questions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|q| q["kind"] == "permission" && q["target"]["task_id"] == task)
        });
        let question = waiting["questions"]
            .as_array()
            .unwrap()
            .iter()
            .find(|q| q["target"]["task_id"] == task)
            .unwrap();
        let target = &agent(&waiting, &task)["target"];
        assert_eq!(&question["target"], target);
        assert!(question["text"].as_str().unwrap().contains("echo fixture"));
        host.reject(json!({"op":"decide","question_id":question["id"],"target":main_target(&waiting),"allow":true}));
        host.reject(
            json!({"op":"answer","question_id":question["id"],"target":target,"text":"yes"}),
        );
        assert_eq!(decisions().len(), index + 1);
        let decision =
            json!({"op":"decide","question_id":question["id"],"target":target,"allow":allow});
        host.accept(decision.clone());
        host.until(|s| agent(s, &task)["state"] == "idle");
        host.reject(decision);
    }
    assert_eq!(
        decisions(),
        [json!("decline"), json!("decline"), json!("accept")]
    );
    host.quit();
    lab.no_children();
    assert_eq!(
        fs::read_to_string(path.join("file")).unwrap(),
        "borrowed uncommitted changes"
    );
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn external_provider_loss_during_a_held_edit_fences_recovery_without_replay() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("wait");
    host.busy();
    host.queue("keep this edit");
    let pending = host.read("snapshot");
    host.main(json!({"op":"hold","item_id":agent(&pending,"main")["queue"][0]["id"]}));
    // Simulate an external package manager unlinking the current generation.
    // Move only our own imported fixture, leaving its live process alone.
    let exe = lab
        .path
        .join("Workspace/artifacts/providers/codex")
        .read_dir()
        .unwrap()
        .map(|entry| entry.unwrap().path().join("bin/codex"))
        .find(|p| p.is_file())
        .unwrap();
    fs::rename(exe, lab.controls.join("removed")).unwrap();
    host.main(json!({"op":"update","action":{"kind":"recheck"}}));
    let running = host.read("snapshot");
    assert_eq!(agent(&running, "main")["state"], "busy");
    let status =
        host.ask(json!({"op":"update","target":main_target(&running),"action":{"kind":"status"}}));
    assert_eq!(status["type"], "settings");
    let entry = status["value"]["components"]
        .as_array()
        .unwrap()
        .iter()
        .find(|c| c["component"] == "codex")
        .unwrap();
    assert!(
        entry["reason"].is_string() && entry["can_recover"] == false,
        "{entry}"
    );
    assert_eq!(entry["state"], "blocked");
    assert!(entry["expected"].is_string());
    let refusal=host.reject(json!({"op":"update","target":main_target(&running),"action":{"kind":"recover","component":"codex","expected":entry["expected"]}}));
    assert_ne!(refusal["code"], "invalid_request");
    assert!(!lab.events().iter().any(|e| e["event"] == "turn/interrupt"));
    host.main(json!({"op":"stop"}));
    let stopped =
        host.until(|s| agent(s, "main")["paused"] == true && main_target(s)["turn_id"].is_null());
    let trace = lab.events();
    let matching: Vec<_> = trace
        .iter()
        .filter(|event| {
            event["turn"] == main_target(&running)["turn_id"]
                && event["session"] == main_target(&running)["session_id"]
                && matches!(event["event"].as_str(), Some("turn/interrupt" | "terminal"))
        })
        .collect();
    assert_eq!(matching.len(), 2);
    assert_eq!(matching[0]["event"], "turn/interrupt");
    assert_eq!(matching[1]["data"], "interrupted");
    assert_eq!(agent(&stopped, "main")["queue"][0]["held"], true);
    host.quit();
    lab.no_children();
    let mut next = lab.launch();
    let fresh = next.read("hello");
    assert_ne!(codex(&fresh)["state"], "connected");
    assert_eq!(agent(&fresh, "main")["queue"][0]["held"], true);
    assert_eq!(agent(&fresh, "main")["queue"][0]["text"], "keep this edit");
    assert_eq!(lab.inputs(), ["wait"]);
    next.quit();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn unread_provider_queue_page_prevents_even_loading_the_saved_thread() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.queue("first");
    host.idle();
    let before = lab
        .events()
        .iter()
        .filter(|e| e["event"] == "thread/queue/list")
        .count();
    lab.mark("foreign-queue");
    host.queue("do not replay");
    let blocked = host.until(|s| agent(s, "main")["paused"] == true);
    let row = agent(&blocked, "main");
    assert_eq!(row["queue"][0]["text"], "do not replay");
    assert!(row["reason"].is_string());
    let trace = lab.events();
    assert!(
        trace
            .iter()
            .filter(|e| e["event"] == "thread/queue/list")
            .count()
            > before
    );
    assert!(!trace.iter().any(|e| e["event"] == "thread/resume"));
    assert_eq!(lab.inputs(), ["first"]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn restart_keeps_a_question_and_routes_one_correlated_answer() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(batch("question"));
    let pending = host.until(|s| {
        s["questions"][0]["status"] == "pending" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    let question = &pending["questions"][0];
    assert_eq!(question["kind"], "question");
    assert_eq!(question["choices"], json!(["Monday", "Tuesday"]));
    host.quit();
    lab.no_children();
    let mut next = lab.launch();
    let hello = next.read("hello");
    let latest = &hello["questions"][0];
    assert_eq!(latest["id"], question["id"]);
    assert_eq!(latest["choices"], question["choices"]);
    assert_eq!(latest["status"], "pending");
    assert_ne!(latest["target"]["owner_id"], question["target"]["owner_id"]);
    for wrong in [&question["target"], main_target(&hello)] {
        next.reject(
            json!({"op":"answer","target":wrong,"question_id":question["id"],"text":"stale"}),
        );
    }
    let answer = json!({"op":"answer","id":"answer-once","target":latest["target"],
        "question_id":latest["id"],"text":"Monday"});
    let accepted = next.accept(answer.clone());
    let replied = next.until(|s| {
        s["questions"][0]["status"] == "answered" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    assert_eq!(next.accept(answer), accepted);
    next.reject(
        json!({"op":"answer","target":agent(&replied,"leaf")["target"],
        "question_id":latest["id"],"text":"another answer"}),
    );
    assert_eq!(lab.inputs().len(), 2);
    assert!(lab.inputs()[1].ends_with("Monday"));
    let events = lab.events();
    let sent: Vec<_> = events.iter().filter(|e| e["event"] == "input").collect();
    assert_eq!(sent[0]["session"], sent[1]["session"]);
    assert_ne!(sent[0]["turn"], sent[1]["turn"]);
    next.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn inbox_updates_stay_with_the_same_decision_source_without_extra_turns() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(batch("progress-then-question"));
    let pending = host.until(|s| {
        s["questions"][0]["status"] == "pending" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    let question = &pending["questions"][0];
    assert_eq!(question["choices"], json!(["Monday", "Tuesday"]));
    let reply = host.ask(json!({"op":"read_events","target":main_target(&pending),"scoped":false}));
    assert_eq!(reply["type"], "events", "{reply}");
    let page = &reply["page"];
    assert_eq!(page["counts"]["questions"], 1);
    assert_eq!(page["counts"]["approvals"], 0);
    let rows: Vec<_> = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|e| e["kind"] == "progress")
        .collect();
    assert_eq!(rows.len(), 2);
    assert_ne!(rows[0]["id"], rows[1]["id"]);
    assert_eq!(rows[0]["origin"], rows[1]["origin"]);
    assert_eq!(rows[0]["target"], question["target"]);
    assert_eq!(rows[0]["text"], "Checked release calendar");
    assert_eq!(rows[1]["text"], "Checked dependencies");
    assert_eq!(lab.inputs(), ["progress-then-question"]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn fresh_nested_defaults_and_a_single_wake_after_verification() {
    let lab = Lab::new();
    for marker in ["omit-defaults", "hold-leaf-after-done", "deliver-leaf"] {
        lab.mark(marker);
    }
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex"}));
    host.until(|s| codex(s)["state"] == "connected");
    host.queue("delegate");
    let active = host.until(|s| find(s, "leaf").is_some_and(|a| a["state"] == "busy"));
    for task in ["scope", "leaf"] {
        let a = agent(&active, task);
        assert_eq!(a["provider"], "codex");
        assert_eq!(a["requested_model"], "fixture");
        assert_eq!(a["actual_model"], "fixture");
    }
    let events = lab.events();
    let delegates: Vec<_> = events.iter().filter(|e| e["event"] == "delegate").collect();
    assert_eq!(delegates.len(), 2);
    for e in delegates {
        assert!(e["data"].get("provider").is_none() && e["data"].get("model").is_none());
    }
    lab.mark("finish-scope");
    host.until(|s| agent(s, "scope")["state"] == "idle");
    lab.mark("finish-leaf");
    let pending = host.until(|_| lab.events().iter().any(|e| e["event"] == "leaf-held"));
    assert_eq!(agent(&pending, "leaf")["state"], "busy");
    assert_eq!(agent(&pending, "scope")["state"], "idle");
    assert_eq!(agent(&pending, "scope")["queue"], json!([]));
    assert_eq!(lab.inputs(), ["delegate", "coordinate", "investigate"]);
    lab.mark("settle-leaf");
    let settled = host.until(|s| {
        agent(s, "leaf")["state"] == "completed"
            && agent(s, "scope")["state"] == "idle"
            && lab.events().iter().any(|e| e["event"] == "delivery")
    });
    assert_eq!(agent(&settled, "scope")["queue"], json!([]));
    assert_eq!(lab.inputs().len(), 4);
    assert!(lab.inputs()[3].contains("Research complete"));
    let deliveries: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "delivery")
        .map(|e| e["data"].clone())
        .collect();
    assert_eq!(deliveries, [json!(true)]);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn verified_command_denial_pauses_worker_and_informs_parent_without_a_turn() {
    let lab = Lab::new();
    let path = project(&lab);
    let mut host = lab.connected();
    host.main(json!({"op":"add_project","path":path}));
    let id = host.read("snapshot")["projects"][0]["id"].clone();
    host.main(
        json!({"op":"batch","items":[{"id":"writer","name":"Writer","role":"implementer",
        "text":"cancel-permission","project_id":id,"provider":"codex","model":"fixture"}]}),
    );
    let waiting = host.until(|s| s["questions"][0]["kind"] == "permission");
    let q = &waiting["questions"][0];
    let target = &q["target"];
    assert_eq!(target, &agent(&waiting, "writer")["target"]);
    host.accept(json!({"op":"send","mode":"queue","target":target,"text":"queued draft"}));
    let decision = json!({"op":"decide","question_id":q["id"],"target":target,"allow":false});
    host.accept(decision.clone());
    let stopped = host.until(|s| agent(s, "writer")["state"] == "interrupted");
    host.reject(decision);
    lab.no_children();
    host.quit();
    let mut next = lab.launch();
    let recovered = next.read("hello");
    for snapshot in [&stopped, &recovered] {
        let worker = agent(snapshot, "writer");
        assert_eq!(worker["state"], "interrupted");
        assert_eq!(
            worker["reason"],
            "Command denied. Codex ended the turn without running it."
        );
        assert_eq!(worker["paused"], true);
        assert_eq!(worker["queue"].as_array().unwrap().len(), 1);
        assert_eq!(worker["queue"][0]["text"], "queued draft");
        assert_eq!(worker["target"]["session_id"], target["session_id"]);
        assert!(worker["target"]["turn_id"].is_null());
        assert_eq!(snapshot["questions"], json!([]));
        let parent = agent(snapshot, "main");
        assert_eq!(parent["state"], "idle");
        assert_eq!(parent["queue"], json!([]));
        assert_eq!(parent["messages"].as_array().unwrap().iter().filter(|m|
            m["role"] == "system" && m["status"] == "interrupted" &&
            m["text"] == "Command denied for Writer. Codex ended the turn without running it. The queue is paused."
        ).count(), 1);
    }
    let slots = next.ask(json!({"op":"settings","target":main_target(&recovered),
        "action":{"kind":"concurrency"}}));
    assert_eq!(slots["value"]["active"], 0);
    let page =
        next.ask(json!({"op":"read_events","target":main_target(&recovered),"scoped":false}));
    assert!(
        page["page"]["events"]
            .as_array()
            .unwrap()
            .iter()
            .any(|e| e["status"] == "interrupted"
                && e["origin"] == *target
                && e["text"] == agent(&recovered, "writer")["reason"])
    );
    next.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["cancel-permission"]);
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "permission")
            .map(|e| e["data"].clone())
            .collect::<Vec<_>>(),
        [json!("cancel")]
    );
}

#[path = "controlled/model_choices.rs"]
mod model_choices;

#[path = "controlled/enterprise.rs"]
mod enterprise;
