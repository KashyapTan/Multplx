use super::*;
use crate::owner::{ExitProof, ProcessProof};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{os::unix::process::CommandExt, process::Command as Process};
use tempfile::TempDir;

fn open(tmp: &TempDir) -> Host {
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    host.connected = true;
    host
}

fn delegate(host: &mut Host, parent: &Target, role: &str) -> Target {
    let mut state = host.store.state().clone();
    if !parent.is_main() {
        catalog(&mut state);
    }
    let id = format!("job-{}", state.chats.len());
    let item = BatchItem {
        id: id.clone(),
        role: role.into(),
        name: "Writer".into(),
        text: "Check the assignment".into(),
        project_id: None,
        provider: "claude".into(),
        model: "writer".into(),
        hold_seconds: 0,
    };
    let target = state
        .batch(&host.home, parent, &id, &[item])
        .unwrap()
        .remove(0);
    let chat = state.chat(&target).unwrap();
    chat.account = Some("cli:source".into());
    chat.assigned_permission = Some(FileAccess::ReadOnly);
    host.store.commit(state).unwrap();
    target
}

fn fixture() -> (TempDir, Host, Target, Target) {
    let tmp = TempDir::new().unwrap();
    let mut host = open(&tmp);
    let root = host.store.state().chats[MAIN].agent.target.clone();
    let child = delegate(&mut host, &root, "researcher");
    (tmp, host, root, child)
}

fn intent(source: &Target) -> Intent {
    Intent {
        id: "handoff-1".into(),
        source: source.clone(),
        revision: 0,
        provider: "codex".into(),
        account: "cli:destination".into(),
        model: "compact".into(),
        effort: Some("low".into()),
        options: BTreeMap::from([("speed".into(), "normal".into())]),
        note: Some("Review outstanding edits first".into()),
        binding: String::new(),
        was_paused: false,
    }
}

fn request(target: &Target) -> Request {
    let i = intent(target);
    Request {
        v: VERSION,
        id: i.id,
        command: Command::Handoff {
            target: target.clone(),
            revision: i.revision,
            provider: i.provider,
            account: i.account,
            model: i.model,
            effort: i.effort,
            options: i.options,
            note: i.note,
        },
    }
}

fn exited() -> ExitProof {
    let gone = || {
        let mut p = Process::new("/usr/bin/true")
            .process_group(0)
            .spawn()
            .unwrap();
        assert!(p.wait().unwrap().success());
        p.id()
    };
    let guard = gone();
    let child = gone();
    ExitProof {
        process: ProcessProof {
            guard_pid: guard,
            session: guard,
            child_pid: child,
            group: child,
            guard_lifetime: "guard".into(),
            child_lifetime: "child".into(),
            executable: "/usr/bin/true".into(),
            launch_id: "verified".into(),
        },
        code: Some(0),
        signal: None,
        escalated: false,
        output_closed: true,
    }
}

fn started(state: &mut State, target: &Target) -> Target {
    assert!(state.tree.admit(target, now()).unwrap());
    let chat = state.chat(target).unwrap();
    let Some(QueueEffect::Start { turn_id, message }) = chat.queue.release().unwrap() else {
        panic!()
    };
    let next = Target {
        session_id: Some("prior-thread".into()),
        turn_id: Some("prior-turn".into()),
        execution_id: format!("run-{:x}", Sha256::digest(turn_id.as_bytes())),
        ..target.clone()
    };
    chat.queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "prior-turn".into(),
            },
        )
        .unwrap();
    chat.agent.target = next.clone();
    chat.agent.actual_model = chat.agent.requested_model.clone();
    let row = chat.submission_row(&message, "sent", Some(now()));
    chat.agent.messages.push(row);
    chat.execution = Some(provider::Dispatch {
        submitted: true,
        proof: Some(exited().process),
        ..Default::default()
    });
    state.tree.update_target(&next).unwrap();
    next
}

