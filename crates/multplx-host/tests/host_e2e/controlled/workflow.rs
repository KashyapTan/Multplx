//! Exercise the client wire through provider turns and authority changes.
use super::*;

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn identical_messages_keep_their_ids_through_removal_and_delivery() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.queue("wait");
    let busy = h.busy();
    let send = |id: &str| {
        json!({"op":"send","target":main_target(&busy),
        "mode":"queue","text":"identical","id":id})
    };
    for id in ["first", "discard", "second"] {
        assert_eq!(h.accept(send(id)), h.accept(send(id)));
    }
    let pending = h.read("snapshot");
    let queue = agent(&pending, "main")["queue"].as_array().unwrap();
    let ids = queue
        .iter()
        .map(|q| q["client_message_id"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(ids, ["first", "discard", "second"]);
    h.main(json!({"op":"delete","item_id":queue[1]["id"]}));
    for (id, status) in [
        ("first", "saved"),
        ("second", "saved"),
        ("discard", "removed"),
        ("late", "not_saved"),
    ] {
        let inspected = h.main(json!({"op":"inspect_send","request_id":id}));
        assert_eq!(inspected["status"], status);
        if status == "saved" {
            assert_eq!(inspected["submission_state"], "queued");
        } else {
            assert!(inspected["submission_state"].is_null());
        }
    }
    assert_eq!(h.reject(send("late"))["code"], "conflict");
    lab.mark("finish-wait");
    let done = h.idle();
    let delivered = agent(&done, "main")["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["role"] == "user" && r["text"] == "identical")
        .map(|r| r["id"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(delivered, ["first", "second"]);
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    h.read("hello");
    assert_eq!(h.reject(send("late"))["code"], "conflict");
    for id in delivered {
        let inspected = h.main(json!({"op":"inspect_send","request_id":id}));
        assert_eq!(inspected["status"], "saved");
        assert_eq!(inspected["submission_state"], "settled");
        h.accept(send(id));
    }
    h.quit();
    lab.no_children();
    assert_eq!(lab.inputs(), ["wait", "identical", "identical"]);
}

fn proposals(h: &mut Host, count: u64) -> Vec<Value> {
    let s = h.read("snapshot");
    assert_eq!(s["inbox_counts"]["approvals"], count);
    let reply = h.ask(
        json!({"op":"read_events","target":main_target(&s),"scoped":true,"category":"permission"}),
    );
    let page = &reply["page"];
    assert_eq!(page["counts"]["approvals"], count, "{reply}");
    let mut rows = page["events"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["kind"] == "application")
        .cloned()
        .collect::<Vec<_>>();
    assert_eq!(rows.len(), 2, "{page}");
    rows.sort_by_key(|r| {
        r["application_action"]["target_name"]
            .as_str()
            .unwrap()
            .to_owned()
    });
    for (row, name) in rows.iter().zip(["ledger-east", "ledger-west"]) {
        let action = &row["application_action"];
        assert_eq!(action["target_name"], name);
        assert_eq!(action["operation"], "add_mcp");
        assert_eq!(action["requester_id"], main_target(&s)["conversation_id"]);
        assert_eq!(action["actor"], agent(&s, "main")["name"]);
        assert!(action["id"].is_string() && action["created_at_ms"].is_u64());
        assert_eq!(row["correlation_id"], action["id"]);
        assert_eq!(row["actor_id"], action["requester_id"]);
        assert!(action["validation"].is_null(), "{row}");
        assert!(!row.to_string().contains("/usr/bin/false"));
        if row["status"] == "pending" {
            assert_eq!(row["target"], *main_target(&s));
        } else {
            assert!(row["target"].is_null() && action["decided_at_ms"].is_u64());
        }
    }
    assert_ne!(rows[0]["id"], rows[1]["id"]);
    rows
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn conversational_servers_keep_one_review_per_proposal_across_restart() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.queue("Review two servers.");
    h.idle();
    let pending = proposals(&mut h, 2);
    assert!(pending.iter().all(|r| r["status"] == "pending"));
    h.quit();
    lab.no_children();

    let mut h = lab.launch();
    h.read("hello");
    let reopened = proposals(&mut h, 2);
    for (i, allow) in [(1, false), (0, true)] {
        let request = json!({"op":"settings","id":format!("decide-{i}"),"target":reopened[i]["target"],
            "action":{"kind":"application","request":{"action":"decide","id":pending[i]["correlation_id"],"allow":allow}}});
        let receipt = h.accept(request.clone());
        assert_eq!(h.accept(request), receipt);
        let audit = proposals(&mut h, i as u64);
        assert_eq!(audit[i]["id"], pending[i]["id"]);
        assert_eq!(
            audit[i]["application_action"]["created_at_ms"],
            pending[i]["application_action"]["created_at_ms"]
        );
        if allow {
            assert!(
                matches!(audit[i]["status"].as_str(), Some("approved" | "applied")),
                "{}",
                audit[i]
            );
        } else {
            assert_eq!(audit[i]["status"], "denied");
        }
    }
    let inventory = extensions::read(&mut h, json!({"kind":"mcp"}));
    let rows = inventory["servers"].as_array().unwrap();
    assert!(!rows.iter().any(|s| s["name"] == "ledger-west"));
    let approved = rows
        .iter()
        .filter(|s| s["name"] == "ledger-east")
        .collect::<Vec<_>>();
    assert_eq!(approved.len(), 1);
    let row = approved[0];
    assert_eq!(row["managed"], true);
    assert_eq!(row["codexEnabled"], false);
    assert!(row["last_used_at"].is_null());
    h.main(json!({"op":"settings","action":{"kind":"remove_mcp","name":"ledger-east","revision":row["revision"]}}));
    let inventory = extensions::read(&mut h, json!({"kind":"mcp"}));
    assert!(
        inventory["servers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["name"] != "ledger-east")
    );
    proposals(&mut h, 0);
    assert_eq!(lab.inputs(), ["Review two servers."]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn cursor_starts_workers_with_other_runtime_markers_present() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "cursor");
    lab.mark("runtime-markers");
    let connected = accounts::verified(&mut h, &lab, "cursor");
    let select = accounts::select(&connected, "cursor");
    let model = select["model"].clone();
    assert_eq!(model, "gemini-fixture");
    h.accept(select);
    // Force the second launch to reverify the same package while the
    // first ACP process and its transient PID file are definitely live.
    let mut markers = Vec::new();
    for id in ["first", "second"] {
        h.main(
            json!({"op":"batch","items":[{"id":id,"name":id,"role":"researcher",
            "provider":"cursor","model":model,"text":"wait"}]}),
        );
        let busy = h.until(|s| {
            let a = agent(s, id);
            assert_ne!(a["state"], "failed", "{a}");
            a["state"] == "busy"
                && a["target"]["turn_id"].is_string()
                && lab
                    .events()
                    .iter()
                    .any(|e| e["event"] == "input" && e["session"] == a["target"]["session_id"])
        });
        let session = &agent(&busy, id)["target"]["session_id"];
        let trace = lab.events();
        let input = trace
            .iter()
            .find(|e| e["event"] == "input" && &e["session"] == session)
            .unwrap();
        let path = trace
            .iter()
            .find(|e| e["event"] == "marker" && e["pid"] == input["pid"])
            .unwrap();
        let marker = PathBuf::from(path["data"].as_str().unwrap());
        assert!(marker.starts_with(lab.path.join("Workspace/artifacts/providers/cursor")));
        markers.push(marker);
        for path in &markers {
            assert!(path.symlink_metadata().unwrap().is_file());
            assert_eq!(
                fs::read(path).unwrap(),
                b"cursor-agent|Fri Dec 25 10:11:12 2026"
            );
        }
    }
    assert_ne!(markers[0], markers[1]);
    assert_eq!(markers[0].parent(), markers[1].parent());
    let both = h.read("snapshot");
    for id in ["first", "second"] {
        let worker = agent(&both, id);
        assert_eq!(worker["state"], "busy");
        assert_ne!(worker["can_steer"], true);
        h.reject(json!({"op":"send","mode":"steer","target":worker["target"],"text":format!("finish {id}")}));
        assert_eq!(agent(&h.read("snapshot"), id)["target"], worker["target"]);
        assert_eq!(worker["can_interrupt_and_follow_up"], true);
        let request = json!({"id":format!("finish-{id}"),"op":"send","mode":"interrupt_and_follow_up","target":worker["target"],"text":format!("finish {id}")});
        let receipt = h.accept(request.clone());
        assert_eq!(h.accept(request), receipt);
        if id == "first" {
            let settled = h.until(|s| {
                agent(s, "first")["state"] == "idle" && agent(s, "first")["queue"] == json!([])
            });
            assert_eq!(
                agent(&settled, "second")["target"],
                agent(&both, "second")["target"]
            );
            assert_eq!(agent(&settled, "second")["state"], "busy");
        }
    }
    h.until(|s| {
        ["first", "second"].iter().all(|id| {
            let a = agent(s, id);
            a["state"] == "idle"
                && a["actual_model"] == model
                && a["target"]["session_id"] == agent(&both, id)["target"]["session_id"]
                && a["paused"] != true
                && a["queue"] == json!([])
                && a["messages"].as_array().unwrap().iter().any(|m| {
                    m["role"] == "assistant" && m["text"] == format!("Received: finish {id}")
                })
        })
    });
    h.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
    assert_eq!(
        lab.inputs().iter().filter(|input| *input == "wait").count(),
        2
    );
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn hidden_question_stays_actionable_and_retirement_requires_closeout() {
    let lab = Lab::new();
    let mut h = lab.connected();
    h.main(batch("progress-then-question"));
    let pending = h.until(|s| {
        s["questions"][0]["status"] == "pending" && agent(s, "leaf")["target"]["turn_id"].is_null()
    });
    let worker = agent(&pending, "leaf");
    let action = |op: &str| json!({"op":op,"target":worker["target"]});
    assert!(worker["retirement_blocker"].is_string());
    h.reject(action("retire"));
    h.reject(action("complete"));
    h.accept(action("hide_from_graph"));
    let hidden = h.read("snapshot");
    assert_eq!(agent(&hidden, "leaf")["graph_hidden"], true);
    assert_eq!(agent(&hidden, "leaf")["state"], worker["state"]);
    assert_eq!(hidden["questions"], pending["questions"]);
    let q = &hidden["questions"][0];
    h.accept(json!({"op":"answer","target":q["target"],"question_id":q["id"],"text":"Monday"}));
    let settled = h.until(|s| {
        let a = agent(s, "leaf");
        a["state"] == "idle" && a["queue"] == json!([]) && lab.inputs().len() == 2
    });
    let leaf = agent(&settled, "leaf");
    assert_eq!(leaf["graph_hidden"], true);
    let action = |op: &str| json!({"op":op,"target":leaf["target"]});
    h.accept(action("restore_to_graph"));
    assert_ne!(agent(&h.read("snapshot"), "leaf")["graph_hidden"], true);
    h.accept(action("archive"));
    assert_eq!(agent(&h.read("snapshot"), "leaf")["archived"], true);
    h.reject(action("retire"));
    h.accept(action("open"));
    h.accept(action("cancel"));
    let cancelled = h.read("snapshot");
    assert_eq!(agent(&cancelled, "leaf")["state"], "cancelled");
    h.reject(action("complete"));
    h.accept(action("retire"));
    h.reject(action("open"));
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    let restored = h.read("hello");
    let retired = agent(&restored, "leaf");
    assert_eq!(retired["state"], "retired");
    assert_eq!(retired["archived"], true);
    assert_eq!(retired["messages"], leaf["messages"]);
    h.reject(json!({"op":"resume","target":retired["target"]}));
    h.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 2);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn invalid_cursor_marker_holds_the_saved_input_across_restart_without_replaying_it() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "cursor");
    lab.mark("runtime-markers");
    let connected = accounts::verified(&mut h, &lab, "cursor");
    h.accept(accounts::select(&connected, "cursor"));
    h.queue("wait");
    h.until(|s| main_target(s)["turn_id"].is_string() && lab.inputs() == ["wait"]);
    h.queue("retain me");
    let pending = h.read("snapshot");
    let queued = &agent(&pending, "main")["queue"][0];
    assert_eq!(queued["text"], "retain me");

    let events = lab.events();
    let marker = events
        .iter()
        .rev()
        .find(|e| e["event"] == "marker")
        .unwrap();
    let bad = PathBuf::from(marker["data"].as_str().unwrap()).with_file_name("2147483647");
    assert!(bad.starts_with(lab.path.join("Workspace/artifacts/providers/cursor")));
    fs::write(&bad, b"invalid metadata").unwrap();
    h.main(json!({"op":"update","action":{"kind":"recheck"}}));
    let blocked = h.read("snapshot");
    let info = blocked["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == "cursor")
        .unwrap();
    assert_eq!(info["state"], "changed", "{info}");
    assert_eq!(info["execution_blocked"], true);
    assert_eq!(agent(&blocked, "main")["state"], "busy");
    h.main(json!({"op":"stop"}));
    h.until(|s| agent(s, "main")["paused"] == true && main_target(s)["turn_id"].is_null());
    h.quit();
    lab.no_children();

    let mut next = lab.launch();
    let restored = next.read("hello");
    let main = agent(&restored, "main");
    assert_eq!(main["paused"], true);
    assert_eq!(main["queue"].as_array().unwrap().len(), 1);
    assert_eq!(&main["queue"][0], queued);
    assert_eq!(fs::read(bad).unwrap(), b"invalid metadata");
    assert_eq!(lab.inputs(), ["wait"]);
    next.quit();
    lab.no_children();
}
