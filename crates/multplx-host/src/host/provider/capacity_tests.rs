//! An unrestricted, single-threaded provider. Each independent request starts
//! work, then suspends on its own gate until the test supplies a terminal event.
//! No subprocess per turn, account lookup, network or sleep is involved.
use super::*;
use serde_json::json;
use std::{
    cell::Cell,
    future::poll_fn,
    pin::Pin,
    rc::Rc,
    task::{Context, Poll, Waker},
};

struct HeldTurn {
    target: Target,
    release: Rc<Cell<Option<Outcome>>>,
    work: Pin<Box<dyn Future<Output = (String, Outcome)>>>,
}

impl HeldTurn {
    fn start(state: &mut State, selected: &Target) -> Self {
        let reserved = state.reserve_turn(selected).unwrap().unwrap();
        let chat = state.chat(&reserved).unwrap();
        let input = chat.queue.active().unwrap().message.clone();
        let row = chat.submission_row(&input, "sent", Some(now()));
        chat.agent.messages.push(row);
        let mut target = reserved.clone();
        let turn = format!("turn-{}", target.task_id);
        target.session_id = Some(format!("session-{}", target.task_id));
        target.turn_id = Some(turn.clone());
        chat.agent.target = target.clone();
        let run = chat.record().unwrap();
        run.prelaunch = false;
        run.submitted = true;
        run.proof = Some(ProcessProof {
            guard_pid: 100,
            guard_lifetime: "g".into(),
            child_pid: 101,
            child_lifetime: "c".into(),
            launch_id: target.execution_id.clone(),
            executable: "/fixture".into(),
            group: 100,
            session: 100,
        });
        chat.observe(TurnEvent::Started {
            provider_turn_id: turn,
        })
        .unwrap();
        state.tree.submitted(&reserved, &input.id).unwrap();
        state.tree.update_target(&target).unwrap();

        let release = Rc::new(Cell::new(None));
        let gate = release.clone();
        let mut work = Box::pin(async move {
            let answer = format!("Received {}", input.text);
            let outcome = poll_fn(|_| gate.take().map_or(Poll::Pending, Poll::Ready)).await;
            (answer, outcome)
        });
        assert!(
            work.as_mut()
                .poll(&mut Context::from_waker(Waker::noop()))
                .is_pending()
        );
        Self {
            target,
            release,
            work,
        }
    }

    fn finish(mut self, state: &mut State, result: Outcome) {
        self.release.set(Some(result));
        let Poll::Ready((text, outcome)) = self
            .work
            .as_mut()
            .poll(&mut Context::from_waker(Waker::noop()))
        else {
            panic!("released request is still pending")
        };
        let chat = state.chat(&self.target).unwrap();
        assert_eq!(chat.queue.state(), "busy");
        chat.final_answer("answer", text);
        chat.observe(TurnEvent::Terminal { outcome }).unwrap();
        let run = chat.record().unwrap();
        run.terminal = Some(outcome);
        let process = run.proof.clone().unwrap();
        state
            .finish(
                &self.target,
                Some(ExitProof {
                    process,
                    output_closed: true,
                    code: Some(0),
                    signal: None,
                    escalated: false,
                }),
            )
            .unwrap();
    }
}

fn fill(state: &mut State, pending: &mut Vec<Target>, running: &mut Vec<HeldTurn>) {
    while let Some(selected) = state.tree.next(pending, now()) {
        running.push(HeldTurn::start(state, &selected));
        pending.retain(|t| t != &selected);
    }
    assert_eq!(state.tree.active_background(), running.len());
}

