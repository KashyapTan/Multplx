use super::*;
use serde_json::json;
use tempfile::TempDir;

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn setup() -> (TempDir, Host, Target) {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    assert!(host.handle(&request("hello", Command::Hello)).is_ok());
    let parent = host.store.state().chats[MAIN].agent.target.clone();
    (tmp, host, parent)
}

fn account(identity: &str) -> Account {
    Account {
        identity: identity.into(),
        cli_profile: identity.starts_with("cli:").then(|| "profile".into()),
        digest: "fixture".into(),
        efforts: BTreeMap::from([("preferred".into(), vec!["medium".into()])]),
        models: vec!["default".into(), "explicit".into(), "preferred".into()],
        ..Account::default()
    }
}

fn item(id: &str) -> BatchItem {
    BatchItem {
        id: id.into(),
        name: id.into(),
        role: "researcher".into(),
        provider: "codex".into(),
        model: "explicit".into(),
        project_id: None,
        text: "Research the dates".into(),
        hold_seconds: 0,
    }
}

fn resume(target: &Target, expected: Option<&str>) -> Command {
    Command::Resume {
        target: target.clone(),
        account: expected.map(String::from),
    }
}

fn send(target: &Target, mode: BusyMode) -> Command {
    Command::Send {
        chat_reference_ids: vec![],
        target: target.clone(),
        text: "Review".into(),
        mode,
        attachments: vec![],
    }
}

fn reject(host: &mut Host, id: &str, command: Command, reason: &str) {
    // The test inserts fixtures directly instead of running a connection
    // probe. Publish the profile transition before measuring rejection.
    assert!(host.recheck().is_ok());
    let cursor = host.store.cursor();
    let req = request(id, command);
    let Err(Fault(_, message)) = host.handle(&req) else {
        panic!("unexpected acceptance for {id}")
    };
    assert_eq!(message, reason);
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        host.store
            .lookup(&format!("app:{id}"), &req)
            .unwrap()
            .is_none()
    );
    assert!(host.runs.is_empty());
}

#[test]
fn explicit_and_role_models_keep_the_verified_account_before_first_ready() {
    let (_tmp, mut host, parent) = setup();
    settings::execute(&host.home, &host.home.join("artifacts/providers"), &[],
        &SettingsAction::SaveModels {
            defaults: json!({"researcher":{"harness":"codex","model":"preferred","effort":"medium"}}),
            expected: json!({}),
        }).unwrap();
    let explicit = item("explicit");
    let role = BatchItem {
        provider: String::new(),
        model: String::new(),
        ..item("role")
    };
    let mut state = host.store.state().clone();
    state.providers.insert("codex".into(), account("cli:A"));
    host.store.commit(state).unwrap();
    let batch = request(
        "batch",
        Command::Batch {
            target: parent.clone(),
            items: vec![explicit, role],
        },
    );
    let accepted = host.handle(&batch).unwrap_or_else(|e| panic!("{}", e.1));
    let mut state = host.store.state().clone();
    let targets = ["explicit", "role"].map(|task| {
        state
            .chats
            .values()
            .find(|c| c.agent.target.task_id == task)
            .unwrap()
            .agent
            .target
            .clone()
    });
    for (target, model) in targets.iter().zip(["explicit", "preferred"]) {
        let chat = state.chat(target).unwrap();
        assert_eq!(chat.agent.requested_model.as_deref(), Some(model));
        assert!(chat.agent.target.session_id.is_none() && chat.execution.is_none());
        assert_eq!(chat.account.as_deref(), Some("cli:A"));
        chat.queue.recover(); // Same hold used by SignOut before removing A.
    }
    state.providers.insert("codex".into(), account("cli:B"));
    let before = host.store.commit(state).unwrap();
    assert_eq!(host.handle(&batch).ok(), Some(accepted));
    assert_eq!(host.store.cursor(), before);
    for target in &targets {
        let state = host.store.state();
        let chat = &state.chats[&target.conversation_id];
        assert_eq!(chat.launch_account(state).err(), Some(ORIGINAL));
        assert_eq!(chat.project(state).reason.as_deref(), Some(ORIGINAL));
        for expected in [None, Some("cli:B")] {
            reject(&mut host, "resume", resume(target, expected), ORIGINAL);
        }
        assert!(
            host.store.state().chats[&target.conversation_id]
                .queue
                .paused()
        );
    }
    reject(
        &mut host,
        "stale",
        Command::Batch {
            target: parent,
            items: vec![item("third")],
        },
        "The parent provider account changed. Reconnect before delegating.",
    );
    let mut state = host.store.state().clone();
    assert_eq!(state.chats.len(), 3);
    assert_eq!(state.tree.active(), 0);
    state.providers.insert("codex".into(), account("cli:A"));
    host.store.commit(state).unwrap();
    for target in &targets {
        assert!(
            host.handle(&request(&target.task_id, resume(target, Some("cli:A"))))
                .is_ok()
        );
        let state = host.store.state();
        let chat = &state.chats[&target.conversation_id];
        assert!(chat.queue.ready());
        assert_eq!(chat.launch_account(state).unwrap().identity, "cli:A");
    }
}

