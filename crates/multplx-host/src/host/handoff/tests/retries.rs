//! Races between provider acceptance, human decisions and a second handoff.
use super::*;

fn next(state: &State, previous: &Target) -> Target {
    state.chats[&previous.conversation_id].agent.target.clone()
}

fn submitted(state: &State, id: &str) -> bool {
    let fact = state
        .tree
        .facts()
        .find(|f| f.envelope.kind == "human-decision" && f.envelope.correlation_id == id)
        .unwrap();
    state.tree.decision_links(fact).unwrap().submitted
}

fn settle(state: &mut State, child: &Target) -> Target {
    let active = started(state, child);
    state.chat(&active).unwrap().agent.messages.clear();
    state.fixture_exit(&active, Outcome::Completed, false, true);
    next(state, child)
}

#[test]
fn a_direct_answer_settles_only_the_matching_child_wait_without_a_duplicate_wake() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let idle = settle(&mut state, &child);
    state.tree.ask(&idle, "pick", "Which city?").unwrap();
    assert!(!state.tree.wait(&idle, "city", "pick", Some(5)).unwrap());
    assert!(
        !state
            .tree
            .wait(&idle, "other", "separate", Some(10))
            .unwrap()
    );
    let answer = state.tree.answer(&idle, "human", "pick", "Kyoto").unwrap();
    state.route(&idle, answer).unwrap();
    assert!(state.tree.due(6).is_empty());
    assert!(state.tree.wait(&idle, "later", "pick", None).unwrap());
    assert_eq!(state.tree.due(11).len(), 1);
    assert_eq!(state.chats[&idle.conversation_id].queue.items().len(), 1);
}

#[test]
fn pre_start_quota_keeps_the_exact_decision_through_redispatch_and_restart() {
    let (tmp, mut host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let idle = settle(&mut state, &child);
    state.tree.ask(&idle, "pick", "Which city?").unwrap();
    let text = format!("  {} Kyoto  ", "東".repeat(500));
    let answer = state.tree.answer(&idle, "human", "pick", &text).unwrap();
    let correlation = answer.id.clone();
    state.route(&idle, answer).unwrap();
    assert!(state.tree.admit(&idle, now()).unwrap());
    let chat = state.chat(&idle).unwrap();
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let active = Target {
        execution_id: format!("run-{:x}", Sha256::digest(turn_id.as_bytes())),
        ..idle.clone()
    };
    let row = chat.submission_row(&message, "sent", Some(now()));
    chat.agent.messages.push(row);
    chat.agent.target = active.clone();
    let exit = exited();
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        proof: Some(exit.process.clone()),
        quota_failure: true,
        failure: Some("quota".into()),
        ..Default::default()
    });
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Uncertain {
                reason: "quota".into(),
            },
        )
        .unwrap();
    chat.exits.insert(active.execution_id.clone(), exit);
    state.tree.update_target(&active).unwrap();
    assert!(active.turn_id.is_none() && !submitted(&state, &correlation));
    let idle = host
        .settle_source(&mut state, &active, Source::Quota)
        .unwrap_or_else(|e| panic!("{}", e.1));
    state
        .switch_executor(&idle, intent(&active))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let middle = next(&state, &idle);
    let mut another = intent(&middle);
    another.id = "retry-on-new-provider".into();
    another.note = Some("Use a short answer".into());
    state
        .switch_executor(&middle, another)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(!submitted(&state, &correlation));
    host.store.commit(state).unwrap();
    drop(host);

    let host = open(&tmp);
    let mut state = host.store.state().clone();
    let fresh = next(&state, &middle);
    let chat = state.chat(&fresh).unwrap();
    let handoff = chat.current_transfer().unwrap();
    assert_eq!(handoff.answers, std::slice::from_ref(&correlation));
    let input = handoff.input.clone();
    assert_eq!(chat.queue.pending_count(), 1);
    chat.queue.apply("resume", QueueCommand::Resume).unwrap();
    let active = started(&mut state, &fresh);
    let context = state
        .chat(&active)
        .unwrap()
        .take_handoff_context(&input)
        .unwrap();
    let packet: serde_json::Value =
        serde_json::from_str(context.split_once('\n').unwrap().1).unwrap();
    let pending = &packet["pending_decisions"];
    assert_eq!(pending.as_array().unwrap().len(), 1);
    assert_eq!(pending[0]["reply_due"], correlation);
    assert_eq!(pending[0]["question"], "Which city?");
    assert_eq!(pending[0]["answer"], text);
    assert_eq!(pending[0]["prior_submission_confirmed"], false);
    state
        .record_submission(&active, "not-this-continuation")
        .unwrap();
    assert!(!submitted(&state, &correlation));
    state.record_submission(&active, &input).unwrap();
    assert!(submitted(&state, &correlation));
    assert!(state.tree.reply(&middle, &correlation, "stale").is_err());
    state
        .tree
        .reply(&active, &correlation, "Understood")
        .unwrap();
    assert_eq!(state.tree.questions()[0].status, "answered");
}

