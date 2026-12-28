use super::*;

fn message(role: &str, n: u64, text: &str) -> Message {
    Message {
        timestamp_ms: Some(n),
        images: vec![],
        actual_model: None,
        role: role.into(),
        text: text.into(),
        status: "completed".into(),
        id: format!("row-{n}"),
        attachments: vec![],
    }
}

fn url(number: u64) -> String {
    format!("https://github.com/team/product/pull/{number}")
}

fn page_request(target: &Target, revision: &str, offset: usize) -> Request {
    request(
        "pulls",
        Command::ReadSessionPullRequests {
            target: target.clone(),
            revision: revision.into(),
            offset,
        },
    )
}

#[test]
fn session_pulls_follow_nested_history_archives_and_late_events_only_in_their_session() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let root = state.chat(&main).unwrap();
    root.agent
        .messages
        .push(message("user", 1, "Review Team/Product#2."));
    root.agent.messages.push(message(
        "assistant",
        2,
        &format!("Here is [one]({}).", url(1)),
    ));
    // A tool label or an approval preview is not a public transcript link.
    root.agent.messages.push(message("system", 3, &url(90)));
    state
        .chat(&parent)
        .unwrap()
        .agent
        .messages
        .push(message("assistant", 4, &url(2)));
    let leaf = state.chat(&child).unwrap();
    leaf.agent.messages.push(message("assistant", 5, &url(3)));
    leaf.created_pulls.insert(url(4), 6);
    leaf.agent.archived = true;
    state
        .tree
        .report(&child, "update", "progress", &url(5), None)
        .unwrap();
    complete(&mut state, &child);
    host.store.commit(state).unwrap();

    let before = host.snapshot();
    assert_eq!(before.session_pull_request_count, Some(5));
    assert_eq!(before.session_pull_requests.len(), 5);
    let rows = &before.session_pull_requests;
    assert_eq!(rows[0].url, url(5));
    assert_eq!(rows[1].url, url(4));
    assert_eq!(rows[2].conversation_id, child.conversation_id);
    assert_eq!(rows[3].conversation_id, parent.conversation_id);
    assert_eq!(rows[3].message_id.as_deref(), Some("row-4"));
    assert_eq!(rows[4].conversation_id, main.conversation_id);
    let revision = before.session_pull_request_revision.unwrap();
    assert!(
        host.snapshot_for(&child.conversation_id)
            .session_pull_requests
            .is_empty()
    );
    assert!(host.handle(&page_request(&main, &revision, 5)).is_err());
    let next = sessions::create(&mut host, &main);
    let empty = host.snapshot();
    assert!(empty.session_pull_requests.is_empty());
    assert_eq!(empty.session_pull_request_count, Some(0));
    assert!(
        empty
            .session_pull_request_revision
            .is_some_and(|rev| !rev.is_empty())
    );
    assert!(host.handle(&page_request(&main, &revision, 0)).is_err());
    assert!(host.handle(&page_request(&next, &revision, 0)).is_err());

    let mut state = host.store.state().clone();
    state
        .chat(&next)
        .unwrap()
        .agent
        .messages
        .push(message("user", 7, &url(6)));
    state
        .tree
        .report(&parent, "late", "progress", &url(7), None)
        .unwrap();
    host.store.commit(state).unwrap();
    let latest = host.snapshot().session_pull_requests;
    assert_eq!(latest.len(), 1);
    assert_eq!(latest[0].url, url(6));
    drop(host);
    let mut host = open(&tmp);
    let current = host.snapshot().agents[0].target.clone();
    assert_eq!(host.snapshot().session_pull_requests, latest);
    let restored = sessions::restore(&mut host, &current);
    let old = host.snapshot().session_pull_requests;
    assert_eq!(old.len(), 6);
    for n in [1, 2, 3, 4, 5, 7] {
        assert!(old.iter().any(|r| r.url == url(n)));
    }
    assert!(host.handle(&page_request(&restored, &revision, 0)).is_err());
}