fn stop(state: &mut State, active: &Target) {
    let chat = state.chat(active).unwrap();
    chat.pending_handoff = Some(intent(active));
    assert!(matches!(
        chat.queue
            .apply(
                "handoff:stop",
                QueueCommand::Stop {
                    turn_id: active.turn_id.clone()
                }
            )
            .unwrap(),
        Some(QueueEffect::Interrupt { .. })
    ));
}

fn catalog(state: &mut State) -> Vec<ProviderInfo> {
    let mut upgrades = serde_json::to_value(&state.upgrades).unwrap();
    let mut providers = vec![];
    for provider in ["codex", "claude"] {
        upgrades["components"][provider] =
            json!({"phase":"current","generation":1,"binding":"synthetic"});
        let account = setup::Account {
            identity: if provider == "codex" {
                "cli:destination"
            } else {
                "cli:source"
            }
            .into(),
            cli_profile: Some("a".repeat(64)),
            digest: "digest".into(),
            connection_id: Some("profile".into()),
            models: vec!["writer".into(), "compact".into()],
            efforts: BTreeMap::from([("compact".into(), vec!["low".into()])]),
            controls: BTreeMap::from([(
                "compact".into(),
                vec![ModelControl {
                    id: "speed".into(),
                    name: "Speed".into(),
                    category: None,
                    current: None,
                    values: vec!["normal".into()],
                    groups: BTreeMap::new(),
                }],
            )]),
            ..Default::default()
        };
        providers.push(serde_json::from_value(json!({
            "id":provider, "state":"connected", "models":account.models, "efforts":account.efforts,
            "controls":account.controls,"account":account.identity,"version":"2.1.352",
        })).unwrap());
        state.providers.insert(provider.into(), account);
    }
    state.upgrades = serde_json::from_value(upgrades).unwrap();
    providers
}

#[test]
fn wire_is_app_only_and_fenced_to_the_visible_child() {
    let (_tmp, mut host, root, child) = fixture();
    let wire = serde_json::to_value(request(&child)).unwrap();
    let decode = |v: &serde_json::Value| Request::decode(&serde_json::to_vec(v).unwrap());
    assert_eq!(decode(&wire).unwrap(), request(&child));
    for (key, value) in [
        ("target", json!(root)),
        ("note", json!("x".repeat(4097))),
        ("note", json!("password=fixture")),
        ("permission", json!("full_access")),
        ("model", json!("")),
        ("account", json!("")),
        ("effort", json!("a\nb")),
    ] {
        let mut wrong = wire.clone();
        wrong[key] = value;
        assert!(decode(&wrong).is_err(), "{key}");
    }
    assert!(host.handle(&request(&root)).is_err());
    let old = Target {
        revision: child.revision + 1,
        ..child.clone()
    };
    assert!(matches!(
        host.handle(&request(&old)),
        Err(Fault("stale_target", _))
    ));
    let snap = host.snapshot();
    assert!(!snap.agents[0].can_handoff && snap.agents[1].can_handoff);
    host.readers.insert("image".into(), child.clone());
    host.read_classes
        .insert("image".into(), inspection::ReadClass::Image);
    assert!(!host.snapshot().agents[1].can_handoff);
    assert!(host.handoff_source(host.store.state(), &child).is_err());
    host.finish_inspection("image".into(), false, Err("Unavailable".into()))
        .map_err(|e| e.1)
        .unwrap();
    assert_eq!(host.store.cursor(), snap.cursor);
    assert!(host.snapshot().agents[1].can_handoff);
    let mut state = host.store.state().clone();
    state
        .tree
        .ask(&child, "question", "Choose an option")
        .unwrap();
    assert!(host.handoff_source(&state, &child).is_ok());
    state.chat(&child).unwrap().permissions.push(Question {
        id: "permit".into(),
        kind: "permission".into(),
        status: "pending".into(),
        text: "Private action".into(),
        target: child.clone(),
        choices: vec![],
    });
    assert!(host.handoff_source(&state, &child).is_err());
    state.chat(&child).unwrap().permissions.clear();
    state.chat(&child).unwrap().agent.archived = true;
    assert!(host.handoff_source(&state, &child).is_err());
    state.chat(&child).unwrap().agent.archived = false;
    state.tree.cancel(&child).unwrap();
    assert!(host.handoff_source(&state, &child).is_err());
}

