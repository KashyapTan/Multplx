//! Real host actions with a synthetic active message and verified catalog.
use super::*;

fn user(text: &str) -> (TempDir, Host, Target, Value) {
    let (tmp, mut host, actor) = fixture_with_message(text);
    let mut state = host.store.state().clone();
    let account = state.providers.get_mut("codex").unwrap();
    for model in ["gpt-6-luna", "gpt-5.6-luna"] {
        account.models.push(model.into());
        account
            .efforts
            .insert(model.into(), vec!["high".into(), "medium".into()]);
    }
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    upgrades["components"]["codex"] =
        json!({"phase":"current","generation":1,"binding":"synthetic"});
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    state.capture_routes(&actor);
    let chat = &state.chats[MAIN];
    assert_eq!(chat.queue.active().unwrap().message.text, text);
    assert!(state.task_routes(&actor).is_some());
    host.store.commit(state).unwrap();
    let routes = call(&mut host, &actor, "inspect", "mx_inspect", json!({}))["task_routes"].clone();
    (tmp, host, actor, routes)
}

fn task(id: &str, reference: &Value) -> Value {
    json!({"id":id,"name":format!("Task {id}"),"role":"researcher","text":"Research","task_route":reference})
}

#[test]
fn effort_is_explicit_even_in_resumed_schema_and_shared_references_are_atomic() {
    let (_tmp, mut host, actor, r) =
        user("Use GPT 6 Luna for task A at high effort, task B at medium effort and task C.");
    let token = &r[0]["ref"];
    let mut a = task("a", token);
    a["effort"] = json!("high");
    let b = json!({"id":"b","name":"Task B","role":"researcher","text":"Research","model":format!("{}:medium",token.as_str().unwrap())});
    let args = json!({"items":[b,task("c",token),a]});
    let assigned = replay(&mut host, &actor, "submit", "mx_delegate", args);
    assert_eq!(assigned["assigned"][0]["effort"], "medium");
    assert_eq!(assigned["assigned"][1]["effort"], Value::Null);
    assert_eq!(assigned["assigned"][2]["effort"], "high");
    assert!(
        host.call(
            &actor,
            "retry",
            "mx_delegate",
            json!({"items":[task("d",token)]})
        )
        .is_err()
    );
}

#[test]
fn swapped_labels_wait_together_and_stale_picker_cannot_change_subscriptions() {
    let (_tmp, mut host, actor, r) = user("Task A with GPT-6 Luna and task B with GPT-5.6 Luna");
    let args = json!({"items":[task("a",&r[1]["ref"]),task("b",&r[0]["ref"])]});
    let receipt = replay(&mut host, &actor, "submit", "mx_delegate", args);
    assert_eq!(receipt["awaiting_model"], json!(["a", "b"]));
    let mut state: State =
        serde_json::from_slice(&serde_json::to_vec(host.store.state()).unwrap()).unwrap();
    let request = state.model_requests().remove(0);
    let choices: Vec<_> = request
        .items
        .iter()
        .map(|item| ModelChoice {
            task_id: item.task_id.clone(),
            option_id: request.options[1].id.clone(),
            options: BTreeMap::new(),
            effort: None,
        })
        .collect();
    let mut changed = state.clone();
    changed.providers.get_mut("codex").unwrap().identity = "cli:different".into();
    assert!(matches!(
        changed.choose_models(&actor, &request.id, &request.revision, &choices, false),
        Err(Fault("stale_target", _))
    ));
    assert_eq!(changed.model_requests()[0].items.len(), 2);
    state
        .choose_models(&actor, &request.id, &request.revision, &choices, false)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(state.model_requests().is_empty());
    for child in state.tree.children(&actor).unwrap() {
        let chat = &state.chats[&child.conversation_id];
        assert_eq!(chat.agent.requested_model.as_deref(), Some("gpt-6-luna"));
        assert_eq!(chat.assigned_effort.as_ref().unwrap().effort, None);
    }
}

#[test]
fn explicit_question_is_not_a_reusable_grant_after_cancellation() {
    let (_tmp, mut host, actor, r) = user("Use GPT 6 Luna or GPT 5.6 Luna for task A");
    let args = json!({"items":[task("a",&json!("ask"))]});
    replay(&mut host, &actor, "submit", "mx_delegate", args);
    let mut state = host.store.state().clone();
    let pending = state.model_requests().remove(0);
    state
        .choose_models(&actor, &pending.id, &pending.revision, &[], true)
        .unwrap_or_else(|e| panic!("{}", e.1));
    host.store.commit(state).unwrap();
    assert!(host.snapshot().model_requests.is_empty());
    for grant in r.as_array().unwrap() {
        let args = json!({"items":[task("other",&grant["ref"])]});
        assert!(host.call(&actor, "new", "mx_delegate", args).is_err());
    }
}

