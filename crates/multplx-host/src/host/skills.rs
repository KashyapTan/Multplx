//! Validate direct human selections at acceptance and before handoff.
use super::*;
use crate::attachments::Attachment;

impl State {
    fn skill_project(
        &self,
        target: &Target,
        refs: &[String],
        text: &str,
    ) -> Result<Option<PathBuf>, String> {
        if !refs.iter().any(|r| r.starts_with("skill_")) {
            return Ok(None);
        }
        if text.trim().is_empty() || refs.iter().filter(|r| r.starts_with("skill_")).count() != 1 {
            return Err("Choose one skill and include a message.".into());
        }
        if target.conversation_id != MAIN {
            return self
                .projects
                .checkout(target)
                .map(|checkout| checkout.map(|c| c.path));
        }
        let Some(id) = self.chats[MAIN].agent.project_id.as_deref() else {
            return Ok(None);
        };
        self.projects.select(id)?;
        let project = self
            .projects
            .list()
            .into_iter()
            .find(|p| p.id == id)
            .ok_or("Select the original project again.")?;
        Ok(Some(PathBuf::from(project.path)))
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
        let project = self.skill_project(target, refs, text)?;
        let files = settings::file_refs(home, project.as_deref(), refs)?;
        self.attachments.pin(target, &files)?;
        self.attachments.resolve(home, target, &files)?;
        Ok(())
    }

    pub(super) fn turn_attachments(
        &self,
        home: &Path,
        target: &Target,
        message: &queue::Message,
    ) -> Result<Vec<Attachment>, String> {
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
        let project = self.skill_project(target, refs, &message.text)?;
        let (files, selected) = settings::resolve_skills(home, project.as_deref(), refs)?;
        let mut parts = self.attachments.resolve(home, target, &files)?;
        parts.extend(selected);
        Ok(parts)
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
