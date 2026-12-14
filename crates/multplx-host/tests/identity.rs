//! A recycled route is evidence of a collision, never a delivery address.
use multplx_host::identity::{Action, Custody, Denied, ExecutionBinding, Launch, Lifetime};
use multplx_host::protocol::Target;

fn execution(name: &str, epoch: u64) -> ExecutionBinding {
    ExecutionBinding {
        target: Target {
            home_id: format!("home-{name}"),
            owner_id: format!("owner-{epoch}"),
            epoch,
            conversation_id: format!("chat-{name}"),
            task_id: "same-task".into(),
            attempt_id: format!("{name}1"),
            generation: 1,
            revision: 1,
            execution_id: format!("E{epoch}"),
            session_id: Some(format!("session-{name}")),
            turn_id: None,
        },
        root_id: "root".into(),
        assignment_generation: 1,
        workflow_revision: None,
        home_lease: format!("home-lease-{name}"),
        worktree_lease: Some(format!("tree-{name}")),
        launch: Launch {
            token: format!("launch-{name}"),
            guard: Lifetime {
                pid: 419,
                birth: format!("G{epoch}"),
            },
            child: Lifetime {
                pid: 420,
                birth: format!("P{epoch}"),
            },
        },
        provider: "codex".into(),
        account: "fixture".into(),
    }
}

const ACTIONS: &[Action] = &[
    Action::Send,
    Action::Attach,
    Action::Interrupt,
    Action::Stop,
    Action::Observe,
    Action::Respond,
    Action::Cleanup,
    Action::Retire,
    Action::Replace,
];

#[test]
fn recycled_route_never_authorizes_the_new_occupant() {
    let a = execution("A", 7);
    let b = execution("B", 8);
    // A click already accepted for validation before the simulated restart.
    let old = Custody::bind(a.clone(), ());
    let click = old.ticket(&a.target).unwrap();
    drop(old);
    for address in ["default:w1:p2", "default:w1:p3"] {
        // Negative control: an unsafe address-only resolver selects B.
        let routes = std::collections::HashMap::from([(address, &b.target)]);
        assert_eq!(routes[address], &b.target);
        assert_ne!(routes[address], &a.target);
        let mut inputs = vec!["B's prior message"];
        let mut live = Custody::bind(b.clone(), &mut inputs);
        assert!(matches!(live.ticket(&a.target), Err(Denied::Changed)));
        for &action in ACTIONS {
            let result = live.dispatch(&click, Some(&b), action, |peer| peer.push("from A"));
            assert_eq!(result, Err(Denied::Changed), "{action:?}");
        }
        let correct = live.ticket(&b.target).unwrap();
        live.dispatch(&correct, Some(&b), Action::Send, |peer| peer.push("from B"))
            .unwrap();
        assert_eq!(inputs, ["B's prior message", "from B"]);
    }
}
