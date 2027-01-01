//! Validate direct human selections at acceptance and before handoff.
use super::*;
use crate::attachments::Attachment;
use crate::library;

/// The registered project is the source of reviewed copies. A worker
/// checkout can restrict delivery at admission or handoff, never grant it.
fn resolve_draft(
    home: &Path,
    agent: &Agent,
    project: Option<&Path>,
    checkout: Option<&Path>,
    reference: &str,
    refs: &[String],
    delivery: library::skills::Delivery<'_>,
) -> Result<(Vec<String>, Vec<Attachment>), String> {
    let id = reference
        .strip_prefix("skill_")
        .and_then(|s| s.split_once('_'))
        .map(|(id, _)| id)
        .ok_or("Choose a valid skill.")?;
    let approved = library::approved_for_conversation(
        home,
        project,
        checkout,
        &agent.provider,
        &agent.role,
        Some(&agent.target.conversation_id),
        Some(id),
    );
    if let Ok(items) = approved
        && let Some(skill) = items
            .iter()
            .find_map(|item| library::skills::selected(delivery, item, reference))
    {
        let files = refs.iter().filter(|id| *id != reference).cloned().collect();
        return Ok((files, vec![skill]));
    }
    // Legacy imports and checkout-local selections have independent
    // path and content identities. Never resolve either kind by name.
    // A registered folder is not a substitute for a worker checkout when
    // resolving a local skill. Personal imports still honor project policy.
    let local = if agent.target.is_worker_thread() {
        checkout
    } else {
        checkout.or(project)
    };
    settings::resolve_in_checkout(home, local, project, refs, delivery)
}

impl State {
    fn recipient_skills(
        &self,
        home: &Path,
        target: &Target,
        text: &str,
        refs: &[String],
        delivery: library::skills::Delivery<'_>,
    ) -> Result<(Vec<String>, Vec<Attachment>), String> {
        let Some(reference) = refs.iter().find(|id| id.starts_with("skill_")) else {
            return Ok((refs.to_vec(), Vec::new()));
        };
        if text.trim().is_empty() || refs.iter().filter(|id| id.starts_with("skill_")).count() != 1
        {
            return Err("Choose one skill and include a message.".into());
        }
        if refs.len() > 8 {
            return Err("Use one skill and up to seven other attachments.".into());
        }
        let agent = &self.chats[&target.conversation_id].agent;
        let project = self.library_project(target)?;
        let checkout = if matches!(delivery, library::skills::Delivery::Validate)
            && self
                .projects
                .pending_worker_skills(target, agent.project_id.as_deref())?
        {
            None
        } else {
            let checkout = self.projects.checkout(target)?;
            if !target.is_main()
                && agent.project_id.as_ref() != checkout.as_ref().map(|c| &c.project_id)
            {
                return Err("Select the original project again.".into());
            }
            checkout
        };
        resolve_draft(
            home,
            agent,
            project.as_deref(),
            checkout.as_ref().map(|c| c.path.as_path()),
            reference,
            refs,
            delivery,
        )
    }

    pub(super) fn pin_human(
        &mut self,
        home: &Path,
        target: &Target,
        text: &str,
        refs: &[String],
    ) -> Result<(), String> {
        if refs.is_empty() {
            return Ok(());
        }
        let (files, _) = self.recipient_skills(
            home,
            target,
            text,
            refs,
            library::skills::Delivery::Validate,
        )?;
        self.attachments.pin(target, &files)?;
        let parts = self.attachments.resolve(home, target, &files)?;
        crate::providers::validate_files(
            &self.chats[&target.conversation_id].agent.provider,
            &parts,
        )
    }

    pub(super) fn turn_attachments(
        &self,
        home: &Path,
        target: &Target,
        message: &queue::Message,
    ) -> Result<Vec<Attachment>, String> {
        self.check_references(target, &message.id)?;
        let refs = &message.attachments;
        if refs.is_empty() {
            return Ok(vec![]);
        }
        if refs.iter().any(|r| r.starts_with("skill_"))
            && self.chats[&target.conversation_id]
                .routed
                .contains(&message.id)
        {
            return Err("Only a direct user message can select a skill.".into());
        }
        let bundles = self.chats[&target.conversation_id]
            .execution
            .as_ref()
            .and_then(|d| d.library.as_ref())
            .map(|access| access.bundles.as_ref());
        let (files, selected) = self.recipient_skills(
            home,
            target,
            &message.text,
            refs,
            library::skills::Delivery::Submit(bundles),
        )?;
        let mut parts = self.attachments.resolve(home, target, &files)?;
        crate::providers::validate_files(
            &self.chats[&target.conversation_id].agent.provider,
            &parts,
        )?;
        parts.extend(selected);
        Ok(parts)
    }
}

