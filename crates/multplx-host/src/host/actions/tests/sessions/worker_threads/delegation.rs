//! Independent chats share a workspace view and scheduler. Their children
//! must keep separate authority, notices, provider contexts and reservations.
use super::*;

fn begin(host: &mut Host, main: &Target, project: Option<&str>) -> Target {
    apply(host, &thread("mine", main, project));
    let worker = host.snapshot().agents.remove(1).target;
    apply(host, &send("user", &worker, "Private work"));
    start(host, worker)
}

#[test]
fn nested_assignments_relay_and_transfer_only_within_the_initiating_thread() {
    let (_tmp, mut host, main) = fixture();
    let worker = begin(&mut host, &main, None);
    let worker = settle(&mut host, &worker);
    apply(&mut host, &thread("other", &main, None));
    let sibling = host.snapshot().agents.remove(2).target;
    let ordinary = delegate(&mut host, &main);
    let mut tree = host.store.state().tree.clone();
    let item = tree.item(&ordinary).unwrap().unwrap().clone();
    let mut nested = item.clone();
    nested.role = "sub-orchestrator".into();
    nested.id = "parent".into();
    let parent = tree
        .batch(&worker, "nested", &[nested], now())
        .unwrap()
        .remove(0);
    let mut outside = item.clone();
    outside.project_id = Some("outside".into());
    assert!(
        tree.batch(&parent, "unassigned-project", &[outside], now())
            .is_err()
    );
    let leaf = tree
        .batch(&parent, "leaf", &[item], now())
        .unwrap()
        .remove(0);
    assert!(tree.quiescent(&worker).is_err());
    assert_eq!(
        tree.task(&leaf).unwrap().unwrap().root_id.as_deref(),
        Some(worker.lease_id())
    );
    assert_eq!(
        tree.children(&main).unwrap(),
        std::slice::from_ref(&ordinary)
    );
    for outsider in [&main, &sibling, &ordinary] {
        assert!(tree.same_session(&leaf, outsider));
        assert!(!tree.same_authority(&leaf, outsider));
        assert!(tree.replace(&leaf, outsider, "move", true).is_err());
    }
    assert!(tree.schedule(&leaf, 0, &[ordinary]).is_err());
    let mut transferred = tree.clone();
    let moved = transferred.replace(&leaf, &worker, "move", true).unwrap();
    assert_eq!(transferred.parent(&moved).unwrap(), Some(&worker));
    assert!(transferred.same_authority(&moved, &parent));

    tree.ask(&leaf, "choice", "Which sample?").unwrap();
    let notices = tree.handoff_notices(&leaf, "handoff", "Ready").unwrap();
    assert_eq!(notices.len(), 2);
    for ((to, message), expected) in notices.iter().zip([&parent, &worker]) {
        assert_eq!(to, expected);
        let pending = || [(message.id.as_str(), message)].into();
        assert!(tree.verified_notices(to, pending()));
        assert!(!tree.verified_notices(&main, pending()));
        assert!(!tree.verified_notices(&sibling, pending()));
    }
    let facts: Vec<_> = tree.facts().filter(|f| f.origin == leaf).collect();
    assert_eq!(facts.len(), 2);
    for fact in facts {
        assert_eq!(fact.envelope.recipient, parent.conversation_id);
        assert_eq!(
            fact.hops
                .iter()
                .map(|h| h.home.as_str())
                .collect::<Vec<_>>(),
            [parent.lease_id(), worker.lease_id()]
        );
    }
    assert_eq!(
        tree.handoff_notices(&parent, "direct", "Done")
            .unwrap()
            .len(),
        1
    );
}

#[test]
fn one_background_slot_passes_between_worker_and_child_and_archive_waits_for_settlement() {
    let (_tmp, mut host, main) = fixture();
    let mut state = host.store.state().clone();
    state.tree.set_concurrency(1).unwrap();
    host.store.commit(state).unwrap();
    let worker = begin(&mut host, &main, None);
    let child = delegate(&mut host, &worker);
    assert!(
        !host
            .store
            .state()
            .tree
            .clone()
            .admit(&child, now())
            .unwrap()
    );
    let idle = settle(&mut host, &worker);
    let mut tree = host.store.state().tree.clone();
    assert!(tree.admit(&child, now()).unwrap());
    assert!(!tree.admit(&idle, now()).unwrap());
    tree.release(&child).unwrap();
    assert!(tree.admit(&idle, now()).unwrap());

    let archive = request(
        "archive",
        Command::Archive {
            target: idle.clone(),
        },
    );
    assert!(host.handle(&archive).is_err());
    assert!(
        !host
            .snapshot()
            .agents
            .iter()
            .find(|a| a.target == idle)
            .unwrap()
            .can_archive
    );
    apply(
        &mut host,
        &request("cancel", Command::Cancel { target: child }),
    );
    apply(&mut host, &archive);
    assert!(
        host.store.state().chats[&idle.conversation_id]
            .agent
            .archived
    );
    assert!(host.store.state().chats[MAIN].queue.items().is_empty());
}

