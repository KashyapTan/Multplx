use super::*;
use crate::coordinator::evidence::Submission;
use serde_json::json;
use tempfile::TempDir;

fn request(id: &str, command: Command) -> Request {
    let r = Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    Request::decode(&serde_json::to_vec(&r).unwrap()).unwrap()
}

fn apply(host: &mut Host, req: &Request) -> Reply {
    host.handle(req)
        .unwrap_or_else(|e| panic!("{}: {}", e.0, e.1))
}

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("init", Command::Hello));
    host
}

pub(super) fn fixture() -> (TempDir, Host, Target, Target, Target) {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut launch = |parent: &Target, role: &str| {
        state
            .batch(
                &host.home,
                parent,
                role,
                &[BatchItem {
                    id: role.into(),
                    role: role.into(),
                    name: role.into(),
                    text: format!("Check {role}"),
                    project_id: None,
                    provider: "fixture".into(),
                    model: "test".into(),
                    hold_seconds: 0,
                }],
            )
            .unwrap()
            .remove(0)
    };
    let parent = launch(&main, "coordinator");
    let child = launch(&parent, "researcher");
    host.store.commit(state).unwrap();
    (tmp, host, main, parent, child)
}

fn read(
    target: &Target,
    scoped: bool,
    category: Option<EventCategory>,
    before: Option<String>,
    limit: u16,
) -> Request {
    request(
        "view",
        Command::ReadEvents {
            target: target.clone(),
            scoped,
            before,
            limit,
            category,
            selected: None,
        },
    )
}

fn page(host: &mut Host, req: &Request) -> EventPage {
    let cursor = host.store.cursor();
    let Reply::Events { page, .. } = apply(host, req) else {
        panic!()
    };
    assert_eq!(cursor, host.store.cursor());
    assert_eq!(page.cursor, cursor);
    *page
}

fn all(host: &mut Host, target: &Target) -> EventPage {
    page(host, &read(target, false, None, None, 100))
}

fn find<'a>(p: &'a EventPage, kind: &str) -> &'a InboxEvent {
    let mut rows = p.events.iter().filter(|e| e.kind == kind);
    let row = rows.next().unwrap();
    assert!(rows.next().is_none(), "duplicate {kind}");
    row
}

fn mark(id: &str, target: &Target, row: &InboxEvent, marker: EventMarker) -> Request {
    request(
        id,
        Command::MarkEvent {
            target: target.clone(),
            event_id: row.id.clone(),
            origin: row.origin.clone(),
            marker,
        },
    )
}

#[test]
fn nested_facts_have_one_subject_and_only_an_exact_answer_can_settle_a_question() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state
        .tree
        .startup(&child, "start", "started", "Reading plan")
        .unwrap();
    for _ in 0..2 {
        state.tree.ask(&child, "pick", "Which plan?").unwrap();
        state
            .tree
            .report(
                &child,
                "progress",
                "progress",
                "Examining alternatives",
                None,
            )
            .unwrap();
    }
    state
        .tree
        .report(&parent, "blocked", "blocked", "Waiting", None)
        .unwrap();
    host.store.commit(state).unwrap();
    let p = all(&mut host, &main);
    assert_eq!(host.snapshot().inbox_counts.as_ref(), Some(&p.counts));
    assert_eq!(p.counts.questions, 1);
    assert_eq!(p.events.len(), 6);
    assert_eq!(find(&p, "note").actor, "host");
    assert_eq!(find(&p, "blocked").origin, parent);
    let q = find(&p, "question");
    assert_eq!(q.status, "pending");
    assert_eq!(q.origin, child);
    assert_eq!(q.target.as_ref(), Some(&child));
    assert_eq!(q.actor_id.as_ref(), Some(&child.conversation_id));
    assert_eq!(q.parent_id.as_ref(), Some(&parent.conversation_id));
    assert!(q.timestamp_ms.is_some());
    assert_eq!(q.question_id.as_deref(), Some("pick"));
    assert!(
        host.handle(&mark("illegal", &main, q, EventMarker::Acknowledged))
            .is_err()
    );
    apply(&mut host, &mark("see", &main, q, EventMarker::Read));
    apply(
        &mut host,
        &mark(
            "ack",
            &main,
            find(&p, "progress"),
            EventMarker::Acknowledged,
        ),
    );
    assert!(!host.schedule && host.runs.is_empty());
    let after = all(&mut host, &main);
    assert_eq!(after.counts.questions, 1);
    assert!(find(&after, "question").read);
    assert!(find(&after, "progress").acknowledged);
    let reply = |target: &Target| {
        request(
            "answer",
            Command::Answer {
                target: target.clone(),
                question_id: "pick".into(),
                text: "Plan A".into(),
            },
        )
    };
    assert!(host.handle(&reply(&parent)).is_err());
    let first = apply(&mut host, &reply(&child));
    assert_eq!(first, apply(&mut host, &reply(&child)));
    let after = all(&mut host, &main);
    assert_eq!(after.counts.questions, 0);
    assert_eq!(find(&after, "question").status, "saved");
    let decision = find(&after, "decision");
    assert_eq!(decision.actor, "human");
    assert!(decision.actor_id.is_none());
    assert_eq!(decision.question_id, q.question_id);
    assert_eq!(decision.text, "Plan A");
    let correlation = decision.correlation_id.as_ref().unwrap();
    let mut state = host.store.state().clone();
    assert!(state.tree.reply(&parent, correlation, "ok").is_err());
    state.tree.submitted(&child, correlation).unwrap();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(find(&all(&mut host, &main), "question").status, "sent");
    state
        .tree
        .reply(&child, correlation, "Plan A applied")
        .unwrap();
    host.store.commit(state).unwrap();
    let p = all(&mut host, &main);
    let reply = find(&p, "reply");
    assert_eq!(reply.question_id, q.question_id);
    assert_eq!(reply.actor_id.as_ref(), Some(&child.conversation_id));
    assert_eq!(find(&p, "question").status, "answered");
}