#[cfg(test)]
#[test]
fn incompatible_files_fail_before_dispatch_and_claude_can_still_use_pdfs() {
    use std::os::unix::fs::PermissionsExt;
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let mut state = host.store.state().clone();
    let target = state.chats[MAIN].agent.target.clone();
    let folder = host
        .home
        .parent()
        .unwrap()
        .join("Attachments/00000000-0000-4000-8000-000000000001");
    crate::store::private_directory(&folder).unwrap();
    let mut files = Vec::new();
    for (name, data) in [
        ("note.pdf", "a note"),
        ("document.txt", "%PDF-1.6"),
        ("raw", "x\0y"),
    ] {
        let file = folder.join(name);
        std::fs::write(&file, data).unwrap();
        std::fs::set_permissions(&file, std::fs::Permissions::from_mode(0o600)).unwrap();
        files.push(
            state
                .attachments
                .add(&host.home, &target, name, &file)
                .unwrap(),
        );
    }
    for provider in ["codex", "cursor", "claude"] {
        let mut draft = state.clone();
        draft.chats.get_mut(MAIN).unwrap().agent.provider = provider.into();
        assert!(
            draft
                .pin_human(&host.home, &target, "Read", &files[..1])
                .is_ok()
        );
        assert_eq!(
            draft
                .pin_human(&host.home, &target, "Read", &files[..2])
                .is_ok(),
            provider == "claude"
        );
        assert!(
            draft
                .pin_human(&host.home, &target, "Read", &files[2..])
                .is_err()
        );
    }
}

#[cfg(test)]
#[test]
fn selected_skill_stays_explicit_and_must_still_be_enabled_at_handoff() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let source = dir.path().join("sample");
    fs::create_dir(&source).unwrap();
    fs::write(
        source.join("SKILL.md"),
        "---\nname: example-task\ndescription: Example\n---\nSummarize the selected paragraphs.",
    )
    .unwrap();
    let call = |action| {
        settings::execute(
            &host.home,
            &host.home.join("artifacts/providers"),
            &[],
            &action,
        )
        .unwrap()
    };
    call(SettingsAction::ImportSkill {
        path: source.to_str().unwrap().into(),
    });
    let row = call(SettingsAction::Skills)["skills"][0].clone();
    let refs = vec![row["invocation"].as_str().unwrap().to_owned()];
    let mut state = host.store.state().clone();
    let target = state.chats[MAIN].agent.target.clone();
    assert!(state.pin_human(&host.home, &target, " ", &refs).is_err());
    state
        .pin_human(&host.home, &target, "Review this", &refs)
        .unwrap();
    let message = queue::Message {
        id: "review".into(),
        text: "Review this".into(),
        attachments: refs,
    };
    let parts = state
        .turn_attachments(&host.home, &target, &message)
        .unwrap();
    assert_eq!(parts.len(), 1);
    assert!(
        String::from_utf8_lossy(&parts[0].bytes).contains("Summarize the selected paragraphs.")
    );
    assert_eq!(message.text, "Review this");
    state
        .chat(&target)
        .unwrap()
        .routed
        .insert(message.id.clone());
    assert!(
        state
            .turn_attachments(&host.home, &target, &message)
            .is_err()
    );
    state.chat(&target).unwrap().routed.clear();
    call(SettingsAction::SetSkill {
        skill_id: row["id"].as_str().unwrap().into(),
        enabled: false,
    });
    assert!(
        state
            .turn_attachments(&host.home, &target, &message)
            .is_err()
    );
    call(SettingsAction::EditSkill {
        skill_id: row["id"].as_str().unwrap().into(),
        revision: call(SettingsAction::Skills)["skills"][0]["revision"]
            .as_str()
            .unwrap()
            .into(),
        instructions: PersonalText("Updated instructions.".into()),
    });
    call(SettingsAction::SetSkill {
        skill_id: row["id"].as_str().unwrap().into(),
        enabled: true,
    });
    // Neither the queued reference nor an already resolved turn can adopt
    // the replacement text without another explicit user selection.
    assert!(
        state
            .turn_attachments(&host.home, &target, &message)
            .is_err()
    );
    assert!(
        String::from_utf8_lossy(&parts[0].bytes).contains("Summarize the selected paragraphs.")
    );
    let current = &call(SettingsAction::Skills)["skills"][0];
    let updated = queue::Message {
        attachments: vec![current["invocation"].as_str().unwrap().into()],
        ..message
    };
    state
        .pin_human(&host.home, &target, &updated.text, &updated.attachments)
        .unwrap();
    call(SettingsAction::RemoveSkill {
        skill_id: current["id"].as_str().unwrap().into(),
        revision: current["revision"].as_str().unwrap().into(),
    });
    assert!(
        state
            .turn_attachments(&host.home, &target, &updated)
            .is_err()
    );
}

