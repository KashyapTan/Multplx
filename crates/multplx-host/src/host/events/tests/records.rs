use super::*;

fn read_records(
    main: &Target,
    decisions: bool,
    before: Option<String>,
    project: Option<&str>,
) -> Request {
    let target = main.clone();
    let project_id = project.map(str::to_owned);
    let command = if decisions {
        Command::ReadDecisions {
            target,
            project_id,
            before,
            limit: 1,
        }
    } else {
        Command::ReadDependencies {
            target,
            project_id,
            before,
            limit: 1,
        }
    };
    request("record-read", command)
}

fn dependencies(host: &mut Host, main: &Target) -> DependencyRow {
    let request = read_records(main, false, None, None);
    let cursor = host.store.cursor();
    let reply = apply(host, &request);
    assert_eq!(apply(host, &request), reply);
    assert_eq!(host.store.cursor(), cursor);
    let Reply::Dependencies { mut page, .. } = reply else {
        panic!()
    };
    assert_eq!(page.cursor, cursor);
    assert_eq!(page.rows.len(), 1);
    page.rows.remove(0)
}

#[test]
fn pins_use_exact_scheduler_completion_and_distinguish_verification_from_other_gates() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state
        .tree
        .schedule(&parent, 0, std::slice::from_ref(&child))
        .unwrap();
    assert!(state.tree.admit(&child, now()).unwrap());
    let id = complete(&mut state, &child);
    host.store.commit(state.clone()).unwrap();
    let row = dependencies(&mut host, &main);
    assert_eq!(row.target, parent);
    assert_eq!(row.prerequisites[0].pin.as_ref(), Some(&child));
    assert_eq!(row.prerequisites[0].status, DependencyStatus::Pending);
    assert_eq!(row.gate, AdmissionGate::Dependencies);
    assert!(row.queue_ready);
    state.tree.release(&child).unwrap();
    state.tree.set_provider_limit("fixture", 0);
    state.fence().unwrap();
    host.store.commit(state.clone()).unwrap();
    let row = dependencies(&mut host, &main);
    assert_eq!(row.prerequisites[0].status, DependencyStatus::Satisfied);
    assert_eq!(row.gate, AdmissionGate::ProviderCapacity);
    assert!(row.paused && !row.queue_ready);
    state.tree.ask(&parent, "choose", "Which result?").unwrap();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(dependencies(&mut host, &main).gate, AdmissionGate::Decision);
    state.tree.revoke(&child, &id).unwrap();
    host.store.commit(state.clone()).unwrap();
    assert_eq!(
        dependencies(&mut host, &main).prerequisites[0].status,
        DependencyStatus::Pending
    );
    let updated = state
        .tree
        .revise(&parent, &child, "change", "Check another result")
        .unwrap();
    state.chat(&child).unwrap().agent.target = updated;
    host.store.commit(state).unwrap();
    let row = dependencies(&mut host, &main);
    assert_eq!(row.prerequisites[0].pin.as_ref(), Some(&child));
    assert_eq!(row.prerequisites[0].status, DependencyStatus::Stale);
    assert!(host.runs.is_empty() && !host.schedule);
}

