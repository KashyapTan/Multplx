//! Real reservation, transcript and owner store with disposable process
//! receipts. The failed provider cannot receive a second Start from these paths.
use super::*;
use crate::providers::Error;
use std::os::unix::process::CommandExt;
use std::process::{Command as Process, Stdio};
use tempfile::TempDir;

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    host.connected = true;
    host
}

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn send(id: &str, target: &Target) -> Request {
    request(
        id,
        Command::Send {
            chat_reference_ids: vec![],
            target: target.clone(),
            text: format!("Input for {id}"),
            mode: BusyMode::Queue,
            attachments: vec![],
        },
    )
}

fn gone() -> u32 {
    let mut child = Process::new("/usr/bin/true")
        .process_group(0)
        .spawn()
        .unwrap();
    assert!(child.wait().unwrap().success());
    child.id()
}

#[test]
fn stop_during_preparation_restores_unsent_input_without_hiding_errors() {
    for failure in [None, Some("Preparation failed")] {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let selected = host.store.state().chats[MAIN].agent.target.clone();
        host.handle(&send("first", &selected))
            .unwrap_or_else(|e| panic!("{}", e.1));
        let mut state = host.store.state().clone();
        let target = state.reserve_turn(&selected).unwrap().unwrap();
        state
            .chat(&target)
            .unwrap()
            .queue
            .apply("stop", QueueCommand::Stop { turn_id: None })
            .unwrap();
        let projects = failure.map_or_else(
            || Ok(state.projects.clone()),
            |reason| Err(reason.to_owned()),
        );
        host.store.commit(state).unwrap();
        host.update(Update::Prepared(Box::new(Preparation {
            target,
            projects,
            library: None,
        })))
        .unwrap_or_else(|e| panic!("{}", e.1));
        let state = host.store.state();
        let chat = &state.chats[MAIN];
        assert!(host.runs.is_empty() && chat.execution.is_none());
        assert!(chat.queue.paused() && !chat.queue.ready());
        assert_eq!(chat.queue.items()[0].text, "Input for first");
        assert_eq!(state.tree.active(), 0);
        if let Some(reason) = failure {
            assert_eq!(chat.queue.state(), "failed");
            assert_eq!(chat.queue.reason(), Some(reason));
        } else {
            assert_eq!(chat.queue.state(), "interrupted");
            assert_eq!(
                chat.queue.reason(),
                Some("Stopped before sending. Review the queue before resuming.")
            );
        }
    }
}

enum Stage {
    BeforeAck { stop: bool },
    ClosedMailbox,
    Started { tool: bool },
}

