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
            identity: "research-account".into(),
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
}