#[test]
fn filtered_pins_redact_foreign_targets_and_scope_tokens_to_the_current_cursor() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let other = state
        .batch(
            &host.home,
            &main,
            "other",
            &[BatchItem {
                id: "review".into(),
                role: "reviewer".into(),
                name: "Review".into(),
                text: "Review facts".into(),
                project_id: None,
                provider: "fixture".into(),
                model: "test".into(),
                hold_seconds: 0,
            }],
        )
        .unwrap()
        .remove(0);
    for target in [&parent, &other] {
        state
            .tree
            .schedule(target, 0, std::slice::from_ref(&child))
            .unwrap();
        state.chat(target).unwrap().agent.project_id = Some("visible".into());
    }
    state.chat(&child).unwrap().agent.project_id = Some("private".into());
    host.store.commit(state.clone()).unwrap();
    let req = read_records(&main, false, None, Some("visible"));
    let reply = apply(&mut host, &req);
    let bytes = serde_json::to_string(&reply).unwrap();
    assert!(!bytes.contains(&child.conversation_id) && !bytes.contains("private"));
    let Reply::Dependencies { page, .. } = reply else {
        panic!()
    };
    let edge = &page.rows[0].prerequisites[0];
    assert_eq!(edge.status, DependencyStatus::Unknown);
    assert!(edge.pin.is_none() && edge.current_state.is_none());
    let token = page.next_before.clone();
    assert!(token.is_some());
    let next = read_records(&main, false, token.clone(), Some("visible"));
    let Reply::Dependencies { page: tail, .. } = apply(&mut host, &next) else {
        panic!()
    };
    assert_ne!(tail.rows[0].target, page.rows[0].target);
    assert!(tail.next_before.is_none());
    assert!(
        host.handle(&read_records(&main, false, token.clone(), None))
            .is_err()
    );
    assert!(
        host.handle(&read_records(&main, true, token, Some("visible")))
            .is_err()
    );
    assert!(
        host.handle(&read_records(&parent, false, None, None))
            .is_err()
    );
    state.tree.ask(&child, "new", "Question").unwrap();
    host.store.commit(state).unwrap();
    assert!(matches!(host.handle(&next), Err(Fault("stale_page", _))));
}

