use super::*;
use serde_json::json;

fn fixture() -> (tempfile::TempDir, Host, State, Target) {
    let tmp = tempfile::tempdir().unwrap();
    let host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let chat = state.chats.get_mut(MAIN).unwrap();
    let account = setup::Account {
        identity: "cli:PRIVATE-A".into(),
        cli_profile: Some("PRIVATE-PROFILE".into()),
        digest: "PRIVATE-PACKAGE".into(),
        ..Default::default()
    };
    chat.account = Some(account.identity.clone());
    state.providers.insert("codex".into(), account);
    chat.agent.target.session_id = Some("PRIVATE-SESSION".into());
    chat.agent.target.turn_id = Some("PRIVATE-TURN".into());
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        ..Default::default()
    });
    let target = chat.agent.target.clone();
    state.tree.update_target(&target).unwrap();
    (tmp, host, state, target)
}

fn source(id: &str) -> Integration {
    let mut source = Integration::new("service", "find", digest(&id)).unwrap();
    source.native = Some(format!("mcp:{id}"));
    source.native_tool = Some(format!("tool:{id}:find"));
    source
}

fn library(revision: &str, credentials: (u64, u64)) -> Option<LibraryUse> {
    Some(LibraryUse {
        id: "service-id".into(),
        revision: revision.into(),
        credentials,
    })
}

#[test]
fn observations_require_a_submitted_current_authenticated_turn() {
    let (_dir, _host, mut state, target) = fixture();
    let source = source("PRIVATE-source");
    for invalid in [None, Some("other")] {
        state.observe_integration(&target, invalid, &source, None);
    }
    let account = Some("cli:PRIVATE-A");
    let mut other = target.clone();
    other.session_id = Some("other".into());
    state.observe_integration(&other, account, &source, None);
    state
        .chats
        .get_mut(MAIN)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .submitted = false;
    state.observe_integration(&target, account, &source, None);
    assert!(state.observations.0.is_empty());
    state
        .chats
        .get_mut(MAIN)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .submitted = true;
    let revision = state.native.revision();
    state.observe_integration(&target, account, &source, None);
    assert_ne!(revision, state.native.revision());
    let entry = state.observations.0.values().next().unwrap();
    assert_eq!(entry.execution, execution(&target));
    let owner = native::owner("codex", &state.providers["codex"]);
    assert_eq!(
        entry.view.native_id,
        Some(digest(&(&owner, "mcp", "mcp:PRIVATE-source")))
    );
    let history = serde_json::to_string(&state.observations).unwrap();
    assert!(!history.contains("PRIVATE"));
    assert!(history.contains("service") && history.contains("find"));
    let restored: History = serde_json::from_str(&history).unwrap();
    assert!(restored.0.values().all(|row| row.execution.is_none()));
    state.expire_integration_uses(&target);
    assert!(
        state
            .observations
            .0
            .values()
            .all(|row| row.execution.is_none())
    );
}

#[test]
fn observations_separate_same_name_sources_and_fence_credential_replacement() {
    let (_dir, mut host, mut state, target) = fixture();
    let account = Some("cli:PRIVATE-A");
    for id in ["first", "second", "first"] {
        state.observe_integration(&target, account, &source(id), None);
    }
    let source = source("first");
    for revision in ["one", "two"] {
        state.observe_integration(&target, account, &source, library(revision, (0, 0)));
    }
    state.observe_integration(&target, account, &source, library("expired", (9, 8)));
    state
        .chats
        .get_mut(MAIN)
        .unwrap()
        .execution
        .as_mut()
        .unwrap()
        .servers = servers::Servers::approved(&[crate::providers::ApprovedServer {
        name: "service".into(),
        revision: "approved".into(),
        entry: json!({}),
        executable_sha256: None,
    }])
    .unwrap();
    state.observe_integration(&target, account, &source, None);
    assert_eq!(state.observations.0.len(), 6);
    host.store.commit(state.clone()).unwrap();
    let views = host.integration_uses();
    assert_eq!(views.len(), 5);
    assert_eq!(views.iter().filter(|v| v.library.is_some()).count(), 2);
    assert!(
        views
            .iter()
            .any(|v| v.approved_revision.as_deref() == Some("approved") && v.native_id.is_none())
    );
    assert!(views.iter().all(|v| !v.live && v.tools == ["find"]));
    assert_eq!(
        views
            .iter()
            .map(|v| &v.id)
            .collect::<std::collections::BTreeSet<_>>()
            .len(),
        5
    );
    state.observations =
        serde_json::from_value(serde_json::to_value(&state.observations).unwrap()).unwrap();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(host.integration_uses().len(), 5);
    for key in ["profile", "account", "project", "workspace", "provider"] {
        let mut switched = state.clone();
        let chat = switched.chats.get_mut(MAIN).unwrap();
        let account = switched.providers.get_mut("codex").unwrap();
        match key {
            "profile" => account.cli_profile = Some("other".into()),
            "account" => {
                account.identity = "cli:other".into();
                chat.account = Some(account.identity.clone());
            }
            "project" => chat.agent.project_id = Some("other".into()),
            "workspace" => {
                chat.agent.target.home_id = "other".into();
                let prior = &views[0];
                assert_ne!(
                    scope(chat, &native::owner("codex", account)),
                    state
                        .observations
                        .0
                        .values()
                        .find(|r| r.view.id == prior.id)
                        .unwrap()
                        .scope
                );
                continue;
            }
            _ => chat.agent.provider = "claude".into(),
        }
        host.store.commit(switched).unwrap();
        assert!(host.integration_uses().is_empty(), "{key}");
    }
}

#[test]
fn observations_keep_a_bounded_history_and_distinct_tool_keys() {
    let (_dir, _host, mut state, target) = fixture();
    for index in 0..MAX_USES + 4 {
        let mut source = source("first");
        source.tool = format!("tool_{index}");
        state.observe_integration(&target, Some("cli:PRIVATE-A"), &source, None);
    }
    assert_eq!(state.observations.0.len(), MAX_USES);
    assert_eq!(
        state
            .observations
            .0
            .values()
            .map(|row| &row.view.id)
            .collect::<std::collections::BTreeSet<_>>()
            .len(),
        1
    );
}