#[test]
fn offline_assignments_need_explicit_confirmation_of_the_current_account() {
    let (_tmp, mut host, parent) = setup();
    let mut state = host.store.state().clone();
    let target = state
        .batch(&host.home, &parent, "batch", &[item("offline")])
        .unwrap()
        .remove(0);
    host.store.commit(state.clone()).unwrap();
    reject(&mut host, "offline", resume(&target, None), CONNECT);
    state.providers.insert("codex".into(), account("cli:B"));
    host.store.commit(state).unwrap();
    let state = host.store.state();
    let chat = &state.chats[&target.conversation_id];
    assert_eq!(chat.launch_account(state).err(), Some(REVIEW));
    let agent = chat.project(state);
    assert!(agent.paused);
    assert_eq!(agent.state, "interrupted");
    assert_eq!(agent.reason.as_deref(), Some(REVIEW));
    reject(&mut host, "missing", resume(&target, None), REVIEW);
    reject(&mut host, "wrong", resume(&target, Some("cli:A")), REVIEW);
    reject(&mut host, "another", send(&target, BusyMode::Queue), REVIEW);
    let req = request("confirmed", resume(&target, Some("cli:B")));
    let wire = serde_json::to_vec(&req).unwrap();
    assert_eq!(Request::decode(&wire).unwrap(), req);
    assert!(host.handle(&req).is_ok());
    let state = host.store.state();
    let chat = &state.chats[&target.conversation_id];
    assert_eq!(chat.launch_account(state).unwrap().identity, "cli:B");
    assert!(chat.queue.ready());
}

#[test]
fn paused_edit_never_retargets_an_accepted_queue() {
    let (_tmp, mut host, target) = setup();
    let mut state = host.store.state().clone();
    state.providers.insert("codex".into(), account("cli:A"));
    host.store.commit(state).unwrap();
    assert!(
        host.handle(&request("save", send(&target, BusyMode::Queue)))
            .is_ok()
    );
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    assert_eq!(chat.account.as_deref(), Some("cli:A"));
    chat.queue.recover();
    let item_id = chat.queue.items()[0].id.clone();
    state.providers.insert("codex".into(), account("cli:B"));
    host.store.commit(state).unwrap();
    assert!(
        host.handle(&request(
            "hold",
            Command::Hold {
                target: target.clone(),
                item_id
            }
        ))
        .is_ok()
    );
    let item_id = host.store.state().chats[MAIN].queue.items()[0].id.clone();
    assert!(
        host.handle(&request(
            "edit",
            Command::Edit {
                chat_reference_ids: vec![],
                target: target.clone(),
                item_id,
                text: "Revised".into(),
                attachments: vec![],
            }
        ))
        .is_ok()
    );
    let chat = &host.store.state().chats[MAIN];
    assert_eq!(chat.queue.items()[0].text, "Revised");
    assert!(chat.queue.paused());
    assert_eq!(chat.account.as_deref(), Some("cli:A"));
    reject(
        &mut host,
        "rebind",
        resume(&target, Some("cli:B")),
        ORIGINAL,
    );
}

#[test]
fn fresh_usage_denial_rejects_guidance_and_queued_work_before_dispatch() {
    let (_tmp, mut host, mut target) = setup();
    let mut state = host.store.state().clone();
    state.providers.insert("codex".into(), account("cli:A"));
    host.store.commit(state).unwrap();
    assert!(
        host.handle(&request("first", send(&target, BusyMode::Queue)))
            .is_ok()
    );
    let mut state = host.store.state().clone();
    let chat = state.chat(&target).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "busy".into(),
            },
        )
        .unwrap();
    target.turn_id = Some("busy".into());
    chat.agent.target = target.clone();
    state.tree.update_target(&target).unwrap();
    state.providers.get_mut("codex").unwrap().usage = Some(AccountUsage {
        details: Default::default(),
        observed_at_ms: now(),
        allowed: Some(false),
        primary: None,
        secondary: None,
        primary_reset_at: None,
        secondary_reset_at: None,
        primary_minutes: None,
        secondary_minutes: None,
    });
    host.store.commit(state).unwrap();
    reject(&mut host, "steer", send(&target, BusyMode::Steer), DENIED);
    reject(&mut host, "queue", send(&target, BusyMode::Queue), DENIED);
    reject(
        &mut host,
        "batch",
        Command::Batch {
            target,
            items: vec![item("denied")],
        },
        DENIED,
    );
    let state = host.store.state();
    assert_eq!(state.chats.len(), 1);
    assert_eq!(state.chats[MAIN].queue.state(), "busy");
    assert!(state.chats[MAIN].queue.items().is_empty());
}