fn complete(state: &mut State, child: &Target) -> String {
    let current = Target {
        session_id: Some("thread".into()),
        turn_id: Some("turn".into()),
        ..child.clone()
    };
    state.chat(child).unwrap().agent.target = current.clone();
    state.tree.update_target(&current).unwrap();
    let proof = state
        .ledger
        .record(
            &state.tree,
            &state.projects,
            &current,
            "record",
            Submission {
                summary: "Verified summary".into(),
                artifact: Some("Findings".into()),
                commit: None,
                checks: vec![],
                limitations: String::new(),
            },
        )
        .unwrap();
    let id = proof.id.clone();
    state.tree.record(&current, proof).unwrap();
    state
        .ledger
        .verify_report(&state.tree, &state.projects, &current, &id)
        .unwrap();
    state
        .tree
        .report(&current, "done", "done", "Ready for review", Some(&id))
        .unwrap();
    state.chat(&current).unwrap().agent.target = child.clone();
    state.tree.update_target(child).unwrap();
    id
}

#[test]
fn observing_verified_result_is_replay_safe_across_owner_change_and_never_delivers() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let id = complete(&mut state, &child);
    let queues = serde_json::to_vec(&state.chats).unwrap();
    host.store.commit(state).unwrap();
    let p = all(&mut host, &main);
    let result = find(&p, "result");
    assert_eq!(result.evidence_id.as_ref(), Some(&id));
    assert!(result.verified && !result.delivered && !result.read);
    assert_eq!(result.status, "verified");
    assert_eq!(result.origin.turn_id.as_deref(), Some("turn"));
    assert_eq!(result.target.as_ref(), Some(&child));
    assert_eq!(find(&p, "evidence").actor, "agent");
    assert_eq!(p.counts.unread_results, 1);
    let scoped = page(&mut host, &read(&parent, true, None, None, 40));
    assert_eq!(scoped.counts.unread_results, 0);
    assert_eq!(scoped.events.len(), 1);
    let scoped = page(&mut host, &read(&child, true, None, None, 40));
    let task = scoped.task.unwrap();
    assert_eq!(task.parent_id.as_ref(), Some(&parent.conversation_id));
    assert_eq!(task.text.as_deref(), Some("Check researcher"));
    assert_eq!(task.evidence_id.as_ref(), Some(&id));
    assert!(task.accepted_at_ms.is_some() && task.verified && !task.delivered);
    assert_eq!(scoped.counts.unread_results, 1);
    assert!(
        host.handle(&mark("bad", &child, result, EventMarker::Read))
            .is_err()
    );
    let mut wrong = result.clone();
    wrong.origin = child.clone();
    assert!(
        host.handle(&mark("bad", &main, &wrong, EventMarker::Read))
            .is_err()
    );
    let ack = mark("ack", &main, result, EventMarker::Acknowledged);
    let receipt = apply(&mut host, &ack);
    let saved = host.store.cursor();
    assert_eq!(apply(&mut host, &ack), receipt);
    assert!(
        host.handle(&mark("ack", &main, result, EventMarker::Read))
            .is_err()
    );
    assert_eq!(host.store.cursor(), saved);
    assert_eq!(
        serde_json::to_vec(&host.store.state().chats).unwrap(),
        queues
    );
    assert!(!host.schedule && host.runs.is_empty());
    assert!(!host.store.state().tree.delivered(&child).unwrap());
    drop(host);
    let mut host = open(&tmp);
    let saved = host.store.cursor();
    assert_eq!(apply(&mut host, &ack), receipt);
    assert_eq!(host.store.cursor(), saved);
    assert!(host.handle(&read(&main, false, None, None, 3)).is_err());
    let current = host.store.state().chats[MAIN].agent.target.clone();
    apply(
        &mut host,
        &mark("read", &current, result, EventMarker::Read),
    );
    let p = all(&mut host, &current);
    assert_eq!(p.counts.unread_results, 0);
    let after = find(&p, "result");
    assert_eq!(after.origin, result.origin);
    assert_eq!(after.id, result.id);
    assert!(after.read && after.acknowledged && !after.delivered);
    assert_eq!(after.target.as_ref().unwrap().owner_id, current.owner_id);
}