#[test]
fn child_report_survives_switch_and_restart_without_becoming_a_main_wake() {
    let (tmp, mut host, main) = fixture();
    let worker = begin(&mut host, &main, None);
    let child = delegate(&mut host, &worker);
    assert_ne!(
        host.scratch(&child).unwrap(),
        host.scratch(&worker).unwrap()
    );
    assert_eq!(
        host.store
            .home_lease(child.lease_id())
            .unwrap()
            .home
            .parent
            .as_deref(),
        Some(worker.lease_id())
    );
    let visible = call(&mut host, &main, "inspect", "mx_inspect", json!({}));
    assert!(!visible.to_string().contains(&child.conversation_id));
    let idle = settle(&mut host, &worker);
    let main = settle(&mut host, &main);
    apply(&mut host, &create("elsewhere", &main));
    reports::complete(&mut host, "read", "Private result");
    assert!(host.snapshot().evidence.is_empty());
    let state = host.store.state();
    let completed = &state.chats[&child.conversation_id].agent.target;
    let thread = completed.session_id.as_deref().unwrap();
    assert!(state.thread_in_other_session(&main, "codex", thread));
    assert!(state.thread_in_other_session(&idle, "codex", thread));
    assert!(!state.thread_in_other_session(completed, "codex", thread));
    assert!(state.chats[MAIN].queue.items().is_empty());
    assert_eq!(state.chats[&idle.conversation_id].queue.items().len(), 1);
    for field in ["root_id", "parent_home"] {
        let mut value = serde_json::to_value(state).unwrap();
        value["tree"]["nodes"][&child.conversation_id]["assignment"]["task"][field] =
            json!(main.lease_id());
        let tampered: State = serde_json::from_value(value).unwrap();
        assert!(tampered.validate_sessions().is_err());
    }
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("again", Command::Hello));
    let other = current(&host);
    apply(&mut host, &select("back", &other, MAIN));
    let snapshot = host.snapshot();
    assert_eq!(snapshot.evidence.len(), 1);
    assert!(snapshot.agents[0].queue.is_empty());
    let agent = |id: &str| {
        snapshot
            .agents
            .iter()
            .find(|a| a.target.conversation_id == id)
            .unwrap()
    };
    let parent = agent(&idle.conversation_id);
    assert_eq!(parent.queue.len(), 1);
    assert!(parent.parent_id.is_none() && !parent.can_archive);
    let restored = agent(&child.conversation_id);
    assert_eq!(
        restored.parent_id.as_deref(),
        Some(idle.conversation_id.as_str())
    );
    assert_eq!(
        host.store.state().tree.parent(&restored.target).unwrap(),
        Some(&parent.target)
    );
}

#[test]
fn project_delegation_allocates_distinct_worker_and_child_checkouts() {
    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "repo");
    let worker = begin(&mut host, &main, Some(&project));
    let mut state = host.store.state().clone();
    let root = state.projects.prepare(&worker).unwrap().unwrap();
    host.store.commit(state).unwrap();
    call(
        &mut host,
        &worker,
        "delegate",
        "mx_delegate",
        json!({
           "items":[{"id":"read","name":"Read","role":"researcher","text":"Inspect files","project_id":project}]
        }),
    );
    let mut state = host.store.state().clone();
    let child = state.tree.children(&worker).unwrap().remove(0);
    let lease = state.projects.prepare(&child).unwrap().unwrap();
    assert_eq!(lease.project_id, project);
    assert_ne!(root.path, lease.path);
    assert_ne!(root.branch, lease.branch);
    assert_ne!(root.lease, lease.lease);
    state.validate_sessions().unwrap();
}