#[test]
fn destination_is_exact_and_independent_of_source_usage() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let mut info = catalog(&mut state);
    let mut choice = intent(&child);
    choice.binding = state
        .validate_destination(&choice, &info)
        .unwrap_or_else(|e| panic!("{}", e.1));
    state.providers.remove("claude");
    assert!(state.validate_destination(&choice, &info).is_ok());
    for bad in [
        Intent {
            provider: "missing".into(),
            ..choice.clone()
        },
        Intent {
            account: "cli:another".into(),
            ..choice.clone()
        },
        Intent {
            revision: 1,
            ..choice.clone()
        },
        Intent {
            model: "retired".into(),
            ..choice.clone()
        },
        Intent {
            effort: Some("high".into()),
            ..choice.clone()
        },
        Intent {
            options: BTreeMap::from([("speed".into(), "fast".into())]),
            ..choice.clone()
        },
    ] {
        assert!(state.validate_destination(&bad, &info).is_err());
    }
    info[0].execution_blocked = true;
    assert!(state.validate_destination(&choice, &info).is_err());
    info[0].execution_blocked = false;
    state.providers.get_mut("codex").unwrap().connection_id = Some("replacement".into());
    assert!(state.validate_destination(&choice, &info).is_err());

    let info = catalog(&mut state);
    let mut local = Intent {
        provider: "claude".into(),
        account: "cli:source".into(),
        ..intent(&child)
    };
    assert!(state.validate_destination(&local, &info).is_ok());
    local.model = "writer".into();
    local.options.clear();
    local.effort = None;
    assert!(state.validate_destination(&local, &info).is_err());
    state.chat(&child).unwrap().account = Some("cli:previous".into());
    assert!(state.validate_destination(&local, &info).is_ok());
}