#[test]
fn only_recorded_parent_delivery_is_displayed_and_revision_preserves_original_proof() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let id = complete(&mut state, &child);
    let projected_delivery = |state: &State| {
        state.chats[&child.conversation_id]
            .project(state)
            .parent_delivered
    };
    assert_eq!(projected_delivery(&state), Some(false));
    let mut revoked = state.clone();
    revoked.tree.revoke(&child, &id).unwrap();
    host.store.commit(revoked).unwrap();
    let p = all(&mut host, &main);
    assert_eq!(p.counts.unread_results, 0);
    assert_eq!(find(&p, "result").status, "revoked");
    assert!(!find(&p, "result").verified);
    state
        .ledger
        .verify_completion(&state.tree, &state.projects, &child)
        .unwrap();
    assert!(
        state
            .tree
            .deliver(&main, &child, "finish", "Reviewed")
            .is_err()
    );
    state
        .tree
        .deliver(&parent, &child, "finish", "Reviewed")
        .unwrap();
    assert_eq!(projected_delivery(&state), Some(true));
    host.store.commit(state.clone()).unwrap();
    let p = all(&mut host, &main);
    assert_eq!(p.counts.unread_results, 1);
    assert_eq!(find(&p, "result").status, "delivered");
    let d = find(&p, "delivery");
    assert_eq!(d.actor_id.as_ref(), Some(&parent.conversation_id));
    assert_eq!(d.evidence_id.as_ref(), Some(&id));
    assert!(d.delivered && d.verified && !d.acknowledged);
    let revised = state
        .tree
        .follow_up(&child, "next", "Another task")
        .unwrap();
    state.chat(&child).unwrap().agent.target = revised.clone();
    assert_eq!(projected_delivery(&state), Some(false));
    host.store.commit(state).unwrap();
    let p = page(&mut host, &read(&revised, true, None, None, 100));
    assert_eq!(p.counts.unread_results, 0);
    let result = find(&p, "result");
    assert_eq!(result.status, "superseded");
    assert!(result.target.is_none() && result.delivered);
    assert_eq!(find(&p, "assignment").text, "Check researcher");
    let task = p.task.unwrap();
    assert_eq!(task.text.as_deref(), Some("Another task"));
    assert!(!task.delivered && task.evidence_id.is_none());
}

