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
            images: vec![],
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

// Only the guarded exit is confirmed. There is no terminal provider event.
fn stopped_fixture(host: &Host, interrupt: bool) -> (State, Target) {
    let mut state = host.store.state().clone();
    let mut target = state.chats[MAIN].agent.target.clone();
    assert!(state.tree.admit(&target, now()).unwrap());
    let chat = state.chat(&target).unwrap();
    for id in ["submitted", "draft"] {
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
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let item_id = chat.queue.items().remove(0).id;
    chat.queue
        .apply("hold", QueueCommand::Hold { item_id })
        .unwrap();
    target.execution_id = format!("run-{:x}", Sha256::digest(turn_id.as_bytes()));
    target.session_id = Some("session".into());
    target.turn_id = Some("turn".into());
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    if interrupt {
        assert!(matches!(
            chat.queue.apply(
                "stop",
                QueueCommand::Stop {
                    turn_id: target.turn_id.clone()
                }
            ),
            Ok(Some(QueueEffect::Interrupt { .. }))
        ));
        assert!(
            chat.queue
                .apply(
                    "second-stop",
                    QueueCommand::Stop {
                        turn_id: target.turn_id.clone()
                    }
                )
                .unwrap()
                .is_none()
        );
    }
    let process = gone();
    chat.agent.target = target.clone();
    let row = chat.submission_row(&message, "sent", None);
    chat.agent.messages.push(row);
    chat.execution = Some(provider::Dispatch {
        proof: Some(process.clone()),
        submitted: true,
        failure: Some("lost connection".into()),
        ..Default::default()
    });
    chat.exits.insert(
        target.execution_id.clone(),
        crate::owner::ExitProof {
            process,
            output_closed: true,
            code: Some(1),
            signal: None,
            escalated: false,
        },
    );
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Uncertain {
                reason: "lost connection".into(),
            },
        )
        .unwrap();
    state.tree.update_target(&target).unwrap();
    (state, target)
}

#[test]
fn explicit_interrupt_recovery_keeps_edits_and_never_replays() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let (state, target) = stopped_fixture(&host, true);
    let pending = state.chats[MAIN].queue.items();
    assert!(pending[0].held);
    host.store.commit(state).unwrap();
    let ready = host.snapshot();
    assert_eq!(
        ready.agents[0].turn_verification,
        Some(TurnVerification::ExitedUnconfirmed)
    );
    let command = req(
        "recover",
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
            "stale",
            Command::Reconcile {
                target: target.clone()
            }
        ))
        .is_err()
    );
    let chat = &host.store.state().chats[MAIN];
    assert_eq!(chat.agent.target.owner_id, target.owner_id);
    assert_ne!(chat.agent.target.attempt_id, target.attempt_id);
    assert!(chat.agent.target.session_id.is_none() && chat.agent.target.turn_id.is_none());
    assert_eq!(chat.queue.items(), pending);
    assert!(chat.queue.paused() && !chat.queue.ready());
    assert_eq!(chat.recovery.len(), 1);
    assert!(chat.recovery[0].dispatch.lost.is_none());
    assert_eq!(chat.agent.messages[0].status, "uncertain");
    assert!(chat.execution.is_none() && host.runs.is_empty());
}

