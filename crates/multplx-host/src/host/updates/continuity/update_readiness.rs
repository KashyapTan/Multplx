use super::*;
use tempfile::TempDir;

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("Workspace")).unwrap();
    apply(&mut host, "hello", Command::Hello);
    host
}

fn apply(host: &mut Host, id: &str, command: Command) {
    host.handle(&Request {
        v: VERSION,
        id: id.into(),
        command,
    })
    .unwrap_or_else(|e| panic!("{} {}", e.0, e.1));
}

fn additional(host: &mut Host, id: &str) -> Target {
    let state = host.store.state();
    let previous = state.selected_session().to_owned();
    let target = state.chats[&previous].agent.target.clone();
    apply(
        host,
        id,
        Command::CreateWorkspaceSession {
            target,
            expected_workspace_session_id: previous,
        },
    );
    let state = host.store.state();
    state.chats[state.selected_session()].agent.target.clone()
}

#[test]
fn recovery_requires_the_exact_saved_workspace_for_each_main() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let first = host.store.state().chats[MAIN].agent.target.clone();
    let second = additional(&mut host, "second");
    let third = additional(&mut host, "third");
    let state = host.store.state();
    let original = host.scratch(&first).unwrap();
    let later = host.scratch(&second).unwrap();
    assert_ne!(original, later);
    assert_eq!(
        host.saved_workspace(state, &first).ok().unwrap().0,
        original
    );
    assert_eq!(host.saved_workspace(state, &second).ok().unwrap().0, later);
    assert!(host.saved_workspace(state, &third).is_err());
    assert!(!host.scratch_path(&third).exists());
    // An existing directory belonging to another session cannot stand in.
    std::os::unix::fs::symlink(&original, host.scratch_path(&third)).unwrap();
    assert!(host.saved_workspace(state, &third).is_err());
}

fn delivered(state: &mut State, home: &Path, main: &Target, i: usize) -> Target {
    let item = BatchItem {
        id: format!("worker-{i}"),
        role: "researcher".into(),
        name: "Reader".into(),
        text: "Read the assignment".into(),
        project_id: None,
        provider: "codex".into(),
        model: "fixture".into(),
        hold_seconds: 0,
    };
    let mut child = state
        .batch(home, main, &format!("batch-{i}"), &[item])
        .unwrap()
        .remove(0);
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    for event in [
        TurnEvent::Started {
            provider_turn_id: "read".into(),
        },
        TurnEvent::Terminal {
            outcome: Outcome::Completed,
        },
        TurnEvent::Verified {
            provider_turn_id: "read".into(),
            outcome: Outcome::Completed,
        },
    ] {
        chat.queue.observe(&turn_id, event).unwrap();
    }
    child.session_id = Some(format!("saved-worker-{i}"));
    chat.agent.target = child.clone();
    state.tree.update_target(&child).unwrap();
    if i < 2 {
        state.tree.ask(&child, "question", "Continue?").unwrap();
        let answer = state
            .tree
            .answer(&child, "answer", "question", "Yes")
            .unwrap();
        state.tree.submitted(&child, &answer.id).unwrap();
        state.tree.reply(&child, &answer.id, "Received").unwrap();
    }
    assert!(!state.tree.wait(&child, "observer", "future", None).unwrap());
    let proof = format!("proof-{i}");
    state
        .tree
        .record(
            &child,
            Evidence {
                id: proof.clone(),
                summary: "Checked".into(),
                verified: true,
                target: Some(child.clone()),
                path: None,
            },
        )
        .unwrap();
    state
        .tree
        .report(&child, "complete", "done", "Checked", Some(&proof))
        .unwrap();
    state
        .tree
        .deliver(main, &child, "accept", "Delivered")
        .unwrap();
    child
}

