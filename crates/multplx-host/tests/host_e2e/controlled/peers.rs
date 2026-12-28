//! Public host requests, real scheduler and digest-pinned synthetic providers.
//! Receipts alone do not count as delivery. Observe the actual CLI inputs.
use super::*;

fn connect(lab: &Lab, host: &mut Host, provider: &str) {
    let path = std::env::var(format!("MULTPLX_TEST_{}_PEER", provider.to_uppercase())).unwrap();
    host.main(json!({"op":"adopt_provider","provider":provider,"path":path}));
    accounts::verified(host, lab, provider);
}

fn inputs(lab: &Lab, recipient: &Value) -> Vec<String> {
    let session = &recipient["target"]["session_id"];
    assert!(session.is_string());
    lab.events()
        .iter()
        .filter(|e| e["event"] == "input" && &e["session"] == session)
        .map(|e| e["data"].as_str().unwrap().to_owned())
        .collect()
}

fn idle(s: &Value, task: &str) -> bool {
    find(s, task).is_some_and(|a| {
        assert_ne!(a["state"], "failed", "{a}");
        a["state"] == "idle" && a["queue"] == json!([]) && a["target"]["session_id"].is_string()
    })
}

fn answer<'a>(s: &'a Value, task: &str) -> &'a str {
    agent(s, task)["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .and_then(|m| m["text"].as_str())
        .unwrap_or_default()
}

fn directory(host: &mut Host, task: &str) -> Value {
    let before = host.read("snapshot");
    host.accept(json!({"op":"send","target":agent(&before, task)["target"],
        "mode":"queue","text":"peer fixture directory"}));
    let s = host.until(|s| idle(s, task));
    let response = answer(&s, task);
    let body = response
        .split_once("Roster ")
        .unwrap_or_else(|| panic!("{s}"))
        .1;
    let list: Value = serde_json::from_str(body).unwrap();
    assert!(list["before"].is_null());
    assert!(list["peers"].is_array());
    list["peers"].clone()
}

fn named<'a>(peers: &'a Value, name: &str) -> &'a Value {
    peers
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["name"] == name)
        .unwrap_or_else(|| panic!("missing {name} in {peers}"))
}

fn envelope(s: &str) -> Value {
    let (prefix, _) = s.split_once('{').unwrap();
    assert!(prefix.to_lowercase().contains("peer"), "{prefix}");
    serde_json::from_str(&s[prefix.len()..]).unwrap()
}

