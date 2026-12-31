use super::*;

fn empty() -> Chat {
    let tmp = tempfile::tempdir().unwrap();
    let host = Host::open(&tmp.path().join("workspace")).unwrap();
    host.store.state().chats[MAIN].clone()
}

fn send(chat: &mut Chat, id: &str, text: &str, files: &[&str], references: &[&str]) {
    chat.apply(
        id,
        &Command::Send {
            target: chat.agent.target.clone(),
            text: text.into(),
            attachments: files.iter().map(|s| s.to_string()).collect(),
            chat_reference_ids: references.iter().map(|s| s.to_string()).collect(),
            mode: BusyMode::Queue,
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
}

fn start(chat: &mut Chat) {
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let title = chat.reserve_title();
    assert!(chat.reserve_title().is_none());
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    chat.agent.target.turn_id = Some("turn".into());
    chat.agent.target.session_id = Some("session".into());
    chat.agent.target.execution_id = "execution".into();
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        new_session: true,
        title,
        ..Default::default()
    });
}

#[test]
fn title_has_one_opportunity_guarded_by_source_name_and_turn() {
    let mut chat = empty();
    assert!(chat.saved_title().is_none());
    send(&mut chat, "message", "Plan the launch", &[], &[]);
    assert_eq!(chat.session_title(), "Launch plan");
    let mut restored: Chat = serde_json::from_value(serde_json::to_value(&chat).unwrap()).unwrap();
    start(&mut restored);
    assert!(!restored.accept_title("turn", "Launch schedule"));
    assert_eq!(restored.session_title(), "Launch plan");
    start(&mut chat);
    assert!(!chat.clone().accept_title("other", "Launch schedule"));
    let mut renamed = chat.clone();
    renamed.agent.name = "Manual title".into();
    assert!(!renamed.accept_title("turn", "Launch schedule"));
    assert_eq!(renamed.session_title(), "Manual title");
    let mut edited = chat.clone();
    edited.title.as_mut().unwrap().text = "User edits".into();
    assert!(!edited.accept_title("turn", "Launch schedule"));
    assert_eq!(edited.session_title(), "User edits");
    let mut old = chat.clone();
    old.title.as_mut().unwrap().source = "other".into();
    assert!(!old.accept_title("turn", "Launch schedule"));
    let mut failed = chat.clone();
    failed.execution.as_mut().unwrap().submitted = false;
    assert!(!failed.accept_title("turn", "Launch schedule"));
    assert!(chat.accept_title("turn", "Launch schedule"));
    assert!(!chat.accept_title("turn", "Launch review"));
    send(&mut chat, "second", "Build a prototype", &[], &[]);
    assert_eq!(chat.session_title(), "Launch schedule");
    assert_eq!(chat.session_preview(), "Plan the launch");
    assert_eq!(chat.display_name(), "Orchestrator");
    assert!(chat.reserve_title().is_none());
}

#[test]
fn queued_title_tracks_edits_and_forgets_deleted_content() {
    let mut chat = empty();
    send(&mut chat, "message", "Plan the launch", &[], &[]);
    let target = chat.agent.target.clone();
    let item = |c: &Chat| c.queue.items()[0].id.clone();
    chat.apply(
        "hold",
        &Command::Hold {
            target: target.clone(),
            item_id: item(&chat),
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    chat.apply(
        "edit",
        &Command::Edit {
            target: target.clone(),
            item_id: item(&chat),
            text: "Review the rollout".into(),
            attachments: vec![],
            chat_reference_ids: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(chat.session_title(), "Rollout review");
    chat.apply(
        "delete",
        &Command::Delete {
            target,
            item_id: item(&chat),
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(chat.title.is_none());
    assert!(chat.session_title().is_empty());
}

#[test]
fn legacy_chats_explicit_names_and_delegations_are_never_renamed() {
    let mut chat = empty();
    chat.agent.name = "Chosen name".into();
    send(&mut chat, "message", "Plan the launch", &[], &[]);
    assert!(chat.title.is_none());
    assert_eq!(chat.session_title(), "Chosen name");
    let mut legacy = serde_json::to_value(&chat).unwrap();
    legacy["agent"]["name"] = serde_json::json!("Orchestrator");
    legacy.as_object_mut().unwrap().remove("title");
    let mut old: Chat = serde_json::from_value(legacy).unwrap();
    send(&mut old, "second", "Review the rollout", &[], &[]);
    assert_eq!(old.session_title(), "Plan the launch");
    assert!(old.title.is_none());
    let mut child = empty();
    child.agent.parent_id = Some("parent".into());
    send(&mut child, "child", "Review the rollout", &[], &[]);
    assert!(child.title.is_none());
}

#[test]
fn attachments_references_secrets_skills_long_text_and_unsupported_providers_stay_local() {
    let fresh = empty();
    let long = format!("Plan the launch {}", "ø".repeat(MAX_INPUT));
    for (provider, text, files, references) in [
        ("claude", "Plan the launch", &[][..], &[][..]),
        ("cursor", "Plan the launch", &[], &[]),
        ("codex", "Plan the launch", &["file"][..], &[]),
        ("codex", "Plan the launch", &[], &["ref"][..]),
        ("codex", long.as_str(), &[], &[]),
        ("codex", "Private secret references (sample)", &[], &[]),
        ("codex", "Use secret-ABC for verification", &[], &[]),
        ("codex", "  /inspect the files", &[], &[]),
        ("codex", "Ask @Writer for the files", &[], &[]),
        ("codex", "Open /private/data", &[], &[]),
        ("codex", "Run \u{2063}MULTPLX_OP:hidden", &[], &[]),
    ] {
        let mut chat = fresh.clone();
        chat.agent.provider = provider.into();
        send(&mut chat, "message", text, files, references);
        assert_eq!(
            chat.session_title(),
            if text.starts_with("Plan") {
                "Launch plan"
            } else {
                "New conversation"
            }
        );
        start(&mut chat);
        assert!(!chat.accept_title("turn", "Launch schedule"));
    }
}

#[test]
fn short_grounded_titles_cannot_echo_prompts_or_expose_tool_context() {
    let source = "Plan the launch";
    for text in [
        "",
        "launch",
        "plan the LAUNCH",
        "Plan the launch!",
        "Release schedule",
        "the review",
        "Launch\nreview",
        "Launch \u{2063}hidden",
        "Launch password",
        "Launch /tmp/private",
        "Launch tool_call",
        "Launch Alice",
        "Launch session-12",
        "Launch review plan design issue summary timeline",
        "Launch ##",
        "Launch secret-123",
    ] {
        assert_eq!(generated_title(text, source), None, "{text}");
    }
    assert_eq!(
        generated_title("Launch schedule", source),
        Some("Launch schedule")
    );
    assert_eq!(
        generated_title("Revue déploiement", "Fais une revue du déploiement"),
        Some("Revue déploiement")
    );
    for text in [
        source,
        "Release",
        "Review",
        "Can you please summarize all the new release notes?",
        "Explain this",
        "研究",
        "💡",
        "Create a calendar that shows all the incoming customer requests",
    ] {
        let title = local_title(text);
        assert!(
            (2..=6).contains(&title.split_whitespace().count()),
            "{title}"
        );
        assert!(title.chars().count() <= MAX_TITLE);
        assert_ne!(normalized(text), normalized(&title));
    }
}