#[test]
fn session_pulls_page_past_clipped_history_and_fence_mutations() {
    let (_tmp, mut host, main, _, _) = fixture();
    let mut state = host.store.state().clone();
    let messages = &mut state.chat(&main).unwrap().agent.messages;
    for n in 1..=350 {
        messages.push(message("assistant", n, &url(n)));
    }
    messages.push(message("user", 351, &"p".repeat(MAX_FRAME_BYTES)));
    messages.push(message("assistant", 352, "End"));
    host.store.commit(state).unwrap();
    let first = host.snapshot();
    assert!(first.agents[0].history_truncated);
    assert!(serde_json::to_vec(&first).unwrap().len() <= MAX_FRAME_BYTES - 4096);
    assert_eq!(first.session_pull_request_count, Some(350));
    assert_eq!(first.session_pull_requests.len(), 128);
    let revision = first.session_pull_request_revision.unwrap();
    let cursor = host.store.cursor();
    let mut all = first.session_pull_requests;
    while all.len() < 350 {
        let reply = apply(&mut host, &page_request(&main, &revision, all.len()));
        assert!(Frame::new(reply.clone()).encode().unwrap().len() < MAX_FRAME_BYTES);
        let Reply::Settings { value, .. } = reply else {
            panic!()
        };
        assert_eq!(value["revision"], revision);
        assert_eq!(value["workspace_session_id"], MAIN);
        assert_eq!(value["offset"], all.len());
        let rows: Vec<SessionPullRequest> = serde_json::from_value(value["rows"].clone()).unwrap();
        assert!(!rows.is_empty() && rows.len() <= 128);
        all.extend(rows);
    }
    assert_eq!(host.store.cursor(), cursor);
    assert_eq!(
        all.into_iter().map(|r| r.url).collect::<Vec<_>>(),
        (1..=350).rev().map(url).collect::<Vec<_>>()
    );
    let mut state = host.store.state().clone();
    state
        .chat(&main)
        .unwrap()
        .agent
        .messages
        .push(message("user", 353, &url(351)));
    host.store.commit(state).unwrap();
    assert!(host.handle(&page_request(&main, &revision, 1)).is_err());
}

#[test]
fn session_pulls_follow_saved_queue_edits_without_stale_or_private_sources() {
    let (_tmp, mut host, main, _, _) = fixture();
    apply(
        &mut host,
        &request(
            "queued",
            Command::Send {
                chat_reference_ids: vec![],
                target: main.clone(),
                mode: BusyMode::Queue,
                text: url(10),
                attachments: vec![],
            },
        ),
    );
    let original = host.snapshot();
    assert_eq!(original.session_pull_requests[0].url, url(10));
    apply(
        &mut host,
        &request(
            "hold",
            Command::Hold {
                target: main.clone(),
                item_id: original.agents[0].queue[0].id.clone(),
            },
        ),
    );
    let item_id = host.snapshot().agents[0].queue[0].id.clone();
    apply(
        &mut host,
        &request(
            "edit",
            Command::Edit {
                chat_reference_ids: vec![],
                target: main.clone(),
                item_id,
                text: url(11),
                attachments: vec![],
            },
        ),
    );
    let changed = host.snapshot();
    assert_eq!(changed.session_pull_requests.len(), 1);
    assert_eq!(changed.session_pull_requests[0].url, url(11));
    apply(
        &mut host,
        &request(
            "delete",
            Command::Delete {
                target: main.clone(),
                item_id: changed.agents[0].queue[0].id.clone(),
            },
        ),
    );
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().permissions.push(Question {
        id: "approval".into(),
        target: main.clone(),
        kind: "permission".into(),
        text: url(12),
        status: "pending".into(),
        choices: vec![],
    });
    host.store.commit(state).unwrap();
    let after = host.snapshot();
    assert_eq!(after.questions[0].text, url(12));
    assert!(after.session_pull_requests.is_empty());
}

#[test]
fn session_pulls_follow_stream_replacement_and_omit_incomplete_numbers() {
    let (_tmp, mut host, main, _, _) = fixture();
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    chat.agent.provider = "codex".into();
    let mut row = message("assistant", 1, &url(12));
    row.status = "sent".into();
    let mut run = provider::Dispatch::default();
    run.partials.insert(row.id.clone());
    chat.execution = Some(run);
    chat.agent.messages.push(row);
    host.store.commit(state).unwrap();
    let partial = host.snapshot();
    assert_eq!(partial.session_pull_request_count, Some(0));
    assert!(partial.session_pull_requests.is_empty());
    assert!(host.snapshot_for(MAIN).session_pull_request_count.is_none());
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().agent.messages[0]
        .text
        .push_str("3. More");
    host.store.commit(state).unwrap();
    assert_eq!(host.snapshot().session_pull_requests[0].url, url(123));
    let mut state = host.store.state().clone();
    let chat = state.chat(&main).unwrap();
    chat.agent.messages[0].text = url(234);
    chat.execution.as_mut().unwrap().partials.clear();
    host.store.commit(state).unwrap();
    let current = host.snapshot().session_pull_requests;
    assert_eq!(current.len(), 1);
    assert_eq!(current[0].url, url(234));
}
