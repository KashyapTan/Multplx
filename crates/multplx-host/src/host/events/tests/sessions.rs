use super::*;

pub(super) fn create(host: &mut Host, current: &Target) -> Target {
    apply(
        host,
        &request(
            "new-session",
            Command::CreateWorkspaceSession {
                target: current.clone(),
                expected_workspace_session_id: current.conversation_id.clone(),
            },
        ),
    );
    let snapshot = host.snapshot();
    assert_eq!(snapshot.agents.len(), 1);
    assert!(snapshot.questions.is_empty() && snapshot.evidence.is_empty());
    assert_eq!(snapshot.inbox_counts, Some(InboxCounts::default()));
    let next = snapshot.agents[0].target.clone();
    assert_ne!(next.conversation_id, current.conversation_id);
    assert_eq!(next.home_id, current.home_id);
    assert!(all(host, &next).events.is_empty());
    next
}

pub(super) fn restore(host: &mut Host, current: &Target) -> Target {
    let command = request(
        "restore-session",
        Command::SelectWorkspaceSession {
            target: current.clone(),
            expected_workspace_session_id: current.conversation_id.clone(),
            workspace_session_id: MAIN.into(),
        },
    );
    let receipt = apply(host, &command);
    let cursor = host.store.cursor();
    assert_eq!(apply(host, &command), receipt);
    assert_eq!(host.store.cursor(), cursor);
    host.store.state().chats[MAIN].agent.target.clone()
}

#[test]
fn hidden_results_remain_in_their_session_and_markers_never_dispatch_work() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    complete(&mut state, &child);
    state.tree.ask(&main, "pick", "First question").unwrap();
    host.store.commit(state).unwrap();
    let first = all(&mut host, &main);
    let result = find(&first, "result");
    let token = page(&mut host, &read(&main, false, None, None, 1))
        .next_before
        .unwrap();
    let completed = |snapshot: &Snapshot| {
        snapshot
            .agents
            .iter()
            .find(|a| a.target.conversation_id == child.conversation_id)
            .and_then(|a| a.completed_at_ms)
    };
    assert_eq!(
        completed(&host.snapshot()).unwrap(),
        result.timestamp_ms.unwrap()
    );
    let next = create(&mut host, &main);
    let original = host.snapshot_for(&parent.conversation_id);
    assert_eq!(original.inbox_counts, Some(first.counts.clone()));
    assert_eq!(completed(&original), result.timestamp_ms);
    assert!(host.handle(&read(&child, true, None, None, 10)).is_err());
    assert!(host.handle(&read(&main, false, None, None, 10)).is_err());
    assert!(
        host.handle(&read(&next, false, None, Some(token), 10))
            .is_err()
    );
    let stale = pinned(read(&next, false, None, None, 1), selection(result));
    assert!(page(&mut host, &stale).selected.is_none());
    assert!(
        host.handle(&mark("foreign", &next, result, EventMarker::Acknowledged))
            .is_err()
    );
    let mut state = host.store.state().clone();
    // A late report from a retained agent belongs only to its existing root.
    state
        .tree
        .report(&parent, "late", "progress", "Earlier work", None)
        .unwrap();
    host.store.commit(state).unwrap();
    assert!(all(&mut host, &next).events.is_empty());
    drop(host);
    let mut host = open(&tmp);
    let current = host.snapshot().agents[0].target.clone();
    assert_eq!(current.conversation_id, next.conversation_id);
    let main = restore(&mut host, &current);
    let old = all(&mut host, &main);
    assert_eq!(old.counts, first.counts);
    assert_eq!(find(&old, "progress").text, "Earlier work");
    assert_eq!(completed(&host.snapshot()), result.timestamp_ms);
    let chats = json!(host.store.state().chats);
    let updated = host.snapshot().workspace_sessions[0].updated_at_ms;
    apply(
        &mut host,
        &mark("acknowledge", &main, result, EventMarker::Acknowledged),
    );
    let marked = all(&mut host, &main);
    assert!(find(&marked, "result").acknowledged);
    assert_eq!(marked.counts.unread_results, 0);
    assert_eq!(host.snapshot().workspace_sessions[0].updated_at_ms, updated);
    assert_eq!(json!(host.store.state().chats), chats);
    assert!(!host.schedule && host.runs.is_empty());
}