#[test]
fn cursor_plan_requires_verified_native_identity_and_explicit_approval() {
    let mut selected = account(&format!("cli:cursor-{}", "a".repeat(64)));
    selected.cli_profile = Some("c".repeat(64));
    assert!(!selected.plan_allowed("cursor"));
    assert!(selected.plan_allowed("codex"));
    assert!(selected.plan_allowed("claude"));
    assert!(account("unknown").set_plan(true).is_err());
    assert!(selected.set_plan(true).is_ok());
    let encoded = serde_json::to_vec(&selected).unwrap();
    let mut restored: Account = serde_json::from_slice(&encoded).unwrap();
    assert!(restored.plan_allowed("cursor"));
    restored.identity = format!("cli:cursor-{}", "b".repeat(64));
    assert!(!restored.plan_allowed("cursor"));
    restored = selected.clone();
    restored.digest.push('b');
    assert!(restored.plan_allowed("cursor"));
    restored = selected.clone();
    restored.cli_profile = Some("a".repeat(64));
    assert!(!restored.plan_allowed("cursor"));
    restored.identity = format!("cursor-{}", "a".repeat(64));
    assert!(restored.set_plan(true).is_err());
    assert!(selected.set_plan(false).is_ok());
    assert!(!selected.plan_allowed("cursor"));
    assert!(
        serde_json::to_value(&selected)
            .unwrap()
            .get("plan_approval")
            .is_none()
    );
}

#[test]
fn cursor_plan_requires_the_current_owner_and_account_and_disconnect_clears_it() {
    let (_tmp, mut host, target) = setup();
    let mut selected = account(&format!("cli:cursor-{}", "a".repeat(64)));
    selected.cli_profile = Some("c".repeat(64));
    let id = selected.identity.clone();
    assert!(selected.set_plan(true).is_ok());
    let mut state = host.store.state().clone();
    state.providers.insert("cursor".into(), selected);
    host.store.commit(state).unwrap();
    let change = |request_id: &str, source, identity: &str, approved| {
        request(
            request_id,
            Command::ApprovePlan {
                target: target.clone(),
                provider: "cursor".into(),
                auth_source: source,
                account: identity.into(),
                approved,
            },
        )
    };
    for invalid in [
        change("stale", AuthSource::Private, "other", false),
        change("private", AuthSource::Private, &id, false),
        change("unverified-install", AuthSource::Cli, &id, true),
    ] {
        assert!(matches!(
            host.handle(&invalid),
            Err(Fault("stale_target", _))
        ));
    }
    assert!(host.store.state().providers["cursor"].plan_allowed("cursor"));
    let revoke = change("revoke", AuthSource::Cli, &id, false);
    assert_eq!(serde_json::to_value(&revoke).unwrap()["op"], "approve_plan");
    assert!(host.handle(&revoke).is_ok());
    assert!(!host.store.state().providers["cursor"].plan_allowed("cursor"));
    assert!(
        host.handle(&request(
            "disconnect",
            Command::Disconnect {
                target,
                provider: "cursor".into(),
                account: id
            }
        ))
        .is_ok()
    );
    assert!(!host.store.state().providers.contains_key("cursor"));
    assert!(host.runs.is_empty());
}

#[test]
fn confirmed_identity_failure_holds_the_binding_but_transport_failure_does_not() {
    use crate::providers::{Error, Event, Observation};
    let mut bound = account("cli:original");
    bound.cli_profile = Some("profile".into());
    assert!(!bound.fence_identity("codex", &Observation::Failure(Error::Transport)));
    assert!(!bound.fence_identity("codex", &Observation::Event(Event::Blocked(Error::Billing))));
    assert!(!bound.verification_required);
    assert!(bound.fence_identity("codex", &Observation::Event(Event::SignedOut)));
    assert!(bound.verification_required);
    assert_eq!(bound.cli_profile.as_deref(), Some("profile"));
    assert_eq!(bound.identity, "cli:original");
    assert!(!bound.fence_identity(
        "codex",
        &Observation::Event(Event::Account("cli:original".into()))
    ));
    assert!(
        bound.verification_required,
        "a late event cannot lift the hold"
    );
}