#[test]
fn permissions_cannot_be_approved_by_observation_and_resolution_survives_reopen() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let queue = &mut state.chat(&child).unwrap().queue;
    let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
        panic!()
    };
    queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    let describe = |s: &mut State, text: &str| {
        let prompt = serde_json::from_value(json!({
            "id":"p","text":text, "kind":"permission","target":child,"status":"pending"
        }))
        .unwrap();
        s.request_permission(prompt)
    };
    assert!(describe(&mut state, "Allow change?").unwrap());
    assert!(!describe(&mut state, "Allow change?").unwrap());
    assert!(describe(&mut state, "Something else").is_err());
    assert!(!state.resolve_permission(&parent, "p").unwrap());
    assert!(!state.resolve_permission(&child, "unrelated").unwrap());
    let mut live = state.clone();
    assert!(live.resolve_permission(&child, "p").unwrap());
    assert!(!live.resolve_permission(&child, "p").unwrap());
    assert_eq!(live.chats[&child.conversation_id].queue.state(), "busy");
    host.store.commit(state).unwrap();
    let p = all(&mut host, &main);
    let prompt = find(&p, "permission");
    assert_eq!(prompt.actor, "provider");
    assert_eq!(prompt.target.as_ref(), Some(&child));
    assert_eq!(prompt.status, "pending");
    let detail = outcomes::detail(&host, &parent);
    assert_eq!(
        detail["exceptions_and_permissions_newest_first"][0]["event"]["kind"],
        "permission_pending"
    );
    assert!(outcomes::detail(&host, &main).is_null());
    assert!(!detail.to_string().contains("Allow change?"));
    assert_eq!(p.counts.approvals, 1);
    assert_eq!(p.counts, host.snapshot().inbox_counts.unwrap());
    assert!(
        host.handle(&mark("bad", &main, prompt, EventMarker::Acknowledged))
            .is_err()
    );
    apply(&mut host, &mark("seen", &main, prompt, EventMarker::Read));
    assert_eq!(all(&mut host, &main).counts.approvals, 1);
    assert!(!host.schedule);
    let decide = |t: &Target, allow| {
        request(
            "choose",
            Command::Decide {
                target: t.clone(),
                question_id: "p".into(),
                allow,
            },
        )
    };
    assert!(host.handle(&decide(&parent, true)).is_err());
    apply(&mut host, &decide(&child, false));
    assert!(host.handle(&decide(&child, true)).is_err());
    let p = all(&mut host, &main);
    assert_eq!(p.counts.approvals, 0);
    let choice = find(&p, "decision");
    assert_eq!(choice.actor, "human");
    assert_eq!(
        choice.text,
        "Chose to decline the request. Awaiting confirmation."
    );
    assert_eq!(choice.correlation_id, prompt.correlation_id);
    assert!(find(&p, "permission").target.is_none());
    let mut state = host.store.state().clone();
    assert!(state.history.decision(&child, "p", true).is_err());
    state.history.resolved(&child, "p");
    state.chat(&child).unwrap().permissions.clear();
    assert!(describe(&mut state, "Allow change?").is_err());
    host.store.commit(state).unwrap();
    drop(host);
    let mut host = open(&tmp);
    let current = host.store.state().chats[MAIN].agent.target.clone();
    let p = all(&mut host, &current);
    let archived = find(&p, "permission");
    assert_eq!(archived.id, prompt.id);
    assert_eq!(archived.status, "resolved");
    assert!(archived.read && archived.target.is_none());
    assert_eq!(
        find(&p, "decision").text,
        "Chose to decline the request. It is now closed."
    );
    assert!(host.snapshot().questions.is_empty());
}

#[test]
fn legacy_and_cancelled_prompts_are_historical_without_invented_times_or_actions() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let prompt = serde_json::from_value(
        json!({"id":"p","text":"Inspect?", "kind":"permission","target":parent,"status":"pending"}),
    )
    .unwrap();
    state.chat(&parent).unwrap().permissions.push(prompt);
    state.tree.ask(&child, "pick", "Which?").unwrap();
    state.tree.cancel(&child).unwrap();
    state.tree.retire(&child).unwrap();
    state.tree.ask(&main, "main-question", "Continue?").unwrap();
    let raw = serde_json::to_value(&state).unwrap();
    assert!(raw.get("history").is_none());
    host.store
        .commit(serde_json::from_value(raw).unwrap())
        .unwrap();
    drop(host);
    let mut host = open(&tmp);
    let current = host.store.state().chats[MAIN].agent.target.clone();
    let p = all(&mut host, &current);
    assert_eq!(
        p.counts,
        InboxCounts {
            questions: 1,
            ..Default::default()
        }
    );
    let archived = find(&p, "permission");
    assert_eq!(archived.status, "uncertain");
    assert!(archived.target.is_none() && archived.timestamp_ms.is_none());
    let child = &host.store.state().chats[&child.conversation_id]
        .agent
        .target
        .clone();
    let child_page = page(&mut host, &read(child, true, None, None, 20));
    assert_eq!(find(&child_page, "question").status, "superseded");
    assert!(find(&child_page, "question").target.is_none());
    assert_eq!(find(&child_page, "cancellation").actor, "host");
    assert_eq!(find(&child_page, "retirement").actor, "host");
    let main_page = page(&mut host, &read(&current, true, None, None, 20));
    assert_eq!(find(&main_page, "question").target.as_ref(), Some(&current));
    let task = main_page.task.unwrap();
    assert!(task.text.is_none() && task.accepted_at_ms.is_none());
}

