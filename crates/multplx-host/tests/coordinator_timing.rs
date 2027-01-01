//! Real awake clock and durable publication with synthetic authenticated peers.
#![cfg(any(target_os = "macos", target_os = "linux"))]

use multplx_host::{
    coordinator::timing::Timing,
    protocol::{BatchItem, Target},
    store::{Domain, Home, Lease, Store, StoreError},
};
use serde::{Deserialize, Serialize};
use std::time::Duration;

fn worker() -> Target {
    Target {
        home_id: "sub-home".into(),
        owner_id: "owner".into(),
        epoch: 1,
        conversation_id: "chat".into(),
        task_id: "wait".into(),
        attempt_id: "attempt".into(),
        generation: 1,
        revision: 1,
        execution_id: "execution".into(),
        session_id: Some("session".into()),
        turn_id: Some("turn".into()),
    }
}

fn item() -> BatchItem {
    BatchItem {
        id: "wait".into(),
        name: "Reader".into(),
        role: "researcher".into(),
        text: "Wait one second.".into(),
        provider: "codex".into(),
        model: "controlled".into(),
        project_id: None,
        hold_seconds: 1,
    }
}

#[derive(Clone, Serialize, Deserialize)]
struct Fixture {
    root: String,
    worker: Target,
    timing: Timing,
    inbox: Vec<String>,
}

impl Fixture {
    fn new(lease: &Lease) -> Self {
        Self {
            root: lease.root_id.clone(),
            worker: Target {
                owner_id: lease.owner_id.clone(),
                epoch: lease.epoch,
                ..worker()
            },
            timing: Timing::default(),
            inbox: Vec::new(),
        }
    }

    fn recover(&mut self, lease: &Lease) {
        let previous = self.worker.clone();
        self.worker.owner_id.clone_from(&lease.owner_id);
        self.worker.epoch = lease.epoch;
        assert!(self.timing.recover(&previous, &self.worker));
        assert!(!self.timing.active(&previous));
        assert!(!self.timing.cancel(&previous));
        assert!(self.timing.complete(&previous).is_err());
    }
}

impl Domain for Fixture {
    fn homes(&self) -> Vec<Home> {
        vec![
            Home {
                id: self.root.clone(),
                parent: None,
                generation: 1,
            },
            Home {
                id: self.worker.home_id.clone(),
                parent: Some(self.root.clone()),
                generation: 1,
            },
        ]
    }
}

#[test]
fn real_clock_owner_restarts_and_lost_publication_do_not_duplicate_delivery() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("host");
    let open = || Store::open(&home, Fixture::new).unwrap();
    let mut store = open();
    let mut state = store.state().clone();
    let request = ("mx_start_hold", item());
    state.timing.arm(&state.worker, &item(), "arm").unwrap();
    assert!(state.timing.turn_ended(&state.worker));
    assert!(!state.timing.turn_ended(&state.worker));
    state.worker.turn_id = None;
    let receipt = store
        .accept("arm", &request, state, "saved", "armed")
        .unwrap();
    drop(store);

    let mut store = open();
    assert_eq!(store.lookup("arm", &request).unwrap(), Some(receipt));
    assert!(matches!(
        store.lookup("arm", &"different"),
        Err(StoreError::Conflict)
    ));
    let mut state = store.state().clone();
    state.recover(store.lease());
    assert!(state.timing.active(&state.worker));
    // Real time only in this integration case. The deterministic tests also
    // cover the exact deadline boundary and suspend without sleeping.
    std::thread::sleep(Duration::from_millis(1010));
    assert!(state.timing.tick());
    store.commit(state).unwrap();
    let mut lost = store.state().clone();
    let first = lost.timing.complete(&lost.worker).unwrap();
    assert!(!first.interrupted);
    drop(store); // Simulate loss before committing report + parent inbox.

    let mut store = open();
    let mut state = store.state().clone();
    state.recover(store.lease());
    assert!(!state.timing.tick());
    assert_eq!(state.timing.pending(), ["chat"]);
    let completion = state.timing.complete(&state.worker).unwrap();
    assert_eq!(completion.id, first.id);
    assert!(completion.summary.contains("elapsed time only"));
    assert!(first.summary.contains("elapsed time only"));
    let receipt: serde_json::Value = serde_json::from_str(&completion.artifact).unwrap();
    assert_eq!(receipt["source"], "runtime");
    assert_eq!(receipt["sleep_policy"], "pause");
    assert!(receipt["arm"]["start"]["precision_ns"].as_u64().unwrap() > 0);
    assert_eq!(
        receipt["arm"]["start"]["boot_id"],
        receipt["fired"]["boot_id"]
    );
    assert!(receipt["hold_elapsed_ns"].as_u64().unwrap() >= 1_000_000_000);
    assert!(receipt["turn_ended"].is_object());
    assert!(completion.artifact.len() < 65_536);
    let parent = Target {
        home_id: state.root.clone(),
        conversation_id: "main".into(),
        task_id: "main".into(),
        ..state.worker.clone()
    };
    state.inbox.push(completion.id.clone());
    assert!(
        !state
            .timing
            .parent_received(&state.worker, "wrong", &parent)
    );
    assert!(
        !state
            .timing
            .parent_received(&state.worker, &completion.id, &state.worker)
    );
    assert!(
        state
            .timing
            .parent_received(&state.worker, &completion.id, &parent)
    );
    assert!(
        !state
            .timing
            .parent_received(&state.worker, &completion.id, &parent)
    );
    store.commit(state).unwrap();
    drop(store);

    let store = open();
    let mut state = store.state().clone();
    state.recover(store.lease());
    assert_eq!(state.inbox, [completion.id]);
    assert!(state.timing.pending().is_empty());
    assert!(state.timing.complete(&state.worker).is_err());
    assert!(!state.timing.tick());
    assert!(!state.timing.active(&state.worker));
}