fn failed(
    host: &mut Host,
    failure: Option<Error>,
    stage: Stage,
    live: Option<u32>,
) -> (Target, Request, Reply) {
    let selected = host.store.state().chats[MAIN].agent.target.clone();
    let input = send("original", &selected);
    let accepted = host.handle(&input).unwrap_or_else(|e| panic!("{}", e.1));
    let mut state = host.store.state().clone();
    let reserved = state.reserve_turn(&selected).unwrap().unwrap();
    let target = Target {
        session_id: Some("original-session".into()),
        turn_id: matches!(stage, Stage::Started { .. }).then(|| "original-turn".into()),
        ..reserved.clone()
    };
    let chat = state.chat(&reserved).unwrap();
    chat.agent.target = target.clone();
    let message = chat.queue.active().unwrap().message.clone();
    let row = chat.submission_row(&message, "sent", Some(now()));
    chat.agent.messages.push(row);
    let guard = gone();
    let child = live.unwrap_or_else(gone);
    let proof = ProcessProof {
        guard_pid: guard,
        guard_lifetime: "guard".into(),
        child_pid: child,
        child_lifetime: "child".into(),
        group: child,
        session: guard,
        launch_id: target.execution_id.clone(),
        executable: "/usr/bin/true".into(),
    };
    let dispatch = chat.record().unwrap();
    dispatch.proof = Some(proof.clone());
    dispatch.prelaunch = false;
    dispatch.submitted = true;
    if let Stage::Started { tool } = stage {
        chat.observe(TurnEvent::Started {
            provider_turn_id: target.turn_id.clone().unwrap(),
        })
        .unwrap();
        chat.append("partial", "Partial answer".into(), false);
        chat.record_tool(
            format!("{}:tool:done", target.execution_id),
            false,
            "Completed activity".into(),
            "completed",
        );
        if tool {
            for id in ["one", "two"] {
                chat.record_tool(
                    format!("{}:tool:{id}", target.execution_id),
                    true,
                    format!("Tool {id}"),
                    "sent",
                );
                chat.record().unwrap().tools.insert(id.into());
            }
        }
    } else if matches!(stage, Stage::BeforeAck { stop: true }) {
        assert!(
            chat.queue
                .apply("stop", QueueCommand::Stop { turn_id: None })
                .unwrap()
                .is_none()
        );
    }
    if target.turn_id.is_some() {
        state.record_submission(&reserved, &message.id).unwrap();
    }
    state.tree.update_target(&target).unwrap();
    if matches!(stage, Stage::ClosedMailbox) {
        // Ready is committed, but the receiver disappeared before Start.
        // The failure callback then arrives after submit marked uncertainty.
        host.store.commit(state).unwrap();
        host.submit(
            &target,
            Control::Start {
                id: message.id,
                text: message.text,
            },
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
        state = host.store.state().clone();
        assert!(
            state
                .chat(&target)
                .unwrap()
                .record()
                .unwrap()
                .failure
                .is_some()
        );
    }
    if let Some(error) = failure {
        state.chat(&target).unwrap().provider_failed(error).unwrap();
    }
    state
        .finish(
            &target,
            Some(ExitProof {
                process: proof,
                code: None,
                signal: Some(15),
                escalated: false,
                output_closed: true,
            }),
        )
        .unwrap();
    host.store.commit(state).unwrap();
    (target, input, accepted)
}

fn automatic(host: &mut Host, target: &Target) {
    host.recover_failed_exit(target, true)
        .unwrap_or_else(|e| panic!("{}", e.1));
}

#[test]
fn verified_provider_failures_start_only_a_new_input_and_preserve_uncertain_history() {
    for (error, tool) in [
        (Some(Error::Oversize), true),
        (Some(Error::Protocol), true),
        (Some(Error::Transport), false),
        (Some(Error::Uncertain), true),
        (None, true),
    ] {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let (old, input, accepted) = failed(&mut host, error, Stage::Started { tool }, None);
        automatic(&mut host, &old);
        let state = host.store.state();
        let chat = &state.chats[MAIN];
        let fresh = chat.agent.target.clone();
        assert!(crate::coordinator::same_assignment(&old, &fresh));
        assert_eq!(fresh.owner_id, old.owner_id);
        assert!(fresh.execution_id.starts_with("recovered-"));
        assert!(fresh.session_id.is_none() && fresh.turn_id.is_none());
        assert!(chat.execution.is_none() && chat.no_execution_effects());
        assert_eq!(chat.recovery.len(), 1);
        assert_eq!(state.tree.active(), 0);
        assert!(!state.history.completed_turn(&old));
        assert!(!chat.queue.paused() && !chat.queue.has_pending());
        assert!(state.thread_in_other_session(&fresh, "codex", "original-session"));
        assert!(!state.thread_in_other_session(&fresh, "codex", "new-session"));
        let snapshot = host.snapshot();
        let agent = &snapshot.agents[0];
        assert_eq!(agent.state, "idle");
        assert_eq!(agent.has_pending_effects, Some(false));
        assert!(agent.reason.is_none() && agent.turn_verification.is_none());
        let rows = &agent.messages;
        assert_eq!(rows[0].status, "uncertain");
        assert_eq!(rows[1].status, "uncertain");
        assert_eq!(rows[2].status, "completed");
        if tool {
            for row in &rows[3..5] {
                assert_eq!(row.status, "uncertain");
                assert!(row.id.starts_with(&format!("{}:tool:", old.execution_id)));
                assert!(row.text.starts_with("Tool "));
            }
        }
        let explanation = rows.last().unwrap();
        assert_eq!(explanation.role, "system");
        assert_eq!(explanation.status, "uncertain");
        assert!(explanation.id.starts_with("recovery:recovered-"));
        assert_eq!(
            explanation.text.contains("too large"),
            error == Some(Error::Oversize)
        );
        assert_eq!(explanation.text.contains("unknown"), tool);
        assert!(!explanation.text.contains("captured"));
        let cursor = host.store.cursor();
        automatic(&mut host, &old);
        host.observed(
            &old.execution_id,
            Observation::Event(Event::Ended {
                turn: old.turn_id.clone().unwrap(),
                status: End::Completed,
            }),
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
        assert_eq!(host.handle(&input).ok(), Some(accepted));
        assert!(host.handle(&send("late", &old)).is_err());
        assert_eq!(host.store.cursor(), cursor);
        assert!(matches!(
            host.handle(&request(
                "inspect",
                Command::InspectSend {
                    target: fresh.clone(),
                    request_id: "original".into(),
                }
            )),
            Ok(Reply::Receipt {
                submission_state: Some(SubmissionState::Uncertain),
                ..
            })
        ));
        let next = send("new", &fresh);
        let reply = host.handle(&next).unwrap_or_else(|e| panic!("{}", e.1));
        assert_eq!(host.handle(&next).ok(), Some(reply));
        let mut state = host.store.state().clone();
        let next = state.reserve_turn(&fresh).unwrap().unwrap();
        assert!(next.session_id.is_none());
        assert_ne!(next.execution_id, old.execution_id);
        let chat = &state.chats[MAIN];
        assert_eq!(chat.queue.active().unwrap().message.id, "new");
        assert!(!chat.queue.has_pending());
        assert!(host.runs.is_empty());
        drop(host);
        let reopened = open(&tmp);
        let chat = &reopened.store.state().chats[MAIN];
        assert_eq!(chat.recovery.len(), 1);
        assert_eq!(chat.queue.items().len(), 1);
        assert_eq!(chat.queue.items()[0].text, "Input for new");
        assert_eq!(chat.agent.messages, *rows);
        assert!(!chat.has_pending_effects());
    }
}

#[test]
fn delayed_guard_reap_rechecks_target_and_a_racing_queue_before_isolation() {
    for queue in [true, false] {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let mut child = Process::new("/bin/cat")
            .stdin(Stdio::piped())
            .process_group(0)
            .spawn()
            .unwrap();
        let (target, _, _) = failed(
            &mut host,
            Some(Error::Transport),
            Stage::Started { tool: true },
            Some(child.id()),
        );
        automatic(&mut host, &target);
        assert_eq!(host.pending_exit_checks.len(), 1);
        assert_eq!(host.store.state().tree.active(), 1);
        let command = request(
            "recover",
            Command::Reconcile {
                target: target.clone(),
            },
        );
        assert!(matches!(host.handle(&command), Err(Fault("blocked", _))));
        if queue {
            host.handle(&send("race", &target))
                .unwrap_or_else(|e| panic!("{}", e.1));
        }
        assert!(child.wait().unwrap().success());
        host.pending_exit_checks.front_mut().unwrap().0 = Instant::now();
        host.recheck_failed_exits()
            .unwrap_or_else(|e| panic!("{}", e.1));
        assert!(host.pending_exit_checks.is_empty());
        if queue {
            let agent = host.snapshot().agents.remove(0);
            assert_eq!(
                agent.turn_verification,
                Some(TurnVerification::ExitedUnconfirmed)
            );
            assert_eq!(agent.target, target);
            host.handle(&command).unwrap_or_else(|e| panic!("{}", e.1));
            let chat = &host.store.state().chats[MAIN];
            assert_eq!(chat.queue.items()[0].text, "Input for race");
            assert!(chat.queue.paused() && !chat.queue.ready());
        } else {
            assert!(host.handle(&command).is_err());
            assert_eq!(host.snapshot().agents[0].state, "idle");
        }
        assert_eq!(host.store.state().tree.active(), 0);
    }
}

#[test]
fn rejected_before_start_can_be_isolated_without_replaying_input() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let (old, _, _) = failed(
        &mut host,
        Some(Error::Unsupported),
        Stage::BeforeAck { stop: false },
        None,
    );
    automatic(&mut host, &old);
    assert_eq!(
        host.snapshot().agents[0].turn_verification,
        Some(TurnVerification::ExitedBeforeAck)
    );
    host.handle(&request("verify", Command::Reconcile { target: old }))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let chat = &host.store.state().chats[MAIN];
    assert!(chat.queue.paused() && !chat.queue.ready());
    assert!(chat.queue.active().is_none() && !chat.queue.has_pending());
    assert_eq!(chat.agent.messages[0].status, "uncertain");
    assert!(recovery::DeliveryFailure::from_error(Error::Unsupported, true).is_none());
}

#[test]
fn exit_before_start_needs_explicit_recovery_even_if_stop_was_requested() {
    for stage in [
        Stage::BeforeAck { stop: false },
        Stage::BeforeAck { stop: true },
        Stage::ClosedMailbox,
    ] {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let (old, original, receipt) = failed(&mut host, Some(Error::Transport), stage, None);
        automatic(&mut host, &old);
        let agent = host.snapshot().agents.remove(0);
        assert_eq!(
            agent.turn_verification,
            Some(TurnVerification::ExitedBeforeAck)
        );
        assert_eq!(agent.target, old);
        assert_eq!(agent.state, "uncertain");
        assert!(old.session_id.is_some() && old.turn_id.is_none());
        assert_eq!(host.store.state().tree.active(), 1);
        let request = request(
            "verify",
            Command::Reconcile {
                target: old.clone(),
            },
        );
        let damages: &[fn(&mut Chat)] = &[
            |chat| chat.record().unwrap().delivery_failure = None,
            |chat| {
                chat.record().unwrap().delivery_failure =
                    Some(recovery::DeliveryFailure::Connection)
            },
            |chat| chat.record().unwrap().submitted = false,
            |chat| chat.record().unwrap().proof = None,
            |chat| chat.exits.clear(),
            |chat| chat.exits.values_mut().next().unwrap().output_closed = false,
            |chat| chat.agent.messages.clear(),
            |chat| chat.agent.messages[0].text.push('x'),
            |chat| {
                chat.record().unwrap().tools.insert("impossible".into());
            },
            |chat| {
                chat.append("unsolicited", "unexpected output".into(), false);
            },
            |chat| {
                chat.observe(TurnEvent::Blocked {
                    reason: "Permission".into(),
                })
                .unwrap();
            },
        ];
        for (index, damage) in damages.iter().enumerate() {
            let mut state = host.store.state().clone();
            damage(state.chat(&old).unwrap());
            assert!(
                host.reconcile(&mut state, &request).is_err(),
                "damage {index}"
            );
            assert_eq!(state.tree.active(), 1);
        }
        host.handle(&request).unwrap_or_else(|e| panic!("{}", e.1));
        let chat = &host.store.state().chats[MAIN];
        assert!(chat.queue.paused() && !chat.queue.has_pending() && chat.queue.active().is_none());
        assert_eq!(chat.agent.messages[0].status, "uncertain");
        assert!(chat.agent.messages[1].text.contains("before confirming"));
        assert_ne!(chat.agent.target.attempt_id, old.attempt_id);
        assert!(chat.agent.target.session_id.is_none());
        let cursor = host.store.cursor();
        assert_eq!(host.handle(&original).ok(), Some(receipt));
        assert_eq!(host.store.cursor(), cursor);
    }
}
