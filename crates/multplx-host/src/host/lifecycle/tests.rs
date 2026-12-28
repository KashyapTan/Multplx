use super::*;
use crate::owner::{ExitProof, ProcessProof};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("Workspace")).unwrap();
    assert!(host.handle(&request("connect", Command::Hello)).is_ok());
    host
}

fn item(id: &str, role: &str) -> BatchItem {
    BatchItem {
        id: id.into(),
        role: role.into(),
        name: id.into(),
        text: "Review docs".into(),
        project_id: None,
        provider: "codex".into(),
        model: "test".into(),
        hold_seconds: 0,
    }
}

fn fixture() -> (TempDir, Host, Target, Target) {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let targets = state
        .batch(
            &host.home,
            &main,
            "batch",
            &[item("writer", "researcher"), item("lead", "coordinator")],
        )
        .unwrap();
    let mut child = targets[0].clone();
    let parent = targets[1].clone();
    // Simulate settled assignments, without launching a provider.
    for target in &targets {
        let queue = &mut state.chat(target).unwrap().queue;
        let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
            panic!()
        };
        for event in [
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
            TurnEvent::Terminal {
                outcome: Outcome::Completed,
            },
            TurnEvent::Verified {
                provider_turn_id: "turn".into(),
                outcome: Outcome::Completed,
            },
        ] {
            queue.observe(&turn_id, event).unwrap();
        }
    }
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:verified".into(),
            cli_profile: Some("a".repeat(64)),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
    let chat = state.chat(&child).unwrap();
    child.session_id = Some("saved-thread".into());
    child.execution_id = "run-1".into();
    chat.agent.target = child.clone();
    chat.account = Some("cli:verified".into());
    chat.agent.messages.push(Message {
        timestamp_ms: None,
        images: vec![],
        actual_model: None,
        id: "m".into(),
        role: "assistant".into(),
        text: "Draft".into(),
        status: "completed".into(),
        attachments: vec![],
    });
    chat.exits.insert(
        child.execution_id.clone(),
        ExitProof {
            process: ProcessProof {
                guard_pid: 100,
                child_pid: 101,
                guard_lifetime: "g".into(),
                child_lifetime: "c".into(),
                launch_id: "proof".into(),
                executable: "/fixture".into(),
                group: 100,
                session: 100,
            },
            code: Some(0),
            signal: None,
            escalated: false,
            output_closed: true,
        },
    );
    state.tree.update_target(&child).unwrap();
    host.store.commit(state).unwrap();
    (tmp, host, child, parent)
}

#[test]
fn cancellation_preserves_sent_decision_and_allows_retirement_after_restart() {
    let (tmp, mut host, child, sibling) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "q", "Use the archive?").unwrap();
    let answer = state.tree.answer(&child, "a", "q", "No").unwrap();
    state.tree.submitted(&child, &answer.id).unwrap();
    assert!(state.tree.quiescent(&child).is_err());
    assert_eq!(state.tree.questions()[0].status, "sent");
    host.store.commit(state).unwrap();
    let cancel = request(
        "cancel",
        Command::Cancel {
            target: child.clone(),
        },
    );
    assert!(host.handle(&cancel).is_ok());
    drop(host);

    let mut host = open(&tmp);
    let state = host.store.state();
    let current = state.chats[&child.conversation_id].agent.target.clone();
    assert_ne!(child.owner_id, current.owner_id);
    assert_eq!(state.tree.questions()[0].status, "superseded");
    assert_eq!(
        state
            .tree
            .state(&state.chats[&sibling.conversation_id].agent.target)
            .unwrap(),
        "idle"
    );
    state.tree.quiescent(&current).unwrap();
    assert!(
        host.handle(&request(
            "retire",
            Command::Retire {
                target: current.clone()
            }
        ))
        .is_ok()
    );
    host.store.state().tree.quiescent(&current).unwrap();
    assert_eq!(host.store.state().tree.questions()[0].status, "superseded");
}