#[test]
fn only_bounded_current_researcher_arms_are_accepted() {
    let mut timing = Timing::default();
    let target = worker();
    for invalid in [
        BatchItem {
            hold_seconds: 0,
            ..item()
        },
        BatchItem {
            hold_seconds: 86401,
            ..item()
        },
        BatchItem {
            role: "reviewer".into(),
            ..item()
        },
        BatchItem {
            id: "other".into(),
            ..item()
        },
    ] {
        assert!(timing.arm(&target, &invalid, "arm").is_err());
    }
    assert!(timing.arm(&target, &item(), "").is_err());
    assert!(
        timing
            .arm(
                &Target {
                    turn_id: None,
                    ..worker()
                },
                &item(),
                "arm"
            )
            .is_err()
    );
    assert!(
        timing
            .arm(
                &Target {
                    session_id: None,
                    ..worker()
                },
                &item(),
                "arm"
            )
            .is_err()
    );
    assert!(
        timing
            .arm(
                &Target {
                    revision: 0,
                    ..worker()
                },
                &item(),
                "arm"
            )
            .is_err()
    );
    timing.arm(&target, &item(), "arm").unwrap();
    timing.arm(&target, &item(), "arm").unwrap();
    assert!(timing.arm(&target, &item(), "another").is_err());
    assert!(
        timing
            .arm(
                &target,
                &BatchItem {
                    hold_seconds: 2,
                    ..item()
                },
                "arm"
            )
            .is_err()
    );
    assert!(!timing.parent_received(&target, "arm", &target));
}

#[test]
fn exact_recipient_fencing_and_independent_siblings() {
    let mut timers = Timing::default();
    let current = worker();
    timers.arm(&current, &item(), "first").unwrap();
    let sibling = Target {
        home_id: "sibling".into(),
        conversation_id: "other".into(),
        ..worker()
    };
    timers.arm(&sibling, &item(), "second").unwrap();
    for stale in [
        Target {
            home_id: "sibling".into(),
            ..worker()
        },
        Target {
            owner_id: "wrong".into(),
            ..worker()
        },
        Target {
            epoch: 2,
            ..worker()
        },
        Target {
            conversation_id: "other".into(),
            ..worker()
        },
        Target {
            task_id: "other".into(),
            ..worker()
        },
        Target {
            attempt_id: "other".into(),
            ..worker()
        },
        Target {
            generation: 2,
            ..worker()
        },
        Target {
            revision: 2,
            ..worker()
        },
        Target {
            execution_id: "other".into(),
            ..worker()
        },
        Target {
            session_id: Some("other".into()),
            ..worker()
        },
        Target {
            turn_id: Some("other".into()),
            ..worker()
        },
    ] {
        assert!(!timers.active(&stale));
        assert!(!timers.turn_ended(&stale));
        assert!(!timers.cancel(&stale));
        assert!(!timers.recover(&current, &stale));
        assert!(!timers.recover(&stale, &current));
    }
    assert!(timers.cancel(&current));
    assert!(timers.arm(&current, &item(), "first").is_err());
    let revised = Target {
        revision: 2,
        ..worker()
    };
    timers.arm(&revised, &item(), "revised").unwrap();
    assert!(!timers.cancel(&current));
    assert!(timers.active(&revised));
    assert!(timers.active(&sibling));
}