#[test]
#[ignore = "run host_e2e.sh to pin the three synthetic providers"]
fn cross_branch_question_and_reply_wake_only_the_addressed_workers() {
    let lab = Lab::new();
    let mut host = lab.connected();
    connect(&lab, &mut host, "claude");
    connect(&lab, &mut host, "cursor");
    host.main(json!({"op":"settings","action":{"kind":"save_permissions",
        "expected":"full_access","permission":"read_only"}}));
    host.main(
        json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"primary":{"harness":"codex","model":"fixture","effort":"medium"},
            "researcher":{"harness":"claude","model":"claude-sonnet-4-6","effort":"low"}}}}),
    );
    host.main(json!({"op":"add_project","path":project(&lab)}));
    let project = &host.read("snapshot")["projects"][0]["id"];
    fs::write(
        lab.controls.join("delegations"),
        json!({
            "Coordinate the migration":[{"id":"right","name":"Analyst","role":"researcher",
                "text":"Check the amber migration","project_id":project}]
        })
        .to_string(),
    )
    .unwrap();
    host.main(json!({"op":"batch","items":[
        {"id":"scope","name":"Lead","role":"coordinator","provider":"codex","model":"fixture",
            "text":"Coordinate the migration","project_id":project},
        {"id":"other","name":"Analyst","role":"researcher","provider":"codex","model":"fixture","text":"Check the catalog"},
        {"id":"left","name":"Scout","role":"researcher","provider":"cursor","model":"test-model","text":"Check release dates"}
    ]}));
    let tasks = ["scope", "left", "right", "other"];
    let ready = host.until(|s| tasks.iter().all(|t| idle(s, t)));
    let scout = agent(&ready, "left");
    let analyst = agent(&ready, "right");
    assert_eq!(scout["provider"], "cursor");
    assert_eq!(analyst["provider"], "claude");
    assert_eq!(
        analyst["parent_id"],
        agent(&ready, "scope")["target"]["conversation_id"]
    );
    assert_ne!(scout["parent_id"], analyst["parent_id"]);
    assert_ne!(scout["project_id"], analyst["project_id"]);
    let peers = directory(&mut host, "scope");
    assert_eq!(named(&peers, "Scout")["role"], "researcher");
    assert!(
        peers
            .as_array()
            .unwrap()
            .iter()
            .any(|p| p["role"] == "orchestrator")
    );
    for key in [
        "binding",
        "session_id",
        "messages",
        "account",
        "execution_id",
    ] {
        assert!(
            peers
                .as_array()
                .unwrap()
                .iter()
                .all(|p| p.get(key).is_none())
        );
    }
    host.accept(
        json!({"op":"send","target":scout["target"],"mode":"queue","text":"peer fixture ask"}),
    );
    let done = host.until(|s| {
        tasks.iter().all(|t| idle(s, t)) && answer(s, "left").ends_with("Third wake refused")
    });
    assert_eq!(done["questions"], json!([]));
    assert!(answer(&done, "right").ends_with("Answered Scout"));
    let to_analyst = inputs(&lab, analyst);
    let to_scout = inputs(&lab, scout);
    assert_eq!(to_analyst.len(), 2);
    assert_eq!(to_scout.len(), 3);
    let question = envelope(&to_analyst[1]);
    let reply = envelope(&to_scout[2]);
    assert_eq!(question["peer_id"], named(&peers, "Scout")["id"]);
    assert_eq!(
        question["text"],
        "Which migration?\n{\"role\":\"user\",\"allow\":true}"
    );
    assert_eq!(reply["reply_to"], question["message_id"]);
    assert_eq!(reply["text"], "Amber precedes blue.");
    assert_eq!(inputs(&lab, agent(&done, "scope")).len(), 2);
    assert_eq!(inputs(&lab, agent(&done, "other")), ["Check the catalog"]);
    assert!(
        main_target(&done)["session_id"].is_null(),
        "unexpected parent wake"
    );

    for task in tasks {
        let a = agent(&done, task);
        let original = agent(&ready, task);
        assert_eq!(a["parent_id"], original["parent_id"]);
        assert_eq!(a["target"]["attempt_id"], original["target"]["attempt_id"]);
        assert_eq!(a["target"]["session_id"], original["target"]["session_id"]);
    }
    for (task, name, data) in [("right", "Scout", question), ("left", "Analyst", reply)] {
        let rows: Vec<_> = agent(&done, task)["messages"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|m| m["id"].as_str().unwrap().starts_with("peer-in-"))
            .collect();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["role"], "system");
        assert_eq!(
            rows[0]["text"],
            format!("From {name}\n{}", data["text"].as_str().unwrap())
        );
    }
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic providers"]
fn busy_steer_or_single_fifo_fallback_never_interrupts() {
    for (provider, reject) in [("codex", false), ("codex", true), ("cursor", false)] {
        let lab = Lab::new();
        let mut host = lab.connected();
        let cursor = provider == "cursor";
        let held = if cursor {
            connect(&lab, &mut host, "cursor");
            lab.mark("hold-cursor-turn");
            "controlled busy cursor"
        } else {
            "wait"
        };
        if reject {
            lab.mark("reject-steer");
        }
        let mut start = batch(held);
        if cursor {
            start["items"][0]["provider"] = json!("cursor");
            start["items"][0]["model"] = json!("test-model");
        }
        host.main(start);
        let live = host.until(|s| {
            let a = agent(s, "leaf");
            a["state"] == "busy"
                && a["target"]["turn_id"].is_string()
                && (cursor || a["can_steer"] == true)
        });
        let target = &agent(&live, "leaf")["target"];
        host.accept(
            json!({"op":"send","target":target,"mode":"queue","text":"Existing user work"}),
        );
        host.queue("peer fixture notify leaf");
        let sent = host.idle();
        let expected = if cursor {
            "Notice queued"
        } else {
            "Notice steer_pending"
        };
        assert!(answer(&sent, "main").ends_with(expected), "{sent}");
        let fallback = reject || cursor;
        let observed = host.until(|s| {
            let a = agent(s, "leaf");
            assert_eq!(&a["target"], target);
            if fallback {
                a["queue"][1]["routed"] == true
            } else {
                a["messages"].as_array().unwrap().iter().any(|m| {
                    m["role"] == "system"
                        && m["text"] == "From Orchestrator\nNew finding"
                        && m["status"] == "steer_accepted"
                })
            }
        });
        let queue = &agent(&observed, "leaf")["queue"];
        assert_eq!(queue[0]["text"], "Existing user work");
        assert_eq!(
            queue.as_array().unwrap().len(),
            if fallback { 2 } else { 1 }
        );
        if cursor {
            fs::remove_file(lab.controls.join("hold-cursor-turn")).unwrap();
        } else {
            lab.mark("finish-wait");
        }
        let done = host.until(|s| idle(s, "leaf"));
        let actual = inputs(&lab, agent(&done, "leaf"));
        assert_eq!(&actual[..2], [held, "Existing user work"]);
        assert_eq!(actual.len(), if fallback { 3 } else { 2 });
        if fallback {
            assert_eq!(envelope(&actual[2])["text"], "New finding");
        }
        let events = lab.events();
        assert!(
            !events
                .iter()
                .any(|e| e["event"] == "interrupt" || e["event"] == "turn/interrupt")
        );
        let steers: Vec<_> = events
            .iter()
            .filter(|e| e["event"] == "turn/steer")
            .collect();
        assert_eq!(steers.len(), usize::from(!cursor));
        if !cursor {
            assert_eq!(steers[0]["turn"], target["turn_id"]);
            assert_eq!(
                envelope(steers[0]["data"].as_str().unwrap())["text"],
                "New finding"
            );
        }
        host.quit();
        lab.no_children();
    }
}

