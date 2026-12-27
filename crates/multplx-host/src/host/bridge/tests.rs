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
    let run = |access: &Access, action| {
        access
            .execute(&host.home, projects, target, action, &|| false)
            .map(|output| output.value)
    };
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
            conversation_id: None,
            id: row["id"].as_str().unwrap().into(),
            revision: row["revision"].as_str().unwrap().into(),
            providers: vec!["codex".into()],
            roles: vec!["orchestrator".into()],
            enabled: true,
            approve_environment: false,
            approve_env_file: None,
            autostart: false,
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
            integration: None,
            reads_skill: false,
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
        query: None,
        query_digest: None,
        legacy_sse: false,
        headers: Default::default(),
        literals: Default::default(),
        automatic: false,
        options: Default::default(),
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
        catalog: "catalog".into(),
        schemas: Arc::new(BTreeMap::from([("lookup".into(), "schema".into())])),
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
        integration: None,
        reads_skill: false,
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
            Ok(json!({"content":"old-account-response"}).into()),
        )
        .unwrap_err();
    assert!(message.contains("may have run") && !message.contains("old-account"));
}

// Real assignment, queue and permission owners. The synthetic provider turns
// share a server and call name so only the exact target can distinguish them.
fn two_turns() -> (tempfile::TempDir, Host, Target, Target) {
    let dir = tempfile::tempdir().unwrap();
    let mut host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let items = ["first", "second"].map(|name| BatchItem {
        id: name.into(),
        name: name.into(),
        role: "researcher".into(),
        text: "Look up one entry".into(),
        project_id: None,
        provider: "fixture".into(),
        model: "test".into(),
        hold_seconds: 0,
    });
    let mut targets = state.batch(&host.home, &main, "readers", &items).unwrap();
    for target in &mut targets {
        assert!(state.tree.admit(target, now()).unwrap());
        let chat = state.chat(target).unwrap();
        let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
            panic!()
        };
        let provider_turn_id = format!("turn-{turn_id}");
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Started {
                    provider_turn_id: provider_turn_id.clone(),
                },
            )
            .unwrap();
        target.turn_id = Some(provider_turn_id);
        target.session_id = Some(format!("session-{}", target.task_id));
        target.execution_id = format!("execution-{turn_id}");
        chat.agent.target = target.clone();
        chat.execution = Some(provider::Dispatch {
            submitted: true,
            ..Default::default()
        });
        state.tree.update_target(target).unwrap();
    }
    host.store.commit(state).unwrap();
    (dir, host, targets.remove(0), targets.remove(0))
}

fn running_lookup(host: &mut Host, target: &Target) -> Arc<AtomicBool> {
    let cancelled = Arc::new(AtomicBool::new(false));
    host.bridge.running.insert(
        tools::request_id(target, "lookup"),
        Job {
            integration: None,
            reads_skill: false,
            target: target.clone(),
            call: "lookup".into(),
            item: Some("directory".into()),
            listing: None,
            grant: None,
            cancelled: cancelled.clone(),
        },
    );
    cancelled
}