#[test]
fn opaque_pagination_is_stable_after_new_facts_and_refuses_cross_scope_and_bad_limits() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    for id in ["a", "b", "c", "d"] {
        state.tree.report(&child, id, "progress", id, None).unwrap();
    }
    state.tree.ask(&parent, "choice", "Ready?").unwrap();
    host.store.commit(state.clone()).unwrap();
    let updates = Some(EventCategory::Update);
    let before = page(&mut host, &read(&main, false, updates, None, 100));
    let first = page(&mut host, &read(&main, false, updates, None, 2));
    assert_eq!(first.counts.questions, 1);
    assert_eq!(first.events, before.events[..2]);
    let token = first.next_before;
    assert!(token.is_some());
    state
        .tree
        .report(&child, "e", "failed", "Stopped", None)
        .unwrap();
    host.store.commit(state).unwrap();
    let rest = page(&mut host, &read(&main, false, updates, token.clone(), 2));
    assert_eq!(rest.events, before.events[2..]);
    assert!(rest.next_before.is_none());
    let p = all(&mut host, &main);
    assert_eq!(find(&p, "failed").text, "Stopped");
    for bad in [
        read(&main, false, None, token.clone(), 2),
        read(&child, true, updates, token, 2),
        read(&child, false, None, None, 2),
        read(&main, false, None, Some("guessed".into()), 2),
    ] {
        assert!(host.handle(&bad).is_err());
    }
    let mut raw = json!({"id":"probe","v":1,"op":"read_events","scoped":true,"target":child});
    assert!(matches!(
        Request::decode(&serde_json::to_vec(&raw).unwrap())
            .unwrap()
            .command,
        Command::ReadEvents { limit: 40, .. }
    ));
    for n in [0, 101] {
        raw["limit"] = json!(n);
        assert!(Request::decode(&serde_json::to_vec(&raw).unwrap()).is_err());
        raw["limit"] = json!(40);
    }
    for (k, v) in [
        ("category", "everything"),
        ("before", " "),
        ("action", "answer"),
    ] {
        let mut bad = raw.clone();
        bad[k] = json!(v);
        assert!(Request::decode(&serde_json::to_vec(&bad).unwrap()).is_err());
    }
}

#[test]
fn page_byte_limit_splits_escaped_reports_without_dropping_an_event() {
    let (_tmp, host, main, _, child) = fixture();
    let mut state = host.store.state().clone();
    for id in 0..24 {
        state
            .tree
            .report(
                &child,
                &id.to_string(),
                "progress",
                &"🔭\n".repeat(9000),
                None,
            )
            .unwrap();
    }
    let get = |before, selected| {
        state
            .event_page(
                &main,
                false,
                Some(EventCategory::Update),
                Window {
                    before,
                    limit: 100,
                    selected,
                },
                1,
            )
            .unwrap_or_else(|e| panic!("{}", e.1))
    };
    let first = get(None, None);
    assert!(first.events.len() < 24);
    let after = get(Some(first.next_before.as_deref().unwrap()), None);
    assert_eq!(first.events.len() + after.events.len(), 24);
    assert!(after.next_before.is_none());
    let row = after.events.last().unwrap();
    let pin = selection(row);
    let pinned = get(None, Some(&pin));
    assert_eq!(pinned.selected.as_ref(), Some(row));
    assert!(pinned.events.len() < first.events.len());
    let tail = get(pinned.next_before.as_deref(), Some(&pin));
    assert_eq!(tail.selected.as_ref(), Some(row));
    assert_eq!(pinned.events.len() + tail.events.len(), 24);
    assert_eq!(tail.events.last(), Some(row));
    for page in [first, after, pinned, tail] {
        assert!(
            serde_json::to_vec(&Reply::Events {
                id: "q".repeat(512),
                page: Box::new(page)
            })
            .unwrap()
            .len()
                < MAX_FRAME_BYTES
        );
    }
}

