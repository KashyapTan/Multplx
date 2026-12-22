use super::*;
use crate::owner::ProcessProof;
use std::os::unix::process::CommandExt;
use std::process::Command as Process;
use tempfile::TempDir;

fn gone() -> ProcessProof {
    let mut a = Process::new("/usr/bin/true")
        .process_group(0)
        .spawn()
        .unwrap();
    let mut b = Process::new("/usr/bin/true")
        .process_group(0)
        .spawn()
        .unwrap();
    a.wait().unwrap();
    b.wait().unwrap();
    ProcessProof {
        guard_pid: a.id(),
        child_pid: b.id(),
        group: b.id(),
        session: a.id(),
        launch_id: "launch".into(),
        guard_lifetime: "guard".into(),
        child_lifetime: "child".into(),
        executable: "/usr/bin/true".into(),
    }
}

#[test]
fn absence_requires_positive_evidence_for_every_process_and_group() {
    let proof = gone();
    proof.verify_absent().unwrap();
    for pid in [0, 1, u32::MAX, std::process::id()] {
        let mut old = proof.clone();
        old.guard_pid = pid;
        old.session = pid;
        old.guard_lifetime = "unrelated-old-process".into();
        assert!(old.verify_absent().is_err());
    }
    let mut damaged = proof;
    damaged.group = damaged.guard_pid;
    assert!(damaged.verify_absent().is_err());
}

fn req(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}
fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("private")).unwrap();
    assert!(host.handle(&req("hello", Command::Hello)).is_ok());
    host
}

fn reserve(tmp: &TempDir, submitted: bool, proof: Option<ProcessProof>, prelaunch: bool) -> Target {
    seed(tmp, submitted, proof, prelaunch, false)
}

fn seed(
    tmp: &TempDir,
    submitted: bool,
    proof: Option<ProcessProof>,
    prelaunch: bool,
    worker: bool,
) -> Target {
    seed_with_cancellation(tmp, submitted, proof, prelaunch, worker, false)
}

fn seed_with_cancellation(
    tmp: &TempDir,
    submitted: bool,
    proof: Option<ProcessProof>,
    prelaunch: bool,
    worker: bool,
    cancelled: bool,
) -> Target {
    let mut host = open(tmp);
    let mut state = host.store.state().clone();
    let cid = if worker {
        let main = state.chats[MAIN].agent.target.clone();
        state
            .batch(
                &host.home,
                &main,
                "assignment",
                &[BatchItem {
                    id: "worker".into(),
                    name: "Writer".into(),
                    role: "researcher".into(),
                    text: "Read notes".into(),
                    provider: "fixture".into(),
                    model: "example".into(),
                    hold_seconds: 0,
                    project_id: None,
                }],
            )
            .unwrap()
            .remove(0)
            .conversation_id
    } else {
        MAIN.to_owned()
    };
    let chat = state.chats.get_mut(&cid).unwrap();
    let mut t = chat.agent.target.clone();
    state.tree.admit(&t, now()).unwrap();
    for id in ["first", "second"] {
        chat.queue
            .apply(
                id,
                QueueCommand::Send {
                    message: queue::Message {
                        id: id.into(),
                        text: id.into(),
                        attachments: vec![],
                    },
                    mode: BusyMode::Queue,
                    expected_turn: None,
                },
            )
            .unwrap();
    }
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    t.execution_id = format!("run-{:x}", Sha256::digest(turn_id.as_bytes()));
    chat.execution = Some(provider::Dispatch {
        proof,
        submitted,
        prelaunch,
        ..Default::default()
    });
    if submitted {
        t.session_id = Some("prior".into());
        t.turn_id = Some("turn".into());
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Started {
                    provider_turn_id: "turn".into(),
                },
            )
            .unwrap();
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Blocked {
                    reason: "Approval".into(),
                },
            )
            .unwrap();
        chat.permissions.push(Question {
            id: "permission".into(),
            target: t.clone(),
            kind: "permission".into(),
            choices: vec![],
            text: "Edit notes?".into(),
            status: "pending".into(),
        });
        chat.agent.messages.push(Message {
            timestamp_ms: None,
            actual_model: None,
            id: "first".into(),
            role: "user".into(),
            text: "first".into(),
            status: "sent".into(),
            attachments: vec![],
        });
    }
    chat.agent.target = t.clone();
    state.tree.update_target(&t).unwrap();
    if worker {
        state.tree.ask(&t, "old", "Which notes?").unwrap();
    }
    if cancelled {
        // Older hosts accepted cancellation with drafts and permission
        // prompts. Simulate a crash before the previous process exited.
        state.tree.cancel(&t).unwrap();
        state
            .chat(&t)
            .unwrap()
            .apply("cancel", &Command::Stop { target: t.clone() })
            .unwrap_or_else(|e| panic!("{}", e.1));
    }
    state.pending_quits.insert("lost-quit".into());
    host.store.commit(state).unwrap();
    t
}

