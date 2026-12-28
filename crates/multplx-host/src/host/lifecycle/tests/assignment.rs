use super::*;

fn apply(host: &mut Host, id: &str, command: Command) {
    host.handle(&request(id, command))
        .unwrap_or_else(|e| panic!("{}", e.1));
}

fn settle_reply(host: &mut Host, target: &Target, outcome: Outcome, denied: bool) {
    let mut state = host.store.state().clone();
    let mut turn = target.clone();
    turn.turn_id = Some("turn".into());
    let chat = state.chat(target).unwrap();
    let reply = chat.agent.messages.last_mut().unwrap();
    reply.id = format!("{}:reply", target.execution_id);
    reply.text = "Result retained verbatim.".into();
    state.history.turn(
        &turn,
        Some(MAIN),
        events::Stage::Settled(Some(outcome)),
        denied,
    );
    host.store.commit(state).unwrap();
}

#[test]
fn user_acceptance_records_and_delivers_the_settled_reply_once_without_provider_work() {
    let (tmp, mut host, child, _) = fixture();
    let complete = Command::Complete {
        target: child.clone(),
    };
    assert!(host.handle(&request("early", complete.clone())).is_err());
    settle_reply(&mut host, &child, Outcome::Completed, false);
    let available = host
        .snapshot()
        .agents
        .into_iter()
        .find(|a| a.target == child)
        .unwrap();
    assert!(available.completion_blocker.is_none());
    assert!(available.retirement_blocker.is_some());
    apply(&mut host, "accept", complete.clone());
    apply(&mut host, "accept", complete);
    let state = host.store.state();
    let proof = state.tree.completion(&child).unwrap().unwrap().to_owned();
    assert!(state.tree.delivered(&child).unwrap());
    assert!(state.chats[MAIN].queue.items().is_empty());
    assert_eq!(state.tree.evidence().len(), 1);
    assert!(
        state
            .ledger
            .read(&child, &proof)
            .unwrap()
            .contains("Result retained verbatim.")
    );
    assert!(state.tree.facts().any(|wake| wake.envelope.kind == "done"
        && wake.envelope.recipient == MAIN
        && wake.envelope.automatic_wake == Some(false)));
    drop(host);
    let mut host = open(&tmp);
    let state = host.store.state();
    let current = &state.chats[&child.conversation_id].agent.target;
    assert!(state.tree.delivered(current).unwrap());
    state
        .ledger
        .verify_completion(&state.tree, &state.projects, current)
        .unwrap();
    let agent = host
        .snapshot()
        .agents
        .into_iter()
        .find(|a| a.target == *current)
        .unwrap();
    assert!(agent.accepted_by_user && agent.parent_delivered == Some(true));
    assert_eq!(
        acceptance_actors(&mut host, agent.target),
        ("human".into(), "human".into())
    );
}

fn assignment_events(host: &mut Host, target: Target) -> EventPage {
    let reply = host
        .handle(&request(
            "events",
            Command::ReadEvents {
                target,
                scoped: true,
                before: None,
                limit: 100,
                category: None,
                selected: None,
            },
        ))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let Reply::Events { page, .. } = reply else {
        panic!()
    };
    *page
}

fn acceptance_actors(host: &mut Host, target: Target) -> (String, String) {
    let page = assignment_events(host, target);
    let actor = |kind: &str| {
        let row = page.events.iter().find(|e| e.kind == kind).unwrap();
        assert!(row.accepted_by_user && row.delivered);
        row.actor.clone()
    };
    (actor("result"), actor("delivery"))
}

#[test]
fn failed_denied_or_cancelled_turns_are_never_recorded_as_success() {
    for (outcome, denied) in [
        (Outcome::Failed, false),
        (Outcome::Interrupted, false),
        (Outcome::Completed, true),
    ] {
        let (_tmp, mut host, child, _) = fixture();
        settle_reply(&mut host, &child, outcome, denied);
        let complete = Command::Complete {
            target: child.clone(),
        };
        assert!(host.handle(&request("complete", complete.clone())).is_err());
        apply(
            &mut host,
            "cancel",
            Command::Cancel {
                target: child.clone(),
            },
        );
        assert!(host.handle(&request("late", complete)).is_err());
        assert!(host.store.state().tree.evidence().is_empty());
        apply(
            &mut host,
            "retire",
            Command::Retire {
                target: child.clone(),
            },
        );
        for command in [
            Command::Open {
                target: child.clone(),
            },
            Command::Resume {
                target: child.clone(),
                account: None,
            },
        ] {
            assert!(host.handle(&request("revive", command)).is_err());
        }
        assert_eq!(host.store.state().tree.state(&child).unwrap(), "retired");
    }
}