#[test]
fn cancellation_archives_unsent_answer_only_after_user_resolves_draft() {
    let (tmp, mut host, child, _) = fixture();
    let target = || child.clone();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "q", "Skip appendix?").unwrap();
    host.store.commit(state).unwrap();
    let answer = request(
        "answer",
        Command::Answer {
            target: target(),
            question_id: "q".into(),
            text: "Yes".into(),
        },
    );
    assert!(host.handle(&answer).is_ok());
    assert!(
        host.handle(&request(
            "draft",
            Command::Send {
                chat_reference_ids: vec![],
                target: target(),
                text: "Separate work".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            }
        ))
        .is_ok()
    );
    let queue = || {
        host.store.state().chats[&child.conversation_id]
            .queue
            .items()
    };
    let original = queue();
    assert_eq!(original.len(), 2);
    let cancel = request("cancel", Command::Cancel { target: target() });
    assert!(matches!(host.handle(&cancel), Err(Fault(_, reason)) if reason.contains("drafts")));
    assert_eq!(
        host.store.state().chats[&child.conversation_id]
            .queue
            .items(),
        original
    );
    assert_eq!(host.store.state().tree.questions()[0].status, "saved");
    assert!(
        host.handle(&request(
            "remove",
            Command::Delete {
                target: target(),
                item_id: original[1].id.clone(),
            }
        ))
        .is_ok()
    );
    assert!(host.handle(&cancel).is_ok());
    assert!(host.handle(&answer).is_ok());
    drop(host);
    let host = open(&tmp);
    let state = host.store.state();
    let chat = &state.chats[&child.conversation_id];
    assert!(chat.queue.items().is_empty());
    assert_eq!(state.tree.questions()[0].status, "superseded");
    let saved = chat
        .agent
        .messages
        .iter()
        .filter(|m| m.status == "cancelled")
        .collect::<Vec<_>>();
    assert_eq!(saved.len(), 1);
    assert_eq!(saved[0].text, original[0].text);
    assert_eq!(saved[0].role, "system");
    state.idle(&chat.agent.target).unwrap();
    state.tree.quiescent(&chat.agent.target).unwrap();
}

#[test]
fn cancellation_preserves_active_reservations_and_refuses_uncertain_starts() {
    let (_tmp, host, mut child, _) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "q", "Next step?").unwrap();
    let answer = state.tree.answer(&child, "a", "q", "Stop here").unwrap();
    state.route(&child, answer.clone()).unwrap();
    assert!(state.tree.admit(&child, now()).unwrap());
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.execution = Some(provider::Dispatch::default());
    assert!(state.cancel(&child, "starting").is_err());
    let chat = state.chat(&child).unwrap();
    assert_eq!(chat.queue.active().unwrap().message.id, answer.id);
    chat.execution.as_mut().unwrap().submitted = true;
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "live".into(),
            },
        )
        .unwrap();
    child.turn_id = Some("live".into());
    chat.agent.target = child.clone();
    state.tree.update_target(&child).unwrap();
    state.tree.submitted(&child, &answer.id).unwrap();
    let mut uncertain = state.clone();
    uncertain.chat(&child).unwrap().queue.recover();
    assert!(uncertain.cancel(&child, "uncertain").is_err());
    assert_eq!(uncertain.tree.questions()[0].status, "sent");
    assert_eq!(uncertain.tree.active(), 1);

    assert!(
        matches!(state.cancel(&child, "live"), Ok(Some(QueueEffect::Interrupt { provider_turn_id, .. })) if provider_turn_id == "live")
    );
    assert_eq!(state.tree.questions()[0].status, "superseded");
    assert_eq!(state.tree.active(), 1);
    assert!(state.tree.quiescent(&child).is_err());
    assert!(state.tree.retire(&child).is_err());
    assert!(state.idle(&child).is_err());
    assert!(state.tree.reply(&child, &answer.id, "Too late").is_err());
}