#[test]
fn interrupt_recovery_rechecks_exit_absence_and_open_effects() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let (state, target) = stopped_fixture(&host, true);
    let command = req(
        "recover",
        Command::Reconcile {
            target: target.clone(),
        },
    );
    let changes: &[fn(&mut Chat)] = &[
        |chat| chat.exits.clear(),
        |chat| chat.execution.as_mut().unwrap().proof = None,
        |chat| {
            chat.exits
                .values_mut()
                .next()
                .unwrap()
                .process
                .launch_id
                .push('x')
        },
        |chat| chat.exits.values_mut().next().unwrap().output_closed = false,
        |chat| chat.exits.values_mut().next().unwrap().signal = Some(9),
        |chat| chat.exits.values_mut().next().unwrap().code = None,
        |chat| {
            chat.execution.as_mut().unwrap().tools.insert("open".into());
        },
        |chat| {
            chat.routed.insert("draft".into());
        },
        |chat| chat.agent.messages[0].status = "pending".into(),
        |chat| {
            let mut prior = chat.agent.messages[0].clone();
            prior.id = "prior".into();
            prior.status = "uncertain".into();
            chat.agent.messages.insert(0, prior);
        },
        |chat| {
            chat.permissions.push(Question {
                id: "permission".into(),
                target: chat.agent.target.clone(),
                kind: "permission".into(),
                choices: vec![],
                text: "Approve?".into(),
                status: "pending".into(),
            })
        },
    ];
    for change in changes {
        let mut invalid = state.clone();
        change(invalid.chat(&target).unwrap());
        assert!(host.recovery_path(&invalid, &target).is_err());
        assert!(host.reconcile(&mut invalid, &command).is_err());
        assert!(invalid.chats[MAIN].queue.active().is_some());
    }
    let (unstopped, other) = stopped_fixture(&host, false);
    assert!(host.recovery_path(&unstopped, &other).is_err());
    let mut waiting = state.clone();
    waiting.tree.wait(&target, "wait", "trigger", None).unwrap();
    assert!(host.recovery_path(&waiting, &target).is_err());
    let mut quitting = state.clone();
    quitting.pending_quits.insert("pending".into());
    assert!(host.recovery_path(&quitting, &target).is_err());
    host.readers.insert("active-read".into(), target.clone());
    assert!(host.recovery_path(&state, &target).is_err());
    host.readers.clear();
    let mut live = state;
    let chat = live.chat(&target).unwrap();
    let exit = chat.exits.get_mut(&target.execution_id).unwrap();
    exit.process.child_pid = std::process::id();
    exit.process.group = exit.process.child_pid;
    chat.execution.as_mut().unwrap().proof = Some(exit.process.clone());
    assert!(host.recovery_path(&live, &target).is_ok());
    assert!(matches!(
        host.reconcile(&mut live, &command),
        Err(Fault("blocked", _))
    ));
    assert!(live.chats[MAIN].queue.active().is_some());
}

fn legacy_tool_exit(host: &Host) -> (State, Target) {
    let (mut state, target) = stopped_fixture(host, false);
    let chat = state.chat(&target).unwrap();
    let dispatch = chat.execution.as_mut().unwrap();
    dispatch.tools.insert("tool-id".into());
    dispatch.failure = Some("The provider message exceeded the size limit".into());
    let turn = chat.queue.active().unwrap().turn_id.clone();
    chat.queue
        .observe(
            &turn,
            TurnEvent::Uncertain {
                reason: dispatch.failure.clone().unwrap(),
            },
        )
        .unwrap();
    chat.agent.messages.push(Message {
        id: format!("{}:tool:tool-id", target.execution_id),
        status: "sent".into(),
        text: "Read an external result".into(),
        role: "system".into(),
        timestamp_ms: Some(123),
        actual_model: None,
        attachments: vec![],
        images: vec![],
    });
    // Decode an old record without a typed provider failure.
    let saved = serde_json::to_value(state).unwrap();
    assert!(
        saved["chats"][MAIN]["execution"]
            .get("delivery_failure")
            .is_none()
    );
    (serde_json::from_value(saved).unwrap(), target)
}