#[test]
fn a_coordinator_only_gets_the_requested_reference_and_no_parent_excerpt() {
    let (_tmp, mut host, actor, r) =
        user("Use GPT 6 Luna for task A. Confidential context. GPT 5.6 Luna for task B");
    let lead = json!({"name":"Coordinate","id":"lead","role":"coordinator","text":"Coordinate B","forward_routes":[r[1]["ref"]]});
    // A second recipient cannot claim an out-of-scope or already forwarded
    // reference. Reject the entire batch without spending the first grant.
    let cursor = host.store.cursor();
    for (role, token, reason) in [
        ("researcher", &r[0]["ref"], "in-scope coordinator"),
        ("coordinator", &r[1]["ref"], "already used"),
    ] {
        let other = json!({"name":"Other","id":"other","role":role,"text":"Research","forward_routes":[token]});
        let batch = json!({"items":[lead, other]});
        assert!(matches!(
            host.call(&actor, role, "mx_delegate", batch),
            Err(Fault(_, message)) if message.contains(reason)
        ));
        assert_eq!(host.store.cursor(), cursor);
        let state = host.store.state();
        assert!(state.tree.children(&actor).unwrap().is_empty());
        assert_eq!(state.task_routes(&actor).as_ref(), Some(&r));
    }
    let args = json!({"items":[lead]});
    replay(&mut host, &actor, "submit", "mx_delegate", args);
    let lead = host.store.state().tree.children(&actor).unwrap().remove(0);
    let active = start(&mut host, lead);
    let inspect = call(&mut host, &active, "inspect", "mx_inspect", json!({}));
    let grants = inspect["task_routes"].as_array().unwrap();
    assert_eq!(grants.len(), 1);
    assert_eq!(grants[0]["ref"], r[1]["ref"]);
    assert!(!grants[0]["task"].as_str().unwrap().contains("confidential"));
    let args = json!({"items":[task("b",&r[0]["ref"])]});
    assert!(host.call(&active, "wrong", "mx_delegate", args).is_err());
    let args = json!({"items":[task("b",&r[1]["ref"])]});
    assert_eq!(
        call(&mut host, &active, "right", "mx_delegate", args)["assigned"][0]["model"],
        "gpt-5.6-luna"
    );
}

#[test]
fn a_single_correction_uses_the_explicit_choice_even_if_the_old_model_is_named_last() {
    let (_tmp, mut host, actor, r) = user("Use GPT-6 Luna instead of GPT-5.6 Luna for task A.");
    let args = json!({"items":[task("a",&r[0]["ref"])]});
    assert_eq!(
        call(&mut host, &actor, "correct", "mx_delegate", args)["assigned"][0]["model"],
        "gpt-6-luna"
    );
}

#[test]
fn a_subset_cannot_silently_use_another_tasks_model() {
    let (_tmp, mut host, actor, r) =
        user("Use GPT-6 Luna for task A. Use GPT-5.6 Luna for task B.");
    let args = json!({"items":[task("a",&r[1]["ref"])]});
    assert_eq!(
        call(&mut host, &actor, "mistake", "mx_delegate", args)["awaiting_model"],
        json!(["a"])
    );
}

