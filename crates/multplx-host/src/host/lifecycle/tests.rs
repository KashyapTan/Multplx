use super::*;
use crate::owner::{ExitProof, ProcessProof};
use std::fs;
use std::os::unix::fs::PermissionsExt;
use tempfile::TempDir;

fn request(id: &str, command: Command) -> Request {
    Request {
        v: VERSION,
        id: id.into(),
        command,
    }
}

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("Workspace")).unwrap();
    assert!(host.handle(&request("connect", Command::Hello)).is_ok());
    host
}

fn item(id: &str, role: &str) -> BatchItem {
    BatchItem {
        id: id.into(),
        role: role.into(),
        name: id.into(),
        text: "Review docs".into(),
        project_id: None,
        provider: "fixture".into(),
        model: "test".into(),
        hold_seconds: 0,
    }
}

fn fixture() -> (TempDir, Host, Target, Target) {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let targets = state
        .batch(
            &host.home,
            &main,
            "batch",
            &[item("writer", "researcher"), item("lead", "coordinator")],
        )
        .unwrap();
    let mut child = targets[0].clone();
    let parent = targets[1].clone();
    // Simulate settled assignments, without launching a provider.
    for target in &targets {
        let queue = &mut state.chat(target).unwrap().queue;
        let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
            panic!()
        };
        for event in [
            TurnEvent::Started {
                provider_turn_id: "turn".into(),
            },
            TurnEvent::Terminal {
                outcome: Outcome::Completed,
            },
            TurnEvent::Verified {
                provider_turn_id: "turn".into(),
                outcome: Outcome::Completed,
            },
        ] {
            queue.observe(&turn_id, event).unwrap();
        }
    }
    state.providers.insert(
        "fixture".into(),
        setup::Account {
            identity: "verified".into(),
            digest: "fixture".into(),
            ..Default::default()
        },
    );
    let chat = state.chat(&child).unwrap();
    child.session_id = Some("saved-thread".into());
    child.execution_id = "run-1".into();
    chat.agent.target = child.clone();
    chat.account = Some("verified".into());
    chat.agent.messages.push(Message {
        timestamp_ms: None,
        actual_model: None,
        id: "m".into(),
        role: "assistant".into(),
        text: "Draft".into(),
        status: "completed".into(),
        attachments: vec![],
    });
    chat.exits.insert(
        child.execution_id.clone(),
        ExitProof {
            process: ProcessProof {
                guard_pid: 100,
                child_pid: 101,
                guard_lifetime: "g".into(),
                child_lifetime: "c".into(),
                launch_id: "proof".into(),
                executable: "/fixture".into(),
                group: 100,
                session: 100,
            },
            code: Some(0),
            signal: None,
            escalated: false,
            output_closed: true,
        },
    );
    state.tree.update_target(&child).unwrap();
    host.store.commit(state).unwrap();
    (tmp, host, child, parent)
}

#[test]
fn end_pauses_only_the_selected_chat_and_reopens_the_same_thread() {
    let (tmp, mut host, child, parent) = fixture();
    let end = request(
        "end",
        Command::EndSession {
            target: child.clone(),
        },
    );
    host.handle(&end).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&end).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    assert!(
        host.handle(&request(
            "stale",
            Command::Stop {
                target: child.clone()
            }
        ))
        .is_err()
    );
    assert!(host.runs.is_empty());
    drop(host);
    let mut host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    let current = chat.agent.target.clone();
    assert_eq!(child.session_id, current.session_id);
    assert_eq!(chat.agent.messages[0].text, "Draft");
    assert!(chat.queue.paused());
    assert!(
        !host.store.state().chats[&parent.conversation_id]
            .queue
            .paused()
    );
    assert!(
        host.handle(&request(
            "resume",
            Command::Resume {
                target: current,
                account: None
            }
        ))
        .is_ok()
    );
    assert!(host.runs.is_empty());
}

#[test]
fn transfer_rotates_the_attempt_and_lease_without_dispatch_or_history_loss() {
    let (tmp, mut host, child, parent) = fixture();
    let lease = host.store.home_lease(&child.home_id).unwrap().clone();
    let req = request(
        "move",
        Command::Transfer {
            target: child.clone(),
            parent: parent.clone(),
        },
    );
    host.handle(&req).unwrap_or_else(|e| panic!("{}", e.1));
    let cursor = host.store.cursor();
    assert!(host.handle(&req).is_ok());
    assert_eq!(host.store.cursor(), cursor);
    let state = host.store.state();
    let current = &state.chats[&child.conversation_id].agent.target;
    assert_ne!(child.attempt_id, current.attempt_id);
    assert_eq!(child.generation + 1, current.generation);
    assert!(current.session_id.is_none());
    assert_eq!(state.tree.parent(current).unwrap(), Some(&parent));
    assert_eq!(
        state
            .tree
            .task(current)
            .unwrap()
            .unwrap()
            .retained_executions[0]
            .runtime
            .session_id,
        child.session_id
    );
    assert!(state.projects.checkout(&child).is_err());
    assert!(state.projects.checkout(current).unwrap().is_none());
    let new = host.store.home_lease(&child.home_id).unwrap();
    assert_eq!(new.home.parent.as_ref(), Some(&parent.home_id));
    assert_ne!(lease.token, new.token);
    assert!(host.runs.is_empty());
    drop(host);
    let host = open(&tmp);
    let chat = &host.store.state().chats[&child.conversation_id];
    assert_eq!(chat.agent.messages[0].text, "Draft");
    assert_eq!(chat.agent.parent_id, Some(parent.conversation_id));
    assert!(!chat.queue.ready());
}