#[test]
fn five_project_free_assignments_release_turn_capacity_and_report_once() {
    use multplx_host::coordinator::{Tree, evidence::Ledger};
    use multplx_host::projects::Projects;
    use multplx_host::queue::{Mode, QueueCommand, QueueState};

    let home = tempfile::tempdir().unwrap();
    let root = Target {
        home_id: "root".into(),
        conversation_id: "main".into(),
        task_id: "main".into(),
        turn_id: None,
        ..worker()
    };
    let mut tree = Tree::new(&root, 2, 1);
    let mut projects = Projects::default();
    let mut ledger = Ledger::default();
    let mut timing = Timing::default();
    let mut inbox = QueueState::new(&root.conversation_id);
    let items: Vec<_> = ["codex", "codex", "codex", "claude", "cursor"]
        .into_iter()
        .enumerate()
        .map(|(i, provider)| BatchItem {
            id: format!("worker-{i}"),
            provider: provider.into(),
            ..item()
        })
        .collect();
    let mut actors = tree.batch(&root, "batch", &items, 1).unwrap();
    assert_eq!(actors, tree.batch(&root, "batch", &items, 2).unwrap());
    for (actor, assignment) in actors.iter_mut().zip(&items) {
        projects.bind(home.path(), actor, assignment).unwrap();
        assert!(projects.prepare(actor).unwrap().is_none());
        assert!(tree.admit(actor, 3).unwrap());
        assert!(!timing.active(actor));
        actor.execution_id = format!("exec-{}", assignment.id);
        actor.session_id = Some(format!("session-{}", assignment.id));
        actor.turn_id = Some(format!("turn-{}", assignment.id));
        tree.update_target(actor).unwrap();
        let accepted = tree.item(actor).unwrap().unwrap();
        timing.arm(actor, accepted, &assignment.id).unwrap();
        assert!(tree.report(actor, "forged", "done", "ready", None).is_err());
        assert!(timing.turn_ended(actor));
        tree.release(actor).unwrap();
        actor.turn_id = None;
        tree.update_target(actor).unwrap();
        assert!(timing.active(actor));
    }
    assert_eq!(tree.active(), 0);
    std::thread::sleep(Duration::from_millis(1010));
    assert!(timing.tick());
    assert_eq!(timing.pending().len(), 5);
    for actor in &actors {
        let result = timing.complete(actor).unwrap();
        let evidence = ledger
            .record_hold(
                &tree,
                &projects,
                actor,
                &result.id,
                &result.summary,
                &result.artifact,
            )
            .unwrap();
        let eid = evidence.id.clone();
        tree.record(actor, evidence).unwrap();
        let message = tree
            .finish_hold(actor, &result.id, &result.summary, &eid)
            .unwrap()
            .unwrap();
        let parent = tree.parent(actor).unwrap().unwrap();
        assert_eq!(parent, &root);
        inbox
            .apply(
                &result.id,
                QueueCommand::Send {
                    message,
                    mode: Mode::Queue,
                    expected_turn: None,
                },
            )
            .unwrap();
        assert!(timing.parent_received(actor, &result.id, parent));
        ledger.verify_completion(&tree, &projects, actor).unwrap();
        assert!(timing.complete(actor).is_err());
    }
    assert_eq!(inbox.items().len(), 5);
    assert_eq!(tree.evidence().len(), 5);
    assert!(timing.pending().is_empty());
}