#[test]
fn old_stuck_tool_can_be_isolated_before_or_after_owner_change_with_edits_intact() {
    for restart in [false, true] {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let (state, original) = legacy_tool_exit(&host);
        let saved = state.chats[MAIN].queue.items();
        assert!(saved[0].held);
        host.store.commit(state).unwrap();
        if restart {
            drop(host);
            host = open(&tmp);
        }
        let before = host.snapshot().agents.remove(0);
        assert_eq!(
            before.turn_verification,
            Some(if restart {
                TurnVerification::OwnerLost
            } else {
                TurnVerification::ExitedUnconfirmed
            })
        );
        assert_eq!(before.state, "uncertain");
        let command = req(
            "recover",
            Command::Reconcile {
                target: before.target.clone(),
            },
        );
        let receipt = host.handle(&command).unwrap_or_else(|e| panic!("{}", e.1));
        let cursor = host.store.cursor();
        assert_eq!(host.handle(&command).ok(), Some(receipt));
        assert_eq!(host.store.cursor(), cursor);
        let chat = &host.store.state().chats[MAIN];
        assert_eq!(chat.agent.messages[0].status, "uncertain");
        assert_eq!(chat.agent.messages[1].status, "uncertain");
        assert_eq!(chat.agent.messages[1].text, "Read an external result");
        assert_eq!(chat.agent.messages[1].timestamp_ms, Some(123));
        assert!(chat.agent.messages[2].text.contains("unknown"));
        assert!(chat.agent.messages[2].text.contains("won't resend"));
        assert!(!chat.has_pending_effects());
        assert_eq!(chat.queue.items(), saved);
        assert!(chat.queue.paused() && !chat.queue.ready());
        let retired = &chat.recovery[0];
        assert_eq!(retired.origin.as_ref().unwrap().1, original);
        assert_eq!(retired.active.message.id, "submitted");
        assert!(retired.dispatch.tools.contains("tool-id"));
        assert_eq!(
            retired.dispatch.proof.as_ref(),
            Some(&chat.exits[&original.execution_id].process)
        );
        assert!(host.runs.is_empty());
        let fresh = chat.agent.target.clone();
        assert_ne!(fresh.attempt_id, before.target.attempt_id);
        assert_eq!(fresh.generation, before.target.generation + 1);
        assert!(fresh.session_id.is_none() && fresh.turn_id.is_none());
        assert_eq!(host.snapshot().agents[0].state, "interrupted");
        assert!(
            host.handle(&req(
                "stale",
                Command::Reconcile {
                    target: before.target
                }
            ))
            .is_err()
        );
        drop(host);
        let reopened = open(&tmp);
        let restored = &reopened.store.state().chats[MAIN];
        assert_eq!(restored.queue.items(), saved);
        assert_eq!(restored.recovery.len(), 1);
        assert!(!restored.has_pending_effects());
    }
}

#[test]
fn stale_tool_requires_exact_rows_receipts_and_no_pending_decision() {
    let tmp = TempDir::new().unwrap();
    let host = open(&tmp);
    let (state, target) = legacy_tool_exit(&host);
    let request = req(
        "isolate",
        Command::Reconcile {
            target: target.clone(),
        },
    );
    let damages: &[fn(&mut Chat)] = &[
        |c| c.agent.messages[1].id = "prior:tool:tool-id".into(),
        |c| c.agent.messages[1].id.push('x'),
        |c| c.agent.messages[1].role = "assistant".into(),
        |c| c.agent.messages[1].status = "completed".into(),
        |c| c.agent.messages[0].text.push('x'),
        |c| c.agent.messages.swap(0, 1),
        |c| c.agent.messages.push(c.agent.messages[1].clone()),
        |c| c.execution.as_mut().unwrap().tools.clear(),
        |c| {
            c.execution.as_mut().unwrap().tools.insert("another".into());
        },
        |c| c.execution.as_mut().unwrap().prelaunch = true,
        |c| c.execution.as_mut().unwrap().compact = true,
        |c| c.execution.as_mut().unwrap().submitted = false,
        |c| c.execution.as_mut().unwrap().terminal = Some(Outcome::Completed),
        |c| c.execution.as_mut().unwrap().failure = None,
        |c| c.execution.as_mut().unwrap().proof = None,
        |c| c.exits.clear(),
        |c| c.exits.values_mut().next().unwrap().output_closed = false,
        |c| c.exits.values_mut().next().unwrap().signal = Some(9),
        |c| {
            c.exits
                .values_mut()
                .next()
                .unwrap()
                .process
                .launch_id
                .push('x')
        },
        |c| {
            c.permissions.push(Question {
                id: "pending".into(),
                text: "Allow this action?".into(),
                target: c.agent.target.clone(),
                choices: vec![],
                kind: "permission".into(),
                status: "pending".into(),
            })
        },
    ];
    for (index, change) in damages.iter().enumerate() {
        let mut invalid = state.clone();
        change(invalid.chat(&target).unwrap());
        assert!(
            host.recovery_path(&invalid, &target).is_err(),
            "damage {index}"
        );
        assert!(
            host.reconcile(&mut invalid, &request).is_err(),
            "damage {index}"
        );
        assert_eq!(invalid.tree.active(), 1);
        assert!(invalid.chats[MAIN].queue.active().is_some());
        assert!(invalid.chats[MAIN].recovery.is_empty());
    }
    let mut decision = state;
    decision
        .tree
        .ask(&target, "pending", "Which action?")
        .unwrap();
    assert!(host.recovery_path(&decision, &target).is_err());
    assert!(host.reconcile(&mut decision, &request).is_err());
    assert_eq!(decision.tree.questions()[0].status, "pending");
}