#[test]
fn hide_survives_restart_without_closing_an_open_question_or_changing_history() {
    let (tmp, mut host, child, sibling) = fixture();
    let mut state = host.store.state().clone();
    state
        .tree
        .ask(&child, "question", "Which section?")
        .unwrap();
    host.store.commit(state).unwrap();
    let before = host.snapshot();
    apply(
        &mut host,
        "hide",
        Command::HideFromGraph {
            target: child.clone(),
        },
    );
    assert_eq!(host.snapshot().questions, before.questions);
    assert_eq!(host.snapshot().inbox_counts, before.inbox_counts);
    assert!(
        !host.store.state().chats[&sibling.conversation_id]
            .agent
            .graph_hidden
    );
    assert!(
        host.handle(&request(
            "retire",
            Command::Retire {
                target: child.clone()
            }
        ))
        .is_err()
    );
    drop(host);
    let mut host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    let target = chat.agent.target.clone();
    assert!(chat.agent.graph_hidden);
    assert_eq!(chat.agent.messages[0].text, "Draft");
    assert_eq!(host.store.state().tree.state(&target).unwrap(), "blocked");
    apply(&mut host, "show", Command::RestoreToGraph { target });
    assert!(
        !host.store.state().chats[&child.conversation_id]
            .agent
            .graph_hidden
    );
}

#[test]
fn failure_before_submission_keeps_its_reason_after_hiding_and_cancelling() {
    let (_tmp, mut host, _, parent) = fixture();
    let mut state = host.store.state().clone();
    let child = state
        .batch(
            &host.home,
            &parent,
            "pending",
            &[item("pending", "researcher")],
        )
        .unwrap()
        .remove(0);
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::NotSubmitted {
                reason: "The provider was unavailable.".into(),
            },
        )
        .unwrap();
    let original = chat.queue.items();
    host.store.commit(state).unwrap();
    apply(
        &mut host,
        "hide",
        Command::HideFromGraph {
            target: child.clone(),
        },
    );
    let chat = &host.store.state().chats[&child.conversation_id];
    assert!(chat.agent.graph_hidden && chat.queue.paused());
    assert_eq!(chat.queue.items(), original);
    assert!(
        host.handle(&request(
            "no-result",
            Command::Complete {
                target: child.clone()
            }
        ))
        .is_err()
    );
    apply(
        &mut host,
        "cancel",
        Command::Cancel {
            target: child.clone(),
        },
    );
    let state = host.store.state();
    let chat = &state.chats[&child.conversation_id];
    assert!(chat.queue.items().is_empty());
    assert_eq!(chat.queue.reason(), Some("The provider was unavailable."));
    assert_eq!(chat.agent.messages[0].status, "cancelled");
    assert_eq!(state.tree.state(&child).unwrap(), "cancelled");
}

#[test]
fn verified_done_can_be_accepted_without_overwriting_its_evidence() {
    let (_tmp, mut host, child, _) = fixture();
    let mut state = host.store.state().clone();
    let id = record_done(&mut state, &child, true);
    host.store.commit(state).unwrap();
    let failure = host
        .handle(&request(
            "early",
            Command::Retire {
                target: child.clone(),
            },
        ))
        .err()
        .unwrap();
    assert!(failure.1.contains("delivery"));
    let projected = host
        .snapshot()
        .agents
        .into_iter()
        .find(|a| a.target == child)
        .unwrap();
    assert!(!projected.can_archive && projected.archive_blocker.unwrap().contains("deliver"));
    let main = host.store.state().chats[MAIN].agent.target.clone();
    let request = crate::application::Request::Invoke {
        operation: "complete".into(),
        arguments: [(
            "conversation_id".to_owned(),
            serde_json::json!(child.conversation_id),
        )]
        .into(),
    };
    let mut state = host.store.state().clone();
    let proposal = host
        .agent_application(&mut state, &main, "review", &request)
        .unwrap();
    assert_eq!(proposal["status"], "pending");
    assert!(!state.tree.delivered(&child).unwrap());
    host.store.commit(state).unwrap();
    apply(
        &mut host,
        "approval",
        Command::Settings {
            target: main,
            action: SettingsAction::Application {
                request: Box::new(crate::application::Request::Decide {
                    id: "review".into(),
                    allow: true,
                }),
            },
        },
    );
    let state = host.store.state();
    assert!(state.tree.delivered(&child).unwrap());
    assert_eq!(state.tree.completion(&child).unwrap(), Some(id.as_str()));
    assert_eq!(state.tree.evidence().len(), 1);
    assert_eq!(
        acceptance_actors(&mut host, child),
        ("agent".into(), "human".into())
    );
}