#[test]
fn cancellation_recovery_only_moves_proven_internal_unsent_items_once() {
    let (tmp, mut host, child, _) = fixture();
    let mut state = host.store.state().clone();
    let target = state
        .batch(&host.home, &child, "pending", &[item("review", "reviewer")])
        .unwrap()
        .remove(0);
    let chat = state.chat(&target).unwrap();
    let token = chat.queue.items()[0].id.clone();
    chat.apply(
        "draft",
        &Command::Send {
            chat_reference_ids: vec![],
            target: target.clone(),
            text: "My draft".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    let draft = chat.queue.items()[1].clone();
    chat.apply(
        "hold",
        &Command::Hold {
            target: target.clone(),
            item_id: draft.id,
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    let held = chat.queue.items()[1].clone();
    // Reproduce the exact paused queue from the previous cancellation path.
    state.tree.cancel(&target).unwrap();
    state
        .chat(&target)
        .unwrap()
        .apply(
            "old",
            &Command::Stop {
                target: target.clone(),
            },
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
    host.store.commit(state).unwrap();
    drop(host);
    for _ in 0..2 {
        let host = open(&tmp);
        let state = host.store.state();
        let chat = &state.chats[&target.conversation_id];
        assert_eq!(chat.queue.items().as_slice(), std::slice::from_ref(&held));
        assert!(state.idle(&chat.agent.target).is_err());
        assert_eq!(chat.agent.messages.len(), 1);
        assert_eq!(chat.agent.messages[0].status, "cancelled");
        assert_eq!(chat.agent.messages[0].id, token.rsplit_once('@').unwrap().0);
    }
}

#[test]
fn end_pauses_only_the_selected_chat_and_reopens_the_same_thread() {
    let (tmp, mut host, child, parent) = fixture();
    let end = request(
        "end",
        Command::EndSession {
            target: child.clone(),
        },
    );
    host.handle(&end).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&end).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        host.handle(&request(
            "stale",
            Command::Stop {
                target: child.clone()
            }
        ))
        .is_err()
    );
    assert!(host.runs.is_empty());
    drop(host);
    let mut host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    let current = chat.agent.target.clone();
    assert_eq!(child.session_id, current.session_id);
    assert_eq!(chat.agent.messages[0].text, "Draft");
    assert!(chat.queue.paused());
    assert!(
        !host.store.state().chats[&parent.conversation_id]
            .queue
            .paused()
    );
    assert!(
        host.handle(&request(
            "resume",
            Command::Resume {
                target: current,
                account: None
            }
        ))
        .is_ok()
    );
    assert!(host.runs.is_empty());
}

#[test]
fn transfer_rotates_the_attempt_and_lease_without_dispatch_or_history_loss() {
    let (tmp, mut host, child, parent) = fixture();
    let lease = host.store.home_lease(&child.home_id).unwrap().clone();
    let req = request(
        "move",
        Command::Transfer {
            target: child.clone(),
            parent: parent.clone(),
        },
    );
    host.handle(&req).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&req).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    let current = &state.chats[&child.conversation_id].agent.target;
    assert_ne!(child.attempt_id, current.attempt_id);
    assert_eq!(child.generation + 1, current.generation);
    assert!(current.session_id.is_none());
    assert_eq!(state.tree.parent(current).unwrap(), Some(&parent));
    assert_eq!(
        state
            .tree
            .task(current)
            .unwrap()
            .unwrap()
            .retained_executions[0]
            .runtime
            .session_id,
        child.session_id
    );
    assert!(state.projects.checkout(&child).is_err());
    assert!(state.projects.checkout(current).unwrap().is_none());
    let new = host.store.home_lease(&child.home_id).unwrap();
    assert_eq!(new.home.parent.as_ref(), Some(&parent.home_id));
    assert_ne!(lease.token, new.token);
    assert!(host.runs.is_empty());
    drop(host);
    let host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    assert_eq!(chat.agent.messages[0].text, "Draft");
    assert_eq!(chat.agent.parent_id, Some(parent.conversation_id));
    assert!(!chat.queue.ready());
}

#[test]
fn refuse_unverified_exit_uncertain_actions_pending_work_and_stale_accounts() {
    let (_tmp, host, child, parent) = fixture();
    let requests = [
        request(
            "move",
            Command::Transfer {
                target: child.clone(),
                parent,
            },
        ),
        request(
            "end",
            Command::EndSession {
                target: child.clone(),
            },
        ),
    ];
    for index in 0..8 {
        let mut state = host.store.state().clone();
        let chat = state.chat(&child).unwrap();
        match index {
            0 => chat.exits.clear(),
            1 => {
                chat.exits
                    .get_mut(&child.execution_id)
                    .unwrap()
                    .output_closed = false
            }
            2 => chat.agent.messages[0].status = "uncertain".into(),
            3 => chat.account = Some("changed".into()),
            4 => chat.execution = Some(Default::default()),
            5 => {
                state.tree.ask(&child, "ask", "Which branch?").unwrap();
            }
            6 => {
                state
                    .route(
                        &child,
                        queue::Message {
                            id: "pending".into(),
                            text: "Wait".into(),
                            attachments: vec![],
                        },
                    )
                    .unwrap();
            }
            _ => chat.agent.archived = true,
        }
        for req in &requests {
            assert!(
                host.lifecycle(&mut state.clone(), req).is_err(),
                "case {index}"
            );
        }
    }
}

#[test]
fn reject_stale_parent_wrong_role_and_unsubmitted_files() {
    let (_tmp, mut host, child, parent) = fixture();
    let mut stale = parent.clone();
    stale.epoch += 1;
    for (target, parent) in [(child.clone(), stale), (parent.clone(), child.clone())] {
        assert!(
            host.handle(&request("bad", Command::Transfer { target, parent }))
                .is_err()
        );
    }
    let folder = host
        .home
        .parent()
        .unwrap()
        .join("Attachments/00000000-0000-4000-8000-000000000001");
    crate::store::private_directory(&folder).unwrap();
    let file = folder.join("draft.txt");
    fs::write(&file, "Unsubmitted").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let mut state = host.store.state().clone();
    state
        .attachments
        .add(&host.home, &child, "attach", &file)
        .unwrap();
    assert!(
        host.lifecycle(
            &mut state,
            &request(
                "move",
                Command::Transfer {
                    target: child.clone(),
                    parent
                }
            )
        )
        .is_err()
    );
    assert!(state.attachments.has_drafts(&child).unwrap());
}

#[test]
fn git_transfer_reconciles_a_crash_after_rebind_before_adoption() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let source = root.join("repo");
    fs::create_dir(&source).unwrap();
    let git = crate::projects::git_directory().unwrap().join("git");
    for args in [
        &["init", "-b", "main"][..],
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "Base",
        ],
    ] {
        let result = std::process::Command::new(&git)
            .args(args)
            .current_dir(&source)
            .env_clear()
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut task = item("dev", "implementer");
    task.project_id = Some(state.projects.add(&host.home, &source).unwrap().id);
    let old = state
        .batch(&host.home, &main, "batch", &[task])
        .unwrap()
        .remove(0);
    let before = state.projects.prepare(&old).unwrap().unwrap();
    fs::write(before.path.join("progress"), "preserve this").unwrap();
    let successor = Target {
        attempt_id: "replacement".into(),
        generation: old.generation + 1,
        ..old.clone()
    };
    assert!(state.projects.transfer(&old, &old).is_err());
    state.projects.transfer(&old, &successor).unwrap();
    assert!(state.projects.checkout(&old).is_err());
    assert!(state.projects.checkout(&successor).is_err());
    let bytes = serde_json::to_vec(&state.projects).unwrap();
    let first = state.projects.clone().prepare(&successor).unwrap().unwrap();
    let mut recovered: Projects = serde_json::from_slice(&bytes).unwrap();
    let second = recovered.prepare(&successor).unwrap().unwrap();
    assert_eq!(first, second);
    assert_eq!(first.path, before.path);
    assert_eq!(first.branch, before.branch);
    assert_ne!(first.lease, before.lease);
    assert_eq!(
        fs::read_to_string(first.path.join("progress")).unwrap(),
        "preserve this"
    );
    state.projects.adopt(&successor, &recovered).unwrap();
    assert_eq!(state.projects.checkout(&successor).unwrap(), Some(second));
    host.store.commit(state).unwrap();
}

mod archive;
mod assignment;
mod retirement;

#[test]
fn session_recovery_needs_exact_saved_session_failure_and_exit_proof() {
    let (_tmp, host, child, _) = fixture();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    let mut agent = chat.agent.clone();
    agent.state = "failed".into();
    agent.paused = true;
    agent.reason = Some(crate::providers::Error::Resume.to_string());
    let available = |state: &State, agent: &Agent| {
        host.needs_session_recovery(state, &state.chats[&child.conversation_id], agent, &[])
    };
    assert!(!available(&state, &agent));
    agent.needs_session_recovery = true;
    assert!(available(&state, &agent));
    let mut other = agent.clone();
    other.target.session_id = Some("other".into());
    assert!(!available(&state, &other));
    state.chat(&child).unwrap().exits.clear();
    assert!(!available(&state, &agent));
}

#[test]
fn replace_session_keeps_assignment_account_queue_and_history_without_replay() {
    let (tmp, mut host, child, _) = fixture();
    let mut state = host.store.state().clone();
    let command = Command::Send {
        chat_reference_ids: vec![],
        target: child.clone(),
        text: "Unsent".into(),
        mode: queue::Mode::Queue,
        attachments: vec![],
    };
    let chat = state.chat(&child).unwrap();
    chat.apply("draft", &command)
        .unwrap_or_else(|e| panic!("{}", e.1));
    let items = chat.queue.items();
    let replace = request(
        "replace",
        Command::ReplaceSession {
            target: child.clone(),
        },
    );
    // Check the unpaused state directly. An installation recheck in
    // handle() can itself pause work if the test executable changed.
    assert!(host.lifecycle(&mut state, &replace).is_err());
    state.chat(&child).unwrap().queue.recover();
    let mut missing_exit = state.clone();
    missing_exit.chat(&child).unwrap().exits.clear();
    host.store.commit(missing_exit).unwrap();
    assert!(host.handle(&replace).is_err());
    state.providers.clear();
    host.store.commit(state).unwrap();
    host.handle(&replace).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&replace).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.handle(&request("stale", command)).is_err());
    assert!(host.runs.is_empty());
    drop(host);
    let host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    assert_eq!(chat.agent.target.attempt_id, child.attempt_id);
    assert!(chat.agent.target.session_id.is_none());
    assert_eq!(chat.account.as_deref(), Some("cli:verified"));
    assert_eq!(chat.queue.items(), items);
    assert!(chat.queue.paused());
    assert!(!chat.queue.ready());
    assert_eq!(chat.agent.messages.len(), 2);
    assert_eq!(chat.agent.messages[0].text, "Draft");
}