#[test]
fn turn_observations_and_issue_provenance_are_facts_without_ancestor_wakes() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let old = state.tree.facts().count();
    for (i, stage) in [
        Stage::Started,
        Stage::Settled(Some(Outcome::Completed)),
        Stage::Settled(Some(Outcome::Interrupted)),
        Stage::Settled(Some(Outcome::Failed)),
        Stage::Settled(None),
    ]
    .into_iter()
    .enumerate()
    {
        let observed = Target {
            execution_id: format!("observed-{i}"),
            ..main.clone()
        };
        state.history.turn(&observed, None, stage, false);
        state.history.turn(&observed, None, stage, false);
    }
    assert_eq!(old, state.tree.facts().count());
    state
        .tree
        .report(&child, "attempt", "blocked", "Incomplete", None)
        .unwrap();
    state.history.issue(&child, "attempt", Reporter::Host);
    state
        .tree
        .report(&parent, "attempt", "failed", "Incomplete", None)
        .unwrap();
    state.history.issue(&parent, "attempt", Reporter::Agent);
    host.store.commit(state).unwrap();
    let p = page(&mut host, &read(&main, true, None, None, 40));
    assert_eq!(p.events.len(), 5);
    for kind in [
        "started",
        "completed",
        "interrupted",
        "failed",
        "not_submitted",
    ] {
        let row = p.events.iter().find(|e| e.status == kind).unwrap();
        assert_eq!(row.category, EventCategory::Activity);
        assert!(row.timestamp_ms.is_some() && row.parent_id.is_none());
        assert!(!row.verified && !row.delivered);
    }
    let p = all(&mut host, &main);
    let blocker = find(&p, "blocked");
    assert_eq!(blocker.actor, "host");
    assert!(blocker.actor_id.is_none());
    assert_eq!(blocker.parent_id.as_ref(), Some(&parent.conversation_id));
    let failure = find(&p, "failed");
    assert_eq!(failure.actor, "agent");
    assert_eq!(failure.actor_id.as_ref(), Some(&parent.conversation_id));
}

#[test]
fn same_provider_prompt_id_can_be_reused_on_another_turn_without_inheriting_a_choice() {
    let (_tmp, mut host, main, _, _) = fixture();
    let mut state = host.store.state().clone();
    let mut first = main.clone();
    first.session_id = Some("thread".into());
    first.turn_id = Some("prior".into());
    state
        .history
        .permission(&first, "42", "First", None)
        .unwrap();
    state.history.decision(&first, "42", true).unwrap();
    host.store.commit(state.clone()).unwrap();
    let waiting = all(&mut host, &main);
    let approval = find(&waiting, "decision");
    assert_eq!(
        approval.text,
        "Chose to approve the request. Awaiting confirmation."
    );
    assert!(approval.target.is_none());
    state.history.resolved(&first, "42");
    let second = Target {
        turn_id: Some("next".into()),
        ..first.clone()
    };
    let chat = state.chat(&main).unwrap();
    chat.apply(
        "start",
        &Command::Send {
            chat_reference_ids: vec![],
            target: main.clone(),
            text: "Another".into(),
            mode: BusyMode::Queue,
            attachments: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "next".into(),
            },
        )
        .unwrap();
    chat.agent.target = second.clone();
    state.tree.update_target(&second).unwrap();
    let prompt = serde_json::from_value(json!({
        "id":"42","kind":"permission","target":second,"text":"Second","status":"pending"
    }))
    .unwrap();
    assert!(state.request_permission(prompt).unwrap());
    assert!(state.resolve_permission(&first, "42").is_err());
    host.store.commit(state).unwrap();
    let p = all(&mut host, &second);
    assert_eq!(p.counts.approvals, 1);
    let choice = find(&p, "decision");
    assert_eq!(choice.id, approval.id);
    assert_eq!(
        choice.text,
        "Chose to approve the request. It is now closed."
    );
    let prompts = page(
        &mut host,
        &read(&second, false, Some(EventCategory::Permission), None, 40),
    );
    assert_eq!(prompts.events.len(), 2);
    let prior = prompts.events.iter().find(|e| e.origin == first).unwrap();
    let current = prompts.events.iter().find(|e| e.origin == second).unwrap();
    assert_eq!(choice.correlation_id, prior.correlation_id);
    assert_ne!(current.correlation_id, prior.correlation_id);
    assert_ne!(current.id, prior.id);
    assert!(current.parent_id.is_none() && current.target.as_ref() == Some(&second));
    assert_eq!(current.status, "pending");
    assert_eq!(prior.status, "resolved");
    assert!(prior.target.is_none());
    assert!(
        host.handle(&request(
            "stale",
            Command::Decide {
                target: first,
                question_id: "42".into(),
                allow: true
            }
        ))
        .is_err()
    );
    assert_eq!(all(&mut host, &second).counts.approvals, 1);
}

fn selection(row: &InboxEvent) -> EventSelection {
    EventSelection {
        id: row.id.clone(),
        origin: row.origin.clone(),
    }
}

fn pinned(mut read: Request, pin: EventSelection) -> Request {
    let Command::ReadEvents { selected, .. } = &mut read.command else {
        panic!()
    };
    *selected = Some(pin);
    request(&read.id, read.command)
}