#[test]
fn reused_question_ids_keep_only_the_original_answer_even_after_reopening() {
    let (tmp, mut host, main, _, _) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&main, "pick", "First question").unwrap();
    host.store.commit(state).unwrap();
    let first = all(&mut host, &main);
    let old = find(&first, "question");
    assert!(old.answer.is_none());
    let next = create(&mut host, &main);
    let mut state = host.store.state().clone();
    state.tree.ask(&next, "pick", "Second question").unwrap();
    let a = state
        .tree
        .answer(&main, "choose", "pick", "First answer")
        .unwrap();
    let b = state
        .tree
        .answer(&next, "choose", "pick", "Second answer")
        .unwrap();
    assert_ne!(a.id, b.id);
    assert!(state.tree.reply(&main, &b.id, "Wrong session").is_err());
    state.tree.reply(&main, &a.id, "Received").unwrap();
    host.store.commit(state).unwrap();
    let latest = page(
        &mut host,
        &read(&next, false, Some(EventCategory::Question), None, 1),
    );
    let current = find(&latest, "question");
    assert_ne!(old.id, current.id);
    assert_eq!(current.answer.as_deref(), Some("Second answer"));
    assert!(latest.next_before.is_none());
    assert!(!json!(latest).to_string().contains("First answer"));
    apply(&mut host, &mark("seen", &next, current, EventMarker::Read));
    drop(host);
    let mut host = open(&tmp);
    let current = host.snapshot().agents[0].target.clone();
    let restored = restore(&mut host, &current);
    let feed = all(&mut host, &restored);
    let prior = find(&feed, "question");
    assert!(!prior.read);
    assert_eq!(prior.id, old.id);
    assert_eq!(prior.answer.as_deref(), Some("First answer"));
    assert_eq!(prior.status, "answered");
    assert!(!json!(feed).to_string().contains("Second answer"));
}

#[test]
fn older_live_permission_keeps_its_scope_reason_and_timestamp_through_newer_events() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let queue = &mut state.chat(&child).unwrap().queue;
    let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
        panic!()
    };
    queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "running".into(),
            },
        )
        .unwrap();
    let prompt = Question {
        target: child.clone(),
        id: "review".into(),
        text: "Review this change".into(),
        kind: "permission".into(),
        status: "pending".into(),
        choices: vec![],
    };
    state
        .request_permission_with_reason(prompt.clone(), Some(ReviewReason::Provider))
        .unwrap();
    assert!(
        state
            .request_permission_with_reason(prompt, Some(ReviewReason::User))
            .is_err()
    );
    let id = permission_id(&child, "review");
    state.history.permissions.get_mut(&id).unwrap().requested_ns = Some(10_000_000);
    state.tree.ask(&parent, "question", "Continue?").unwrap();
    host.store.commit(state).unwrap();
    let old = all(&mut host, &main);
    let consent = find(&old, "permission");
    assert_eq!(old.events.last(), Some(consent));
    assert_eq!(consent.timestamp_ms, Some(10));
    assert_eq!(
        consent.permission_audit.unwrap().reason,
        Some(ReviewReason::Provider)
    );
    assert_eq!(old.counts.approvals, 1);
    assert!(consent.answer.is_none());
    let active = json!(host.store.state().chats[&child.conversation_id]);
    let next = create(&mut host, &main);
    let background = host.snapshot_for(&parent.conversation_id);
    assert_eq!(background.inbox_counts, Some(old.counts.clone()));
    let mut view = json!({});
    host.store
        .state()
        .add_recent_outcomes(&parent, &background, &mut view)
        .unwrap();
    assert_eq!(
        view["recent_outcomes"]["exceptions_and_permissions_newest_first"][0]["event"]["kind"],
        "permission_pending"
    );
    assert!(outcomes::detail(&host, &next).is_null());
    let deny = request(
        "deny",
        Command::Decide {
            target: child.clone(),
            question_id: "review".into(),
            allow: false,
        },
    );
    assert!(host.handle(&deny).is_err());
    let restored = restore(&mut host, &next);
    assert_eq!(
        json!(host.store.state().chats[&child.conversation_id]),
        active
    );
    let pinned = pinned(read(&restored, false, None, None, 1), selection(consent));
    assert_eq!(page(&mut host, &pinned).selected.as_ref(), Some(consent));
    apply(&mut host, &deny);
    let page = page(&mut host, &pinned);
    let resolved = page.selected.unwrap();
    assert_eq!(resolved.timestamp_ms, consent.timestamp_ms);
    assert_eq!(
        resolved.permission_audit.unwrap().choice,
        Some(PermissionChoice::Denied)
    );
    assert_eq!(
        resolved.permission_audit.unwrap().reason,
        Some(ReviewReason::Provider)
    );
    assert!(resolved.target.is_none());
    assert_eq!(page.counts.approvals, 0);
}