#[test]
fn provider_upgrade_preserves_waits_across_delivery_and_owner_rotation() {
    let (_dir, host, worker, sibling) = fixture();
    let mut tree = host.store.state().tree.clone();
    let mut main = tree.parent(&worker).unwrap().unwrap().clone();
    tree.cancel(&sibling).unwrap();
    assert!(!tree.wait(&main, "main", "later", None).unwrap());
    assert!(!tree.wait(&worker, "observer", "later", None).unwrap());
    assert!(!tree.wait(&worker, "timer", "other", Some(100)).unwrap());
    // Neither an unfinished child nor a live timer is a dormant wait.
    assert!(tree.update_ready(&main).is_err());
    assert!(tree.update_ready(&worker).is_err());
    tree.record(
        &worker,
        Evidence {
            id: "proof".into(),
            summary: "Checked".into(),
            verified: true,
            target: Some(worker.clone()),
            path: None,
        },
    )
    .unwrap();
    tree.report(&worker, "complete", "done", "Checked", Some("proof"))
        .unwrap();
    assert!(tree.update_ready(&main).is_err());
    tree.deliver(&main, &worker, "accept", "Delivered").unwrap();

    let saved = serde_json::to_vec(&tree).unwrap();
    for target in [&worker, &main] {
        assert!(tree.quiescent(target).is_err());
        tree.update_ready(target).unwrap();
    }
    assert_eq!(serde_json::to_vec(&tree).unwrap(), saved);
    let mut restored: Tree = serde_json::from_slice(&saved).unwrap();
    let prior = main.clone();
    main.owner_id = "renewed".into();
    main.epoch += 1;
    restored.update_target(&main).unwrap();
    assert!(restored.update_ready(&prior).is_err());
    restored.update_ready(&main).unwrap();
    assert!(restored.due(101).is_empty());
    restored
        .startup(&main, "later", "started", "Correlation arrived")
        .unwrap();
    // A resolved wait can still own an unqueued notification.
    assert!(restored.update_ready(&main).is_err());
    let due = restored.due(102);
    assert_eq!(due.len(), 1);
    assert_eq!(due[0].0, main);
    assert!(restored.due(103).is_empty());
    restored.update_ready(&main).unwrap();
    assert!(restored.quiescent(&worker).is_err());
}

