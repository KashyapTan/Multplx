use super::*;
use serde_json::Value;

pub(super) fn detail(host: &Host, actor: &Target) -> Value {
    let mut view = json!({});
    host.store
        .state()
        .add_recent_outcomes(actor, &host.snapshot(), &mut view)
        .unwrap();
    view["recent_outcomes"].take()
}

const EVENTS: &str = "exceptions_and_permissions_newest_first";
const RESULTS: &str = "latest_evidence_newest_first";

#[test]
fn retrospective_keeps_interruption_and_permission_order_after_busy_history_and_restart() {
    let (tmp, mut host, main, parent, _) = fixture();
    assert_eq!(detail(&host, &main), Value::Null);
    let mut state = host.store.state().clone();
    let h = &mut state.history;
    h.turn(
        &main,
        None,
        Stage::Settled(Some(Outcome::Interrupted)),
        false,
    );
    let observed = Target {
        execution_id: "private-execution".into(),
        session_id: Some("private-session".into()),
        turn_id: Some("private-turn".into()),
        ..parent.clone()
    };
    for (i, allow) in [true, false].into_iter().enumerate() {
        let id = format!("private-id-{i}");
        h.permission(
            &observed,
            &id,
            "private path, arguments and credentials",
            Some(MAIN),
        )
        .unwrap();
        h.decision(&observed, &id, allow).unwrap();
        h.resolved(&observed, &id);
    }
    h.turn(
        &observed,
        Some(MAIN),
        Stage::Settled(Some(Outcome::Interrupted)),
        true,
    );
    // Controlled timestamps keep ordering independent of wall-clock resolution.
    for event in h.turns.values_mut() {
        event.observed_ns = if event.denied { 4 } else { 1 };
    }
    for prompt in h.permissions.values_mut() {
        let (choice, stamp) = prompt.choice.as_mut().unwrap();
        *stamp = if *choice == PermissionChoice::Approved {
            2
        } else {
            3
        };
    }
    // Successful activity must not push exceptional outcomes out of view.
    for i in 0..100 {
        h.turn(
            &Target {
                execution_id: format!("ok-{i}"),
                ..main.clone()
            },
            None,
            Stage::Settled(Some(Outcome::Completed)),
            false,
        );
    }
    // Ten accepted direct reports are a separate window from exceptional events.
    let batch: Vec<_> = (0..10)
        .map(|i| BatchItem {
            id: format!("report-{i}"),
            role: "researcher".into(),
            name: format!("Report {i}"),
            text: "private accepted work".into(),
            project_id: None,
            provider: "fixture".into(),
            model: "test".into(),
            hold_seconds: 0,
        })
        .collect();
    for task in state.batch(&host.home, &main, "reports", &batch).unwrap() {
        complete(&mut state, &task);
        state
            .tree
            .deliver(
                &main,
                &task,
                &format!("accept-{}", task.task_id),
                "Reviewed",
            )
            .unwrap();
    }
    host.store.commit(state).unwrap();
    let before = serde_json::to_vec(host.store.state()).unwrap();
    let outcome = detail(&host, &main);
    assert_eq!(before, serde_json::to_vec(host.store.state()).unwrap());
    let results = outcome[RESULTS].as_array().unwrap();
    assert_eq!(results.len(), 10);
    assert!(results.iter().all(|r| r["status"] == "delivered"));
    let events = outcome[EVENTS].as_array().unwrap();
    assert_eq!(events.len(), 4);
    assert_eq!(
        events[0]["event"]["kind"],
        "turn_interrupted_by_confirmed_command_denial"
    );
    assert_eq!(
        events[1]["event"],
        json!({"kind":"decline_chosen","closed":true})
    );
    assert_eq!(
        events[2]["event"],
        json!({"kind":"approval_chosen_execution_unverified","closed":true})
    );
    assert_eq!(
        events[3]["event"],
        json!({"kind":"turn_interrupted_cause_unknown"})
    );
    assert_eq!(events[0]["turn_group"], events[2]["turn_group"]);
    assert_ne!(events[0]["agent_index"], events[3]["agent_index"]);
    assert_eq!(outcome["truncated"], false);
    for secret in [
        "private",
        &main.owner_id,
        &parent.home_id,
        "arguments",
        "credentials",
    ] {
        assert!(!outcome.to_string().contains(secret));
    }
    drop(host);
    let next = open(&tmp);
    let actor = &next.store.state().chats[MAIN].agent.target;
    assert_ne!(actor.owner_id, main.owner_id);
    assert_eq!(detail(&next, actor), outcome);
}