#[test]
fn completion_date_survives_delivery_and_archiving_but_clears_on_the_next_revision() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    complete(&mut state, &child);
    host.store.commit(state.clone()).unwrap();
    let date = find(&all(&mut host, &main), "result").timestamp_ms.unwrap();
    state
        .tree
        .deliver(&parent, &child, "review", "Accepted")
        .unwrap();
    state.chat(&child).unwrap().agent.archived = true;
    host.store.commit(state.clone()).unwrap();
    let projected = |host: &Host| {
        host.snapshot()
            .agents
            .into_iter()
            .find(|agent| agent.target.conversation_id == child.conversation_id)
            .unwrap()
    };
    let completed = projected(&host);
    assert!(completed.archived);
    assert_eq!(completed.completed_at_ms, Some(date));
    state.chat(&child).unwrap().agent.archived = false;
    let revision = state
        .tree
        .follow_up(&child, "next", "Review again")
        .unwrap();
    state.chat(&child).unwrap().agent.target = revision;
    host.store.commit(state).unwrap();
    assert!(projected(&host).completed_at_ms.is_none());
    assert_eq!(
        find(&all(&mut host, &main), "result").timestamp_ms,
        Some(date)
    );
}

#[test]
fn model_requests_share_their_batch_time_without_combining_sessions() {
    let (_tmp, mut host, main, parent, _) = fixture();
    let mut state = host.store.state().clone();
    let pending = || model_routes::Pending::unavailable("same-group", "fixture", "Test");
    state.chat(&parent).unwrap().awaiting_model = Some(pending());
    host.store.commit(state).unwrap();
    let old = host.snapshot().model_requests.remove(0);
    assert_eq!(old.target, main);
    assert_eq!(
        old.created_at_ms.unwrap(),
        host.store
            .state()
            .tree
            .accepted_at(&parent)
            .unwrap()
            .unwrap()
    );
    let next = create(&mut host, &main);
    let mut state = host.store.state().clone();
    let active = state
        .batch(
            &host.home,
            &next,
            "coordinator",
            &[BatchItem {
                id: "coordinator".into(),
                role: "coordinator".into(),
                name: "Second coordinator".into(),
                text: "New task".into(),
                project_id: None,
                provider: "fixture".into(),
                model: "test".into(),
                hold_seconds: 0,
            }],
        )
        .unwrap()
        .remove(0);
    state.chat(&active).unwrap().awaiting_model = Some(pending());
    host.store.commit(state).unwrap();
    let visible = host.snapshot().model_requests;
    assert_eq!(visible.len(), 1);
    assert_eq!(visible[0].target, next);
    assert_eq!(visible[0].items.len(), 1);
    assert_eq!(visible[0].items[0].name, "Second coordinator");
    assert_ne!(visible[0].revision, old.revision);
    assert_eq!(host.snapshot_for(MAIN).model_requests, vec![old]);
}

#[test]
fn board_blocker_tracks_only_the_latest_current_agent_report_and_ignores_read_markers() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let status = |snapshot: Snapshot| {
        snapshot
            .agents
            .into_iter()
            .find(|agent| agent.target.conversation_id == child.conversation_id)
            .unwrap()
            .reported_blocker
            .unwrap()
    };
    state
        .tree
        .report(&child, "hold", "blocked", "Awaiting input", None)
        .unwrap();
    state.history.issue(&child, "hold", Reporter::Agent);
    host.store.commit(state.clone()).unwrap();
    assert!(!status(host.snapshot()), "queued input takes precedence");
    let queue = &mut state.chat(&child).unwrap().queue;
    let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
        panic!()
    };
    queue
        .observe(
            &turn_id,
            TurnEvent::Verified {
                provider_turn_id: "run".into(),
                outcome: Outcome::Completed,
            },
        )
        .unwrap();
    host.store.commit(state.clone()).unwrap();
    assert!(status(host.snapshot()));
    let row = find(&all(&mut host, &main), "blocked").clone();
    apply(
        &mut host,
        &mark("ack", &main, &row, EventMarker::Acknowledged),
    );
    assert!(status(host.snapshot()));
    let next = create(&mut host, &main);
    assert_eq!(host.snapshot().agents[0].reported_blocker, Some(false));
    assert!(status(host.snapshot_for(&child.conversation_id)));
    restore(&mut host, &next);
    let state = host.store.state().clone();
    let project = |mut agent: Agent| {
        state.project_task_statuses(std::slice::from_mut(&mut agent));
        agent.reported_blocker.unwrap()
    };
    let agent = state.chats[&child.conversation_id].project(&state);
    for change in [
        "owner",
        "epoch",
        "execution",
        "session",
        "turn",
        "revision",
        "archived",
        "busy",
    ] {
        let mut altered = agent.clone();
        match change {
            "owner" => altered.target.owner_id.push_str("-next"),
            "epoch" => altered.target.epoch += 1,
            "execution" => altered.target.execution_id.push_str("-next"),
            "session" => altered.target.session_id = Some("next".into()),
            "turn" => altered.target.turn_id = Some("active".into()),
            "revision" => altered.target.revision += 1,
            "archived" => altered.archived = true,
            _ => altered.state = "busy".into(),
        }
        assert!(!project(altered), "{change}");
    }
    let mut revised = state.clone();
    let new = revised
        .tree
        .revise(&parent, &child, "revise", "Recheck")
        .unwrap();
    revised.chat(&child).unwrap().agent.target = new;
    host.store.commit(revised).unwrap();
    assert!(!status(host.snapshot()));
    for kind in ["progress", "failed", "blocked", "done"] {
        let mut updated = state.clone();
        if kind == "done" {
            complete(&mut updated, &child);
        } else {
            updated
                .tree
                .report(&child, "new", kind, "Updated", None)
                .unwrap();
            updated.history.issue(&child, "new", Reporter::Host);
        }
        host.store.commit(updated).unwrap();
        assert!(!status(host.snapshot()), "{kind}");
    }
}