#[test]
fn pending_answers_are_never_truncated_or_lost_in_the_recent_history_limit() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    for i in 0..9 {
        let id = format!("item-{i}");
        state.tree.ask(&child, &id, "What direction?").unwrap();
        let answer = state
            .tree
            .answer(&child, &format!("human-{i}"), &id, &format!("choice-{i}"))
            .unwrap();
        state.tree.submitted(&child, &answer.id).unwrap();
    }
    let context = state
        .handoff_context(&child, &intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let packet: serde_json::Value =
        serde_json::from_str(context.text.split_once('\n').unwrap().1).unwrap();
    assert_eq!(packet["pending_decisions"].as_array().unwrap().len(), 9);
    assert!(context.answers.is_empty());
    for unsafe_answer in [
        "password=protected value",
        "```script```",
        &"A".repeat(8193),
    ] {
        let mut bad = state.clone();
        bad.tree.ask(&child, "unsafe", "Question").unwrap();
        let answer = bad
            .tree
            .answer(&child, "human-unsafe", "unsafe", unsafe_answer)
            .unwrap();
        bad.tree.submitted(&child, &answer.id).unwrap();
        assert!(matches!(
            bad.handoff_context(&child, &intent(&child)),
            Err(Fault("blocked", _))
        ));
    }
}

#[test]
fn replacing_pending_or_submitted_continuations_preserves_history_with_one_new_direction() {
    let (_tmp, host, _, child) = fixture();
    for launched in [false, true] {
        let mut state = host.store.state().clone();
        state
            .switch_executor(&child, intent(&child))
            .unwrap_or_else(|e| panic!("{}", e.1));
        let first = next(&state, &child);
        let prior = state
            .chat(&first)
            .unwrap()
            .current_transfer()
            .unwrap()
            .input
            .clone();
        if launched {
            let active = started(&mut state, &first);
            let chat = state.chat(&active).unwrap();
            let message = chat.agent.messages.pop().unwrap();
            chat.take_handoff_context(&prior).unwrap();
            state.fixture_exit(&active, Outcome::Completed, false, true);
            let chat = state.chats.get_mut(&child.conversation_id).unwrap();
            let row = chat
                .agent
                .messages
                .iter_mut()
                .find(|row| row.id == prior)
                .unwrap();
            row.role = message.role;
        } else {
            let chat = state.chat(&first).unwrap();
            let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
                panic!()
            };
            chat.queue
                .observe(
                    &turn_id,
                    TurnEvent::NotSubmitted {
                        reason: "failed to start".into(),
                    },
                )
                .unwrap();
        }
        let current = next(&state, &child);
        let mut new = intent(&current);
        new.id = "next".into();
        new.note = Some("Use the updated design".into());
        state
            .switch_executor(&current, new)
            .unwrap_or_else(|e| panic!("{}", e.1));
        let chat = &state.chats[&child.conversation_id];
        assert_eq!(chat.queue.pending_count(), 1);
        assert!(!chat.queue.outstanding(&prior));
        let history: Vec<_> = chat
            .agent
            .messages
            .iter()
            .filter(|m| m.id == prior)
            .collect();
        assert_eq!(history.len(), 1);
        assert_eq!(
            history[0].status,
            if launched { "completed" } else { "cancelled" }
        );
        let context = chat.current_transfer().unwrap().context.as_ref().unwrap();
        let packet: serde_json::Value =
            serde_json::from_str(context.split_once('\n').unwrap().1).unwrap();
        assert_eq!(
            packet["prior_directions"][0]["direction"],
            "Review outstanding edits first"
        );
        assert_eq!(
            packet["prior_directions"][0]["status"],
            if launched {
                "completed"
            } else {
                "not_submitted"
            }
        );
        assert_eq!(packet["user_direction"], "Use the updated design");
    }
}