#[test]
fn structured_decisions_join_exact_assignment_and_correlation_across_restart_and_pages() {
    let (tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    for (task, answer) in [
        (&parent, "Parent private"),
        (&child, "Custom exact answer\nwith line break"),
    ] {
        state
            .tree
            .ask_with_choices(task, "same-id", "Which plan?", vec!["A".into(), "B".into()])
            .unwrap();
        let routed = state
            .tree
            .answer(task, "same-request", "same-id", answer)
            .unwrap();
        assert_eq!(
            routed,
            state
                .tree
                .answer(task, "same-request", "same-id", answer)
                .unwrap()
        );
        if task == &child {
            state.tree.submitted(task, &routed.id).unwrap();
            state
                .tree
                .reply(task, &routed.id, "Explicit reply")
                .unwrap();
            state.chat(task).unwrap().agent.project_id = Some("visible".into());
        }
    }
    state
        .tree
        .report(&child, "progress", "working", "Do not include", None)
        .unwrap();
    host.store.commit(state).unwrap();
    let read = read_records(&main, true, None, None);
    let cursor = host.store.cursor();
    let first = apply(&mut host, &read);
    assert_eq!(apply(&mut host, &read), first);
    let Reply::Decisions { page, .. } = first else {
        panic!()
    };
    assert_eq!(page.rows.len(), 1);
    let tail_request = read_records(&main, true, page.next_before.clone(), None);
    let Reply::Decisions { page: tail, .. } = apply(&mut host, &tail_request) else {
        panic!()
    };
    let rows = [&page.rows[0], &tail.rows[0]];
    assert_ne!(rows[0].decision.id, rows[1].decision.id);
    let saved = rows.iter().find(|e| e.decision.origin == parent).unwrap();
    assert_eq!(saved.question.status, "saved");
    assert!(!saved.submitted && saved.reply.is_none());
    assert_eq!(host.store.cursor(), cursor);
    assert!(host.store.state().history.markers.is_empty());
    drop(host);
    let mut host = open(&tmp);
    assert!(host.handle(&read).is_err());
    let current = host.store.state().chats[MAIN].agent.target.clone();
    let reply = apply(
        &mut host,
        &read_records(&current, true, None, Some("visible")),
    );
    let bytes = serde_json::to_string(&reply).unwrap();
    assert!(!bytes.contains("Parent private") && !bytes.contains("Do not include"));
    let Reply::Decisions { page, .. } = reply else {
        panic!()
    };
    assert!(page.next_before.is_none());
    let answer = &page.rows[0];
    assert_eq!(answer.choices, ["A", "B"]);
    assert!(answer.submitted);
    assert_eq!(answer.question.status, "answered");
    assert_eq!(answer.decision.text, "Custom exact answer\nwith line break");
    let reply = answer.reply.as_ref().unwrap();
    assert_eq!(reply.text, "Explicit reply");
    assert_eq!(reply.correlation_id, answer.decision.correlation_id);
    assert_eq!(reply.origin, child);
}

#[test]
fn historical_decisions_stay_whole_under_wire_budget_and_never_rebind() {
    let (_tmp, host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    let answer = "🕰\n".repeat(8000);
    for index in 0..14 {
        let id = format!("choice-{index}");
        state.tree.ask(&child, &id, "Which result?").unwrap();
        let sent = state.tree.answer(&child, &id, &id, &answer).unwrap();
        // A reply may arrive before submission is separately recorded.
        state.tree.reply(&child, &sent.id, &answer).unwrap();
    }
    let new = state
        .tree
        .revise(&parent, &child, "revise", "Check a different scope")
        .unwrap();
    state.chat(&child).unwrap().agent.target = new;
    let fetch = |before| {
        let window = super::super::records::Read::new(&main, None, before, 40, 1)
            .unwrap_or_else(|e| panic!("{}", e.1));
        state
            .decisions_page(window)
            .unwrap_or_else(|e| panic!("{}", e.1))
    };
    let first = fetch(None);
    let second = fetch(first.next_before.as_deref());
    assert!(first.next_before.is_some() && second.next_before.is_none());
    let mut seen = std::collections::BTreeSet::new();
    for page in [first, second] {
        for row in &page.rows {
            assert!(seen.insert(row.decision.id.clone()));
            assert_eq!(row.question.origin, child);
            assert!(row.question.target.is_none() && row.decision.target.is_none());
            assert_eq!(row.question.status, "answered");
            assert!(!row.submitted);
            assert_eq!(row.decision.text, answer);
            let reply = row.reply.as_ref().unwrap();
            assert_eq!(reply.text, answer);
            assert_eq!(reply.correlation_id, row.decision.correlation_id);
            assert!(reply.target.is_none());
        }
        let frame = Frame::new(Reply::Decisions {
            id: "x".repeat(512),
            page: Box::new(page),
        });
        assert!(frame.encode().unwrap().len() <= MAX_FRAME_BYTES);
    }
    assert_eq!(seen.len(), 14);
}

#[test]
fn main_decisions_stay_workspace_wide_when_switching_same_named_projects() {
    let temp = TempDir::new().unwrap();
    let mut host = open(&temp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut register = |folder: &str| {
        let path = temp
            .path()
            .canonicalize()
            .unwrap()
            .join(folder)
            .join("shop");
        std::fs::create_dir_all(&path).unwrap();
        let git = |args: &[&str]| {
            let result =
                std::process::Command::new(crate::projects::git_directory().unwrap().join("git"))
                    .current_dir(&path)
                    .env_clear()
                    .env("GIT_CONFIG_NOSYSTEM", "1")
                    .env("GIT_CONFIG_GLOBAL", "/dev/null")
                    .args(args)
                    .output()
                    .unwrap();
            assert!(
                result.status.success(),
                "{}",
                String::from_utf8_lossy(&result.stderr)
            );
        };
        git(&["init", "-b", "main"]);
        git(&[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "base",
        ]);
        state.projects.add(&host.home, &path).unwrap()
    };
    let a = register("a");
    let b = register("b");
    assert_eq!(a.name, b.name);
    assert_ne!(a.id, b.id);
    let mut children = vec![];
    for (key, project) in [("a", &a), ("b", &b)] {
        let target = state
            .batch(
                &host.home,
                &main,
                key,
                &[BatchItem {
                    id: "review".into(),
                    role: "reviewer".into(),
                    name: "Review".into(),
                    text: "Examine the result".into(),
                    project_id: Some(project.id.clone()),
                    provider: "fixture".into(),
                    model: "test".into(),
                    hold_seconds: 0,
                }],
            )
            .unwrap()
            .remove(0);
        state
            .tree
            .ask(&target, "choice", "Which approach?")
            .unwrap();
        state.tree.answer(&target, "answer", "choice", key).unwrap();
        children.push(target);
    }
    host.store.commit(state).unwrap();
    let select = |host: &mut Host, project: &Project| {
        apply(
            host,
            &request(
                &format!("choose-{}", project.id),
                Command::SelectProject {
                    target: main.clone(),
                    project_id: project.id.clone(),
                },
            ),
        );
    };
    let read = |host: &mut Host, before, project| {
        let Reply::Decisions { page, .. } =
            apply(host, &read_records(&main, true, before, project))
        else {
            panic!()
        };
        page
    };
    select(&mut host, &a);
    let mut state = host.store.state().clone();
    state
        .tree
        .ask(&main, "choice", "A private workspace question")
        .unwrap();
    let answer = state
        .tree
        .answer(&main, "answer", "choice", "A private workspace answer")
        .unwrap();
    state.tree.submitted(&main, &answer.id).unwrap();
    state.tree.reply(&main, &answer.id, "Recorded").unwrap();
    host.store.commit(state).unwrap();
    let previous = read(&mut host, None, None);
    assert!(previous.next_before.is_some());
    select(&mut host, &b);
    assert!(matches!(
        host.handle(&read_records(&main, true, previous.next_before, None)),
        Err(Fault("stale_page", _))
    ));
    for (project, child) in [(&b, &children[1]), (&a, &children[0])] {
        let page = read(&mut host, None, Some(project.id.as_str()));
        assert!(
            !serde_json::to_string(&page)
                .unwrap()
                .contains("private workspace")
        );
        assert!(page.next_before.is_none());
        assert_eq!(page.rows.len(), 1);
        assert_eq!(&page.rows[0].question.origin, child);
        assert_eq!(page.rows[0].project_id.as_ref(), Some(&project.id));
    }
    let mut seen = std::collections::BTreeSet::new();
    let mut before = None;
    loop {
        let mut page = read(&mut host, before, None);
        let row = page.rows.remove(0);
        assert!(seen.insert(row.question.origin.conversation_id.clone()));
        if row.question.origin == main {
            assert!(row.project_id.is_none());
            assert_eq!(row.decision.text, "A private workspace answer");
            assert_eq!(row.reply.unwrap().text, "Recorded");
        }
        before = page.next_before;
        if before.is_none() {
            break;
        }
    }
    assert_eq!(seen.len(), 3);
    assert!(seen.contains(MAIN));
}

#[test]
fn decisions_and_dependencies_require_the_selected_session_even_without_project_filters() {
    let (_tmp, mut host, main, parent, child) = fixture();
    let mut state = host.store.state().clone();
    state
        .tree
        .schedule(&parent, 0, std::slice::from_ref(&child))
        .unwrap();
    for actor in [&child, &main] {
        state.tree.ask(actor, "choose", "First?").unwrap();
        state
            .tree
            .answer(actor, "answer", "choose", "First")
            .unwrap();
    }
    host.store.commit(state).unwrap();
    assert_eq!(dependencies(&mut host, &main).target, parent);
    let Reply::Decisions { page, .. } = apply(&mut host, &read_records(&main, true, None, None))
    else {
        panic!()
    };
    let token = page.next_before.unwrap();
    let next = sessions::create(&mut host, &main);
    for decisions in [true, false] {
        assert!(
            host.handle(&read_records(&main, decisions, None, None))
                .is_err()
        );
        let reply = apply(&mut host, &read_records(&next, decisions, None, None));
        assert_eq!(json!(reply)["page"]["rows"], json!([]));
    }
    assert!(
        host.handle(&read_records(&next, true, Some(token), None))
            .is_err()
    );
    let mut state = host.store.state().clone();
    state.tree.ask(&next, "choose", "Second?").unwrap();
    state
        .tree
        .answer(&next, "answer", "choose", "Second")
        .unwrap();
    host.store.commit(state).unwrap();
    let Reply::Decisions { page, .. } = apply(&mut host, &read_records(&next, true, None, None))
    else {
        panic!()
    };
    assert!(page.next_before.is_none());
    assert_eq!(page.rows[0].decision.text, "Second");
    assert_eq!(page.rows[0].question.origin, next);
    assert!(page.rows[0].project_id.is_none());
    let back = sessions::restore(&mut host, &next);
    assert_eq!(dependencies(&mut host, &back).target, parent);
}