#[test]
fn update_quit_retains_nine_dormant_waits_and_two_settled_replies() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let mut roots = [
        host.store.state().chats[MAIN].agent.target.clone(),
        additional(&mut host, "second"),
        additional(&mut host, "third"),
    ];
    let mut state = host.store.state().clone();
    // The cargo test binary has no paired app. Use an actual synthetic
    // manifest so both preflight and the command's fresh observation run.
    host.runtime = crate::upgrade::Runtime::test_bundle(tmp.path(), 4);
    state.upgrades = Default::default();
    state.verify_upgrades(&host);
    let mut workers = Vec::new();
    for (i, t) in roots.iter_mut().enumerate() {
        workers.push(delivered(&mut state, &host.home, t, i));
        let chat = state.chat(t).unwrap();
        t.session_id = Some(format!("saved-main-{i}"));
        chat.agent.target = t.clone();
        state.tree.update_target(t).unwrap();
        for n in 0..=i {
            assert!(
                !state
                    .tree
                    .wait(t, &format!("wait-{n}"), "later", None)
                    .unwrap()
            );
        }
    }
    for t in roots.iter().chain(workers.iter()) {
        assert!(state.tree.quiescent(t).is_err());
        state.tree.update_ready(t).unwrap();
    }
    let before = serde_json::to_vec(&state.tree).unwrap();
    assert!(state.require_update_idle("codex").is_ok());
    host.store.commit(state).unwrap();
    let cursor = host.store.cursor();
    host.require_drain(cursor, true)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(
        serde_json::to_vec(&host.store.state().tree).unwrap(),
        before
    );
    apply(
        &mut host,
        "update-quit",
        Command::QuitForUpdate {
            target: roots.last().unwrap().clone(),
            cursor,
        },
    );
    host.drain().unwrap_or_else(|e| panic!("{}", e.1));
    assert!(matches!(host.settle_quit("update-quit"), Ok(true)));
    drop(host);
    let reopened = open(&tmp);
    let state = reopened.store.state();
    let mut restored = state.tree.clone();
    assert!(state.require_update_idle("codex").is_ok());
    for t in roots.iter().chain(workers.iter()) {
        let current = &state.chats[&t.conversation_id].agent.target;
        assert_ne!(current.owner_id, t.owner_id);
        assert_eq!(current.session_id, t.session_id);
        assert!(restored.quiescent(current).is_err());
        if current.is_main() {
            restored
                .startup(current, "later", "started", "Wake")
                .unwrap();
            assert!(restored.update_ready(current).is_err());
        }
    }
    assert_eq!(restored.due(now()).len(), 6);
    assert!(restored.due(now()).is_empty());
}

#[test]
fn no_session_still_fences_runnable_work_decisions_and_notices() {
    let tmp = TempDir::new().unwrap();
    let host = open(&tmp);
    let state = host.store.state();
    let t = &state.chats[MAIN].agent.target;
    assert!(t.session_id.is_none());
    assert!(state.require_update_idle("codex").is_ok());
    let mut candidate = state.clone();
    candidate.tree.ask(t, "decision", "Ready?").unwrap();
    assert!(candidate.require_update_idle("codex").is_err());
    let mut candidate = state.clone();
    candidate
        .tree
        .wait(t, "timer", "later", Some(u64::MAX))
        .unwrap();
    assert!(candidate.require_update_idle("codex").is_err());
    let mut candidate = state.clone();
    candidate.tree.wait(t, "notice", "later", None).unwrap();
    candidate
        .tree
        .startup(t, "later", "started", "Wake")
        .unwrap();
    assert!(candidate.require_update_idle("codex").is_err());
    let mut candidate = state.clone();
    candidate
        .chat(t)
        .unwrap()
        .queue
        .apply(
            "send",
            QueueCommand::Send {
                message: queue::Message {
                    id: "send".into(),
                    text: "queued".into(),
                    attachments: vec![],
                },
                mode: BusyMode::Queue,
                expected_turn: None,
            },
        )
        .unwrap();
    assert!(candidate.require_update_idle("codex").is_err());
}

#[test]
fn first_bundle_review_survives_its_own_compaction_hold_but_not_new_work() {
    let tmp = TempDir::new().unwrap();
    let host = open(&tmp);
    let mut state = host.store.state().clone();
    state.upgrades = Default::default();
    let first = crate::upgrade::Runtime::test_bundle(tmp.path(), 41);
    state
        .upgrades
        .inspect_test_bundle(&first, &state.inventory());
    assert!(state.upgrades.blocked("codex").is_none());
    let mut target = state.chats[MAIN].agent.target.clone();
    target.session_id = Some("existing-session".into());
    state.chats.get_mut(MAIN).unwrap().agent.target = target.clone();
    state.tree.update_target(&target).unwrap();
    let before = state.chats[MAIN].project(&state).compact_unavailable;
    state.upgrades.simulate_previous_owner_exit();
    let next = crate::upgrade::Runtime::test_bundle(tmp.path(), 42);
    let reviewed = state
        .upgrades
        .inspect_test_bundle(&next, &state.inventory());
    assert!(!state.upgrades.bundle_current());
    assert_ne!(
        before,
        state.chats[MAIN].project(&state).compact_unavailable
    );
    // Recover rechecks the installation after showing the user the review.
    let inventory = state.inventory();
    state.upgrades.inspect_test_bundle(&next, &inventory);
    let mut changed = inventory.clone();
    changed[0].target.revision += 1;
    assert!(state.upgrades.apply(&reviewed, &changed).is_err());
    state.upgrades.apply(&reviewed, &inventory).unwrap();
    assert!(state.upgrades.bundle_current());
}

