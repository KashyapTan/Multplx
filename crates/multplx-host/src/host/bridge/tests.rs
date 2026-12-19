use super::*;
use crate::library;
use std::fs;

#[test]
fn launch_scope_is_a_ceiling_and_each_read_requires_a_current_copy() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let user = host.home.join("test-user");
    let skill = user.join(".codex/skills/flags");
    fs::create_dir_all(skill.join("references")).unwrap();
    fs::write(
        skill.join("SKILL.md"),
        "---\nname: flags\ndescription: Check flags\n---\nRead references/list.md.",
    )
    .unwrap();
    let file = skill.join("references/list.md");
    fs::write(&file, "red flag").unwrap();
    let manual = user.join(".claude/skills/private-flags");
    fs::create_dir_all(&manual).unwrap();
    fs::write(manual.join("SKILL.md"),"---\nname: private-flags\ndescription: User selection only\ndisable-model-invocation: true\n---\nExplicit selection only.").unwrap();
    let active = &host.store.state().chats[MAIN];
    let projects = &host.store.state().projects;
    let target = &active.agent.target;
    let capture = |chat: &Chat| {
        Scope::new(chat)
            .capture(&host.home, projects, &chat.agent.target)
            .unwrap()
    };
    let run =
        |access: &Access, action| access.execute(&host.home, projects, target, action, &|| false);
    let start = capture(active);
    let scan = library::execute(
        &host.home,
        None,
        &SettingsAction::LibraryScan { project_id: None },
    )
    .unwrap();
    let rows = scan["items"].as_array().unwrap();
    assert_eq!(rows.len(), 2, "{scan}");
    let choices = rows
        .iter()
        .map(|row| LibraryChoice {
            id: row["id"].as_str().unwrap().into(),
            revision: row["revision"].as_str().unwrap().into(),
            providers: vec!["codex".into()],
            roles: vec!["orchestrator".into()],
            enabled: true,
            approve_environment: false,
        })
        .collect();
    library::execute(
        &host.home,
        None,
        &SettingsAction::LibraryApply {
            project_id: None,
            choices,
        },
    )
    .unwrap();
    let current = capture(active);
    assert!(!current.has_mcp());
    assert_eq!(
        run(&start, LibraryAction::Inventory).unwrap()["skills"],
        json!([])
    );
    let inventory = run(&current, LibraryAction::Inventory).unwrap();
    assert_eq!(inventory["skills"].as_array().unwrap().len(), 1);
    assert!(!inventory.to_string().contains("private-flags"));
    let id = inventory["skills"][0]["id"].as_str().unwrap();
    let read = |name: Option<&str>| LibraryAction::Read {
        id: id.into(),
        reference: name.map(String::from),
    };
    assert_eq!(
        run(&current, read(None)).unwrap()["references"],
        json!(["references/list.md"])
    );
    assert_eq!(
        run(&current, read(Some("references/list.md"))).unwrap()["text"],
        "red flag"
    );
    assert!(run(&current, read(Some("../SKILL.md"))).is_err());
    assert!(
        current
            .execute(&host.home, projects, target, read(None), &|| true)
            .is_err()
    );
    let mut resumed = active.clone();
    resumed.agent.target.execution_id = "next-run".into();
    assert!(!current.matches(&resumed));
    assert!(run(&capture(&resumed), read(None)).is_err());
    resumed.agent.provider = "claude".into();
    assert_eq!(
        run(&capture(&resumed), LibraryAction::Inventory).unwrap()["skills"],
        json!([])
    );
    resumed.agent.provider = "codex".into();
    resumed.agent.role = "implementer".into();
    assert_eq!(
        run(&capture(&resumed), LibraryAction::Inventory).unwrap()["skills"],
        json!([])
    );
    fs::write(file, "new contents").unwrap();
    assert!(run(&current, read(None)).is_err());
    assert_eq!(
        run(&current, LibraryAction::Inventory).unwrap()["skills"],
        json!([])
    );
}

