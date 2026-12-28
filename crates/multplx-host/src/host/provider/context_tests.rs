use super::*;

#[test]
fn context_window_tracks_workspace_session_model_and_account_without_clearing_history() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    host.connected = true;
    let mut state = host.store.state().clone();
    let window = ContextWindow {
        used_tokens: 7,
        capacity_tokens: 100,
    };
    let mut legacy = serde_json::to_value(&state.chats[MAIN].agent).unwrap();
    assert!(legacy.get("context_window").is_none());
    legacy["usage"] = serde_json::json!({"input_tokens": 12345, "output_tokens": 500});
    let old: Agent = serde_json::from_value(legacy).unwrap();
    assert!(old.context_window.is_none());

    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:fixture".into(),
            cli_profile: Some("profile".into()),
            digest: "build".into(),
            models: vec!["one".into(), "two".into()],
            ..Default::default()
        },
    );
    let chat = state.chats.get_mut(MAIN).unwrap();
    chat.account = Some("cli:fixture".into());
    chat.agent.target.session_id = Some("provider-session".into());
    chat.agent.actual_model = Some("one".into());
    chat.agent.requested_model = Some("one".into());
    chat.agent.usage = old.usage;
    chat.agent.context_window = Some(window);
    let target = chat.agent.target.clone();
    state.tree.update_target(&target).unwrap();
    host.store.commit(state).unwrap();
    let first = host.snapshot().agents.remove(0);
    assert_eq!(first.context_window, Some(window));

    let create = Request {
        id: "fresh".into(),
        v: VERSION,
        command: Command::CreateWorkspaceSession {
            target,
            expected_workspace_session_id: MAIN.into(),
        },
    };
    host.handle(&create)
        .unwrap_or_else(|err| panic!("{}", err.1));
    let fresh = host.snapshot().agents.remove(0);
    assert_ne!(fresh.target.conversation_id, MAIN);
    assert!(fresh.context_window.is_none());
    assert!(fresh.usage.is_none());
    assert_eq!(
        host.snapshot_for(MAIN).agents[0].context_window,
        Some(window)
    );

    let select = Request {
        id: "prior".into(),
        v: VERSION,
        command: Command::SelectWorkspaceSession {
            expected_workspace_session_id: fresh.target.conversation_id.clone(),
            target: fresh.target,
            workspace_session_id: MAIN.into(),
        },
    };
    host.handle(&select)
        .unwrap_or_else(|err| panic!("{}", err.1));
    let restored = host.snapshot().agents.remove(0);
    assert_eq!(restored.context_window, Some(window));
    assert_eq!(restored.usage, first.usage);

    // Reserve in a staged copy. Before provider launch the new execution
    // has no context reading, even when resuming the very same session.
    let mut staged = host.store.state().clone();
    let previous = restored.target;
    staged
        .chat(&previous)
        .unwrap()
        .apply(
            "continue",
            &Command::Send {
                chat_reference_ids: vec![],
                target: previous.clone(),
                mode: BusyMode::Queue,
                text: "Continue".into(),
                attachments: vec![],
            },
        )
        .unwrap_or_else(|err| panic!("{}", err.1));
    let current = staged.reserve_turn(&previous).unwrap().unwrap();
    assert_ne!(current.execution_id, previous.execution_id);
    assert_eq!(current.session_id, previous.session_id);
    assert!(staged.chats[MAIN].agent.context_window.is_none());
    assert_eq!(staged.chats[MAIN].agent.usage, first.usage);

    for (model, account) in [("two", "cli:fixture"), ("one", "cli:other")] {
        let mut state = host.store.state().clone();
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.agent.requested_model = Some(model.into());
        chat.account = Some(account.into());
        host.store.commit(state).unwrap();
        let unavailable = host.snapshot().agents.remove(0);
        assert!(unavailable.context_window.is_none());
        assert_eq!(unavailable.usage, first.usage);
    }
}