#[test]
fn homebrew_handoff_consumes_only_the_previous_settled_update_quit() {
    use crate::upgrade::homebrew::tests::{ID, command, install};
    for requested in [true, false] {
        let tmp = TempDir::new().unwrap();
        let home = tmp.path().join("Workspace");
        let launch = |runtime| {
            let store = Store::open(&home, State::initial).unwrap();
            let mut host = Host::restore(&home, store, runtime).unwrap();
            apply(&mut host, "hello", Command::Hello);
            host
        };
        let mut old = launch(install(tmp.path(), 41, 300));
        let cursor = old.store.cursor();
        let target = old.store.state().chats[MAIN].agent.target.clone();
        // A normal quit with the same caller ID grants no update authority.
        let quit = if requested {
            Command::QuitForUpdate { target, cursor }
        } else {
            Command::QuitConfirmed { target, cursor }
        };
        apply(&mut old, ID, quit);
        old.drain().unwrap_or_else(|e| panic!("{}", e.1));
        let mut settled = old.store.state().clone();
        settled.upgrades.simulate_previous_owner_exit();
        old.store.commit(settled).unwrap();
        assert!(matches!(old.settle_quit(ID), Ok(true)));
        drop(old);

        let runtime = install(tmp.path(), 42, 200);
        let mut new = launch(runtime.clone());
        let state = new.store.state();
        let action = command(&state.upgrades);
        let target = state.chats[MAIN].agent.target.clone();
        let req = Request {
            v: VERSION,
            id: "confirm".into(),
            command: Command::Update { target, action },
        };
        let wire = serde_json::to_vec(&req).unwrap();
        let reply = new.handle(&Request::decode(&wire).unwrap());
        if requested {
            let response = reply.unwrap_or_else(|e| panic!("{} {}", e.0, e.1));
            assert!(matches!(response, Reply::Receipt {status,..} if status=="saved"));
        } else {
            assert!(reply.is_err())
        }
        assert_eq!(new.store.state().upgrades.bundle_current(), requested);
        drop(new);
        for _ in 0..2 {
            let reopened = launch(runtime.clone());
            assert_eq!(reopened.store.state().upgrades.bundle_current(), requested);
            assert!(reopened.brew_handoff.is_none());
        }
    }
}

#[test]
fn second_replacement_before_catalog_refresh_requires_exact_checkpoint() {
    let tmp = TempDir::new().unwrap();
    let host = open(&tmp);
    let mut state = host.store.state().clone();
    let chat = state.chats.get_mut(MAIN).unwrap();
    chat.agent.target.session_id = Some("verified".into());
    chat.agent.actual_model = Some("fixture".into());
    chat.account = Some("cli:owner".into());
    let t = chat.agent.target.clone();
    host.scratch(&t).unwrap();
    let (updates, exit) = crate::upgrade::Upgrades::missing_after_checkpoint(&chat.agent);
    chat.exits.insert(t.execution_id.clone(), exit);
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:owner".into(),
            digest: updates.prior_installation("codex").unwrap().sha256.clone(),
            cli_profile: Some("bound-profile".into()),
            catalog_refresh_required: true,
            models: vec!["stale".into()],
            ..Default::default()
        },
    );
    state.upgrades = updates;
    state.tree.update_target(&t).unwrap();
    assert!(state.verified_account("codex").is_none());
    host.can_upgrade(&state, "codex")
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(state.verified_account("codex").is_none());
    for case in 0..7 {
        let mut bad = state.clone();
        let account = bad.providers.get_mut("codex").unwrap();
        let chat = bad.chats.get_mut(MAIN).unwrap();
        match case {
            0 => account.verification_required = true,
            1 => account.cli_profile = None,
            2 => account.identity = "cli:different".into(),
            3 => account.digest = "a".repeat(64),
            4 => chat.agent.target.session_id = Some("other".into()),
            5 => chat.exits.clear(),
            _ => chat.agent.target.execution_id = "other".into(),
        }
        assert!(host.can_upgrade(&bad, "codex").is_err(), "case {case}");
    }
}
