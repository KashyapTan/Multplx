use super::*;

fn run(host: &mut Host, id: &str, command: Command) {
    host.handle(&request(id, command))
        .unwrap_or_else(|e| panic!("{}", e.1));
}

pub(super) fn branch() -> (TempDir, Host, Target, Target) {
    let (tmp, mut host, _, parent) = fixture();
    let mut state = host.store.state().clone();
    let child = state
        .batch(
            &host.home,
            &parent,
            "nested",
            &[item("nested", "researcher")],
        )
        .unwrap()
        .remove(0);
    host.store.commit(state).unwrap();
    (tmp, host, parent, child)
}

fn assert_blocked(host: &mut Host, parent: &Target, reason: &str) {
    let agent = host
        .snapshot()
        .agents
        .into_iter()
        .find(|a| a.target == *parent)
        .unwrap();
    assert!(!agent.can_archive);
    let blocker = agent.archive_blocker.unwrap();
    assert!(blocker.contains(reason), "{blocker}");
    let args = [(
        "conversation_id".to_owned(),
        serde_json::json!(parent.conversation_id),
    )]
    .into();
    assert_eq!(
        host.effect("preview", "archive", &args).unwrap_err(),
        blocker
    );
    let Err(failure) = host.handle(&request(
        "blocked",
        Command::Archive {
            target: parent.clone(),
        },
    )) else {
        panic!()
    };
    assert_eq!(failure.1, blocker);
    assert!(
        !host.store.state().chats[&parent.conversation_id]
            .agent
            .archived
    );
}

#[test]
fn coordinator_waits_for_child_work_and_settlement_before_archiving() {
    let (_tmp, mut host, parent, child) = branch();
    assert_blocked(&mut host, &parent, "queued");
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
        panic!()
    };
    host.store.commit(state).unwrap();
    assert_blocked(&mut host, &parent, "running child");
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::NotSubmitted {
                reason: "Unavailable".into(),
            },
        )
        .unwrap();
    chat.retain_cancelled_routes();
    host.store.commit(state).unwrap();
    assert_blocked(&mut host, &parent, "child assignments");
    run(&mut host, "cancel", Command::Cancel { target: child });
    let agent = host
        .snapshot()
        .agents
        .into_iter()
        .find(|a| a.target == parent)
        .unwrap();
    assert!(agent.can_archive && agent.archive_blocker.is_none());
    run(
        &mut host,
        "archive",
        Command::Archive {
            target: parent.clone(),
        },
    );
    assert!(
        host.store.state().chats[&parent.conversation_id]
            .agent
            .archived
    );
}

#[test]
fn existing_archived_parent_preserves_model_decision_until_explicit_restore() {
    let (tmp, mut host, parent, child) = branch();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    chat.account = None;
    chat.awaiting_model = Some(model_routes::Pending::unavailable(
        "group",
        "codex",
        "Choose a model.",
    ));
    host.store.commit(state).unwrap();
    assert_blocked(&mut host, &parent, "model choice");
    let mut legacy = host.store.state().clone();
    legacy.chat(&parent).unwrap().agent.archived = true;
    host.store.commit(legacy).unwrap();
    drop(host);
    let mut host = open(&tmp);
    let group = host.snapshot().model_requests.remove(0);
    assert_eq!(group.target.conversation_id, parent.conversation_id);
    let decision = Command::ChooseModels {
        target: group.target.clone(),
        request_id: group.id,
        revision: group.revision,
        choices: vec![],
        cancel: true,
    };
    assert!(host.handle(&request("closed", decision.clone())).is_err());
    assert_eq!(host.snapshot().model_requests.len(), 1);
    run(
        &mut host,
        "restore",
        Command::Open {
            target: group.target,
        },
    );
    run(&mut host, "resolve", decision);
    assert!(host.snapshot().model_requests.is_empty());
}

#[test]
fn archived_parent_retains_late_notice_and_requires_resume_after_open() {
    let (_tmp, mut host, parent, _) = branch();
    let mut state = host.store.state().clone();
    state.chat(&parent).unwrap().agent.archived = true;
    state
        .route(
            &parent,
            queue::Message {
                id: "late".into(),
                text: "Child update".into(),
                attachments: vec![],
            },
        )
        .unwrap();
    host.store.commit(state).unwrap();
    run(
        &mut host,
        "restore",
        Command::Open {
            target: parent.clone(),
        },
    );
    let queue = &host.store.state().chats[&parent.conversation_id].queue;
    assert!(queue.paused() && !queue.ready());
    assert_eq!(queue.items()[0].text, "Child update");
}

#[test]
fn unresolved_prerequisite_and_dependent_both_keep_their_routes() {
    let (_tmp, mut host, prerequisite, dependent) = fixture();
    let mut state = host.store.state().clone();
    state
        .tree
        .schedule(&dependent, 1, std::slice::from_ref(&prerequisite))
        .unwrap();
    host.store.commit(state).unwrap();
    assert_blocked(&mut host, &prerequisite, "depend on");
    assert_blocked(&mut host, &dependent, "prerequisites");
}
