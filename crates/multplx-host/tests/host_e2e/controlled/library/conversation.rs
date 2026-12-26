//! Only the provider is scripted. The local server receives a real tool
//! call via the session bridge after each decision is durably accepted.
use super::*;

#[path = "../../../fixtures/reviewed_paths.rs"]
mod reviewed_paths;

fn allow_proposals(h: &mut Host) {
    let settings = read(h, json!({"kind":"application","request":{"action":"read"}}));
    assert_eq!(settings["values"]["application.worker_access"], true);
    assert_eq!(
        settings["values"]["application.worker_mcp_proposals"],
        false
    );
    h.main(
        json!({"op":"settings","action":{"kind":"application","request":{
        "action":"set","revision":settings["revision"],"values":{"application.worker_mcp_proposals":true}}}}),
    );
}

fn inventory_row(h: &mut Host, lab: &Lab, name: &str) -> Value {
    let library = saved(h);
    let entry = item(&library, name);
    let inventory = read(h, json!({"kind":"mcp"}));
    let rows = inventory["servers"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["name"] == name)
        .collect::<Vec<_>>();
    assert_eq!(rows.len(), 1);
    let row = rows[0];
    assert_eq!(row["origin"], "local");
    assert_eq!(row["id"], entry["id"]);
    assert_eq!(row["library_id"], entry["id"]);
    assert_eq!(row["revision"], entry["revision"]);
    assert_eq!(row["providers"], json!(["codex"]));
    assert_eq!(row["roles"], json!(["orchestrator"]));
    assert!(!inventory.to_string().contains(nonce(lab)));
    row.clone()
}

fn lookup(h: &mut Host, lab: &Lab, name: &str, script: &str, expected: &mut Vec<String>) {
    let approved = inventory_row(h, lab, name);
    assert!(approved["last_used_at"].is_null());
    assert_eq!(events(lab), *expected);
    h.queue(&format!("library lookup {name}"));
    answer(h, "main", &format!("{}-{script}/sample", nonce(lab)));
    expected.extend(
        ["start", "list", "start", "list", "call sample"].map(|event| format!("{script} {event}")),
    );
    assert_eq!(events(lab), *expected);
    let used = inventory_row(h, lab, name);
    assert_eq!(approved["id"], used["id"]);
    assert_eq!(approved["revision"], used["revision"]);
    assert_eq!(used["tools"], json!(["lookup"]));
    assert!(used["last_used_at"].is_u64());
}

fn assignment(row: &Value, enabled: bool) -> Value {
    json!({"id":row["library_id"],"revision":row["revision"],
        "providers":row["providers"],"roles":row["roles"],"enabled":enabled})
}

fn replace_and_review(h: &mut Host, lab: &Lab, expected: &mut Vec<String>) {
    // Preserve the name but change the actual executable argument and answer.
    let prior = inventory_row(h, lab, "alerts");
    let replacement = json!({"name":"alerts","command":"/usr/bin/python3",
        "args":[server(lab,"replacement")]});
    let mut action = json!({"kind":"library_preview_edit_local","id":prior["library_id"],
        "revision":prior["revision"],"server":replacement});
    let preview = read(h, action.clone());
    let candidate = item(&preview, "alerts");
    assert_eq!(candidate["id"], prior["library_id"]);
    assert_ne!(candidate["revision"], prior["revision"]);
    assert!(candidate["blocked"].is_null());
    action["kind"] = json!("library_edit_local");
    action["choice"] = assignment(&prior, false);
    action["choice"]["revision"] = candidate["revision"].clone();
    h.main(json!({"op":"settings","action":action}));

    // Neither an old edit nor a stale approval can authorize the new script.
    let target = main_target(&h.read("snapshot")).clone();
    h.reject(json!({"op":"settings","target":target,"action":action}));
    reject_apply(h, &[assignment(&prior, true)]);
    let edited = inventory_row(h, lab, "alerts");
    assert_eq!(edited["id"], prior["id"]);
    assert_ne!(edited["revision"], prior["revision"]);
    assert_eq!(edited["harnesses"][0]["status"], "disabled");
    assert!(edited["last_used_at"].is_null());
    super::inventory(h, "Inventory [] [metrics,tickets]");
    let review = read(
        h,
        json!({"kind":"library_read_local","id":edited["library_id"],
        "revision":edited["revision"]}),
    );
    assert_eq!(review["args"], replacement["args"]);
    assert_eq!(review["enabled"], false);
    assert_eq!(review["autostart"], false);
    assert_eq!(events(lab), *expected);
    apply(h, &[assignment(&edited, true)]);
    let renewed = inventory_row(h, lab, "alerts");
    assert_eq!(renewed["id"], prior["id"]);
    assert_ne!(renewed["revision"], edited["revision"]);
    lookup(h, lab, "alerts", "replacement", expected);
}