#[test]
fn refuse_unverified_exit_uncertain_actions_pending_work_and_stale_accounts() {
    let (_tmp, host, child, parent) = fixture();
    let requests = [
        request(
            "move",
            Command::Transfer {
                target: child.clone(),
                parent,
            },
        ),
        request(
            "end",
            Command::EndSession {
                target: child.clone(),
            },
        ),
    ];
    for index in 0..8 {
        let mut state = host.store.state().clone();
        let chat = state.chat(&child).unwrap();
        match index {
            0 => chat.exits.clear(),
            1 => {
                chat.exits
                    .get_mut(&child.execution_id)
                    .unwrap()
                    .output_closed = false
            }
            2 => chat.agent.messages[0].status = "uncertain".into(),
            3 => chat.account = Some("changed".into()),
            4 => chat.execution = Some(Default::default()),
            5 => {
                state.tree.ask(&child, "ask", "Which branch?").unwrap();
            }
            6 => {
                state
                    .route(
                        &child,
                        queue::Message {
                            id: "pending".into(),
                            text: "Wait".into(),
                            attachments: vec![],
                        },
                    )
                    .unwrap();
            }
            _ => chat.agent.archived = true,
        }
        for req in &requests {
            assert!(
                host.lifecycle(&mut state.clone(), req).is_err(),
                "case {index}"
            );
        }
    }
}

#[test]
fn reject_stale_parent_wrong_role_and_unsubmitted_files() {
    let (_tmp, mut host, child, parent) = fixture();
    let mut stale = parent.clone();
    stale.epoch += 1;
    for (target, parent) in [(child.clone(), stale), (parent.clone(), child.clone())] {
        assert!(
            host.handle(&request("bad", Command::Transfer { target, parent }))
                .is_err()
        );
    }
    let folder = host
        .home
        .parent()
        .unwrap()
        .join("Attachments/00000000-0000-4000-8000-000000000001");
    crate::store::private_directory(&folder).unwrap();
    let file = folder.join("draft.txt");
    fs::write(&file, "Unsubmitted").unwrap();
    fs::set_permissions(&file, fs::Permissions::from_mode(0o600)).unwrap();
    let mut state = host.store.state().clone();
    state
        .attachments
        .add(&host.home, &child, "attach", &file)
        .unwrap();
    assert!(
        host.lifecycle(
            &mut state,
            &request(
                "move",
                Command::Transfer {
                    target: child.clone(),
                    parent
                }
            )
        )
        .is_err()
    );
    assert!(state.attachments.has_drafts(&child).unwrap());
}

#[test]
fn git_transfer_reconciles_a_crash_after_rebind_before_adoption() {
    let tmp = TempDir::new().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let source = root.join("repo");
    fs::create_dir(&source).unwrap();
    let git = crate::projects::git_directory().unwrap().join("git");
    for args in [
        &["init", "-b", "main"][..],
        &[
            "-c",
            "user.name=Test",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "Base",
        ],
    ] {
        let result = std::process::Command::new(&git)
            .args(args)
            .current_dir(&source)
            .env_clear()
            .env("GIT_CONFIG_NOSYSTEM", "1")
            .env("GIT_CONFIG_GLOBAL", "/dev/null")
            .output()
            .unwrap();
        assert!(
            result.status.success(),
            "{}",
            String::from_utf8_lossy(&result.stderr)
        );
    }
    let mut host = open(&tmp);
    let mut state = host.store.state().clone();
    let main = state.chats[MAIN].agent.target.clone();
    let mut task = item("dev", "implementer");
    task.project_id = Some(state.projects.add(&host.home, &source).unwrap().id);
    let old = state
        .batch(&host.home, &main, "batch", &[task])
        .unwrap()
        .remove(0);
    let before = state.projects.prepare(&old).unwrap().unwrap();
    fs::write(before.path.join("progress"), "preserve this").unwrap();
    let successor = Target {
        attempt_id: "replacement".into(),
        generation: old.generation + 1,
        ..old.clone()
    };
    assert!(state.projects.transfer(&old, &old).is_err());
    state.projects.transfer(&old, &successor).unwrap();
    assert!(state.projects.checkout(&old).is_err());
    assert!(state.projects.checkout(&successor).is_err());
    let bytes = serde_json::to_vec(&state.projects).unwrap();
    let first = state.projects.clone().prepare(&successor).unwrap().unwrap();
    let mut recovered: Projects = serde_json::from_slice(&bytes).unwrap();
    let second = recovered.prepare(&successor).unwrap().unwrap();
    assert_eq!(first, second);
    assert_eq!(first.path, before.path);
    assert_eq!(first.branch, before.branch);
    assert_ne!(first.lease, before.lease);
    assert_eq!(
        fs::read_to_string(first.path.join("progress")).unwrap(),
        "preserve this"
    );
    state.projects.adopt(&successor, &recovered).unwrap();
    assert_eq!(state.projects.checkout(&successor).unwrap(), Some(second));
    host.store.commit(state).unwrap();
}
