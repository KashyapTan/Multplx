use super::*;

fn choice(s: &Value, who: &str) -> Value {
    let a = agent(s, who);
    json!({"op":"set_preferences","target":a["target"],"provider":"codex","account":codex(s)["account"],
        "model":"compact","effort":"low","permission":"read_only","revision":a["preferences"]["revision"]})
}

fn selections(lab: &Lab) -> Vec<Value> {
    lab.events()
        .into_iter()
        .filter(|e| e["event"] == "selection")
        .map(|e| e["data"].clone())
        .collect()
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn verified_revision_survives_restart_and_applies_to_the_next_turn_only() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("preferences");
    h.main(json!({"op":"connect","provider":"codex"}));
    let before = h.until(|s| codex(s)["state"] == "connected");
    let p = &agent(&before, "main")["preferences"];
    assert_eq!(p["model"], "fixture");
    assert_eq!(p["editable"], true, "{p}");
    assert_eq!(p["permissions"], json!(["read_only"]));
    let request = choice(&before, "main");
    for (key, value) in [
        ("permission", "workspace_edit"),
        ("account", "changed"),
        ("effort", "medium"),
        ("model", "unknown"),
        ("provider", "other"),
    ] {
        let mut changed = request.clone();
        changed[key] = json!(value);
        h.reject(changed);
    }
    let mut save = request.clone();
    save["id"] = json!("first-settings");
    assert_eq!(h.accept(save.clone()), h.accept(save));
    h.reject(request.clone());
    h.reject(json!({"op":"set_model","target":main_target(&before),"provider":"codex","model":"fixture"}));
    assert_eq!(
        agent(&h.read("snapshot"), "main")["preferences"]["revision"],
        1
    );
    assert!(lab.inputs().is_empty());
    h.quit();
    let mut h = lab.launch();
    let saved = h.read("hello");
    let a = agent(&saved, "main");
    assert!(a["actual_model"].is_null());
    assert_eq!(a["preferences"]["model"], "compact");
    assert_eq!(a["preferences"]["effort"], "low");
    h.reject(request);
    h.queue("wait");
    let busy = h.busy();
    assert_eq!(agent(&busy, "main")["preferences"]["editable"], false);
    h.reject(choice(&busy, "main"));
    lab.mark("finish-wait");
    let idle = h.idle();
    assert_eq!(agent(&idle, "main")["actual_model"], "compact");
    let mut change = choice(&idle, "main");
    change["model"] = json!("fixture");
    change["effort"] = Value::Null;
    h.accept(change);
    assert_eq!(
        agent(&h.read("snapshot"), "main")["actual_model"],
        "compact"
    );
    h.queue("next");
    h.idle();
    assert_eq!(
        selections(&lab),
        [
            json!(["compact", "low", false]),
            json!(["fixture", "medium", false])
        ]
    );
    let after = h.read("snapshot");
    lab.mark("preferences-account");
    h.main(json!({"op":"connect","provider":"codex"}));
    let changed = h.until(|s| {
        codex(s)["state"] == "connected" && codex(s)["account"] != codex(&after)["account"]
    });
    assert_eq!(agent(&changed, "main")["preferences"]["editable"], false);
    h.reject(choice(&changed, "main"));
    assert_eq!(lab.inputs().len(), 2);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn scoped_downgrade_never_answers_an_approval_or_edits_the_parent() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("preferences");
    h.main(json!({"op":"connect","provider":"codex"}));
    h.until(|s| codex(s)["state"] == "connected");
    let path = project(&lab);
    h.main(json!({"op":"add_project","path":path}));
    let id = h.read("snapshot")["projects"][0]["id"].clone();
    h.main(json!({"op":"batch","items":[{"id":"w","name":"worker","role":"implementer","project_id":id,"text":"permission","model":"fixture","provider":"codex"}]}));
    let pending = h.until(|s| s["questions"][0]["kind"] == "permission");
    h.reject(choice(&pending, "w"));
    assert!(!lab.events().iter().any(|e| e["event"] == "permission"));
    let q = &pending["questions"][0];
    h.accept(json!({"op":"decide","target":q["target"],"question_id":q["id"],"allow":false}));
    let idle = h.until(|s| agent(s, "w")["state"] == "idle");
    let w = agent(&idle, "w");
    assert_eq!(
        w["preferences"]["permissions"],
        json!(["read_only", "workspace_edit"])
    );
    h.accept(choice(&idle, "w"));
    h.accept(json!({"op":"send","target":w["target"],"mode":"queue","text":"permission"}));
    let after = h.until(|s| agent(s, "w")["state"] == "idle" && selections(&lab).len() == 2);
    assert_eq!(
        selections(&lab),
        [
            json!(["fixture", null, true]),
            json!(["compact", "low", false])
        ]
    );
    assert_eq!(
        agent(&after, "main")["preferences"],
        agent(&idle, "main")["preferences"]
    );
    let mut restore = choice(&after, "w");
    restore["permission"] = json!("workspace_edit");
    h.accept(restore);
    assert_eq!(lab.inputs().len(), 2);
    assert_eq!(
        agent(&h.read("snapshot"), "w")["preferences"]["permission"],
        "workspace_edit"
    );
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn saving_the_only_model_uses_its_verified_default_on_start_and_resume() {
    // Same single-model catalog and explicit preference save as the UI fixture.
    let lab = Lab::new();
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex","auth_source":"private"}));
    let s = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&s)["models"], json!(["fixture"]));
    let mut save = choice(&s, "main");
    save["model"] = json!("fixture");
    save.as_object_mut().unwrap().remove("effort");
    h.accept(save);
    h.queue("first");
    let first = h.idle();
    h.queue("second");
    let second = h.idle();
    assert!(main_target(&first)["session_id"].is_string());
    assert_eq!(
        main_target(&first)["session_id"],
        main_target(&second)["session_id"]
    );
    assert_eq!(
        selections(&lab),
        [
            json!(["fixture", "medium", false]),
            json!(["fixture", "medium", false])
        ]
    );
    lab.mark("missing-model-default");
    h.queue("retain");
    let failed = h.until(|s| agent(s, "main")["state"] == "failed");
    assert_eq!(agent(&failed, "main")["paused"], true);
    assert_eq!(agent(&failed, "main")["queue"][0]["text"], "retain");
    assert_eq!(lab.inputs(), ["first", "second"]);
    let trace = lab.events();
    assert_eq!(
        trace
            .iter()
            .filter(|e| e["event"] == "thread/resume")
            .count(),
        1
    );
    assert_eq!(trace.last().unwrap()["event"], "model/list");
    h.quit();
    lab.no_children();
}