#[test]
fn rejected_interrupt_never_authorizes_a_successor_or_poisons_a_verified_exit() {
    let (_tmp, host, _, child) = fixture();
    for outcome in [Outcome::Completed, Outcome::Interrupted] {
        let mut state = host.store.state().clone();
        let active = started(&mut state, &child);
        stop(&mut state, &active);
        let chat = state.chat(&active).unwrap();
        chat.refused_handoff_stop();
        assert!(chat.pending_handoff.is_none());
        assert!(chat.queue.paused());
        assert!(chat.execution.as_ref().unwrap().failure.is_none());
        assert!(chat.queue.active().is_some());
        chat.agent.messages.remove(0);
        state.fixture_exit(&active, outcome, true, true);
        let chat = &state.chats[&child.conversation_id];
        assert!(chat.no_execution_effects() && chat.queue.paused());
        assert!(!chat.queue.has_pending() && chat.handoff.is_none());
        assert_eq!(chat.agent.provider, "claude");
        assert_eq!(state.tree.active_background(), 0);
    }
}

#[test]
fn reopening_message_cannot_escape_a_hold_edit_or_deletion_through_the_brief() {
    let (_tmp, mut host, main, child) = fixture();
    let parent = delegate(&mut host, &main, "coordinator");
    let mut state = host.store.state().clone();
    let child = settle(&mut state, &child);
    state
        .tree
        .report(&child, "unable", "failed", "No current result", None)
        .unwrap();
    let opened = state
        .tree
        .follow_up(&child, "reopen", "Keep this draft private")
        .unwrap();
    let chat = state.chat(&child).unwrap();
    chat.agent.target = opened.clone();
    chat.follow_up = Some((opened.clone(), "follow".into()));
    chat.apply(
        "follow",
        &Command::Send {
            chat_reference_ids: vec![],
            target: opened.clone(),
            mode: BusyMode::Queue,
            text: "Keep this draft private".into(),
            attachments: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(
        state
            .tree
            .brief(&opened)
            .unwrap()
            .contains("Keep this draft private")
    );
    assert!(host.handoff_source(&state, &opened).is_err());
    catalog(&mut state);
    state
        .start_side_chat(
            host.store.lease(),
            &host.home,
            &opened,
            "privacy",
            "Explain",
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
    let side = state.chats["side-privacy"].agent.target.clone();
    let private = |state: &State| {
        let input = state.side_input(&side, "Explain").unwrap();
        assert!(!input.contains("Keep this draft private"));
        assert!(!input.contains("Replacement"));
    };
    private(&state);
    for action in [
        QueueCommand::Hold {
            item_id: "follow@1".into(),
        },
        QueueCommand::Edit {
            item_id: "follow@2".into(),
            text: "Replacement".into(),
            attachments: vec![],
        },
        QueueCommand::Delete {
            item_id: "follow@3".into(),
        },
    ] {
        let id = format!(
            "edit-{}",
            state
                .chat(&opened)
                .unwrap()
                .queue
                .items()
                .last()
                .unwrap()
                .id
        );
        state
            .chat(&opened)
            .unwrap()
            .queue
            .apply(&id, action)
            .unwrap();
        assert!(host.handoff_source(&state, &opened).is_err());
        private(&state);
    }
    // Moving the same brief to another attempt cannot erase its draft origin.
    let moved = state.tree.replace(&opened, &parent, "move", true).unwrap();
    state.projects.transfer(&opened, &moved).unwrap();
    let chat = state.chat(&opened).unwrap();
    chat.agent.target = moved.clone();
    chat.agent.parent_id = Some(parent.conversation_id.clone());
    assert!(!same_assignment(&opened, &moved));
    assert_eq!(chat.reopening_input(), Some("follow"));
    host.store.commit(state).unwrap();
    let mut state = host.store.state().clone();
    assert!(matches!(
        host.handoff_source(&state, &moved),
        Err(Fault("blocked", why)) if why.contains("follow-up")
    ));
    // A fresh parent revision no longer derives authority from that draft.
    let revised = state
        .tree
        .revise(&parent, &moved, "new-revision", "Safe replacement")
        .unwrap();
    state.chat(&moved).unwrap().agent.target = revised.clone();
    assert!(host.handoff_source(&state, &revised).is_ok());
    assert!(!state.tree.brief(&revised).unwrap().contains("private"));
}

#[test]
fn an_unsent_revised_brief_is_subsumed_once_and_bounds_later_progress() {
    let (_tmp, host, main, child) = fixture();
    let mut state = host.store.state().clone();
    let idle = settle(&mut state, &child);
    let parent_action = "tool-parent-change";
    let brief = "Check the assignment";
    let revised = state
        .tree
        .revise(&main, &idle, parent_action, brief)
        .unwrap();
    let chat = state.chat(&idle).unwrap();
    chat.agent.target = revised.clone();
    // The same task text in a previous revision cannot authorize its progress.
    let mut old = chat.agent.messages[0].clone();
    old.id = "old-result".into();
    old.role = "assistant".into();
    old.text = "Old progress".into();
    chat.agent.messages.push(old);
    for id in [parent_action, "tool-another-parent-message"] {
        state
            .route(
                &revised,
                queue::Message {
                    id: id.into(),
                    text: brief.into(),
                    attachments: vec![],
                },
            )
            .unwrap();
    }
    state
        .switch_executor(&revised, intent(&revised))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let first = next(&state, &child);
    let chat = state.chat(&first).unwrap();
    assert_eq!(chat.queue.pending_count(), 2);
    assert!(!chat.queue.outstanding(parent_action));
    assert!(chat.queue.outstanding("tool-another-parent-message"));
    let packet = chat.current_transfer().unwrap().context.as_ref().unwrap();
    assert!(!packet.contains("Old progress"));
    let row = chat.agent.messages.last().unwrap();
    assert!(row.text.contains("Continuation queued"));
    assert!(
        chat.agent
            .messages
            .iter()
            .any(|r| r.id == parent_action && r.status == "cancelled")
    );
    let active = started(&mut state, &first);
    let chat = state.chat(&active).unwrap();
    let submitted = chat.agent.messages.pop().unwrap();
    chat.take_handoff_context(&submitted.id).unwrap();
    state.fixture_exit(&active, Outcome::Completed, true, true);
    // The later unrelated route echoes exactly the same text. It is its
    // own turn and cannot become the start of the accepted revision.
    let current = next(&state, &active);
    let active = started(&mut state, &current);
    let chat = state.chat(&active).unwrap();
    let message = chat.agent.messages.pop().unwrap();
    assert_eq!(message.id, "tool-another-parent-message");
    state.fixture_exit(&active, Outcome::Completed, false, true);
    let current = next(&state, &active);
    state
        .chat(&current)
        .unwrap()
        .agent
        .messages
        .last_mut()
        .unwrap()
        .role = message.role;
    let mut request = intent(&current);
    request.id = "again".into();
    state
        .switch_executor(&current, request)
        .unwrap_or_else(|e| panic!("{}", e.1));
    let packet = state.chats[&child.conversation_id]
        .current_transfer()
        .unwrap()
        .context
        .as_ref()
        .unwrap();
    assert!(packet.contains("Fixture reply"));
    assert!(!packet.contains("Old progress"));
}

#[test]
fn trim_previous_excerpts_before_refusing_an_exact_answer_or_the_latest_note() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let mut current = child;
    let mut last = String::new();
    for i in 0..4 {
        let mut choice = intent(&current);
        choice.id = format!("switch-{i}");
        last = format!("{i}{}", "x".repeat(4095));
        choice.note = Some(last.clone());
        state
            .switch_executor(&current, choice)
            .unwrap_or_else(|e| panic!("{}", e.1));
        current = next(&state, &current);
    }
    let chat = state.chat(&current).unwrap();
    for i in 0..4 {
        let mut row = chat.agent.messages[0].clone();
        row.id = format!("update-{i}");
        row.role = "assistant".into();
        row.status = "completed".into();
        row.text = format!("Update {i} {}", "\\".repeat(1100));
        chat.agent.messages.push(row);
    }
    let answer = "a".repeat(8192);
    state.tree.ask(&current, "pending", "Which one?").unwrap();
    let reply = state
        .tree
        .answer(&current, "human", "pending", &answer)
        .unwrap();
    state.tree.submitted(&current, &reply.id).unwrap();
    let mut choice = intent(&current);
    choice.note = Some("b".repeat(4096));
    let packet = state
        .handoff_context(&current, &choice)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(packet.text.len() <= 32 * 1024);
    let body: serde_json::Value =
        serde_json::from_str(packet.text.split_once('\n').unwrap().1).unwrap();
    assert_eq!(body["user_direction"], choice.note.unwrap());
    assert_eq!(body["pending_decisions"][0]["answer"], answer);
    assert_eq!(body["pending_decisions"][0]["reply_due"], reply.id);
    assert_eq!(
        body["prior_directions"].as_array().unwrap().last().unwrap()["direction"],
        last
    );
    assert!(body["prior_updates"].as_array().unwrap().len() < 4);

    // If mandatory answers alone exceed the bound, do not drop any of them.
    for i in 0..2 {
        let id = format!("long-{i}");
        state.tree.ask(&current, &id, "More?").unwrap();
        let reply = state
            .tree
            .answer(&current, &id, &id, &"\\".repeat(8192))
            .unwrap();
        state.tree.submitted(&current, &reply.id).unwrap();
    }
    assert!(matches!(
        state.handoff_context(&current, &intent(&current)),
        Err(Fault("blocked", why)) if why.contains("outstanding decision")
    ));
}