#[test]
fn retrospective_excludes_nested_archived_and_stale_work_before_capping() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let history = &mut state.history;
    history.turn(&parent, Some(MAIN), Stage::Settled(None), false);
    for i in 0..40 {
        let hidden = Target {
            execution_id: format!("nested-{i}"),
            ..child.clone()
        };
        history.turn(
            &hidden,
            Some(&parent.conversation_id),
            Stage::Settled(Some(Outcome::Failed)),
            false,
        );
        let stale = Target {
            revision: parent.revision + 1,
            execution_id: format!("old-{i}"),
            ..parent.clone()
        };
        history.turn(
            &stale,
            Some(MAIN),
            Stage::Settled(Some(Outcome::Failed)),
            false,
        );
    }
    host.store.commit(state.clone()).unwrap();
    let root = detail(&host, &main);
    assert_eq!(root[EVENTS].as_array().unwrap().len(), 1);
    assert_eq!(root[EVENTS][0]["event"]["kind"], "turn_not_submitted");
    assert_eq!(root["truncated"], false);
    for actor in [&parent, &child] {
        let bounded = detail(&host, actor);
        assert_eq!(bounded[EVENTS].as_array().unwrap().len(), 32);
        assert_eq!(bounded["truncated"], true);
        assert!(
            bounded[EVENTS]
                .as_array()
                .unwrap()
                .iter()
                .all(|row| row["event"]["kind"] == "turn_failed")
        );
    }
    let mut full = json!({"context":"x".repeat(128*1024-32)});
    state
        .add_recent_outcomes(&main, &host.snapshot(), &mut full)
        .unwrap();
    assert!(full.get("recent_outcomes").is_none());
    state.chat(&parent).unwrap().agent.archived = true;
    host.store.commit(state).unwrap();
    assert!(detail(&host, &main).is_null());
}

#[test]
fn completion_must_match_the_current_assignment_and_direct_parent() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let id = complete(&mut state, &child);
    host.store.commit(state.clone()).unwrap();
    assert!(detail(&host, &main).is_null());
    assert_eq!(
        detail(&host, &parent)[RESULTS][0]["status"],
        "done_awaiting_delivery"
    );
    let mut revoked = state.clone();
    revoked.tree.revoke(&child, &id).unwrap();
    host.store.commit(revoked).unwrap();
    assert!(detail(&host, &parent).is_null());
    state
        .tree
        .deliver(&parent, &child, "accept", "private acceptance text")
        .unwrap();
    host.store.commit(state.clone()).unwrap();
    let row = detail(&host, &parent)[RESULTS][0].clone();
    assert_eq!(row["evidence_id"], id);
    assert_eq!(row["status"], "delivered");
    assert!(!row.to_string().contains("private"));
    let new = state
        .tree
        .follow_up(&child, "new", "New assignment")
        .unwrap();
    state.chat(&child).unwrap().agent.target = new;
    host.store.commit(state).unwrap();
    assert!(detail(&host, &parent).is_null());
}

#[test]
fn unknown_or_unconfirmed_permission_cannot_prove_denial_or_execution() {
    let (_tmp, mut host, main, parent, _) = fixture();
    let mut state = host.store.state().clone();
    let h = &mut state.history;
    h.permission(&parent, "id", "private", Some(MAIN)).unwrap();
    h.permission(&parent, "legacy", "private", Some(MAIN))
        .unwrap();
    h.permissions
        .get_mut(&permission_id(&parent, "legacy"))
        .unwrap()
        .requested_ns = None;
    host.store.commit(state.clone()).unwrap();
    let first = detail(&host, &main);
    assert_eq!(first[EVENTS].as_array().unwrap().len(), 1);
    assert_eq!(first[EVENTS][0]["event"]["kind"], "permission_uncertain");
    state.history.decision(&parent, "id", false).unwrap();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(
        detail(&host, &main)[EVENTS][0]["event"],
        json!({"kind":"decline_chosen","closed":false})
    );
    state.history.turn(
        &parent,
        Some(MAIN),
        Stage::Settled(Some(Outcome::Interrupted)),
        false,
    );
    host.store.commit(state).unwrap();
    let outcome = detail(&host, &main);
    assert!(!outcome.to_string().contains("confirmed_command_denial"));
    assert!(
        outcome
            .to_string()
            .contains("turn_interrupted_cause_unknown")
    );
}