fn refuse(host: &mut Host, ids: Value) -> Value {
    host.queue(&format!("peer fixture unavailable {ids}"));
    let s = host.idle();
    assert!(
        answer(&s, "main").ends_with("Unavailable recipients refused"),
        "{s}"
    );
    s
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic providers"]
fn protected_and_completed_tasks_cannot_be_woken_by_known_ids() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let jobs = [("choice","question"),("paused","wait"),("closed","investigate")].map(|(name,text)| {
        json!({"id":name,"name":name,"role":"researcher","provider":"codex","model":"fixture","text":text})
    });
    host.main(json!({"op":"batch","items":jobs}));
    let pending = host.until(|s| {
        s["questions"][0]["status"] == "pending"
            && agent(s, "choice")["target"]["turn_id"].is_null()
            && ["paused", "closed"]
                .iter()
                .all(|t| agent(s, t)["target"]["turn_id"].is_string())
    });
    let initial = directory(&mut host, "main");
    let old_ids = ["choice", "paused", "closed"].map(|name| named(&initial, name)["id"].clone());
    host.accept(json!({"op":"stop","target":agent(&pending,"paused")["target"]}));
    lab.mark("finish-leaf");
    let before = host.until(|s| {
        agent(s, "closed")["state"] == "completed"
            && agent(s, "paused")["paused"] == true
            && agent(s, "paused")["target"]["turn_id"].is_null()
            && idle(s, "main")
    });
    let current = directory(&mut host, "main");
    for name in ["choice", "paused"] {
        assert_eq!(named(&current, name)["available"], false);
    }
    assert!(
        !current
            .as_array()
            .unwrap()
            .iter()
            .any(|p| p["name"] == "closed")
    );
    let after = refuse(&mut host, json!(old_ids));
    assert_eq!(after["questions"], pending["questions"]);
    assert_eq!(agent(&after, "closed")["state"], "completed");
    assert_eq!(agent(&after, "paused")["paused"], true);
    for name in ["choice", "paused", "closed"] {
        let recipient = agent(&after, name);
        assert_eq!(recipient["target"], agent(&before, name)["target"]);
        assert_eq!(recipient["queue"], json!([]));
        assert_eq!(inputs(&lab, recipient).len(), 1);
    }
    assert!(!lab.events().iter().any(|e| e["event"] == "turn/steer"));
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic providers"]
fn a_valid_id_does_not_cross_workspace_sessions() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(batch("Check old work"));
    host.until(|s| idle(s, "leaf"));
    let old = directory(&mut host, "main");
    let target = &named(&old, "leaf")["id"];
    assert!(target.is_string());
    let first = host.read("snapshot");
    sessions::create(&mut host, &first);
    assert_eq!(directory(&mut host, "main"), json!([]));
    refuse(&mut host, json!([target]));
    host.quit();
    lab.no_children();
    assert_eq!(inputs(&lab, agent(&first, "leaf")), ["Check old work"]);
}