#[cfg(test)]
#[test]
fn manual_library_copy_requires_current_approval_for_the_actual_recipient() {
    use std::fs;
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().canonicalize().unwrap().join("workspace")).unwrap();
    let source = host.home.join("test-user/.claude/skills/explicit");
    fs::create_dir_all(source.join("references")).unwrap();
    let doc = "---\nname: explicit\ndescription: Test\ndisable-model-invocation: true\n---\nUse references/check.md.";
    let file = source.join("references/check.md");
    fs::write(source.join("SKILL.md"), doc).unwrap();
    fs::write(&file, "Reviewed text").unwrap();
    let scan = library::execute(
        &host.home,
        None,
        &SettingsAction::LibraryScan { project_id: None },
    )
    .unwrap();
    let choice = |row: &serde_json::Value, enabled| SettingsAction::LibraryApply {
        project_id: None,
        choices: vec![LibraryChoice {
            conversation_id: None,
            id: row["id"].as_str().unwrap().into(),
            revision: row["revision"].as_str().unwrap().into(),
            providers: vec!["cursor".into()],
            roles: vec!["orchestrator".into(), "implementer".into()],
            enabled,
            approve_environment: false,
            approve_env_file: None,
            autostart: false,
        }],
    };
    library::execute(&host.home, None, &choice(&scan["items"][0], true)).unwrap();
    let rows = settings::execute(
        &host.home,
        &host.home.join("artifacts/providers"),
        &[],
        &SettingsAction::Skills,
    )
    .unwrap();
    let row = &rows["skills"][0];
    assert_eq!(row["source"], "library");
    assert_eq!(row["explicitOnly"], true);
    let request = queue::Message {
        id: "direct".into(),
        text: "Use this".into(),
        attachments: vec![row["invocation"].as_str().unwrap().into()],
    };
    let mut state = host.store.state().clone();
    let target = state.chats[MAIN].agent.target.clone();
    state.chat(&target).unwrap().agent.provider = "cursor".into();
    state
        .pin_human(&host.home, &target, &request.text, &request.attachments)
        .unwrap();
    let resolve = |s: &State| s.turn_attachments(&host.home, &target, &request);
    let attachments = resolve(&state).unwrap();
    assert_eq!(attachments.len(), 1);
    assert!(String::from_utf8_lossy(&attachments[0].bytes).contains("Reviewed text"));
    let mut worker = state.chats[MAIN].agent.clone();
    worker.role = "implementer".into();
    check_worker_draft_policy(&host.home, &worker, &request.attachments);
    state.chat(&target).unwrap().agent.provider = "claude".into();
    assert!(resolve(&state).is_err());
    state.chat(&target).unwrap().agent.provider = "cursor".into();
    state.chat(&target).unwrap().agent.role = "researcher".into();
    assert!(resolve(&state).is_err());
    state.chat(&target).unwrap().agent.role = "orchestrator".into();
    fs::write(&file, "Unreviewed text").unwrap();
    assert!(resolve(&state).is_err());
    fs::write(&file, "Reviewed text").unwrap();
    let saved = library::execute(
        &host.home,
        None,
        &SettingsAction::LibraryList { project_id: None },
    )
    .unwrap();
    library::execute(&host.home, None, &choice(&saved["items"][0], false)).unwrap();
    assert!(resolve(&state).is_err());
    assert_eq!(fs::read_to_string(source.join("SKILL.md")).unwrap(), doc);
}

