//! Two real child peers. Rotate one logical route between validation and
//! action. The stale caller can neither read pending B data nor signal B.

use std::path::Path;
use std::process::Command;
use std::time::Duration;

use multplx_host::identity::{Action, Custody, Denied, ExecutionBinding};
use multplx_host::owner::Guard;

fn worker(home: &str) -> (ExecutionBinding, Custody<Guard>) {
    let mut command = Command::new("/bin/cat");
    command.env_clear().current_dir("/");
    let mut guard =
        Guard::spawn_with(Path::new(env!("CARGO_BIN_EXE_multplx-host")), command).unwrap();
    let p = guard.proof();
    let binding: ExecutionBinding = serde_json::from_value(serde_json::json!({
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
    guard.ready().unwrap();
    (binding.clone(), Custody::bind(binding, guard))
}

#[test]
fn reused_addresses_and_pid_do_not_redirect_effects() {
    let (a, mut old) = worker("A");
    let (b, mut live) = worker("B");
    let grant_a = old.ticket(&a.target).unwrap();
    let grant_b = live.ticket(&b.target).unwrap();

    // Validation completed above. Swap the selected route before dispatch.
    assert_ne!(a.launch.token, b.launch.token);
    let mut reused = b.clone();
    reused.launch.child.birth = a.launch.child.birth.clone();
    assert_eq!(reused.launch.child.pid, b.launch.child.pid);
    let mut reused_guard = b.clone();
    reused_guard.launch.guard.birth = a.launch.guard.birth.clone();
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
        for (ticket, current) in [
            (&grant_a, &a),
            (&grant_a, &b),
            (&grant_b, &reused),
            (&grant_b, &reused_guard),
        ] {
            assert_eq!(
                live.dispatch(ticket, Some(current), action, |_| panic!(
                    "stale effect reached live worker"
                )),
                Err::<(), _>(Denied::Changed)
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