#[test]
fn nested_notices_follow_the_assignment_session_even_when_another_session_is_selected() {
    let (_tmp, mut host, original, _) = fixture();
    host.handle(&Request {
        v: VERSION,
        id: "session-two".into(),
        command: Command::CreateWorkspaceSession {
            target: original.clone(),
            expected_workspace_session_id: MAIN.into(),
        },
    })
    .unwrap_or_else(|e| panic!("{}", e.1));
    let main = host.snapshot().agents.remove(0).target;
    let parent = delegate(&mut host, &main, "sub-orchestrator");
    let child = delegate(&mut host, &parent, "reviewer");
    let mut state = host.store.state().clone();
    state.selected_session = Some(MAIN.into());
    state
        .chat(&main)
        .unwrap()
        .queue
        .apply("pause", QueueCommand::Stop { turn_id: None })
        .unwrap();
    state
        .switch_executor(&child, intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let fresh = &state.chats[&child.conversation_id].agent.target;
    assert!(same_assignment(&child, fresh));
    assert_ne!(fresh.execution_id, child.execution_id);
    assert_eq!(state.tree.parent(fresh).unwrap(), Some(&parent));
    assert!(!state.chats[MAIN].queue.has_pending());
    assert!(state.chats[&main.conversation_id].queue.paused());
    let mut ids = vec![];
    for owner in [&main, &parent] {
        let queue = state.chats[&owner.conversation_id].queue.items();
        let notices: Vec<_> = queue
            .iter()
            .filter(|row| row.text.starts_with("Handoff"))
            .collect();
        assert_eq!(notices.len(), 1);
        let message = notices[0];
        for s in ["codex", "claude", "compact", &child.task_id] {
            assert!(message.text.contains(s));
        }
        for s in [
            "cli:",
            "Review outstanding edits first",
            "Check the assignment",
        ] {
            assert!(!message.text.contains(s));
        }
        ids.push(message.id.clone());
    }
    assert_ne!(ids[0], ids[1]);
    let facts: Vec<_> = state
        .tree
        .facts()
        .filter(|f| f.envelope.summary.starts_with("Handoff"))
        .collect();
    assert_eq!(facts.len(), 1);
    assert_eq!(facts[0].hops.len(), 2);
    assert!(facts[0].hops.iter().all(|hop| matches!(
        hop.disposition,
        crate::coordinator::Disposition::FollowUp(_)
    )));
    state.validate_sessions().unwrap();

    // Moving the coordinator itself preserves its existing children and
    // emits just one notice to its direct parent, which is also the root.
    let before = state.tree.children(&parent).unwrap();
    let mut request = intent(&parent);
    request.id = "move-parent".into();
    state
        .switch_executor(&parent, request)
        .unwrap_or_else(|e| panic!("{}", e.1));
    let moved = &state.chats[&parent.conversation_id].agent.target;
    assert_eq!(state.tree.children(moved).unwrap(), before);
    assert_eq!(state.chats[&main.conversation_id].queue.pending_count(), 2);
}

#[test]
fn only_a_typed_quota_exit_with_absent_processes_frees_a_submitted_reservation() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let active = started(&mut state, &child);
    let chat = state.chat(&active).unwrap();
    assert!(matches!(chat.turn_source(), Ok(Source::Busy)));
    let ticket = chat.queue.active().unwrap().turn_id.clone();
    let failure = crate::providers::Error::Quota.to_string();
    chat.queue
        .observe(
            &ticket,
            TurnEvent::Uncertain {
                reason: failure.clone(),
            },
        )
        .unwrap();
    chat.execution.as_mut().unwrap().failure = Some(failure);
    let exit = exited();
    chat.execution.as_mut().unwrap().proof = Some(exit.process.clone());
    chat.exits.insert(active.execution_id.clone(), exit);
    assert!(
        chat.turn_source().is_err(),
        "a matching error string grants no authority"
    );
    chat.execution.as_mut().unwrap().quota_failure = true;
    assert!(matches!(
        host.handoff_source(&state, &active),
        Ok(Source::Quota)
    ));
    for damage in [
        "missing",
        "open",
        "different",
        "tool",
        "lost",
        "terminal",
        "permission",
        "earlier input",
    ] {
        let mut bad = state.clone();
        let chat = bad.chat(&active).unwrap();
        match damage {
            "missing" => chat.exits.clear(),
            "open" => {
                chat.exits
                    .get_mut(&active.execution_id)
                    .unwrap()
                    .output_closed = false
            }
            "different" => {
                chat.exits
                    .get_mut(&active.execution_id)
                    .unwrap()
                    .process
                    .launch_id = "other".into()
            }
            "tool" => {
                chat.execution
                    .as_mut()
                    .unwrap()
                    .tools
                    .insert("write".into());
            }
            "lost" => chat.execution.as_mut().unwrap().lost = Some(active.clone()),
            "terminal" => chat.execution.as_mut().unwrap().terminal = Some(Outcome::Completed),
            "permission" => chat.permissions.push(Question {
                id: "permit".into(),
                kind: "permission".into(),
                status: "pending".into(),
                text: "Private action".into(),
                target: active.clone(),
                choices: vec![],
            }),
            "earlier input" => chat.agent.messages.insert(
                0,
                Message {
                    id: "old".into(),
                    role: "user".into(),
                    status: "sent".into(),
                    text: "Other input".into(),
                    timestamp_ms: None,
                    images: vec![],
                    actual_model: None,
                    attachments: vec![],
                },
            ),
            _ => unreachable!(),
        }
        assert!(host.handoff_source(&bad, &active).is_err(), "{damage}");
        assert_eq!(bad.tree.active_background(), 1);
    }
    let mut live = state.clone();
    let chat = live.chat(&active).unwrap();
    let proof = &mut chat.exits.get_mut(&active.execution_id).unwrap().process;
    proof.guard_pid = std::process::id();
    proof.session = proof.guard_pid;
    chat.execution.as_mut().unwrap().proof = Some(proof.clone());
    assert!(
        host.settle_source(&mut live, &active, Source::Quota)
            .is_err()
    );
    assert_eq!(live.tree.active_background(), 1);

    let idle = host
        .settle_source(&mut state, &active, Source::Quota)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert_eq!(state.tree.active_background(), 0);
    assert!(idle.turn_id.is_none());
    let chat = state.chat(&idle).unwrap();
    assert!(chat.no_execution_effects());
    assert_eq!(chat.agent.messages[0].status, "failed");
    assert!(!chat.queue.has_pending());
    state
        .switch_executor(&idle, intent(&active))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let chat = &state.chats[&child.conversation_id];
    assert!(chat.agent.target.session_id.is_none());
    assert_eq!(chat.queue.pending_count(), 1);
    assert!(state.thread_in_other_session(&chat.agent.target, "claude", "prior-thread"));
    assert!(!state.thread_in_other_session(&chat.agent.target, "codex", "prior-thread"));
    assert!(state.check(&active).is_err());
}

