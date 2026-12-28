use super::*;

fn maintenance(submitted: bool) -> (State, Target, ProcessProof) {
    let tmp = tempfile::tempdir().unwrap();
    let host = Host::open(&tmp.path().join("Workspace")).unwrap();
    let mut state = host.store.state().clone();
    let mut target = state.chats[MAIN].agent.target.clone();
    target.session_id = Some("same-thread".into());
    state.tree.update_target(&target).unwrap();
    assert!(state.tree.admit(&target, now()).unwrap());
    let chat = state.chats.get_mut(MAIN).unwrap();
    chat.agent.target = target.clone();
    chat.agent.compaction = Some(Compaction {
        id: "manual".into(),
        session_id: target.session_id.clone(),
        status: CompactionStatus::Running,
        message: "Compacting".into(),
    });
    let proof = ProcessProof {
        guard_pid: std::process::id(),
        guard_lifetime: "guard".into(),
        child_pid: std::process::id() + 1,
        child_lifetime: "child".into(),
        launch_id: "private".into(),
        executable: "/fixture".into(),
        group: std::process::id() + 1,
        session: std::process::id(),
    };
    chat.execution = Some(Dispatch {
        compact: true,
        submitted,
        proof: Some(proof.clone()),
        ..Default::default()
    });
    chat.apply(
        "later",
        &Command::Send {
            chat_reference_ids: vec![],
            target: target.clone(),
            mode: BusyMode::Queue,
            text: "saved".into(),
            attachments: vec![],
        },
    )
    .unwrap_or_else(|e| panic!("{}", e.1));
    (state, target, proof)
}

#[test]
fn compaction_holds_a_lost_resume_even_before_submission_and_fences_malformed_exit() {
    for submitted in [true, false] {
        let (mut state, target, proof) = maintenance(submitted);
        assert_ne!(state.provider_run_key(&target), target.execution_id);
        let mut exit = ExitProof {
            process: proof,
            code: Some(0),
            signal: None,
            escalated: false,
            output_closed: true,
        };
        exit.process.launch_id = "another".into();
        state.finish(&target, Some(exit)).unwrap();
        assert!(!state.recover_compactions().unwrap());
        let chat = &state.chats[MAIN];
        assert!(chat.compacting());
        assert_eq!(
            chat.agent.compaction.as_ref().unwrap().status,
            CompactionStatus::Unconfirmed
        );
        assert_eq!(state.tree.active(), 1);
        assert_eq!(chat.queue.items()[0].text, "saved");
        assert_eq!(chat.agent.target, target);
    }
}

#[test]
fn compaction_unknown_exit_holds_queued_input_but_verified_completion_releases_it() {
    for completed in [false, true] {
        let (mut state, target, proof) = maintenance(true);
        if completed {
            state.chat(&target).unwrap().record().unwrap().terminal = Some(Outcome::Completed);
        }
        let exit = ExitProof {
            process: proof,
            code: Some(0),
            signal: None,
            escalated: false,
            output_closed: true,
        };
        state.finish(&target, Some(exit)).unwrap();
        let chat = &state.chats[MAIN];
        assert!(!chat.compacting());
        assert_eq!(state.tree.active(), 0);
        assert_eq!(chat.queue.items()[0].text, "saved");
        assert_eq!(chat.queue.ready(), completed);
        assert_eq!(chat.queue.paused(), !completed);
        assert_eq!(chat.agent.target, target);
        assert!(chat.agent.messages.is_empty());
        assert_eq!(
            chat.agent.compaction.as_ref().unwrap().status,
            if completed {
                CompactionStatus::Completed
            } else {
                CompactionStatus::Unconfirmed
            }
        );
    }
}