#[test]
fn selected_question_survives_a_hundred_newer_facts_only_at_its_exact_origin() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "pending", "Which option?").unwrap();
    host.store.commit(state.clone()).unwrap();
    let p = all(&mut host, &main);
    assert!(p.selected.is_none());
    assert!(serde_json::to_value(&p).unwrap().get("selected").is_none());
    let q = find(&p, "question");
    let head = read(&main, false, None, None, 100);
    let req = pinned(head.clone(), selection(q));
    let on_page = page(&mut host, &req);
    assert_eq!(on_page.selected.as_ref(), Some(find(&on_page, "question")));
    for n in 0..110 {
        state
            .tree
            .report(&parent, &format!("step-{n}"), "progress", "Working", None)
            .unwrap();
    }
    host.store.commit(state).unwrap();
    let refreshed = page(&mut host, &req);
    assert_eq!(refreshed.events.len(), 100);
    assert!(refreshed.events.iter().all(|row| row.id != q.id));
    assert_eq!(refreshed.selected.as_ref(), Some(q));
    assert_eq!(refreshed.counts.questions, 1);
    assert!(refreshed.next_before.is_some());
    for request in [
        pinned(read(&parent, true, None, None, 5), selection(q)),
        pinned(
            read(&main, false, Some(EventCategory::Update), None, 5),
            selection(q),
        ),
        pinned(
            head.clone(),
            EventSelection {
                id: "missing".into(),
                ..selection(q)
            },
        ),
        pinned(
            head.clone(),
            EventSelection {
                origin: Target {
                    owner_id: "other".into(),
                    ..child.clone()
                },
                ..selection(q)
            },
        ),
        pinned(
            head.clone(),
            EventSelection {
                origin: Target {
                    revision: child.revision + 1,
                    ..child.clone()
                },
                ..selection(q)
            },
        ),
    ] {
        assert!(page(&mut host, &request).selected.is_none());
    }
    assert!(
        host.handle(&pinned(read(&child, false, None, None, 5), selection(q)))
            .is_err()
    );
    assert!(!host.schedule && host.runs.is_empty());
    drop(host);
    let mut host = open(&tmp);
    assert!(host.handle(&req).is_err());
    let caller = host.store.state().chats[MAIN].agent.target.clone();
    let current = host.store.state().chats[&child.conversation_id]
        .agent
        .target
        .clone();
    let after = page(
        &mut host,
        &pinned(read(&caller, false, None, None, 100), selection(q)),
    );
    let selected = after.selected.unwrap();
    assert_eq!(selected.origin, child);
    assert_eq!(selected.status, "pending");
    assert_eq!(selected.target.as_ref(), Some(&current));
    let wrong = EventSelection {
        origin: current.clone(),
        ..selection(q)
    };
    assert!(
        page(
            &mut host,
            &pinned(read(&caller, false, None, None, 1), wrong)
        )
        .selected
        .is_none()
    );
    apply(
        &mut host,
        &request(
            "answer",
            Command::Answer {
                target: current,
                question_id: "pending".into(),
                text: "Go".into(),
            },
        ),
    );
    let after = page(
        &mut host,
        &pinned(read(&caller, false, None, None, 1), selection(q)),
    );
    assert_eq!(after.counts.questions, 0);
    assert_eq!(after.selected.unwrap().status, "saved");
}

#[test]
fn older_result_refreshes_before_and_after_an_explicit_follow_up_without_rebinding() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    complete(&mut state, &child);
    for n in 0..105 {
        state
            .tree
            .report(&parent, &format!("step-{n}"), "progress", "Working", None)
            .unwrap();
    }
    host.store.commit(state).unwrap();
    let results = page(
        &mut host,
        &read(&main, false, Some(EventCategory::Result), None, 1),
    );
    let result = find(&results, "result");
    let query = pinned(read(&main, false, None, None, 100), selection(result));
    let first = page(&mut host, &query);
    assert_eq!(first.counts.unread_results, 1);
    assert_eq!(first.selected.as_ref(), Some(result));
    apply(&mut host, &mark("read", &main, result, EventMarker::Read));
    let observed = page(&mut host, &query);
    assert!(observed.cursor > first.cursor);
    assert_eq!(observed.counts.unread_results, 0);
    let pin = observed.selected.unwrap();
    assert!(pin.read && !pin.acknowledged && !pin.delivered && pin.verified);
    assert_eq!(pin.id, result.id);
    let mut state = host.store.state().clone();
    let revised = state
        .tree
        .follow_up(&child, "change", "Do something else")
        .unwrap();
    state.chat(&child).unwrap().agent.target = revised.clone();
    host.store.commit(state).unwrap();
    let history = page(&mut host, &query).selected.unwrap();
    assert_eq!(history.status, "superseded");
    assert_eq!(history.origin, result.origin);
    assert!(history.read && history.target.is_none());
    let scoped = pinned(read(&revised, true, None, None, 1), selection(result));
    assert_eq!(page(&mut host, &scoped).selected.as_ref(), Some(&history));
    assert!(
        host.handle(&pinned(
            read(&child, true, None, None, 1),
            selection(result)
        ))
        .is_err()
    );
    assert!(!host.schedule && host.runs.is_empty());
}