#[cfg(test)]
fn check_worker_draft_policy(home: &Path, worker: &Agent, refs: &[String]) {
    use std::fs;
    let project = home.join("registered");
    let first = home.join("worker-a");
    let second = home.join("worker-b");
    fs::create_dir(&project).unwrap();
    for path in [&first, &second] {
        fs::create_dir_all(path.join(".claude/skills/explicit")).unwrap();
        fs::write(
            path.join(".claude/skills/explicit/SKILL.md"),
            "---\nname: explicit\ndescription: Unreviewed\n---\nDo not send this file.",
        )
        .unwrap();
    }
    let deliver = |path: &Path| {
        resolve_draft(
            home,
            worker,
            Some(&project),
            Some(path),
            &refs[0],
            refs,
            library::skills::Delivery::Submit(None),
        )
        .map(|(_, attachments)| String::from_utf8(attachments[0].bytes.clone()).unwrap())
    };
    let approved = deliver(&first).unwrap();
    assert!(approved.contains("Reviewed text") && !approved.contains("Do not send"));
    // A deny added after admission invalidates A without affecting B.
    let policy = ".claude/settings.local.json";
    fs::write(
        first.join(policy),
        r#"{"skillOverrides":{"explicit":"off"}}"#,
    )
    .unwrap();
    assert!(deliver(&first).is_err());
    assert_eq!(deliver(&second).unwrap(), approved);
    // A worker-local allow cannot reverse a project denial.
    fs::create_dir(project.join(".claude")).unwrap();
    fs::write(
        project.join(policy),
        r#"{"permissions":{"deny":["Skill(explicit)"]}}"#,
    )
    .unwrap();
    fs::write(
        second.join(policy),
        r#"{"skillOverrides":{"explicit":"on"}}"#,
    )
    .unwrap();
    assert!(deliver(&second).is_err());
}

#[cfg(test)]
#[test]
fn failed_removal_keeps_an_active_bundle_and_a_saved_removal_revokes_it() {
    use std::fs;
    let temp = tempfile::tempdir().unwrap();
    let base = temp.path().canonicalize().unwrap();
    let mut host = Host::open(&base.join("workspace")).unwrap();
    let source = base.join("source");
    fs::create_dir_all(source.join("scripts")).unwrap();
    fs::write(
        source.join("SKILL.md"),
        "---\nname: folder\ndescription: Example\n---\nUse scripts/start.py",
    )
    .unwrap();
    fs::write(source.join("scripts/start.py"), "print(1)").unwrap();
    let req = |id: &str, command| Request {
        v: VERSION,
        id: id.into(),
        command,
    };
    assert!(host.handle(&req("open", Command::Hello)).is_ok());
    let call = |action| {
        settings::execute(
            &host.home,
            &host.home.join("artifacts/providers"),
            &[],
            &action,
        )
        .unwrap()
    };
    call(SettingsAction::ImportSkill {
        path: source.to_str().unwrap().into(),
    });
    let row = &call(SettingsAction::Skills)["skills"][0];
    let mut state = host.store.state().clone();
    let target = state.chats[MAIN].agent.target.clone();
    let scope = bridge::Scope::new(&state.chats[MAIN]);
    let access = scope.capture(&host.home, &state.projects, &target).unwrap();
    state.chat(&target).unwrap().execution = Some(provider::Dispatch {
        library: Some(Arc::new(access)),
        ..Default::default()
    });
    let message = queue::Message {
        id: "draft".into(),
        text: "Use this".into(),
        attachments: vec![row["invocation"].as_str().unwrap().into()],
    };
    state
        .pin_human(&host.home, &target, &message.text, &message.attachments)
        .unwrap();
    host.store.commit(state).unwrap();

    let deliver = |host: &Host| {
        host.store
            .state()
            .turn_attachments(&host.home, &target, &message)
    };
    let content = String::from_utf8(deliver(&host).unwrap().remove(0).bytes).unwrap();
    let (_, tail) = content.split_once("Skill directory (JSON)\n").unwrap();
    let staged: PathBuf = serde_json::from_str(tail.lines().next().unwrap()).unwrap();
    assert!(staged.join("scripts/start.py").is_file());
    let remove = |id: &str, revision: String| {
        req(
            id,
            Command::Settings {
                target: target.clone(),
                action: SettingsAction::RemoveSkill {
                    skill_id: row["id"].as_str().unwrap().into(),
                    revision,
                },
            },
        )
    };
    let _ = host.handle(&remove("stale", "0".repeat(64)));
    assert!(host.store.state().operations["stale"].failed.is_some());
    assert!(staged.exists());
    assert!(deliver(&host).is_ok());
    let saved = remove("valid", row["revision"].as_str().unwrap().into());
    assert!(host.handle(&saved).is_ok());
    assert!(!staged.exists());
    assert!(deliver(&host).is_err());
    assert!(source.join("scripts/start.py").is_file());
}