#[test]
fn cancelled_orphan_requires_proof_and_never_creates_a_successor() {
    let tmp = TempDir::new().unwrap();
    let lost = seed_with_cancellation(&tmp, true, Some(gone()), false, true, true);
    let cid = &lost.conversation_id;
    let mut host = open(&tmp);
    let snapshot = host.snapshot();
    let worker = snapshot
        .agents
        .iter()
        .find(|a| a.target == host.store.state().chats[cid].agent.target)
        .unwrap();
    assert_eq!(worker.turn_verification, Some(TurnVerification::OwnerLost));
    let previous = &host.store.state().chats[cid];
    let target = previous.agent.target.clone();
    let drafts = previous.queue.items();
    let request = req(
        "reconcile",
        Command::Reconcile {
            target: target.clone(),
        },
    );
    let mut live = gone();
    live.child_pid = std::process::id();
    live.group = live.child_pid;
    for proof in [None, Some(live)] {
        let mut staged = host.store.state().clone();
        staged
            .chat(&target)
            .unwrap()
            .execution
            .as_mut()
            .unwrap()
            .proof = proof;
        assert!(host.reconcile(&mut staged, &request).is_err());
        assert_eq!(staged.tree.active(), 1);
        assert_eq!(staged.tree.state(&target).unwrap(), "cancelled");
        assert!(staged.chats[cid].queue.active().is_some());
    }
    assert!(
        host.handle(&req(
            "old",
            Command::Reconcile {
                target: lost.clone()
            }
        ))
        .is_err()
    );
    assert_eq!(host.store.state().tree.active(), 1);
    host.handle(&request).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&request).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    let chat = &state.chats[cid];
    let current = chat.agent.target.clone();
    assert_eq!(state.tree.active(), 0);
    assert_eq!(state.tree.state(&current).unwrap(), "cancelled");
    assert_eq!(state.tree.questions()[0].status, "superseded");
    assert_eq!(current.attempt_id, lost.attempt_id);
    assert_eq!(current.generation, lost.generation);
    assert_eq!(current.revision, lost.revision);
    assert!(current.session_id.is_none() && current.turn_id.is_none());
    assert_ne!(current.execution_id, target.execution_id);
    assert!(state.projects.checkout(&current).unwrap().is_none());
    assert!(chat.queue.paused() && chat.queue.active().is_none());
    assert_eq!(chat.queue.items(), drafts);
    assert!(chat.execution.is_none() && chat.permissions.is_empty());
    assert_eq!(chat.recovery.len(), 1);
    assert_eq!(chat.recovery[0].permissions[0].target, lost);
    assert!(chat.recovery[0].interrupted_quits.contains("lost-quit"));
    assert!(state.idle(&current).is_err());
    assert!(
        state
            .tree
            .next(std::slice::from_ref(&current), now())
            .is_none()
    );
    let resume = req(
        "resume",
        Command::Resume {
            target: current.clone(),
            account: None,
        },
    );
    assert!(matches!(host.handle(&resume), Err(Fault(_, reason)) if reason.contains("closed")));
    assert!(host.store.state().chats[cid].queue.paused());
    for command in [
        Command::Answer {
            target: current.clone(),
            question_id: "old".into(),
            text: "None".into(),
        },
        Command::Decide {
            target: current.clone(),
            question_id: "permission".into(),
            allow: true,
        },
        Command::Send {
            target: current.clone(),
            text: "Retry".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
        },
        Command::Retire {
            target: current.clone(),
        },
    ] {
        assert!(host.handle(&req("late", command)).is_err());
    }
    assert!(host.runs.is_empty());
}

