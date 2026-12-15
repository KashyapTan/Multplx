//! Two real child peers. Rotate one logical route between validation and
//! action. The stale caller can neither read pending B data nor signal B.

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use multplx_host::identity::{Action, Custody, Denied, ExecutionBinding};
use multplx_host::owner::Guard;

fn worker(home: &str, same_tick: bool) -> (ExecutionBinding, Custody<Guard>) {
    let mut command = Command::new("/bin/cat");
    command.env_clear().current_dir("/");
    let mut guard =
        Guard::spawn_with(Path::new(env!("CARGO_BIN_EXE_multplx-host")), command).unwrap();
    let p = guard.proof();
    let mut binding: ExecutionBinding = serde_json::from_value(serde_json::json!({
        "target":{
            "home_id":home,"owner_id":"one-host","epoch":8,"conversation_id":home,
            "task_id":"same","attempt_id":"a1","generation":1,"revision":1,
            "execution_id":p.launch_id,"session_id":"recycled-route"
        },
        "root_id":"root","assignment_generation":1,"home_lease":home,
        "launch":{"token":p.launch_id,"guard":{"pid":p.guard_pid,"birth":p.guard_lifetime},
                "child":{"pid":p.child_pid,"birth":p.child_lifetime}},
        "provider":"controlled","account":"test"
    }))
    .unwrap();
    // Linux uses start ticks, device and inode. Two launches of each
    // executable can share a marker. Simulate that in the binding only;
    // the guard still checks the real kernel evidence for each child.
    if same_tick {
        binding.launch.child.birth = "launch-executable-v1=linux:210:1:41".into();
        binding.launch.guard.birth = "launch-executable-v1=linux:210:1:42".into();
    }
    guard.ready().unwrap();
    (binding.clone(), Custody::bind(binding, guard))
}

#[test]
fn reused_addresses_and_pid_do_not_redirect_effects() {
    exercise_route_swap(false);
}

#[test]
fn same_tick_peers_require_their_own_ticket_and_launch_token() {
    exercise_route_swap(true);
}

fn exercise_route_swap(same_tick: bool) {
    let (a, mut old) = worker("A", same_tick);
    let (b, mut live) = worker("B", same_tick);
    let grant_a = old.ticket(&a.target).unwrap();
    let grant_b = live.ticket(&b.target).unwrap();

    // Validation completed above. Swap the selected route before dispatch.
    assert_ne!(a.launch.token, b.launch.token);
    if same_tick {
        assert_eq!(a.launch.child.birth, b.launch.child.birth);
        assert_eq!(a.launch.guard.birth, b.launch.guard.birth);
    }

    // Never borrow A's marker to model PID reuse. It may be identical
    // to B's, leaving an authorized request with no stale field at all.
    let mut reused = b.clone();
    reused.launch.child.birth = "launch-executable-v1=linux:209:1:41".into();
    assert_eq!(reused.launch.child.pid, b.launch.child.pid);
    assert_ne!(reused, b);
    let mut reused_guard = b.clone();
    reused_guard.launch.guard.birth = "launch-executable-v1=linux:209:1:42".into();
    assert_eq!(reused_guard.launch.guard.pid, b.launch.guard.pid);
    assert_ne!(reused_guard, b);

    let mut other_child = b.clone();
    other_child.launch.child.pid = a.launch.child.pid;
    assert_ne!(other_child, b);
    let mut other_guard = b.clone();
    other_guard.launch.guard.pid = a.launch.guard.pid;
    assert_ne!(other_guard, b);

    // Even matching PIDs and births cannot substitute for B's launch
    // token, and copying the entire record cannot recreate its ticket.
    let mut stale_launch = b.clone();
    stale_launch.launch.token.clone_from(&a.launch.token);
    assert_ne!(stale_launch, b);
    let copied_ticket = Custody::bind(b.clone(), ()).ticket(&b.target).unwrap();
    live.dispatch(&grant_b, Some(&b), Action::Send, |peer| {
        peer.send(b"B private")
    })
    .unwrap()
    .unwrap();
    for action in [
        Action::Attach,
        Action::Observe,
        Action::Send,
        Action::Respond,
        Action::Interrupt,
        Action::Stop,
        Action::Cleanup,
        Action::Retire,
        Action::Replace,
    ] {
        for (case, ticket, current) in [
            ("old route", &grant_a, &a),
            ("old ticket", &grant_a, &b),
            ("child birth", &grant_b, &reused),
            ("guard birth", &grant_b, &reused_guard),
            ("child PID", &grant_b, &other_child),
            ("guard PID", &grant_b, &other_guard),
            ("launch token", &grant_b, &stale_launch),
            ("copied record", &copied_ticket, &b),
        ] {
            assert_eq!(
                live.dispatch(ticket, Some(current), action, |_| panic!(
                    "{case} allowed {action:?} on live worker (same_tick={same_tick})"
                )),
                Err::<(), _>(Denied::Changed),
                "{case} did not reject {action:?} as stale (same_tick={same_tick})"
            );
        }
    }
    let exit_a = old
        .dispatch(&grant_a, Some(&a), Action::Stop, Guard::stop)
        .unwrap()
        .unwrap();
    assert_eq!(exit_a.process.launch_id, a.launch.token);
    assert!(old.ticket(&a.target).is_err());

    let observe = |peer: &mut Guard| peer.recv(Duration::from_secs(1));
    assert_eq!(
        live.dispatch(&grant_b, Some(&b), Action::Observe, observe)
            .unwrap()
            .unwrap()
            .unwrap(),
        b"B private"
    );
    live.dispatch(&grant_b, Some(&b), Action::Send, |peer| {
        peer.send(b"B survives")
    })
    .unwrap()
    .unwrap();
    assert_eq!(
        live.dispatch(&grant_b, Some(&b), Action::Observe, observe)
            .unwrap()
            .unwrap()
            .unwrap(),
        b"B survives"
    );
    let empty = live
        .dispatch(&grant_b, Some(&b), Action::Observe, |peer| {
            peer.recv(Duration::from_millis(20))
        })
        .unwrap()
        .unwrap();
    assert_eq!(empty, None);
    let exit_b = live
        .dispatch(&grant_b, Some(&b), Action::Stop, Guard::stop)
        .unwrap()
        .unwrap();
    assert_eq!(exit_b.process.launch_id, b.launch.token);
    assert_eq!(exit_b.code, Some(0));
}