#[test]
fn retirement_preflight_identifies_each_unsettled_owner_without_a_proposal() {
    for reason in [
        "open",
        "outstanding effects",
        "reply",
        "child assignment",
        "depends",
    ] {
        let (_tmp, mut host, child, parent) = fixture();
        let mut state = host.store.state().clone();
        let mut target = &child;
        match reason {
            "open" => {}
            "outstanding effects" => {
                state.chat(&child).unwrap().agent.messages[0].status = "uncertain".into()
            }
            "reply" => {
                state.tree.ask(&child, "ask", "Which section?").unwrap();
                let answer = state
                    .tree
                    .answer(&child, "choice", "ask", "Appendix")
                    .unwrap();
                state.tree.submitted(&child, &answer.id).unwrap();
            }
            "child assignment" => {
                state
                    .batch(&host.home, &parent, "nested", &[item("audit", "reviewer")])
                    .unwrap();
                target = &parent;
            }
            "depends" => {
                state
                    .tree
                    .schedule(&parent, 1, std::slice::from_ref(&child))
                    .unwrap();
                state.tree.cancel(&child).unwrap();
            }
            _ => unreachable!(),
        }
        host.store.commit(state).unwrap();
        let args = [(
            "conversation_id".to_owned(),
            serde_json::json!(target.conversation_id),
        )]
        .into();
        let before = host.store.cursor();
        let failure = host.effect("preview", "retire", &args).unwrap_err();
        assert!(failure.contains(reason), "{reason} -> {failure}");
        assert_eq!(host.store.cursor(), before);
        assert_eq!(host.store.state().pending_reviews().count(), 0);
    }
}

fn record_done(state: &mut State, child: &Target, notify: bool) -> String {
    let mut actor = child.clone();
    actor.session_id.get_or_insert_with(|| "session".into());
    actor.turn_id = Some("original".into());
    state.tree.update_target(&actor).unwrap();
    let proof = state
        .ledger
        .record(
            &state.tree,
            &state.projects,
            &actor,
            "proof",
            crate::coordinator::evidence::Submission {
                summary: "A verified report".into(),
                artifact: Some("Original evidence.".into()),
                commit: None,
                checks: vec![],
                limitations: String::new(),
            },
        )
        .unwrap();
    let id = proof.id.clone();
    state.tree.record(&actor, proof).unwrap();
    let notice = state
        .tree
        .report(&actor, "done", "done", "Ready", Some(&id))
        .unwrap();
    assert_eq!(notice.is_some(), notify);
    state.tree.update_target(child).unwrap();
    id
}