#[test]
fn provider_upgrade_still_fences_reservations_answers_and_deadlines() {
    let (_dir, host, worker, _) = fixture();
    let mut tree = host.store.state().tree.clone();
    assert!(!tree.wait(&worker, "observer", "future", None).unwrap());
    tree.update_ready(&worker).unwrap();
    assert!(tree.admit(&worker, now()).unwrap());
    assert!(tree.update_ready(&worker).is_err());
    tree.release(&worker).unwrap();

    tree.ask(&worker, "question", "Continue?").unwrap();
    assert!(tree.update_ready(&worker).is_err());
    let answer = tree.answer(&worker, "answer", "question", "Yes").unwrap();
    assert!(tree.update_ready(&worker).is_err());
    tree.submitted(&worker, &answer.id).unwrap();
    assert!(tree.update_ready(&worker).is_err());
    tree.reply(&worker, &answer.id, "Received").unwrap();
    tree.update_ready(&worker).unwrap();
    assert!(!tree.wait(&worker, "scheduled", "event", Some(100)).unwrap());
    assert!(tree.update_ready(&worker).is_err());
    assert!(tree.due(99).is_empty());
    assert!(tree.update_ready(&worker).is_err());
    assert_eq!(tree.due(100).len(), 1);
    tree.update_ready(&worker).unwrap();
    assert!(tree.quiescent(&worker).is_err());
}