#[test]
fn event_selection_requires_both_keys_and_no_action_fields() {
    let (_tmp, host, main, _, child) = fixture();
    let mut v = serde_json::to_value(read(&main, false, None, None, 1)).unwrap();
    for bad in [
        json!({"id":"event"}),
        json!({"id":" ","origin":child}),
        json!({"id":"event","origin":child,"allow":true}),
        json!({"id":"event","origin":Target{epoch:0,..child.clone()}}),
    ] {
        v["selected"] = bad;
        assert!(Request::decode(&serde_json::to_vec(&v).unwrap()).is_err());
    }
    assert!(!host.schedule);
}

mod application;

mod codex_prompt;

mod outcomes;

mod records;

mod session_pulls;

mod sessions;

#[test]
fn human_acceptance_keeps_the_authorship_of_agent_reports() {
    for from_reply in [false, true] {
        let (_tmp, mut host, main, parent, child) = fixture();
        let mut state = host.store.state().clone();
        let id = complete(&mut state, &child);
        state
            .tree
            .deliver(&parent, &child, "finish", "Reviewed")
            .unwrap();
        state.ledger.record_user_acceptance(id, from_reply);
        host.store.commit(state).unwrap();
        let events = all(&mut host, &main);
        let delivery = find(&events, "delivery");
        assert!(delivery.accepted_by_user && delivery.actor_id.is_none());
        assert_eq!(delivery.actor, "human");
        let result = find(&events, "result");
        assert!(result.accepted_by_user && result.delivered);
        assert_eq!(result.actor, if from_reply { "human" } else { "agent" });
    }
}

#[test]
fn closed_coordinator_preserves_question_history_and_live_provider_decisions() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "pick", "Which plan?").unwrap();
    assert_eq!(state.inbox_questions()[0].status, "pending");
    state.chat(&parent).unwrap().agent.archived = true;
    assert_eq!(state.inbox_questions()[0].status, "unavailable");
    state.chat(&parent).unwrap().agent.archived = false;
    assert_eq!(state.inbox_questions()[0].status, "pending");
    let queue = &mut state.chat(&child).unwrap().queue;
    let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
        panic!()
    };
    queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
        )
        .unwrap();
    state.request_permission(serde_json::from_value(json!({
        "id":"live","kind":"permission","target":child,"text":"Allow edit?","status":"pending"
    })).unwrap()).unwrap();
    state
        .tree
        .report(&parent, "failure", "failed", "Failed", None)
        .unwrap();
    assert!(state.tree.answer(&child, "answer", "pick", "A").is_err());
    host.store.commit(state).unwrap();
    let snapshot = host.snapshot();
    assert_eq!(
        snapshot
            .questions
            .iter()
            .find(|q| q.id == "pick")
            .unwrap()
            .status,
        "unavailable"
    );
    let global = all(&mut host, &main);
    assert_eq!(global.counts, snapshot.inbox_counts.unwrap());
    assert_eq!(global.counts.questions, 0);
    assert_eq!(global.counts.approvals, 1);
    let scoped = page(&mut host, &read(&child, true, None, None, 100));
    assert_eq!(scoped.counts, global.counts);
    let row = find(&scoped, "question");
    assert!(row.target.is_none() && row.status == "unavailable");
    assert!(row.text.contains("Which plan?") && row.text.contains("cancel"));
    assert_eq!(find(&scoped, "permission").status, "pending");
    assert!(
        host.handle(&request(
            "answer",
            Command::Answer {
                target: child.clone(),
                question_id: "pick".into(),
                text: "A".into(),
            }
        ))
        .is_err()
    );
    apply(
        &mut host,
        &request(
            "deny",
            Command::Decide {
                target: child,
                question_id: "live".into(),
                allow: false,
            },
        ),
    );
    assert_eq!(all(&mut host, &main).counts.approvals, 0);
}

mod search;
