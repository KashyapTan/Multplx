//! A recycled route is evidence of a collision, never a delivery address.
use multplx_host::identity::{Action, Custody, Denied, ExecutionBinding, Launch, Lifetime};
use multplx_host::protocol::{Request, Target};
use std::io::{Read, Write};
use std::process::{Child, ChildStdout, Command, Stdio};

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
    let mut failed = a.target.clone();
    failed.session_id = None;
    for address in ["default:w1:p2", "default:w1:p3"] {
        // Negative control: an address-only lookup that once selected A
        // would now disclose B's conversation to a user opening A.
        let mut routes = std::collections::HashMap::from([(address, &failed)]);
        let stale_address = address.to_owned();
        assert_eq!(routes[stale_address.as_str()], &failed);
        routes.insert(address, &b.target);
        assert_eq!(routes[stale_address.as_str()], &b.target);
        assert_ne!(routes[stale_address.as_str()], &failed);
        let mut inputs = vec!["B's prior message"];
        let mut live = Custody::bind(b.clone(), &mut inputs);
        for op in [
            "open", "send", "stop", "cleanup", "retire", "resume", "archive",
        ] {
            let mut wire = serde_json::json!({"v":1,"id":"click","op":op,"target":failed});
            if op == "send" {
                wire["mode"] = "queue".into();
                wire["text"] = "A's draft".into();
                wire["attachments"] = serde_json::json!(["A-image"]);
            }
            let request = Request::decode(&serde_json::to_vec(&wire).unwrap()).unwrap();
            assert!(matches!(
                live.ticket(request.command.target().unwrap()),
                Err(Denied::Changed)
            ));
            wire["target"]["address"] = address.into();
            assert!(Request::decode(&serde_json::to_vec(&wire).unwrap()).is_err());
        }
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

#[test]
fn every_binding_field_is_checked_again_at_dispatch() {
    let mut b = execution("B", 8);
    b.target.turn_id = Some("active".into());
    let mut live = Custody::bind(b.clone(), ());
    let validated = live.ticket(&b.target).unwrap();
    let altered = [
        ("root_id", "another-root".into()),
        ("assignment_generation", 2.into()),
        ("workflow_revision", 2.into()),
        ("home_lease", "old-lease".into()),
        ("worktree_lease", "reallocated".into()),
        ("launch.token", "another-launch".into()),
        ("launch.guard.pid", 101.into()),
        ("launch.guard.birth", "G7".into()),
        ("launch.child.pid", 102.into()),
        ("launch.child.birth", "P7".into()),
        ("provider", "cursor".into()),
        ("account", "another-account".into()),
        ("target.home_id", "home-A".into()),
        ("target.owner_id", "owner-7".into()),
        ("target.epoch", 7.into()),
        ("target.conversation_id", "chat-A".into()),
        ("target.task_id", "another-task".into()),
        ("target.attempt_id", "B2".into()),
        ("target.generation", 2.into()),
        ("target.revision", 2.into()),
        ("target.execution_id", "E7".into()),
        ("target.session_id", "session-A".into()),
        ("target.turn_id", "replaced".into()),
    ];
    for (field, value) in altered {
        // Change exactly one fact under the handler after taking the ticket.
        let mut record = serde_json::to_value(&b).unwrap();
        *record
            .pointer_mut(&format!("/{}", field.replace('.', "/")))
            .unwrap() = value;
        let current: ExecutionBinding = serde_json::from_value(record).unwrap();
        for &action in ACTIONS {
            assert_eq!(
                live.dispatch(&validated, Some(&current), action, |_| panic!(
                    "crossed {field} on {action:?}"
                )),
                Err::<(), _>(Denied::Changed)
            );
        }
    }
    // Even a byte-identical serialized record cannot mint this old grant.
    let mut replacement = Custody::bind(b.clone(), ());
    assert_eq!(
        replacement.dispatch(&validated, Some(&b), Action::Attach, |_| panic!(
            "wrong pipe"
        )),
        Err::<(), _>(Denied::Changed)
    );
}

/// Use a disposable echo process to observe every byte independently. The
/// parent owns the process through Child. No shell, terminal or backend.
struct Peer(Child);

impl Peer {
    fn start(binding: &mut ExecutionBinding, home: &std::path::Path) -> (Self, ChildStdout) {
        let mut child = Command::new("/bin/cat")
            .env_clear()
            .current_dir(home)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        binding.launch.guard.pid = std::process::id();
        binding.launch.child.pid = child.id();
        let stdout = child.stdout.take().unwrap();
        (Self(child), stdout)
    }
    fn send(&mut self, text: &[u8]) {
        self.0.stdin.as_mut().unwrap().write_all(text).unwrap();
    }
    fn finish(&mut self) {
        // wait closes our private stdin. The process must exit normally.
        assert!(self.0.wait().unwrap().success());
    }
}

impl Drop for Peer {
    fn drop(&mut self) {
        let _ = self.0.wait();
    }
}

#[test]
fn swap_live_peers_after_click_before_effect() {
    for busy in [false, true] {
        let home_a = tempfile::tempdir().unwrap();
        let home_b = tempfile::tempdir().unwrap();
        let mut a = execution("A", 7);
        let mut b = execution("B", 8);
        a.target.turn_id = busy.then(|| "turn-A".into());
        b.target.turn_id = busy.then(|| "turn-B".into());
        let (peer_a, mut stdout_a) = Peer::start(&mut a, home_a.path());
        let mut old = Custody::bind(a.clone(), peer_a);
        let click = old.ticket(&a.target).unwrap();
        let mut delivered = Vec::new();
        // Block the click until the new owner has installed a different
        // process at the same logical slot. A is still alive at the swap.
        let (resume, waiting) = std::sync::mpsc::sync_channel::<Custody<Peer>>(0);
        let (peer_b, mut stdout_b) = Peer::start(&mut b, home_b.path());
        assert_ne!(a.launch.child.pid, b.launch.child.pid);
        let expected = b.clone();
        let pending = std::thread::spawn(move || {
            let mut slot = waiting.recv().unwrap();
            let mut trace = vec![];
            for &action in ACTIONS {
                let result = slot.dispatch(&click, Some(&expected), action, |peer| {
                    peer.send(b"crossed input");
                    "B private transcript"
                });
                trace.push((action, result));
            }
            (slot, trace)
        });
        old.fence();
        let new = Custody::bind(b.clone(), peer_b);
        resume.send(new).unwrap();
        let (mut live, trace) = pending.join().unwrap();
        for (action, result) in trace {
            assert_eq!(result, Err(Denied::Changed), "{action:?}");
        }
        let authorized = live.ticket(&b.target).unwrap();
        live.dispatch(&authorized, Some(&b), Action::Observe, |peer| {
            assert!(peer.0.try_wait().unwrap().is_none());
        })
        .unwrap();
        let idle = if busy {
            live.dispatch(&authorized, Some(&b), Action::Interrupt, |peer| {
                peer.send(b"interrupt B\n")
            })
            .unwrap();
            let idle = live.observe_turn(&authorized, &b, None).unwrap();
            b.target.turn_id = None;
            idle
        } else {
            authorized
        };
        live.dispatch(&idle, Some(&b), Action::Send, |peer| peer.send(b"B only\n"))
            .unwrap();
        live.dispatch(&idle, Some(&b), Action::Stop, Peer::finish)
            .unwrap();
        stdout_b.read_to_end(&mut delivered).unwrap();
        let expected = if busy {
            "interrupt B\nB only\n"
        } else {
            "B only\n"
        };
        assert_eq!(delivered, expected.as_bytes());
        drop(old);
        assert_eq!(stdout_a.read_to_end(&mut Vec::new()).unwrap(), 0);
    }
}