#[test]
fn cancelled_prelaunch_orphan_retains_unsent_brief_without_resubmission() {
    let tmp = TempDir::new().unwrap();
    let lost = seed_with_cancellation(&tmp, false, None, true, true, true);
    let mut host = open(&tmp);
    let cid = &lost.conversation_id;
    let target = host.store.state().chats[cid].agent.target.clone();
    let drafts = host.store.state().chats[cid].queue.items();
    host.handle(&req("isolate", Command::Reconcile { target }))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let state = host.store.state();
    let chat = &state.chats[cid];
    assert_eq!(state.tree.state(&chat.agent.target).unwrap(), "cancelled");
    assert!(chat.queue.paused() && chat.queue.active().is_none());
    assert_eq!(chat.queue.items(), drafts);
    assert!(
        chat.agent
            .messages
            .iter()
            .any(|m| m.status == "cancelled" && m.text == "Read notes")
    );
    assert_eq!(state.tree.active(), 0);
    assert!(host.runs.is_empty());
}

#[test]
fn approval_loss_preserves_uncertainty_without_replaying_or_retargeting() {
    let tmp = TempDir::new().unwrap();
    let lost = reserve(&tmp, true, Some(gone()), false);
    let mut host = open(&tmp);
    let target = host.store.state().chats[MAIN].agent.target.clone();
    assert_ne!(target.owner_id, lost.owner_id);
    assert_eq!(host.snapshot().agents[0].has_pending_effects, Some(true));
    assert!(
        host.handle(&req(
            "stale",
            Command::Reconcile {
                target: lost.clone()
            }
        ))
        .is_err()
    );
    let command = req(
        "isolate",
        Command::Reconcile {
            target: target.clone(),
        },
    );
    host.handle(&command).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&command).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        host.handle(&req(
            "late",
            Command::Decide {
                target,
                question_id: "permission".into(),
                allow: true
            }
        ))
        .is_err()
    );
    drop(host);
    let mut host = open(&tmp);
    let state = host.store.state();
    let chat = &state.chats[MAIN];
    assert!(chat.queue.paused());
    assert_eq!(chat.queue.items().len(), 1);
    assert_eq!(chat.queue.items()[0].text, "second");
    assert!(chat.permissions.is_empty());
    assert!(state.pending_quits.is_empty());
    assert_eq!(state.tree.active(), 0);
    assert_eq!(chat.recovery.len(), 1);
    assert!(!chat.has_pending_effects());
    let projected = &host.snapshot().agents[0];
    assert_eq!(projected.has_pending_effects, Some(false));
    assert!(projected.messages.iter().any(|m| m.status == "uncertain"));
    let prior = &chat.recovery[0];
    assert_eq!(prior.permissions[0].target, lost);
    assert!(prior.interrupted_quits.contains("lost-quit"));
    assert_eq!(prior.active.message.id, "first");
    assert!(
        chat.agent
            .messages
            .iter()
            .any(|m| m.status == "uncertain" && m.text.contains("Edit notes?"))
    );
    let fresh = chat.agent.target.clone();
    assert_ne!(fresh.attempt_id, lost.attempt_id);
    assert!(fresh.session_id.is_none() && fresh.turn_id.is_none());
    assert!(host.runs.is_empty());
    let mut connected = host.store.state().clone();
    connected.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "verified".into(),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
    host.store.commit(connected).unwrap();
    assert!(
        host.handle(&req(
            "continue",
            Command::Resume {
                target: fresh,
                account: Some("verified".into())
            }
        ))
        .is_ok()
    );
    assert!(host.store.state().chats[MAIN].queue.ready());
    assert!(host.runs.is_empty());
}