#[test]
fn interrupted_and_completed_are_distinct_and_failed_preflight_keeps_the_settled_source() {
    let (_tmp, mut host, main, child) = fixture();
    for (outcome, verified, eligible) in [
        (Outcome::Completed, true, false),
        (Outcome::Interrupted, false, false),
        (Outcome::Failed, true, false),
        (Outcome::Interrupted, true, true),
    ] {
        let mut state = host.store.state().clone();
        let active = started(&mut state, &child);
        stop(&mut state, &active);
        assert!(host.handoff_source(&state, &active).is_err());
        // fixture_exit inserts its own source input.
        state.chat(&active).unwrap().agent.messages.clear();
        state.fixture_exit(&active, outcome, false, verified);
        let chat = &state.chats[&child.conversation_id];
        assert_eq!(chat.pending_handoff.is_some(), eligible);
        assert_eq!(chat.execution.is_none(), verified);
        assert_eq!(chat.agent.provider, "claude");
        assert!(!state.chats[MAIN].queue.has_pending());
        if eligible {
            host.store.commit(state).unwrap();
            // No CLI registered. A failed destination cannot undo old exit.
            host.finish_handoff(&active)
                .unwrap_or_else(|e| panic!("{}", e.1));
            let state = host.store.state();
            let chat = &state.chats[&child.conversation_id];
            assert!(chat.pending_handoff.is_none());
            assert!(
                chat.agent
                    .messages
                    .last()
                    .unwrap()
                    .text
                    .starts_with("Handoff stopped.")
            );
            assert!(chat.queue.paused() && !chat.queue.has_pending());
            assert!(chat.execution.is_none() && chat.agent.target.turn_id.is_none());
            assert!(chat.exits.contains_key(&active.execution_id));
            assert_eq!(state.tree.parent(&chat.agent.target).unwrap(), Some(&main));
            assert!(!state.chats[MAIN].queue.has_pending());
        }
    }
}

