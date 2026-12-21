//! Exercise both authenticated actor actions and the separate native batch path.
use super::*;

fn save(host: &Host, expected: Value, defaults: Value) {
    settings::execute(
        &host.home,
        &host.home.join("artifacts/providers"),
        &[],
        &SettingsAction::SaveModels { defaults, expected },
    )
    .unwrap();
}

fn configured() -> (TempDir, Host, Target, Value) {
    let (tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    let c = state.providers.get_mut("codex").unwrap();
    c.models = vec!["catalog-first".into(), "worker-choice".into()];
    c.efforts = BTreeMap::from([
        ("catalog-first".into(), vec!["low".into()]),
        ("worker-choice".into(), vec!["medium".into(), "high".into()]),
    ]);
    state.providers.insert(
        "claude".into(),
        setup::Account {
            identity: "cli:research-account".into(),
            cli_profile: Some("c".repeat(64)),
            digest: "build".into(),
            models: vec!["research-choice".into()],
            efforts: BTreeMap::from([("research-choice".into(), vec!["high".into()])]),
            ..Default::default()
        },
    );
    host.store.commit(state).unwrap();
    let routes = json!({
        "worker":{"harness":"codex","model":"worker-choice","effort":"medium"},
        "researcher":{"harness":"claude","model":"research-choice","effort":"high"}
    });
    save(&host, json!({}), routes.clone());
    (tmp, host, main, routes)
}

fn item(id: &str, role: &str) -> Value {
    json!({"id":id,"name":id,"role":role,"text":"Work on this assignment"})
}

#[test]
fn direct_and_scheduled_children_use_saved_routes_even_when_the_actor_supplies_both_fields() {
    let (_tmp, mut host, main, routes) = configured();
    let first = json!({"items":[item("scope","coordinator")]});
    replay(&mut host, &main, "scope", "mx_delegate", first);
    let coordinator = host.store.state().tree.children(&main).unwrap().remove(0);
    let active = start(&mut host, coordinator);
    let inspect = call(&mut host, &active, "check", "mx_inspect", json!({}));
    assert_eq!(
        inspect["delegation_defaults"]["workers"]["model"],
        "worker-choice"
    );
    assert_eq!(
        inspect["delegation_defaults"]["researchers"]["provider"],
        "claude"
    );
    let mut review = item("quality", "reviewer");
    review["provider"] = json!("codex");
    review["model"] = json!("catalog-first");
    review["priority"] = json!(4);
    let args = json!({"items":[review,item("facts","researcher")]});
    let receipt = replay(&mut host, &active, "two", "mx_delegate", args.clone());
    assert_eq!(
        receipt["assigned"],
        json!([
            {"task":"quality","provider":"codex","model":"worker-choice","effort":"medium"},
            {"task":"facts","provider":"claude","model":"research-choice","effort":"high"}
        ])
    );
    let changed = json!({"worker":{"harness":"codex","model":"catalog-first","effort":"low"}});
    save(&host, routes, changed);
    assert_eq!(
        call(&mut host, &active, "two", "mx_delegate", args),
        receipt
    );
    let restored: State =
        serde_json::from_slice(&serde_json::to_vec(host.store.state()).unwrap()).unwrap();
    let snapshot = host.snapshot();
    for target in restored.tree.children(&active).unwrap() {
        let chat = &restored.chats[&target.conversation_id];
        let agent = &chat.agent;
        let choice = settings::selection(&host.home, &agent.role, &agent.provider).unwrap();
        let account = chat.launch_account(&restored).unwrap();
        let launch = agent
            .launch_preferences(account, &choice, chat.assigned_effort.as_ref())
            .unwrap();
        let (model, effort) = if target.task_id == "facts" {
            ("research-choice", "high")
        } else {
            ("worker-choice", "medium")
        };
        assert_eq!(
            (launch.0.as_str(), launch.1.as_deref()),
            (model, Some(effort))
        );
        let projected = snapshot.agents.iter().find(|a| a.target == target).unwrap();
        assert_eq!(
            projected.preferences.as_ref().unwrap().effort.as_deref(),
            Some(effort)
        );
        let mut drifted = account.clone();
        drifted.efforts.clear();
        assert!(
            agent
                .launch_preferences(&drifted, &choice, chat.assigned_effort.as_ref())
                .is_err()
        );
        drifted.models.clear();
        assert!(
            agent
                .launch_preferences(&drifted, &choice, chat.assigned_effort.as_ref())
                .is_err()
        );
    }
}

#[test]
fn stale_or_cross_provider_suggestions_and_bad_saved_choices_are_atomic() {
    let (_tmp, mut host, main, routes) = configured();
    let mut invalid = item("check", "reviewer");
    let before = host.store.cursor();
    for (key, value) in [("model", "retired"), ("provider", "claude")] {
        invalid[key] = json!(value);
        let args = json!({"items":[item("scope","coordinator"),invalid]});
        assert!(host.call(&main, key, "mx_delegate", args).is_err());
        invalid.as_object_mut().unwrap().remove(key);
    }
    let mut expected = routes;
    for (model, effort) in [("missing", "medium"), ("worker-choice", "low")] {
        let bad = json!({"worker":{"harness":"codex","model":model,"effort":effort}});
        save(&host, expected, bad.clone());
        expected = bad;
        assert!(
            host.call(
                &main,
                model,
                "mx_delegate",
                json!({"items":[item("other","coordinator")]})
            )
            .is_err()
        );
    }
    assert_eq!(host.store.cursor(), before);
    assert!(host.store.state().tree.children(&main).unwrap().is_empty());
}

#[test]
fn verified_provider_default_and_researcher_inheritance_are_pinned() {
    let (_tmp, mut host, main, routes) = configured();
    save(
        &host,
        routes,
        json!({"worker":{"harness":"codex","model":"default","effort":"default"}}),
    );
    let receipt = call(
        &mut host,
        &main,
        "inherit",
        "mx_delegate",
        json!({"items":[item("facts","researcher")]}),
    );
    assert_eq!(receipt["assigned"][0]["model"], "catalog-first");
    assert!(receipt["assigned"][0]["effort"].is_null());
    let state = host.store.state();
    let child = &state.tree.children(&main).unwrap()[0];
    let chat = &state.chats[&child.conversation_id];
    let changed = settings::Selection {
        model: Some("worker-choice".into()),
        ..Default::default()
    };
    // The catalog supplied this fallback. Later settings must not silently
    // convert the fallback into an explicit selection.
    assert!(chat.implicit_model(&changed));
    let mut chat = state.chats[MAIN].clone();
    assert!(chat.implicit_model(&Default::default()));
    assert!(!chat.implicit_model(&changed));
    chat.agent.requested_model = Some("catalog-first".into());
    assert!(!chat.implicit_model(&Default::default()));
}

#[test]
fn independent_model_controls_survive_assignment_and_catalog_drift_blocks_launch() {
    let (_tmp, mut host, main, routes) = configured();
    let mut state = host.store.state().clone();
    let mut account = setup::Account {
        identity: format!("cli:cursor-{}", "a".repeat(64)),
        cli_profile: Some("b".repeat(64)),
        digest: "verified".into(),
        models: vec!["next/v1".into()],
        efforts: BTreeMap::from([("next/v1".into(), vec!["adaptive".into()])]),
        ..Default::default()
    };
    account.set_plan(true).unwrap_or_else(|e| panic!("{}", e.1));
    let controls = [
        ("thinking", vec!["true", "false"]),
        ("style", vec!["auto", "fixed"]),
        ("future", vec![]),
    ]
    .into_iter()
    .map(|(id, values)| ModelControl {
        id: id.into(),
        name: id.into(),
        category: Some("thought_level".into()),
        values: values.into_iter().map(String::from).collect(),
        current: None,
        groups: BTreeMap::new(),
    })
    .collect();
    account.controls.insert("next/v1".into(), controls);
    state.providers.insert("cursor".into(), account);
    let next = json!({"worker":{"harness":"cursor","model":"next/v1","effort":"adaptive",
        "options":{"thinking":"false","style":"fixed"}}});
    state.validate_defaults(&next, &routes).unwrap();
    for (id, value) in [
        ("future", "value"),
        ("thinking", "not-a-value"),
        ("thought_level", "true"),
    ] {
        let mut invalid = next.clone();
        invalid["worker"]["options"][id] = json!(value);
        assert!(state.validate_defaults(&invalid, &routes).is_err());
    }
    host.store.commit(state).unwrap();
    save(&host, routes, next.clone());
    let result = replay(
        &mut host,
        &main,
        "provider-options",
        "mx_delegate",
        json!({"items":[item("scope","coordinator")]}),
    );
    assert_eq!(result["assigned"][0]["options"], next["worker"]["options"]);
    save(&host, next, json!({}));
    let restored: State =
        serde_json::from_slice(&serde_json::to_vec(host.store.state()).unwrap()).unwrap();
    let target = restored.tree.children(&main).unwrap().remove(0);
    let chat = &restored.chats[&target.conversation_id];
    let mut account = chat.launch_account(&restored).unwrap().clone();
    let defaults = settings::selection(&host.home, "coordinator", "cursor").unwrap();
    let assigned = chat.assigned_effort.as_ref();
    assert_eq!(
        chat.agent.model_options(&defaults, assigned)["thinking"],
        "false"
    );
    assert_eq!(
        chat.agent
            .launch_preferences(&account, &defaults, assigned)
            .unwrap()
            .1
            .as_deref(),
        Some("adaptive")
    );
    account.controls.clear();
    assert!(
        chat.agent
            .launch_preferences(&account, &defaults, assigned)
            .is_err()
    );
}

#[test]
fn unavailable_role_waits_without_substituting_or_blocking_healthy_siblings() {
    let (_tmp, mut host, main, _) = configured();
    let mut state = host.store.state().clone();
    state.providers.remove("claude");
    host.store.commit(state).unwrap();
    let args = json!({"items":[item("facts","researcher"),item("scope","coordinator")]});
    let result = replay(&mut host, &main, "mixed", "mx_delegate", args);
    assert_eq!(result["awaiting_model"], json!(["facts"]));
    assert_eq!(result["assigned"][0]["provider"], "codex");
    assert_eq!(result["assigned"][0]["task"], "scope");
    let state = host.store.state();
    let pending = state.model_requests().remove(0);
    assert!(pending.items[0].reason.contains("claude"));
    let targets = state.tree.children(&main).unwrap();
    let waiting = targets.iter().find(|t| t.task_id == "facts").unwrap();
    let child = &state.chats[&waiting.conversation_id];
    assert!(child.account.is_none() && child.execution.is_none());
    assert_eq!(child.agent.provider, "pending");
}

#[test]
fn saved_defaults_bind_the_account_and_allow_explicit_reselection() {
    let (_tmp, mut host, main, original) = configured();
    let mut state = host.store.state().clone();
    let bound = state.bound_defaults(&original, &json!({})).unwrap();
    assert!(!bound.to_string().contains("research-account"));
    assert_eq!(bound["researcher"]["binding"].as_str().unwrap().len(), 64);
    save(&host, original, bound.clone());
    let account = state.providers.get_mut("claude").unwrap();
    account.digest = "new-version".into();
    let choice = settings::selection(&host.home, "researcher", "").unwrap();
    account
        .check_model_binding(choice.binding.as_deref())
        .unwrap();
    account.identity = "cli:another-team".into();
    assert!(
        account
            .check_model_binding(choice.binding.as_deref())
            .is_err()
    );
    host.store.commit(state.clone()).unwrap();
    let args = json!({"items":[item("facts","researcher")]});
    let error = host
        .call(&main, "changed", "mx_delegate", args.clone())
        .unwrap_err();
    assert!(error.1.contains("account or team"));
    let mut changed = bound.clone();
    changed["worker"]["effort"] = json!("high");
    // An unrelated role remains editable, preserving the old binding.
    let reviewed = state.bound_defaults(&changed, &bound).unwrap();
    assert_eq!(reviewed["researcher"], bound["researcher"]);
    changed["researcher"]
        .as_object_mut()
        .unwrap()
        .remove("binding");
    let updated = state.bound_defaults(&changed, &bound).unwrap();
    assert_ne!(
        updated["researcher"]["binding"],
        bound["researcher"]["binding"]
    );
    save(&host, bound, updated);
    let assigned = call(&mut host, &main, "reviewed", "mx_delegate", args);
    assert_eq!(assigned["assigned"][0]["provider"], "claude");
}