#[test]
fn result_destinations_follow_the_settled_execution_and_never_guess_a_later_reply() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    complete(&mut state, &child);
    let first = state
        .tree
        .facts()
        .find(|f| f.envelope.kind == "done")
        .unwrap()
        .origin
        .clone();
    let reply = |id: &str, status: &str| Message {
        timestamp_ms: Some(10),
        id: format!("{}:{id}", first.execution_id),
        role: "assistant".into(),
        text: "Same response".into(),
        status: status.into(),
        images: vec![],
        actual_model: None,
        attachments: vec![],
    };
    let message = reply("final", "completed");
    state.chat(&child).unwrap().agent.messages.extend([
        reply("partial", "interrupted"),
        reply("commentary", "completed"),
        message.clone(),
    ]);
    host.store.commit(state.clone()).unwrap();
    assert!(
        find(&all(&mut host, &main), "result")
            .final_message_id
            .is_none()
    );
    state.history.turn(
        &first,
        Some(&parent.conversation_id),
        Stage::Settled(Some(Outcome::Completed)),
        false,
    );
    // An image alone is a destination for this verified result. An
    // empty, unfinished or ambiguous row still cannot become a link.
    for with_image in [false, true] {
        let mut changed = state.clone();
        let row = changed
            .chat(&child)
            .unwrap()
            .agent
            .messages
            .last_mut()
            .unwrap();
        row.text.clear();
        if with_image {
            row.images.push(ChatImage {
                id: "img_0123456789abcdef0123456789abcdef".into(),
                mime: "image/png".into(),
                size: 100,
                sha256: "a".repeat(64),
                saved: false,
            });
        }
        host.store.commit(changed).unwrap();
        assert_eq!(
            find(&all(&mut host, &main), "result")
                .final_message_id
                .as_deref(),
            with_image.then_some(message.id.as_str())
        );
    }
    for extra in [message.clone(), reply("unfinished", "sent")] {
        let mut ambiguous = state.clone();
        ambiguous.chat(&child).unwrap().agent.messages.push(extra);
        host.store.commit(ambiguous).unwrap();
        assert!(
            find(&all(&mut host, &main), "result")
                .final_message_id
                .is_none()
        );
    }
    state
        .tree
        .deliver(&parent, &child, "finish", "Reviewed")
        .unwrap();
    let next = state.tree.follow_up(&child, "another", "Continue").unwrap();
    let chat = state.chat(&child).unwrap();
    chat.agent.target = next;
    let mut later = message.clone();
    later.id = format!("{}-next:final", first.execution_id);
    chat.agent.messages.push(later);
    host.store.commit(state).unwrap();
    drop(host);
    let mut host = open(&tmp);
    let current = host.snapshot().agents[0].target.clone();
    let feed = all(&mut host, &current);
    let result = find(&feed, "result");
    assert!(result.target.is_none());
    assert_eq!(
        result.final_message_id.as_deref(),
        Some(message.id.as_str())
    );
    assert!(
        feed.events
            .iter()
            .all(|e| e.kind == "result" || e.final_message_id.is_none())
    );
}