#[test]
fn picker_binds_control_values_and_rejects_stale_catalogs() {
    let (_tmp, mut host, actor, _) = user("Use GPT 6 Luna for task A");
    let mut state = host.store.state().clone();
    let control = ModelControl {
        id: "serviceTier".into(),
        name: "Service tier".into(),
        category: None,
        current: Some("basic".into()),
        values: vec!["basic".into(), "fast".into()],
        groups: BTreeMap::new(),
    };
    state
        .providers
        .get_mut("codex")
        .unwrap()
        .controls
        .insert("gpt-6-luna".into(), vec![control]);
    host.store.commit(state).unwrap();
    replay(
        &mut host,
        &actor,
        "ask",
        "mx_delegate",
        json!({"items":[task("a",&json!("ask"))]}),
    );
    let mut state = host.store.state().clone();
    let request = state.model_requests().remove(0);
    let option = request
        .options
        .iter()
        .find(|o| o.model == "gpt-6-luna")
        .unwrap();
    assert_eq!(option.controls[0].id, "serviceTier");
    let mut choice = ModelChoice {
        task_id: "a".into(),
        option_id: option.id.clone(),
        effort: Some("high".into()),
        options: BTreeMap::from([("serviceTier".into(), "unknown".into())]),
    };
    let apply = |s: &mut State, c: &ModelChoice| {
        s.choose_models(
            &actor,
            &request.id,
            &request.revision,
            std::slice::from_ref(c),
            false,
        )
    };
    assert!(apply(&mut state, &choice).is_err());
    choice.options.insert("serviceTier".into(), "fast".into());
    let mut drifted = state.clone();
    drifted.providers.get_mut("codex").unwrap().controls.clear();
    assert!(matches!(
        apply(&mut drifted, &choice),
        Err(Fault("stale_target", _))
    ));
    apply(&mut state, &choice).unwrap_or_else(|e| panic!("{}", e.1));
    let child = state.tree.children(&actor).unwrap().remove(0);
    let saved = state.chats[&child.conversation_id]
        .assigned_effort
        .as_ref()
        .unwrap();
    assert_eq!(saved.options, choice.options);
    assert_eq!(saved.effort, choice.effort);
}

#[test]
fn explicit_route_repairs_redundant_ask_missing_and_display_arguments_once() {
    for extra in [
        json!({}),
        json!({"task_route":"ask"}),
        json!({"model":"route-ask"}),
        json!({"provider":"Codex","model":"GPT 6 Luna","effort":"High"}),
        json!({"provider":"codex","model":"gpt-6-luna","effort":"high"}),
    ] {
        let (_tmp, mut host, actor, r) = user("Use Codex with GPT 6 Luna High for task A.");
        assert_eq!(r[0]["effort"], "high");
        assert_eq!(r[0]["efforts"], json!(["high"]));
        let mut item =
            json!({"id":"a","name":"Task A","role":"researcher","text":"Inspect the output."});
        item.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let receipt = replay(
            &mut host,
            &actor,
            "submit",
            "mx_delegate",
            json!({"items":[item]}),
        );
        assert_eq!(receipt["assigned"][0]["model"], "gpt-6-luna", "{extra}");
        assert_eq!(receipt["assigned"][0]["effort"], "high");
        assert!(host.snapshot().model_requests.is_empty());
        assert!(host.store.state().task_routes(&actor).is_none());
        assert!(
            host.call(
                &actor,
                "again",
                "mx_delegate",
                json!({"items":[task("other",&r[0]["ref"])]})
            )
            .is_err()
        );
    }
}

#[test]
fn natural_mixed_batch_uses_verified_label_and_effort_only_for_the_linked_sibling() {
    let (_tmp, mut host, actor) = fixture_with_message(
        "Can you get someone on Codex with Atlas 2.8 High to look through the release notes? Let me pick the model for a separate check.",
    );
    let mut state = host.store.state().clone();
    let account = state.providers.get_mut("codex").unwrap();
    for (model, label) in [("alpha", "Atlas 2.7"), ("beta", "Atlas 2.8")] {
        account.models.push(model.into());
        account.model_labels.insert(model.into(), label.into());
        account
            .efforts
            .insert(model.into(), vec!["high".into(), "low".into()]);
    }
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    upgrades["components"]["codex"] =
        json!({"phase":"current","generation":1,"binding":"synthetic"});
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    state.capture_routes(&actor);
    let r = state.task_routes(&actor).unwrap();
    assert_eq!(r[0]["model"], "beta");
    assert_eq!(r[0]["effort"], "high");
    host.store.commit(state).unwrap();
    let item = json!({"id":"release","name":"Changelog audit","role":"researcher",
        "text":"Audit changelog","task_route":r[0]["ref"],"model":"Atlas 2.8","effort":"High"});
    let receipt = replay(
        &mut host,
        &actor,
        "submit",
        "mx_delegate",
        json!({"items":[task("separate",&json!("ask")),item]}),
    );
    assert_eq!(
        receipt["assigned"],
        json!([{"task":"release","provider":"codex","model":"beta","effort":"high"}])
    );
    assert_eq!(receipt["awaiting_model"], json!(["separate"]));
    assert_eq!(host.snapshot().model_requests[0].items.len(), 1);
}

