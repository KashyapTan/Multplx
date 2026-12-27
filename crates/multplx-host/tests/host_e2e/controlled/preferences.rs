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
    assert_eq!(p["permission"], "full_access");
    assert_eq!(p["permissions"], json!(["read_only", "full_access"]));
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
    // A connected CLI cannot be silently replaced. Reverification must
    // preserve the old recipient and fence edits after the account drifts.
    let account = &codex(&after)["account"];
    let connect = json!({"op":"connect","target":main_target(&after),"provider":"codex"});
    assert_eq!(h.reject(connect)["code"], "blocked");
    h.reject(json!({"op":"verify_account","provider":"codex","target":main_target(&after),"account":account}));
    let changed = h.read("snapshot");
    assert_eq!(codex(&changed)["account"], *account);
    assert_eq!(codex(&changed)["state"], "verification_required");
    assert_eq!(main_target(&changed), main_target(&after));
    assert_eq!(agent(&changed, "main")["preferences"]["editable"], false);
    let mut change = choice(&changed, "main");
    h.reject(change.clone());
    change["pin_read_only"] = json!(true);
    h.reject(change);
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
    h.main(json!({"op":"settings","action":{"kind":"save_permissions","expected":"full_access","permission":"workspace_edit"}}));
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
        json!(["read_only", "workspace_edit", "full_access"])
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
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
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

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn nested_routes_reach_actual_turns_despite_catalog_first_hints() {
    let lab = Lab::new();
    lab.mark("preferences");
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex"}));
    let connected = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(codex(&connected)["models"], json!(["fixture", "compact"]));
    let route = json!({"harness":"codex","model":"compact","effort":"low"});
    h.main(
        json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"primary":route,"worker":route,"researcher":route}}}),
    );
    let current = h.read("snapshot");
    assert_eq!(agent(&current, "main")["preferences"]["model"], "fixture");
    let next = sessions::create(&mut h, &current);
    assert_eq!(agent(&next, "main")["preferences"]["model"], "compact");
    h.queue("delegate");
    let busy = h.until(|s| find(s, "leaf").is_some_and(|a| a["state"] == "busy"));
    for task in ["scope", "leaf"] {
        let a = agent(&busy, task);
        assert_eq!(a["requested_model"], "compact");
        assert_eq!(a["actual_model"], "compact");
        assert_eq!(a["preferences"]["effort"], "low");
    }
    let hints: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "delegate")
        .map(|e| e["data"]["model"].clone())
        .collect();
    assert_eq!(hints, [json!("fixture"), json!("fixture")]);
    let expected = json!(["compact", "low", false]);
    assert_eq!(selections(&lab), vec![expected; 3]);
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn changing_defaults_fences_stale_model_saves_and_keeps_current_chats() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("preferences");
    h.main(json!({"op":"connect","provider":"codex"}));
    let first = h.until(|s| codex(s)["state"] == "connected");
    let mut stale = choice(&first, "main");
    stale["permission"] = json!("full_access");
    let save = |expected: &str, permission: &str| {
        json!({"op":"settings","action":{
            "kind":"save_permissions","expected":expected,"permission":permission
        }})
    };
    let read = |h: &mut Host| {
        let target = main_target(&h.read("snapshot")).clone();
        h.ask(json!({"op":"settings","target":target,"action":{"kind":"permissions"}}))["value"]["permission"].clone()
    };
    assert_eq!(read(&mut h), "full_access");
    h.main(save("full_access", "workspace_edit"));
    let unchanged = h.read("snapshot");
    let old = &agent(&unchanged, "main")["preferences"];
    assert_eq!(old["permission"], "full_access");
    assert_eq!(
        old["revision"],
        agent(&first, "main")["preferences"]["revision"]
    );
    assert_eq!(old["worker_permission"], "workspace_edit");
    let current = sessions::create(&mut h, &unchanged);
    h.reject(stale);
    assert_eq!(
        agent(&current, "main")["preferences"]["permission"],
        "read_only"
    );
    let mut conflict = save("full_access", "read_only");
    conflict["target"] = main_target(&current).clone();
    assert_eq!(h.reject(conflict)["code"], "conflict");
    h.accept(choice(&current, "main"));
    h.main(save("workspace_edit", "full_access"));
    let retained = h.read("snapshot");
    assert_eq!(
        agent(&retained, "main")["preferences"]["permission"],
        "read_only"
    );
    let mut explicit = choice(&retained, "main");
    explicit["permission"] = json!("full_access");
    h.accept(explicit);
    assert_eq!(
        agent(&h.read("snapshot"), "main")["preferences"]["permission"],
        "full_access"
    );
    assert!(lab.inputs().is_empty());
    h.queue("first");
    h.idle();
    h.main(save("full_access", "read_only"));
    h.quit();
    let mut h = lab.launch();
    let first = h.read("hello");
    assert_eq!(read(&mut h), "read_only");
    let current = &agent(&first, "main")["preferences"];
    assert_eq!(current["worker_permission_limit"], "full_access");
    assert_eq!(current["worker_permission"], "read_only");
    assert_eq!(
        agent(&first, "main")["preferences"]["permission"],
        "full_access"
    );
    h.main(json!({"op":"batch","items":[{"id":"read","name":"Read","role":"researcher","text":"inspect","provider":"codex","model":"fixture"}]}));
    let snap = h.until(|s| agent(s, "read")["actual_model"] == "fixture");
    assert_eq!(
        agent(&snap, "read")["preferences"]["permission"],
        "read_only"
    );
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn provider_refusal_keeps_the_brief_paused_until_an_explicit_restricted_retry() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("preferences");
    lab.mark("deny-full-access");
    h.main(json!({"op":"connect","provider":"codex"}));
    h.until(|s| codex(s)["state"] == "connected");
    h.main(json!({"op":"batch","items":[{"id":"work","name":"Work","role":"researcher","text":"retained brief","provider":"codex","model":"fixture"}]}));
    let paused = h.until(|s| agent(s, "work")["preferences"]["can_reduce_access"] == true);
    let task = agent(&paused, "work");
    assert_eq!(task["paused"], true);
    assert_eq!(task["preferences"]["editable"], false);
    assert_eq!(task["preferences"]["permission"], "full_access");
    assert_eq!(task["queue"][0]["text"], "retained brief");
    assert!(lab.events().iter().all(|e| e["event"] != "thread/start"));
    let mut lower = choice(&paused, "work");
    h.reject(lower.clone()); // a model change as well
    lower["model"] = json!("fixture");
    lower["effort"] = Value::Null;
    h.accept(lower);
    h.quit();
    let mut h = lab.launch();
    let before = h.read("hello");
    let worker = agent(&before, "work");
    assert_eq!(worker["preferences"]["permission"], "read_only");
    assert_eq!(worker["paused"], true);
    assert_eq!(worker["queue"], task["queue"]);
    assert!(lab.inputs().is_empty());
    h.accept(json!({"op":"resume","target":worker["target"]}));
    h.until(|s| {
        agent(s, "work")["state"] == "idle" && agent(s, "work")["actual_model"] == "fixture"
    });
    assert_eq!(lab.inputs(), ["retained brief"]);
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn reselecting_read_only_pins_future_delegations_without_widening_the_chat() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    lab.mark("preferences");
    h.main(json!({"op":"connect","provider":"codex"}));
    h.until(|s| codex(s)["state"] == "connected");
    h.main(json!({"op":"settings","action":{"kind":"save_permissions","expected":"full_access","permission":"workspace_edit"}}));
    let before = h.read("snapshot");
    let first = sessions::create(&mut h, &before);
    let mut model_only = choice(&first, "main");
    model_only["id"] = json!("old-client");
    let receipt = h.accept(model_only.clone());
    model_only["pin_read_only"] = json!(false);
    assert_eq!(h.accept(model_only.clone()), receipt);
    model_only["pin_read_only"] = json!(true);
    assert_eq!(h.reject(model_only)["code"], "conflict");
    let saved = h.read("snapshot");
    let before = &agent(&saved, "main")["preferences"];
    assert_eq!(before["permission"], "read_only");
    assert_eq!(before["worker_permission"], "workspace_edit");
    assert_eq!(before["worker_permission_limit"], "workspace_edit");
    let mut pin = choice(&saved, "main");
    pin["pin_read_only"] = json!(true);
    for (key, value, code) in [
        ("permission", "full_access", "invalid_request"),
        ("permission", "workspace_edit", "invalid_request"),
        ("account", "changed", "stale_target"),
    ] {
        let mut invalid = pin.clone();
        invalid[key] = json!(value);
        assert_eq!(h.reject(invalid)["code"], code);
    }
    let stale = pin.clone();
    pin["id"] = json!("deliberate");
    assert_eq!(h.accept(pin.clone()), h.accept(pin));
    assert_eq!(h.reject(stale)["code"], "stale_target");
    assert!(lab.inputs().is_empty());
    h.quit();

    let mut h = lab.launch();
    let saved = h.read("hello");
    let after = &agent(&saved, "main")["preferences"];
    assert_eq!(after["revision"], before["revision"].as_u64().unwrap() + 1);
    assert_eq!(after["worker_permission_limit"], "read_only");
    h.main(json!({"op":"settings","action":{"kind":"save_permissions","expected":"workspace_edit","permission":"full_access"}}));
    h.accept(choice(&saved, "main"));
    h.main(json!({"op":"add_project","path":project(&lab)}));
    let project = h.read("snapshot")["projects"][0]["id"].clone();
    fs::write(lab.controls.join("delegations"), json!({
        "assign":[{"id":"scope","name":"Scope","role":"coordinator","text":"coordinate","project_id":project}],
        "coordinate":[{"id":"leaf","name":"Leaf","role":"implementer","text":"work","project_id":project}]
    }).to_string()).unwrap();
    h.queue("assign");
    let delegated = h.until(|s| find(s, "leaf").is_some_and(|a| a["actual_model"].is_string()));
    for actor in ["main", "scope", "leaf"] {
        let p = &agent(&delegated, actor)["preferences"];
        assert_eq!(p["permission"], "read_only", "{actor}");
        assert_eq!(p["worker_permission"], "read_only", "{actor}");
        assert_eq!(p["worker_permission_limit"], "read_only", "{actor}");
    }
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn fresh_permission_only_save_preserves_verified_provider_choices() {
    let lab = Lab::new();
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    h.until(|s| codex(s)["state"] == "connected");
    let peer = std::env::var("MULTPLX_TEST_CLAUDE_PEER").unwrap();
    h.main(json!({"op":"adopt_provider","provider":"claude","path":peer}));
    let before = accounts::verified(&mut h, &lab, "claude");
    let original = &agent(&before, "main")["preferences"];
    assert_eq!(original["permission"], "full_access");
    assert_eq!(original["providers"].as_array().unwrap().len(), 2);
    let mut restrict = accounts::select(&before, "codex");
    restrict["permission_only"] = json!(true);
    restrict["pin_read_only"] = json!(true);
    h.accept(restrict.clone());
    let saved = h.read("snapshot");
    let p = &agent(&saved, "main")["preferences"];
    assert_eq!(p["providers"], original["providers"]);
    assert_eq!(p["permission"], "read_only");
    assert_eq!(p["worker_permission_limit"], "read_only");
    assert_eq!(p["model"], original["model"]);
    assert_eq!(p["revision"], 1);
    h.reject(restrict);
    h.quit();

    let mut h = lab.launch();
    let reopened = h.read("hello");
    assert_eq!(&agent(&reopened, "main")["preferences"], p);
    let mut change = accounts::select(&reopened, "claude");
    change["permission_only"] = json!(true);
    h.reject(change);
    h.accept(accounts::select(&reopened, "claude"));
    let chosen = h.read("snapshot");
    let current = agent(&chosen, "main");
    assert_eq!(current["provider"], "claude");
    assert_eq!(current["preferences"]["permission"], "read_only");
    assert_eq!(
        current["preferences"]["worker_permission_limit"],
        "read_only"
    );
    assert_eq!(current["preferences"]["providers"], json!(["claude"]));
    let mut bound = accounts::select(&chosen, "claude");
    bound["permission_only"] = json!(true);
    bound["permission"] = json!("full_access");
    h.accept(bound);
    let bound = h.read("snapshot");
    h.reject(accounts::select(&bound, "codex"));
    assert!(lab.inputs().is_empty());
    h.quit();
    lab.no_children();
}