#[test]
fn intent_replay_after_owner_loss_preserves_custody_and_never_starts_a_replacement() {
    let (tmp, mut host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let active = started(&mut state, &child);
    stop(&mut state, &active);
    let request = request(&active);
    let key = format!("app:{}", request.id);
    host.store
        .accept(&key, &request, state, "saved", "Waiting for verified exit.")
        .unwrap();
    let first = host.handle(&request).ok().unwrap();
    let cursor = host.store.cursor();
    assert_eq!(host.handle(&request).ok(), Some(first.clone()));
    assert_eq!(host.store.cursor(), cursor);
    let mut different = request.clone();
    if let Command::Handoff { note, .. } = &mut different.command {
        *note = Some("Different direction".into());
    }
    assert!(matches!(host.handle(&different), Err(Fault("conflict", _))));
    drop(host);
    let mut host = open(&tmp);
    let cursor = host.store.cursor();
    assert_eq!(host.handle(&request).ok(), Some(first));
    assert_eq!(host.store.cursor(), cursor);
    let agent = host.snapshot().agents.remove(1);
    assert!(!agent.can_handoff && !agent.handoff_pending && agent.handoff_id.is_none());
    assert_eq!(agent.provider, "claude");
    assert_eq!(agent.turn_verification, Some(TurnVerification::OwnerLost));
    assert_eq!(host.store.state().tree.active_background(), 1);
    assert!(
        agent
            .messages
            .iter()
            .any(|m| m.text.contains("host restarted"))
    );
    assert!(host.runs.is_empty());
}

#[test]
fn image_tool_is_registered_for_a_fresh_codex_handoff_and_its_next_resume() {
    use crate::tools::Inventory;
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    state.chat(&child).unwrap().image_tool_advertised = false;
    state
        .switch_executor(&child, intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let chat = state.chats.get_mut(&child.conversation_id).unwrap();
    assert_eq!(chat.agent.provider, "codex");
    assert!(chat.agent.target.session_id.is_none());
    assert_eq!(chat.tool_inventory(), Inventory::Current);
    chat.bind_ready_session("new-thread".into());
    let restored: Chat = serde_json::from_value(serde_json::to_value(chat).unwrap()).unwrap();
    assert_eq!(restored.tool_inventory(), Inventory::Current);
}

#[test]
fn same_assignment_fresh_receipts_and_explicit_resume_for_saved_inputs() {
    let (tmp, mut host, _, child) = fixture();
    let mut state = host.store.state().clone();
    let chat = state.chat(&child).unwrap();
    chat.apply(
        "draft",
        &Command::Send {
            chat_reference_ids: vec![],
            target: child.clone(),
            text: "Do not silently forward this".into(),
            mode: BusyMode::Queue,
            attachments: vec!["file".into()],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    chat.queue
        .apply(
            "held",
            QueueCommand::Hold {
                item_id: "draft@1".into(),
            },
        )
        .unwrap();
    let token = chat.queue.items()[1].clone();
    chat.usage_cache = Some((25, 3));
    let old_id = chat.tool_receipt("same-call");
    let pending_key = format!("pending:{}", child.conversation_id);
    state
        .workspace_approval
        .insert(pending_key.clone(), "old".into());
    state
        .workspace_approval
        .insert("directory:pin".into(), "retained".into());
    let mut choice = intent(&child);
    choice.provider = "claude".into();
    choice.account = "cli:source".into();
    state
        .switch_executor(&child, choice)
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(!state.workspace_approval.contains_key(&pending_key));
    assert_eq!(state.workspace_approval["directory:pin"], "retained");
    let chat = &state.chats[&child.conversation_id];
    let fresh = chat.agent.target.clone();
    assert!(same_assignment(&fresh, &child));
    assert_eq!(chat.permission(), FileAccess::ReadOnly);
    assert_eq!(
        chat.delegation_permission(FileAccess::FullAccess),
        FileAccess::ReadOnly
    );
    assert_eq!(chat.agent.requested_model.as_deref(), Some("compact"));
    let preferences = chat.agent.preferences.as_ref().unwrap();
    assert_eq!(preferences.effort.as_deref(), Some("low"));
    assert_eq!(preferences.options["speed"], "normal");
    assert_eq!(preferences.revision, 1);
    assert_eq!(state.tree.item(&fresh).unwrap().unwrap().model, "compact");
    assert_eq!(
        state.tree.task(&fresh).unwrap().unwrap().runtime.provider,
        "claude"
    );
    assert!(chat.usage_cache.is_none());
    assert_ne!(chat.tool_receipt("same-call"), old_id);
    let queue = chat.queue.items();
    assert_eq!(queue.len(), 2);
    assert_eq!(queue[1], token);
    let first_id = chat.current_transfer().unwrap().input.clone();
    assert!(
        !chat
            .current_transfer()
            .unwrap()
            .context
            .as_ref()
            .unwrap()
            .contains("silently forward")
    );
    assert!(chat.queue.ready());
    assert_eq!(state.chats[MAIN].queue.pending_count(), 1);
    host.store.commit(state).unwrap();
    drop(host);
    let host = open(&tmp);
    let agent = host.snapshot().agents.remove(1);
    assert_eq!(agent.handoff_id.as_deref(), Some("handoff-1"));
    assert!(agent.paused);
    let mut state = host.store.state().clone();
    let chat = state.chat(&agent.target).unwrap();
    chat.queue.apply("resume", QueueCommand::Resume).unwrap();
    let active = started(&mut state, &agent.target);
    let chat = state.chat(&active).unwrap();
    assert!(chat.continued_handoff());
    assert!(chat.native_command_message().is_none());
    assert!(chat.take_handoff_context("wrong").is_none());
    assert!(
        chat.take_handoff_context(&first_id)
            .unwrap()
            .contains("Review outstanding edits first")
    );
    assert!(chat.take_handoff_context(&first_id).is_none());
    chat.agent.messages.clear();
    state.fixture_exit(&active, Outcome::Completed, true, true);
    let chat = &state.chats[&child.conversation_id];
    assert!(chat.queue.paused());
    assert_eq!(chat.queue.items(), vec![token]);
    assert!(chat.queue.accepted_send("draft"));
}

#[test]
fn bounded_context_keeps_only_public_progress_and_current_decisions() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    state.tree.ask(&child, "q", "Which output?").unwrap();
    let answer = state
        .tree
        .answer(&child, "answer", "q", "Export a chart")
        .unwrap();
    state.tree.submitted(&child, &answer.id).unwrap();
    state.tree.ask(&child, "waiting", "Awaiting human").unwrap();
    state
        .tree
        .report(&child, "progress", "working", "Read the new data", None)
        .unwrap();
    let chat = state.chat(&child).unwrap();
    for (id, role, status, text) in [
        ("item", "assistant", "interrupted", "Named the charts"),
        ("thought", "reasoning", "completed", "private deliberation"),
        ("out", "system", "completed", "raw command output"),
        ("approval", "system", "completed", "prior permission"),
        (
            "sensitive",
            "assistant",
            "completed",
            "password=protected-input",
        ),
        ("unconfirmed", "user", "steer_unconfirmed", "unknown steer"),
        ("tool", "assistant", "completed", "```raw block```"),
        ("rejected", "user", "steer_rejected", "rejected steer"),
        ("long", "assistant", "completed", &"é".repeat(24000)),
    ] {
        chat.agent.messages.push(Message {
            id: id.into(),
            role: role.into(),
            status: status.into(),
            text: text.into(),
            images: vec![],
            actual_model: None,
            attachments: vec![],
            timestamp_ms: None,
        });
    }
    let text = state
        .handoff_context(&child, &intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1))
        .text;
    for expected in [
        "Review outstanding edits first",
        "Which output?",
        "Export a chart",
        &answer.id,
        "Read the new data",
        "Named the charts",
        "…",
    ] {
        assert!(text.contains(expected), "{expected}");
    }
    for private in [
        "private deliberation",
        "raw command output",
        "prior permission",
        "protected-input",
        "unknown steer",
        "raw block",
        "rejected steer",
        "cli:source",
        "Awaiting human",
    ] {
        assert!(!text.contains(private), "{private}");
    }
    assert!(text.len() < 4096);
    state
        .switch_executor(&child, intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    let fresh = &state.chats[&child.conversation_id].agent.target;
    assert_eq!(state.tree.state(fresh).unwrap(), "blocked");
    assert!(
        state
            .tree
            .questions()
            .iter()
            .any(|q| q.target == *fresh && q.status == "pending" && q.id == "waiting")
    );
    assert!(
        state
            .tree
            .questions()
            .iter()
            .any(|q| q.target == *fresh && q.status == "sent" && q.id == "q")
    );
    assert!(
        state
            .tree
            .brief(fresh)
            .unwrap()
            .contains("Check the assignment")
    );
    assert!(state.tree.brief(fresh).unwrap().contains(&answer.id));
    assert!(
        state
            .tree
            .clone()
            .reply(&child, &answer.id, "late")
            .is_err()
    );
    assert!(
        state
            .tree
            .clone()
            .reply(fresh, &answer.id, "received")
            .is_ok()
    );
}

mod retries;

#[test]
fn side_chat_handoff_fences_old_source_and_uses_only_the_new_accounts_visible_rows() {
    let (_tmp, host, _, child) = fixture();
    let mut state = host.store.state().clone();
    catalog(&mut state);
    let row = |text: &str| Message {
        id: text.to_owned(),
        text: text.to_owned(),
        role: "assistant".into(),
        status: "completed".into(),
        timestamp_ms: Some(now()),
        actual_model: None,
        attachments: vec![],
        images: vec![],
    };
    state
        .chat(&child)
        .unwrap()
        .agent
        .messages
        .push(row("before-handoff"));
    let side = |state: &mut State, target: &Target, id: &str| {
        state
            .start_side_chat(host.store.lease(), &host.home, target, id, "What changed?")
            .unwrap_or_else(|e| panic!("{}", e.1));
        state.chats[&format!("side-{id}")].agent.target.clone()
    };
    let old = side(&mut state, &child, "first");
    assert!(
        state
            .side_input(&old, "test")
            .unwrap()
            .contains("before-handoff")
    );
    state
        .switch_executor(&child, intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(state.side_input(&old, "test").is_err());
    let fresh = state.chats[&child.conversation_id].agent.target.clone();
    state
        .chat(&fresh)
        .unwrap()
        .agent
        .messages
        .push(row("after-handoff"));
    let new = side(&mut state, &fresh, "second");
    let chat = &state.chats[&new.conversation_id];
    assert_eq!(chat.agent.provider, "codex");
    assert_eq!(chat.account.as_deref(), Some("cli:destination"));
    let prefs = chat.agent.preferences.as_ref().unwrap();
    assert_eq!(prefs.model.as_deref(), Some("compact"));
    assert_eq!(prefs.effort.as_deref(), Some("low"));
    assert_eq!(prefs.options["speed"], "normal");
    let input = state.side_input(&new, "test").unwrap();
    assert!(input.contains("after-handoff"));
    assert!(!input.contains("before-handoff"));
    assert!(!input.contains("cli:"));
}

#[test]
fn stale_side_checkpoint_keeps_ownership_but_no_longer_blocks_provider_updates() {
    let (_tmp, mut host, _, child) = fixture();
    let mut state = host.store.state().clone();
    catalog(&mut state);
    state
        .start_side_chat(host.store.lease(), &host.home, &child, "prior", "Explain")
        .unwrap_or_else(|e| panic!("{}", e.1));
    let side = state.chats["side-prior"].agent.target.clone();
    let active = started(&mut state, &side);
    state
        .switch_executor(&child, intent(&child))
        .unwrap_or_else(|e| panic!("{}", e.1));
    assert!(state.side_source(&active).is_err());
    assert!(
        !host
            .detach_stale_sides(&mut state)
            .unwrap_or_else(|e| panic!("{}", e.1))
    );
    // fixture_exit records the original submitted row as well as its outcome.
    state.chat(&active).unwrap().agent.messages.clear();
    state.fixture_exit(&active, Outcome::Completed, true, true);
    host.store.commit(state).unwrap();
    host.recheck().unwrap_or_else(|e| panic!("{}", e.1));
    let state = host.store.state();
    let old = &state.chats["side-prior"].agent;
    assert!(old.target.session_id.is_none());
    assert!(state.side_chats["side-prior"].detached);
    assert!(old.messages.iter().any(|m| m.text == "Fixture reply"));
    assert!(state.thread_in_other_session(&child, "claude", active.session_id.as_ref().unwrap()));
    assert!(
        state
            .inventory()
            .iter()
            .filter(|a| a.provider == "claude")
            .all(|a| a.target.session_id.is_none())
    );
    host.can_upgrade(state, "claude")
        .unwrap_or_else(|e| panic!("{}", e.1));
}