#[test]
fn user_choice_bad_effort_and_conflicts_stay_pending() {
    for (text, extra) in [
        (
            "Let me pick for task A. GPT 6 Luna is an example.",
            json!({"task_route":"ask"}),
        ),
        (
            "Use GPT 6 Luna with fast service tier for task A.",
            json!({"task_route":"ask"}),
        ),
        (
            "Use GPT 6 Luna High for task A.",
            json!({"task_route":"ask","name":"Task B"}),
        ),
        (
            "Use GPT 6 Luna High for task B.",
            json!({"task_route":"ask"}),
        ),
        (
            "Use GPT 6 Luna High for task A.",
            json!({"provider":"cursor"}),
        ),
        (
            "Use GPT 6 Luna High for task A.",
            json!({"model":"gpt-5.6-luna"}),
        ),
        (
            "Use GPT 6 Luna High for task A.",
            json!({"model":"route-ask:medium", "effort":"High"}),
        ),
        (
            "Use GPT 6 Luna High for task A.",
            json!({"effort":"medium"}),
        ),
        ("Use GPT 6 Luna with low effort for task A.", json!({})),
    ] {
        let (_tmp, mut host, actor, _) = user(text);
        let mut item =
            json!({"id":"a","name":"Task A","role":"researcher","text":"Inspect the output."});
        item.as_object_mut()
            .unwrap()
            .extend(extra.as_object().unwrap().clone());
        let result = replay(
            &mut host,
            &actor,
            "submit",
            "mx_delegate",
            json!({"items":[item]}),
        );
        assert_eq!(result["awaiting_model"], json!(["a"]), "{text} / {extra}");
        let request = host.store.state().model_requests().remove(0);
        assert_eq!(request.items[0].task_id, "a");
    }
}

#[test]
fn compact_model_instruction_is_used_once_and_does_not_rebind_later_work() {
    let (_tmp, mut host, actor, _) = user("GPT 6 Luna High");
    let plain =
        |id: &str| json!({"items":[{"id":id,"name":id,"role":"researcher","text":"Investigate"}]});
    let assigned = call(&mut host, &actor, "first", "mx_delegate", plain("first"));
    assert_eq!(assigned["assigned"][0]["model"], "gpt-6-luna");
    assert_eq!(assigned["assigned"][0]["effort"], "high");
    let later = call(&mut host, &actor, "later", "mx_delegate", plain("later"));
    assert_eq!(later["assigned"][0]["model"], "test");
    assert!(later["assigned"][0]["effort"].is_null());
}

#[test]
fn explicit_execution_providers_leave_only_ambiguous_or_unavailable_routes_pending() {
    let (_tmp, mut host, actor) = fixture_with_message(
        "Task A: Use Claude Code for Sonnet 5.5 high. Task B: Run Sonnet 5.5 through Cursor. \
         Task C: Use Claude Sonnet 5.5. Task D: Use Codex for Sonnet 5.5.",
    );
    let mut state = host.store.state().clone();
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    for provider in ["claude", "cursor"] {
        let model = "claude-sonnet-5-5";
        let mut account = setup::Account {
            identity: format!("cli:{provider}-{}", "a".repeat(64)),
            cli_profile: Some("b".repeat(64)),
            digest: "verified".into(),
            models: vec![model.into()],
            efforts: BTreeMap::from([(model.into(), vec!["high".into()])]),
            ..Default::default()
        };
        if provider == "cursor" {
            account.set_plan(true).unwrap_or_else(|e| panic!("{}", e.1));
        }
        state.providers.insert(provider.into(), account);
        upgrades["components"][provider] =
            json!({"phase":"current","generation":1,"binding":"synthetic"});
    }
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    state.capture_routes(&actor);
    let routes = state.task_routes(&actor).unwrap();
    assert_eq!(routes[0]["provider"], "claude");
    assert_eq!(routes[1]["provider"], "cursor");
    assert!(routes[2]["provider"].is_null());
    assert!(routes[3]["provider"].is_null());
    host.store.commit(state).unwrap();

    let args = json!({"items":[
        task("b", &routes[1]["ref"]),
        task("c", &routes[2]["ref"]),
        task("a", &routes[0]["ref"]),
        task("d", &routes[3]["ref"]),
    ]});
    let receipt = replay(&mut host, &actor, "submit", "mx_delegate", args);
    assert_eq!(
        receipt["assigned"],
        json!([
            {"task":"b","provider":"cursor","model":"claude-sonnet-5-5","effort":null},
            {"task":"a","provider":"claude","model":"claude-sonnet-5-5","effort":"high"}
        ])
    );
    assert_eq!(receipt["awaiting_model"], json!(["c", "d"]));
    assert_eq!(host.snapshot().model_requests[0].items.len(), 2);
}