#[test]
fn late_verified_report_waits_for_explicit_review_after_parent_failure_and_restart() {
    for accept in [true, false] {
        let (tmp, mut host, parent, child) = super::archive::branch();
        let mut state = host.store.state().clone();
        state.chat(&child).unwrap().retain_cancelled_routes();
        assert!(state.tree.admit(&child, now()).unwrap());
        state
            .tree
            .report(&parent, "failure", "failed", "Failed", None)
            .unwrap();
        let id = record_done(&mut state, &child, false);
        assert!(state.check_cancel(&child).is_err());
        assert!(state.check_cancel(&parent).is_err());
        state.tree.release(&child).unwrap();
        let main = state.chats[MAIN].agent.target.clone();
        for actor in [&main, &parent] {
            assert!(
                state
                    .tree
                    .deliver(actor, &child, "delivery", "Reviewed")
                    .is_err()
            );
        }
        assert!(state.tree.cancel(&child).is_err());
        if !accept {
            state.tree.revoke(&child, &id).unwrap();
        }
        host.store.commit(state).unwrap();
        drop(host);
        let mut host = open(&tmp);
        let agent = host
            .snapshot()
            .agents
            .into_iter()
            .find(|a| a.target.conversation_id == child.conversation_id)
            .unwrap();
        assert!(agent.reporting_blocker.is_some());
        assert!(!agent.accepted_by_user && agent.parent_delivered == Some(false));
        assert_eq!(agent.completion_blocker.is_none(), accept);
        assert!(agent.cancellation_blocker.is_none());
        let child = agent.target;
        let parent = host.store.state().chats[&parent.conversation_id]
            .agent
            .target
            .clone();
        let complete = Command::Complete {
            target: child.clone(),
        };
        let rejected = host
            .handle(&request(
                "revise",
                Command::Send {
                    chat_reference_ids: vec![],
                    target: child.clone(),
                    text: "Additional work".into(),
                    attachments: vec![],
                    mode: BusyMode::Queue,
                },
            ))
            .err()
            .unwrap();
        assert!(rejected.1.contains("coordinator"), "{}", rejected.1);
        assert_eq!(
            host.store.state().tree.completion(&child).unwrap(),
            Some(id.as_str())
        );
        if accept {
            apply(&mut host, "accept", complete);
            assert_eq!(
                acceptance_actors(&mut host, child.clone()),
                ("agent".into(), "human".into())
            );
        } else {
            assert!(host.handle(&request("invalid", complete)).is_err());
            apply(
                &mut host,
                "decline",
                Command::Cancel {
                    target: child.clone(),
                },
            );
            assert_eq!(host.store.state().tree.state(&child).unwrap(), "cancelled");
            let page = assignment_events(&mut host, child.clone());
            assert!(
                page.events
                    .iter()
                    .any(|row| row.kind == "cancellation" && row.actor == "human")
            );
            assert!(
                !page
                    .events
                    .iter()
                    .any(|row| row.kind == "delivery" || row.accepted_by_user)
            );
        }
        let state = host.store.state();
        assert_eq!(state.tree.delivered(&child).unwrap(), accept);
        assert_eq!(state.accepted_by_user(&id), accept);
        assert!(state.tree.evidence().iter().any(|proof| proof.id == id));
        assert_eq!(state.tree.state(&parent).unwrap(), "failed");
        assert!(
            state.chats[&parent.conversation_id]
                .queue
                .items()
                .is_empty()
        );
        assert!(state.check_cancel(&parent).is_ok());
    }
}

#[test]
fn child_queue_under_failed_coordinator_cannot_dispatch_and_can_be_cancelled() {
    let (_tmp, mut host, parent, child) = super::archive::branch();
    let mut state = host.store.state().clone();
    state
        .tree
        .report(&parent, "failure", "failed", "Failed", None)
        .unwrap();
    let queued = state.chats[&child.conversation_id].queue.items();
    assert!(!queued.is_empty());
    assert!(
        state
            .tree
            .next(std::slice::from_ref(&child), now())
            .is_none()
    );
    assert!(state.check_submission_workspace(&child).is_err());
    host.store.commit(state).unwrap();
    for (id, command) in [
        (
            "send",
            Command::Send {
                chat_reference_ids: vec![],
                target: child.clone(),
                text: "Additional work".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            },
        ),
        (
            "resume",
            Command::Resume {
                target: child.clone(),
                account: None,
            },
        ),
        (
            "complete",
            Command::Complete {
                target: child.clone(),
            },
        ),
    ] {
        assert!(host.handle(&request(id, command)).is_err());
        assert_eq!(
            host.store.state().chats[&child.conversation_id]
                .queue
                .items(),
            queued
        );
    }
    apply(
        &mut host,
        "cancel",
        Command::Cancel {
            target: child.clone(),
        },
    );
    let state = host.store.state();
    let chat = &state.chats[&child.conversation_id];
    assert!(chat.queue.items().is_empty());
    assert_eq!(chat.agent.messages[0].status, "cancelled");
    assert!(state.check_cancel(&parent).is_ok());
}