#[test]
fn stop_library_expires_the_pending_review_without_granting_permission() {
    let (_dir, mut host, target, other) = two_turns();
    let neighbor = running_lookup(&mut host, &other);
    let id = format!("{PREFIX}{}", tools::request_id(&target, "lookup"));
    let mut state = host.store.state().clone();
    assert!(
        state
            .request_permission(Question {
                id: id.clone(),
                target: target.clone(),
                kind: "permission".into(),
                choices: vec![],
                status: "pending".into(),
                text: "One MCP tool call".into(),
            })
            .unwrap()
    );
    let queue = &mut state.chat(&target).unwrap().queue;
    assert_eq!(queue.state(), "blocked");
    assert!(matches!(
        queue
            .apply(
                "stop",
                QueueCommand::Stop {
                    turn_id: target.turn_id.clone()
                }
            )
            .unwrap(),
        Some(QueueEffect::Interrupt { .. })
    ));
    host.store.commit(state).unwrap();
    host.bridge.reviews.insert(
        id.clone(),
        Review {
            target: target.clone(),
            call: "lookup".into(),
            grant: Grant::default(),
            preview: "Lookup preview".into(),
            action: LibraryAction::Call {
                id: "directory".into(),
                tool: "lookup".into(),
                arguments: json!({}),
                schema_digest: "schema".into(),
            },
        },
    );
    host.stop_library(&target)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(!host.bridge.reviews.contains_key(&id));
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    assert!(chat.permissions.is_empty());
    assert_eq!(chat.queue.state(), "stopping");
    assert!(state.history.decision(&target, &id, true).is_err());
    assert!(host.library_decision(&target, &id, true).is_err());
    assert!(!host.has_library_io(Some(&target)));
    assert!(!neighbor.load(Ordering::Acquire));
    assert_eq!(state.chat(&other).unwrap().queue.state(), "busy");
    let cursor = host.store.cursor();
    host.stop_library(&target)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn stop_library_cancels_only_the_exact_job_and_suppresses_late_results() {
    let (_dir, mut host, target, other) = two_turns();
    let cancelled = running_lookup(&mut host, &target);
    let neighbor = running_lookup(&mut host, &other);
    let mut stale = target.clone();
    stale.turn_id = Some("prior-turn".into());
    host.stop_library(&stale)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(!cancelled.load(Ordering::Acquire));
    host.stop_library(&target)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(cancelled.load(Ordering::Acquire));
    assert!(!neighbor.load(Ordering::Acquire));
    let result = |actor: &Target| {
        host.bridge.running[&tools::request_id(actor, "lookup")].result(
            &host.home,
            true,
            Ok(json!("result").into()),
        )
    };
    assert!(matches!(result(&target), Err(Fault("interrupted", _))));
    assert_eq!(
        result(&other).ok().map(|output| output.value),
        Some(json!("result"))
    );
    // Keep the cancelled job visible until its I/O callback settles.
    assert!(host.has_library_io(Some(&target)));
    host.finish_library(
        &tools::request_id(&target, "lookup"),
        Ok(json!("late").into()),
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(!host.has_library_io(Some(&target)));
    assert!(host.has_library_io(Some(&other)));
    assert!(!neighbor.load(Ordering::Acquire));
}

#[test]
fn skill_activity_reports_only_verified_public_fields() {
    let value = Ok(json!({"name":"use-db", "text":"PRIVATE", "path":"/PRIVATE"}));
    assert_eq!(
        skill_activity(&value, false),
        ("Automatic skill read · use-db".into(), "completed")
    );
    assert_eq!(
        skill_activity(&value, true),
        ("Selected skill read · use-db".into(), "completed")
    );
    assert_eq!(
        skill_activity(&Ok(json!({"name":"/private/file"})), false).0,
        "Automatic skill read"
    );
    assert_eq!(
        skill_activity(&Err(Fault("stale", "PRIVATE".into())), false),
        ("Skill read".into(), "failed")
    );
}

#[test]
fn shared_catalog_pages_authorize_only_returned_schemas_on_the_same_grant() {
    let tmp = tempfile::tempdir().unwrap();
    let grant = Grant::capture(tmp.path(), "server", "r1");
    let page = |catalog: &str, name: &str| json!({"catalog_digest":catalog, "tools":[{"name":name,"schema_digest":"hash"}]});
    let first = Listed::page(None, grant.clone(), &page("a", "one")).unwrap();
    assert!(first.authorize(tmp.path(), "two", "hash").is_err());
    let next = Listed::page(Some(first), grant.clone(), &page("a", "two")).unwrap();
    assert!(next.authorize(tmp.path(), "one", "hash").is_ok());
    assert!(next.authorize(tmp.path(), "two", "hash").is_ok());
    let changed = Listed::page(Some(next.clone()), grant, &page("b", "two")).unwrap();
    assert!(changed.authorize(tmp.path(), "one", "hash").is_err());
    let grant = Grant::capture(tmp.path(), "server", "r2");
    let replaced = Listed::page(Some(next), grant, &page("a", "two")).unwrap();
    assert!(replaced.authorize(tmp.path(), "one", "hash").is_err());
}

const PIXEL: &str =
    "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=";

fn private_output() -> Output {
    let mut result =
        Output::from(json!({"content":[{"type":"text","text":"private result"}],"isError":false}));
    result
        .images
        .push(crate::media::ImagePayload::from_base64(PIXEL, Some("image/png")).unwrap());
    result
}

#[test]
fn captured_library_images_stay_in_activity_and_return_only_this_turns_handle() {
    let (_dir, mut host, target, other) = two_turns();
    let mut state = host.store.state().clone();
    let mut output = private_output();
    state
        .record_library_output(&host.home, &target, "first", &mut output)
        .unwrap();
    host.store.commit(state).unwrap();
    let mut state = host.store.state().clone();
    let images = state.turn_images(&target).unwrap();
    assert_eq!(images.len(), 1);
    let image = &images[0];
    let handle = tools::image_handle(&target, image);
    assert_eq!(handle.len(), 64);
    assert_ne!(handle, tools::image_handle(&other, image));
    assert_eq!(
        output.value["images"],
        json!([{"id":handle,"mime":"image/png","size":image.size}])
    );
    assert!(
        output.value["image_hint"]
            .as_str()
            .unwrap()
            .contains("show")
    );
    assert!(output.images.is_empty());
    let reply = output.value.to_string();
    for private in [PIXEL, &image.id, &image.sha256] {
        assert!(!reply.contains(private));
    }
    let row = state.chats[&target.conversation_id]
        .agent
        .messages
        .last()
        .unwrap();
    assert_eq!(
        row.id,
        format!("{}:tool:library:first", target.execution_id)
    );
    assert_eq!(
        (row.role.as_str(), row.status.as_str()),
        ("system", "completed")
    );
    assert_eq!(row.images, images);
    let serialized = serde_json::to_string(&state).unwrap();
    assert!(!serialized.contains(PIXEL));
    assert!(!serialized.contains("private result"));
    assert!(!serialized.contains(&handle));
    let select = || vec![crate::media::Selection::Existing(image.id.clone())];
    assert!(state.turn_images(&other).unwrap().is_empty());
    assert!(state.show_images(&host.home, &other, select()).is_err());
    assert_eq!(
        state.show_images(&host.home, &target, select()).unwrap(),
        images
    );
    let row = state.chats[&target.conversation_id]
        .agent
        .messages
        .last()
        .unwrap();
    assert_eq!(row.role, "assistant");
    assert_eq!(row.images, images);
}

#[test]
fn unavailable_image_storage_warns_without_changing_service_completion_or_retrying() {
    let (dir, host, target, _) = two_turns();
    let unavailable = dir.path().join("ordinary-file");
    fs::write(&unavailable, "unchanged").unwrap();
    let mut state = host.store.state().clone();
    let mut output = private_output();
    state
        .record_library_output(&unavailable, &target, "storage", &mut output)
        .unwrap();
    assert_eq!(fs::read_to_string(&unavailable).unwrap(), "unchanged");
    assert_eq!(output.value["isError"], false);
    assert!(output.value["warning"].is_string());
    assert!(output.value.get("images").is_none());
    assert!(state.turn_images(&target).unwrap().is_empty());
    let row = state.chats[&target.conversation_id]
        .agent
        .messages
        .last()
        .unwrap();
    assert_eq!(row.status, "completed");
    assert!(row.text.contains("could not be displayed"));
    let mut failed = private_output();
    failed.value["isError"] = json!(true);
    state
        .record_library_output(&host.home, &target, "failed", &mut failed)
        .unwrap();
    assert!(failed.value.get("images").is_none());
    assert!(state.turn_images(&target).unwrap().is_empty());
    assert_eq!(
        state.chats[&target.conversation_id]
            .agent
            .messages
            .last()
            .unwrap()
            .status,
        "failed"
    );
}

#[test]
fn cancelled_or_superseded_library_jobs_drop_private_images_before_capture() {
    let (_dir, mut host, target, _) = two_turns();
    let cancelled = running_lookup(&mut host, &target);
    let key = tools::request_id(&target, "lookup");
    let job = host.bridge.running.get_mut(&key).unwrap();
    job.grant = Some(Grant::capture(&host.home, "fixture", "r1"));
    assert!(matches!(
        job.result(&host.home, false, Ok(private_output())),
        Err(Fault("interrupted", _))
    ));
    cancelled.store(true, Ordering::Release);
    assert!(matches!(
        job.result(&host.home, true, Ok(private_output())),
        Err(Fault("interrupted", _))
    ));
    cancelled.store(false, Ordering::Release);
    job.grant.as_mut().unwrap().oauth += 1;
    assert!(matches!(
        job.result(&host.home, true, Ok(private_output())),
        Err(Fault("stale_tool", _))
    ));
    assert!(host.store.state().turn_images(&target).unwrap().is_empty());
    assert!(!host.home.join("artifacts/chat-images").exists());
}