#[test]
fn concurrency_overlaps_100_workers_with_chat_refills_and_drains() {
    let tmp = tempfile::tempdir().unwrap();
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    state.providers.insert(
        "codex".into(),
        setup::Account {
            identity: "cli:fixture".into(),
            cli_profile: Some("a".repeat(64)),
            digest: "build".into(),
            models: vec!["test".into()],
            ..Default::default()
        },
    );
    let main = state.chats[MAIN].agent.target.clone();
    let items: Vec<_> = (0..120)
        .map(|i| BatchItem {
            id: format!("worker{i}"),
            name: format!("Worker {i}"),
            role: "researcher".into(),
            text: format!("Review {i}"),
            provider: "codex".into(),
            model: "test".into(),
            project_id: None,
            hold_seconds: 0,
        })
        .collect();
    let mut pending = state.batch(&host.home, &main, "batch", &items).unwrap();
    state.check_space().unwrap();
    let mut running = vec![];
    let started = Instant::now();
    for limit in [1, 20, 100] {
        state.tree.set_concurrency(limit).unwrap();
        fill(&mut state, &mut pending, &mut running);
        assert_eq!(running.len(), limit);
        assert_eq!(pending.len(), 120 - limit);
    }
    let elapsed = started.elapsed();
    let unique: BTreeSet<_> = running.iter().map(|run| &run.target.execution_id).collect();
    assert_eq!(unique.len(), 100);
    let blocked = state.chats[&pending[0].conversation_id].project(&state);
    assert_eq!(blocked.state, "blocked");
    assert!(blocked.reason.unwrap().contains("background agent slot"));
    // The process can include other tests. Run this test alone for an
    // isolated sample. State size remains measurable on systems without ps.
    let rss_kib = std::process::Command::new("ps")
        .env_clear()
        .env("PATH", "/bin:/usr/bin")
        .args(["-p", &std::process::id().to_string(), "-o", "rss="])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| String::from_utf8(output.stdout).ok())
        .and_then(|rss| rss.trim().parse::<u64>().ok());
    let bytes = serde_json::to_vec(&state).unwrap().len();
    eprintln!(
        "MX_CAPACITY_IN_PROCESS held=100 queued=20 reservations_per_second={:.1} serialized_state_bytes={bytes} process_rss_kib={rss_kib:?} admission_ms={:.3}",
        100.0 / elapsed.as_secs_f64(),
        elapsed.as_secs_f64() * 1000.0
    );

    host.store.commit(state).unwrap();
    let request = |id: &str, command| Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    let mut handle = |r| host.handle(&r).unwrap_or_else(|e| panic!("{}", e.1));
    handle(request("connect", Command::Hello));
    let chat_start = Instant::now();
    handle(request(
        "question",
        Command::Send {
            chat_reference_ids: vec![],
            target: main.clone(),
            text: "Check progress".into(),
            attachments: vec![],
            mode: BusyMode::Queue,
        },
    ));
    let mut state = host.store.state().clone();
    assert_eq!(
        state.tree.next(&[pending[0].clone(), main.clone()], now()),
        Some(main.clone())
    );
    let chat = HeldTurn::start(&mut state, &main);
    assert_eq!(state.tree.active(), 101);
    assert_eq!(state.concurrency_settings()["active"], 100);
    chat.finish(&mut state, Outcome::Completed);
    let response = state.chats[MAIN].agent.messages.last().unwrap();
    assert_eq!(response.text, "Received Check progress");
    assert_eq!(response.status, "completed");
    eprintln!(
        "MX_CAPACITY_IN_PROCESS held_chat_ms={:.3}",
        chat_start.elapsed().as_secs_f64() * 1000.0
    );
    for turn in &running {
        let chat = state.chat(&turn.target).unwrap();
        assert_eq!(chat.queue.state(), "busy");
        assert!(chat.queue.active().is_some());
    }

    // A verified failure frees just one slot while the others keep running.
    let failed = running.pop().unwrap();
    let failed_id = failed.target.conversation_id.clone();
    failed.finish(&mut state, Outcome::Failed);
    assert_eq!(state.chats[&failed_id].queue.state(), "failed");
    fill(&mut state, &mut pending, &mut running);
    assert_eq!((running.len(), pending.len()), (100, 19));
    state.tree.set_concurrency(101).unwrap();
    fill(&mut state, &mut pending, &mut running);
    assert_eq!((running.len(), pending.len()), (101, 18));

    // Exercise the real provider tool boundary and exact parent delivery.
    let worker = running.pop().unwrap();
    host.store.commit(state).unwrap();
    let mut call = |id, tool, args| {
        host.call(&worker.target, id, tool, args)
            .unwrap_or_else(|e| panic!("{}", e.1))
            .unwrap()
    };
    let evidence = call(
        "proof",
        "mx_record_evidence",
        json!({
            "summary":"Test report", "artifact":"One result", "limitations":"Controlled test"
        }),
    );
    let saved = call(
        "done",
        "mx_report_status",
        json!({
            "status":"done","text":"Finished","evidence_id":evidence["evidence_id"]
        }),
    );
    assert_eq!(saved["status"], "saved");
    let mut state = host.store.state().clone();
    assert!(state.chats[MAIN].queue.items().is_empty());
    state.tree.set_concurrency(1).unwrap();
    assert_eq!(state.tree.active_background(), 101);
    worker.finish(&mut state, Outcome::Completed);
    let reports = state.chats[MAIN].queue.items();
    assert_eq!(reports.len(), 1);
    assert!(
        reports[0]
            .text
            .contains(evidence["evidence_id"].as_str().unwrap())
    );
    while let Some(turn) = running.pop() {
        assert!(state.tree.next(&pending, now()).is_none());
        turn.finish(&mut state, Outcome::Completed);
    }
    fill(&mut state, &mut pending, &mut running);
    assert_eq!((running.len(), pending.len()), (1, 17));
    state.tree.set_concurrency(500).unwrap();
    fill(&mut state, &mut pending, &mut running);
    assert_eq!(running.len(), 18);
    assert!(pending.is_empty());
    for turn in running {
        turn.finish(&mut state, Outcome::Completed);
    }
    assert_eq!(state.tree.active(), 0);
    assert_eq!(state.chats[MAIN].queue.items(), reports);
    assert!(
        state
            .chats
            .values()
            .filter(|c| !c.agent.target.is_main())
            .all(|c| c.queue.items().is_empty() && c.agent.messages.len() == 2)
    );
}