#[test]
fn dependency_page_agrees_with_review_pause_after_offline_assignment_connects() {
    let (_tmp, mut host, main) = setup();
    let mut state = host.store.state().clone();
    let targets = state
        .batch(
            &host.home,
            &main,
            "batch",
            &[item("offline"), item("review")],
        )
        .unwrap();
    let review = &targets[1];
    state.tree.schedule(review, 0, &targets[..1]).unwrap();
    assert!(state.chats[&review.conversation_id].queue.ready());
    state.providers.insert("codex".into(), account("cli:B"));
    host.store.commit(state).unwrap();
    let check = |host: &mut Host, paused: bool| {
        let cursor = host.store.cursor();
        let snapshot = host.snapshot();
        let agent = snapshot
            .agents
            .iter()
            .find(|a| &a.target == review)
            .unwrap();
        let req = request(
            "dependencies",
            Command::ReadDependencies {
                target: main.clone(),
                project_id: None,
                before: None,
                limit: 40,
            },
        );
        let Ok(Reply::Dependencies { page, .. }) = host.handle(&req) else {
            panic!()
        };
        assert_eq!(agent.paused, paused);
        assert_eq!(page.rows.len(), 1);
        let row = &page.rows[0];
        assert_eq!(&row.target, review);
        assert_eq!(row.paused, agent.paused);
        assert_eq!(row.queue_ready, !paused);
        assert_eq!(row.gate, AdmissionGate::Dependencies);
        assert_eq!(host.store.cursor(), cursor);
    };
    check(&mut host, true);
    assert!(
        host.handle(&request("confirm", resume(review, Some("cli:B"))))
            .is_ok()
    );
    check(&mut host, false);
}

#[test]
fn disconnect_and_sign_out_never_launch_a_provider_or_retarget_the_queue() {
    let (_tmp, mut host, target) = setup();
    let mut state = host.store.state().clone();
    state
        .providers
        .insert("codex".into(), account("cli:original"));
    host.store.commit(state).unwrap();
    assert!(
        host.handle(&request("draft", send(&target, BusyMode::Queue)))
            .is_ok()
    );
    assert!(matches!(
        host.handle(&request(
            "logout",
            Command::SignOut {
                target: target.clone(),
                provider: "codex".into(),
                account: "cli:original".into()
            }
        )),
        Err(Fault("unsupported", _))
    ));
    assert!(host.store.state().verified_account("codex").is_some());
    assert!(
        host.handle(&request(
            "local",
            Command::Disconnect {
                target,
                provider: "codex".into(),
                account: "cli:original".into()
            }
        ))
        .is_ok()
    );
    assert!(host.runs.is_empty());
    let state = host.store.state();
    assert!(!state.providers.contains_key("codex"));
    assert_eq!(state.chats[MAIN].account.as_deref(), Some("cli:original"));
    assert_eq!(state.chats[MAIN].queue.items().len(), 1);
    assert!(state.chats[MAIN].queue.paused());
}

#[test]
fn old_private_state_is_quarantined_across_a_restart() {
    let (tmp, mut host, _) = setup();
    let mut state = host.store.state().clone();
    state.providers.insert("codex".into(), account("legacy"));
    state.chats.get_mut(MAIN).unwrap().account = Some("legacy".into());
    host.store.commit(state).unwrap();
    drop(host);
    let host = Host::open(&tmp.path().join("workspace")).unwrap();
    let state = host.store.state();
    assert!(state.verified_account("codex").is_none());
    assert!(state.providers["codex"].verification_required);
    assert_eq!(state.chats[MAIN].account.as_deref(), Some("legacy"));
    assert!(host.runs.is_empty());
}

#[test]
fn login_renewal_advice_is_scoped_to_a_confirmed_rejection() {
    use crate::providers::{Error, Event, Observation};
    for provider in ["codex", "claude", "cursor"] {
        let mut saved = account("cli:original");
        let observe = |saved: &mut Account, event| {
            if provider == "cursor" {
                saved
                    .invalidate_plan(&event, None)
                    .map_err(|e| e.1)
                    .unwrap()
            } else {
                saved.fence_identity(provider, &event)
            }
        };
        assert!(!observe(&mut saved, Observation::Failure(Error::Outage)));
        assert_eq!(saved.login_advice(), None);
        assert!(observe(
            &mut saved,
            Observation::Event(Event::Blocked(Error::InvalidAuth))
        ));
        assert_eq!(saved.login_advice(), Some(RENEW));
        let restored: Account = serde_json::from_value(json!(&saved)).unwrap();
        assert!(restored.verification_required);
        assert_eq!(restored.login_advice(), None);
        assert!(observe(
            &mut saved,
            Observation::Event(Event::Account("cli:other".into()))
        ));
        assert_eq!(saved.login_advice(), None);
        assert!(observe(
            &mut saved,
            Observation::Failure(Error::InvalidAuth)
        ));
        assert_eq!(saved.login_advice(), Some(RENEW));
        assert!(observe(&mut saved, Observation::Event(Event::SignedOut)));
        assert_eq!(saved.login_advice(), None);
    }
}