#[test]
fn reservation_before_launch_restores_unsent_input_at_front_but_keeps_queue_paused() {
    let tmp = TempDir::new().unwrap();
    let previous = reserve(&tmp, false, None, true);
    let mut host = open(&tmp);
    let target = host.store.state().chats[MAIN].agent.target.clone();
    host.handle(&req("resolve", Command::Reconcile { target }))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let chat = &host.store.state().chats[MAIN];
    assert_eq!(chat.agent.target.attempt_id, previous.attempt_id);
    assert_ne!(chat.agent.target.execution_id, previous.execution_id);
    assert_eq!(
        chat.queue
            .items()
            .iter()
            .map(|i| i.text.as_str())
            .collect::<Vec<_>>(),
        ["first", "second"]
    );
    assert!(!chat.queue.ready());
    assert!(chat.queue.paused());
}

#[test]
fn missing_launch_receipt_or_live_owner_blocks_release() {
    let mut live = gone();
    live.child_pid = std::process::id();
    live.group = live.child_pid;
    for (submitted, proof, prelaunch) in [
        (false, None, false),
        (true, None, true),
        (true, Some(live), false),
    ] {
        let tmp = TempDir::new().unwrap();
        reserve(&tmp, submitted, proof, prelaunch);
        let mut host = open(&tmp);
        let target = host.store.state().chats[MAIN].agent.target.clone();
        let cursor = host.store.cursor();
        assert!(
            host.handle(&req("deny", Command::Reconcile { target }))
                .is_err()
        );
        assert_eq!(host.store.cursor(), cursor);
        assert_eq!(host.store.state().tree.active(), 1);
        assert!(host.store.state().chats[MAIN].queue.active().is_some());
    }
}

#[test]
fn worker_recovery_preserves_prior_question_and_rejects_obsolete_answer() {
    let tmp = TempDir::new().unwrap();
    let lost = seed(&tmp, true, Some(gone()), false, true);
    let cid = &lost.conversation_id;
    let mut host = open(&tmp);
    let target = host.store.state().chats[cid].agent.target.clone();
    host.handle(&req("recover", Command::Reconcile { target }))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let state = host.store.state();
    let current = state.chats[cid].agent.target.clone();
    assert_eq!(current.generation, lost.generation + 1);
    assert!(state.projects.checkout(&lost).is_err());
    assert!(state.projects.checkout(&current).unwrap().is_none());
    let questions = state.tree.questions();
    assert_eq!(questions[0].status, "superseded");
    assert_eq!(questions[0].target, lost);
    assert!(
        host.handle(&req(
            "late",
            Command::Answer {
                target: current,
                question_id: "old".into(),
                text: "Here".into()
            }
        ))
        .is_err()
    );
}

#[test]
fn only_an_acknowledged_answer_survives_restart_as_settled_history() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    state.tree.ask(&main, "Q", "Use Monday?").unwrap();
    assert!(state.tree.quiescent(&main).is_err());
    let answer = state.tree.answer(&main, "A", "Q", "yes").unwrap();
    assert_eq!(state.tree.questions()[0].status, "saved");
    assert!(state.tree.quiescent(&main).is_err());
    state.tree.submitted(&main, &answer.id).unwrap();
    assert_eq!(state.tree.questions()[0].status, "sent");
    assert!(state.tree.quiescent(&main).is_err());
    state.tree.reply(&main, &answer.id, "Monday").unwrap();
    host.store.commit(state).unwrap();
    drop(host);

    let host = open(&tmp);
    let snapshot = host.snapshot();
    let current = &snapshot.agents[0];
    assert_ne!(current.target.owner_id, main.owner_id);
    assert_eq!(snapshot.questions[0].target, current.target);
    assert_eq!(snapshot.questions[0].status, "answered");
    assert_eq!(current.has_pending_effects, Some(false));
    let state = host.store.state();
    state.idle(&current.target).unwrap();
    state.tree.quiescent(&current.target).unwrap();
}