fn wait_for_proposal(h: &mut Host, lab: &Lab, task: &str, name: &str) -> Value {
    let start = Instant::now();
    loop {
        let s = h.read("snapshot");
        let actor = agent(&s, task);
        if answered(&s, task, "Approval requested") {
            return s;
        }
        // The queue also reports uncertainty between a normal terminal
        // event and verified exit. Fail early only on a lost transport.
        let disconnected = actor["reason"] == "The provider connection failed";
        if disconnected || start.elapsed() >= LIMIT {
            let log = lab.events();
            let same_session = |e: &&Value| e["session"] == actor["target"]["session_id"];
            let calls = log
                .iter()
                .filter(same_session)
                .filter(|e| e["event"] == "proposal-rpc")
                .map(|e| &e["data"])
                .collect::<Vec<_>>();
            let terminals = log
                .iter()
                .filter(same_session)
                .filter(|e| e["event"] == "terminal")
                .count();
            let approvals = &s["inbox_counts"]["approvals"];
            panic!(
                "Unsettled {task} proposal for {name}, disconnected={disconnected}. \
                 Preview (1) and invoke (2) results {calls:?}, {terminals} terminals, {approvals} approvals"
            );
        }
        thread::sleep(STEP);
    }
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn orchestrator_and_opted_in_worker_add_local_servers_via_inbox() {
    let lab = Lab::with_temp(reviewed_paths::tempdir());
    let mut h = lab.connected();
    allow_proposals(&mut h);
    let names = ["tickets", "alerts", "metrics"];
    let mut expected = vec![];
    for (name, task) in names.into_iter().zip(["main", "main", "leaf"]) {
        let definition =
            json!({"name":name,"command":"/usr/bin/python3","args":[server(&lab,name)]});
        let prompt = format!("library propose {definition}");
        if task == "main" {
            h.queue(&prompt);
        } else {
            h.main(batch(&prompt));
        }
        let done = wait_for_proposal(&mut h, &lab, task, name);
        let actor = agent(&done, task);
        let target = main_target(&h.read("snapshot")).clone();
        let reply = h.ask(
            json!({"op":"read_events","target":target,"scoped":false,"category":"permission"}),
        );
        assert_eq!(reply["page"]["counts"]["approvals"], 1);
        let row = reply["page"]["events"]
            .as_array()
            .unwrap()
            .iter()
            .find(|r| r["kind"] == "application" && r["status"] == "pending")
            .unwrap();
        let proposal = &row["application_action"];
        assert_eq!(proposal["operation"], "library_add_local");
        assert_eq!(proposal["requester_id"], actor["target"]["conversation_id"]);
        assert_eq!(proposal["actor"], actor["name"]);
        assert_eq!(proposal["target_name"], name);
        assert!(proposal["validation"].is_null());
        assert_eq!(row["target"], target);
        assert!(!row.to_string().contains(nonce(&lab)));
        assert!(
            read(&mut h, json!({"kind":"mcp"}))["servers"]
                .as_array()
                .unwrap()
                .iter()
                .all(|r| r["name"] != name)
        );
        let request = json!({"op":"settings","target":target,"id":format!("allow-{name}"),"action":{
            "kind":"application","request":{"action":"decide","id":proposal["id"],"allow":true}}});
        assert_eq!(h.accept(request.clone()), h.accept(request));
        lookup(&mut h, &lab, name, name, &mut expected);
    }
    replace_and_review(&mut h, &lab, &mut expected);
    // Disable a single registration and remove it through the same API
    // the Settings page uses. Neither sibling loses its assignment.
    let entry = inventory_row(&mut h, &lab, "alerts");
    apply(&mut h, &[assignment(&entry, false)]);
    let disabled = inventory_row(&mut h, &lab, "alerts");
    assert_eq!(disabled["harnesses"][0]["status"], "disabled");
    h.main(json!({"op":"settings","action":{"kind":"library_remove",
        "id":disabled["library_id"],"revision":disabled["revision"]}}));
    let inventory = read(&mut h, json!({"kind":"mcp"}));
    assert!(
        inventory["servers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["name"] != "alerts")
    );
    super::inventory(&mut h, "Inventory [] [metrics,tickets]");
    assert_eq!(events(&lab), expected);
    h.quit();
    lab.no_children();
}
