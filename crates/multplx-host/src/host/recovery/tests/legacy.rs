use super::*;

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
fn changing_owner_does_not_validate_a_conflicting_exit_or_tool_record() {
    let damages: &[fn(&mut Chat)] = &[
        |chat| chat.exits.values_mut().next().unwrap().output_closed = false,
        |chat| {
            chat.exits
                .values_mut()
                .next()
                .unwrap()
                .process
                .launch_id
                .push('x')
        },
        |chat| chat.agent.messages[1].id = "another:tool:tool-id".into(),
        |chat| chat.agent.messages[1].status = "completed".into(),
    ];
    for change in damages {
        let tmp = TempDir::new().unwrap();
        let mut host = open(&tmp);
        let (mut state, target) = legacy_tool_exit(&host);
        change(state.chat(&target).unwrap());
        host.store.commit(state).unwrap();
        drop(host);
        let mut host = open(&tmp);
        let agent = host.snapshot().agents.remove(0);
        assert_ne!(agent.target.owner_id, target.owner_id);
        assert_eq!(agent.turn_verification, Some(TurnVerification::Unverified));
        let command = req(
            "recover",
            Command::Reconcile {
                target: agent.target,
            },
        );
        let cursor = host.store.cursor();
        assert!(host.handle(&command).is_err());
        assert_eq!(host.store.cursor(), cursor);
        assert_eq!(host.store.state().tree.active(), 1);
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

#[test]
fn manual_exit_keeps_intact_child_notices_on_their_original_assignment_only() {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let (mut state, target) = legacy_tool_exit(&host);
    let child = state
        .batch(
            &host.home,
            &target,
            "assignment",
            &[BatchItem {
                id: "child".into(),
                name: "Writer".into(),
                role: "researcher".into(),
                text: "Review notes".into(),
                provider: "fixture".into(),
                model: "example".into(),
                hold_seconds: 0,
                project_id: None,
            }],
        )
        .unwrap()
        .remove(0);
    for (recipient, note) in state
        .tree
        .handoff_notices(&child, "handoff", "New context")
        .unwrap()
    {
        state.route(&recipient, note).unwrap();
    }
    state
        .tree
        .record(
            &child,
            Evidence {
                id: "proof".into(),
                summary: "Result".into(),
                path: None,
                verified: true,
                target: Some(child.clone()),
            },
        )
        .unwrap();
    let notice = state
        .tree
        .report(&child, "report", "done", "Review", Some("proof"))
        .unwrap()
        .unwrap();
    state.route(&target, notice).unwrap();
    let pending = state.chats[MAIN].queue.items();
    assert_eq!(pending.len(), 3);
    assert!(pending[0].held);
    let command = req(
        "recover",
        Command::Reconcile {
            target: target.clone(),
        },
    );
    let mut forged = state.clone();
    forged
        .route(
            &target,
            queue::Message {
                id: "bogus".into(),
                text: "Conflicting instruction".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    assert!(host.reconcile(&mut forged, &command).is_err());
    let mut missing = state.clone();
    missing.chat(&target).unwrap().routed.clear();
    assert!(host.reconcile(&mut missing, &command).is_err());
    let damages: &[fn(&mut serde_json::Value)] = &[
        |s| s["chats"][MAIN]["queue"]["pending"][1]["message"]["text"] = "Another note".into(),
        |s| s["chats"][MAIN]["queue"]["pending"][2]["revision"] = 2.into(),
        |s| {
            let event = s["tree"]["events"]
                .as_object_mut()
                .unwrap()
                .values_mut()
                .find(|e| e["envelope"]["kind"] == "done")
                .unwrap();
            event["hops"][0]["cursor"] = 0.into();
        },
        |s| {
            let event = s["tree"]["events"]
                .as_object_mut()
                .unwrap()
                .values_mut()
                .find(|e| e["envelope"]["kind"] == "task-note")
                .unwrap();
            event["envelope"]["recipient"] = "another-session".into();
        },
    ];
    for (index, damage) in damages.iter().enumerate() {
        let mut invalid = serde_json::to_value(&state).unwrap();
        damage(&mut invalid);
        let mut invalid: State = serde_json::from_value(invalid).unwrap();
        assert!(
            host.reconcile(&mut invalid, &command).is_err(),
            "damage {index}"
        );
        assert_eq!(invalid.tree.active(), 1);
    }
    host.store.commit(state).unwrap();
    assert_eq!(
        host.snapshot()
            .agents
            .iter()
            .find(|a| a.target == target)
            .unwrap()
            .turn_verification,
        Some(TurnVerification::ExitedUnconfirmed)
    );
    let receipt = host.handle(&command).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert_eq!(host.handle(&command).ok(), Some(receipt));
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    let chat = &state.chats[MAIN];
    assert!(crate::coordinator::same_assignment(
        &target,
        &chat.agent.target
    ));
    assert_ne!(chat.agent.target.execution_id, target.execution_id);
    assert!(chat.agent.target.session_id.is_none() && chat.agent.target.turn_id.is_none());
    assert_eq!(chat.queue.items(), pending);
    assert!(chat.queue.paused() && !chat.queue.ready());
    assert!(chat.execution.is_none() && host.runs.is_empty());
    assert!(chat.recovery[0].routed.is_empty());
    assert_eq!(state.tree.active(), 0);
    assert_eq!(state.tree.parent(&child).unwrap(), Some(&chat.agent.target));
}