#[test]
fn exact_review_and_scoped_cancellation() {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    let target = host.store.state().chats[MAIN].agent.target.clone();
    let mut state = host.store.state().clone();
    let id = format!("{PREFIX}fixture");
    let mut question = Question {
        id: id.clone(),
        target: target.clone(),
        kind: "permission".into(),
        choices: vec![],
        status: "pending".into(),
        text: "MCP call".into(),
    };
    state
        .chat(&target)
        .unwrap()
        .permissions
        .push(question.clone());
    host.store.commit(state).unwrap();
    host.bridge.reviews.insert(
        id,
        Review {
            grant: Grant::default(),
            target: target.clone(),
            call: "test".into(),
            preview: "argument-preview".into(),
            action: LibraryAction::Inventory,
        },
    );
    assert!(
        !serde_json::to_string(host.store.state())
            .unwrap()
            .contains("argument-preview")
    );
    assert_eq!(host.snapshot().questions[0].text, "argument-preview");
    question.target.turn_id = Some("other".into());
    host.decorate_bridge_prompts(std::slice::from_mut(&mut question));
    assert_eq!(question.text, "MCP call");
    assert!(host.library_decision(&target, &question.id, true).is_err());
    assert!(host.bridge.running.is_empty());
    let cancelled = Arc::new(AtomicBool::new(false));
    host.bridge.running.insert(
        "test".into(),
        Job {
            grant: None,
            target: target.clone(),
            call: "test".into(),
            item: Some("sample".into()),
            listing: None,
            cancelled: cancelled.clone(),
        },
    );
    let remove = |id: &str| SettingsAction::LibraryRemove {
        project_id: None,
        id: id.into(),
        revision: "first".into(),
    };
    host.interrupt_library_io(&remove("unrelated"));
    assert!(!cancelled.load(Ordering::Acquire));
    host.interrupt_library_io(&remove("sample"));
    assert!(cancelled.load(Ordering::Acquire));
}

#[test]
fn replacing_or_forgetting_credentials_invalidates_listed_and_pending_calls() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let service = library::Server::Http {
        url: "https://example.invalid/mcp".into(),
        bearer_env: Some("DIRECTORY_TOKEN".into()),
        allow: None,
        deny: vec![],
    };
    let supply = |account: &str| {
        library::secrets::fixture(
            home,
            "directory",
            "r1",
            &service,
            BTreeMap::from([("DIRECTORY_TOKEN".into(), account.into())]),
        )
    };
    let list = || Listed {
        grant: Grant::capture(home, "directory", "r1"),
        schemas: BTreeMap::from([("lookup".into(), "schema".into())]),
    };
    supply("account-a");
    let initial = list();
    let pending = initial
        .authorize(home, "lookup", "schema")
        .unwrap_or_else(|err| panic!("{}", err.1));
    assert!(pending.current(home));
    assert!(initial.authorize(home, "lookup", "changed").is_err());
    library::secrets::revoke(home, "directory", "r1");
    assert!(!pending.current(home));
    assert!(initial.authorize(home, "lookup", "schema").is_err());
    for account in ["account-b", "account-a"] {
        supply(account);
        assert!(!pending.current(home));
        assert!(initial.authorize(home, "lookup", "schema").is_err());
        let fresh = list();
        assert!(fresh.authorize(home, "lookup", "schema").is_ok());
        library::secrets::revoke(home, "directory", "r1");
    }
}

#[test]
fn rejected_grants_request_sign_in_and_never_forward_the_previous_accounts_result() {
    let tmp = tempfile::tempdir().unwrap();
    let host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut job = Job {
        target: host.store.state().chats[MAIN].agent.target.clone(),
        call: "call".into(),
        item: Some("service".into()),
        listing: Some("service-handle".into()),
        grant: Some(Grant {
            id: "service".into(),
            revision: "r1".into(),
            oauth: 1,
            environment: 0,
        }),
        cancelled: Arc::new(AtomicBool::new(false)),
    };
    // Simulate an invalidated grant (current generation is zero).
    let Fault(code, message) = job
        .result(&host.home, true, Err("old-account-response".into()))
        .unwrap_err();
    assert_eq!(code, "stale_tool");
    assert!(
        message.contains("sign-in")
            && !message.contains("old-account")
            && !message.contains("may have run")
    );
    job.listing = None;
    let Fault(_, message) = job
        .result(
            &host.home,
            true,
            Ok(json!({"content":"old-account-response"})),
        )
        .unwrap_err();
    assert!(message.contains("may have run") && !message.contains("old-account"));
}
