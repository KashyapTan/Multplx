//! On-demand predictions for a completed chat. The client only names the
//! answer. The host selects the account, model and context, never a draft.
use super::*;
use crate::providers::{Config, PREDICT};

pub(in crate::host) struct Prediction {
    config: Config,
    source: String,
    current: std::sync::Weak<Target>,
}

impl Prediction {
    pub(in crate::host) fn run(self) -> Option<String> {
        crate::providers::driver::predict(self.config, &self.source, || {
            self.current.strong_count() != 0
        })
    }
}

fn excerpt(text: &str) -> String {
    // Preserve both the topic and the conclusion of long answers.
    if text.chars().count() <= 6000 {
        return text.to_owned();
    }
    let start = text.chars().take(3000).collect::<String>();
    let end = text.chars().rev().take(3000).collect::<Vec<_>>();
    format!("{start} … {}", end.into_iter().rev().collect::<String>())
}

// A delegated worker's first request is a routed system row. Never use
// arbitrary system activity, a sibling's brief or a superseded assignment.
fn previous_request<'a>(messages: &'a [Message], brief: Option<&str>) -> Option<&'a Message> {
    messages.iter().rev().find(|m| {
        m.role == "user"
            || (m.role == "system" && m.status == "completed" && Some(m.id.as_str()) == brief)
    })
}

impl Host {
    pub(in crate::host) fn prepare_prediction(
        &mut self,
        target: &Target,
        answer_id: &str,
    ) -> Result<Option<Prediction>, Fault> {
        let state = self.store.state();
        let cid = &target.conversation_id;
        let Some(chat) = state.chats.get(cid) else {
            return Ok(None);
        };
        let agent = &chat.agent;
        if !state.prompt_suggestions_enabled
            || self.quitting
            || !self.connected
            || !state.in_selected_session(cid)
            || &agent.target != target
            || target.is_side_chat()
            || target.session_id.is_none()
            || agent.archived
            || chat.queue.paused()
            || chat.queue.has_pending()
            || !chat.no_execution_effects()
            || state.timing.active(target)
            || !matches!(state.tree.state(target), Ok("idle" | "completed"))
            || state.upgrades.blocked(&agent.provider).is_some()
            || self.suggestions.entries.contains_key(cid)
            || self.suggestions.attempted.get(cid) == Some(&target.execution_id)
        {
            return Ok(None);
        }
        let Some(turn) = state.history.completed_turn_id(target) else {
            return Ok(None);
        };
        let Some(answer) = agent
            .messages
            .iter()
            .rev()
            .find(|m| matches!(m.role.as_str(), "user" | "assistant"))
        else {
            return Ok(None);
        };
        if answer.id != answer_id
            || answer.status != "completed"
            || answer.role != "assistant"
            || answer.text.trim().is_empty()
            || (!target.is_main()
                && !answer
                    .timestamp_ms
                    .or(agent.completed_at_ms)
                    .is_some_and(|stamp| {
                        now()
                            .checked_sub(stamp)
                            .is_some_and(|age| age <= 172_800_000)
                    }))
        {
            return Ok(None);
        }
        let cursor = agent.provider == "cursor";
        let brief =
            (cursor && !target.is_main() && target.revision == 1).then(|| format!("brief-{cid}"));
        let user = previous_request(&agent.messages, brief.as_deref());
        if user.is_some_and(|m| {
            !m.attachments.is_empty()
                || titles::private_input(&m.text)
                || m.text.trim_start().starts_with(['/', '$', '!'])
        }) {
            return Ok(None);
        }
        let Ok(account) = chat.launch_account(state) else {
            return Ok(None);
        };
        let Some(model) = agent.actual_model.as_deref().filter(|m| !m.is_empty()) else {
            return Ok(None);
        };
        let (cwd, checkout) = self.saved_workspace(state, target)?;
        let codex = agent.provider == "codex";
        let source = if codex {
            turn.to_owned()
        } else {
            if !matches!(agent.provider.as_str(), "claude" | "cursor")
                || titles::private_input(&answer.text)
            {
                return Ok(None);
            }
            serde_json::json!({
                "previous_request":user.map(|m| excerpt(&m.text)),
                "completed_answer":excerpt(&answer.text)
            })
            .to_string()
        };
        let mut config = self
            .registry
            .prepare(
                target,
                &agent.provider,
                &agent.role,
                // Cursor includes these instructions in every ACP prompt
                // without system append. The prediction input already has them.
                if cursor { "" } else { PREDICT },
                &cwd,
                Some(model),
                codex && chat.workspace_edit() && checkout.is_some(),
            )
            .map_err(|e| e.to_string())?;
        if config.sha256 != account.digest {
            return Ok(None);
        }
        config.account = Some(account.identity.clone());
        config.prediction_only = true;
        if codex {
            // Verify the existing checkpoint without changing its policy or starting a turn.
            config.full_access = chat.permission() == FileAccess::FullAccess;
            config.verify_checkpoint = true;
            config.codex_hooks_approved = account.codex_hooks_approved;
            config.codex_workspace_approved = account.codex_workspace_approved;
            config.personal_instructions_approved = account.personal_instructions_approved;
        } else {
            config.resume = None;
            config.apply_preferences = true;
            if cursor {
                // Fresh ACP sessions otherwise inherit the CLI's default effort,
                // even when the completed worker explicitly selected Low.
                let defaults = chat.launch_defaults(&settings::defaults(&self.home)?);
                let assigned = chat.assigned_effort.as_ref();
                let Ok((selected, effort)) = agent.launch_preferences(account, &defaults, assigned)
                else {
                    return Ok(None);
                };
                if selected != model {
                    return Ok(None);
                }
                config.effort = effort;
                config.options = agent.model_options(&defaults, assigned);
            }
            // This short prediction has its own effort. Never change the
            // conversation's preferences or send an unsupported CLI value.
            if account
                .efforts
                .get(model)
                .is_some_and(|levels| levels.iter().any(|level| level == "low"))
            {
                config.effort = Some("low".into());
            }
        }
        let Some(profile) = account.cli_profile.as_deref() else {
            return Ok(None);
        };
        self.registry
            .use_cli_profile(&mut config, Some(profile))
            .map_err(|e| e.to_string())?;
        servers::prepare(&self.home, &mut config, servers::Purpose::Verification)?;
        self.suggestions
            .attempted
            .insert(cid.clone(), target.execution_id.clone());
        let current = Arc::new(target.clone());
        let prediction = Prediction {
            config,
            source,
            current: Arc::downgrade(&current),
        };
        self.suggestions.predicting.insert(cid.clone(), current);
        Ok(Some(prediction))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cursor_uses_only_its_own_initial_brief_until_a_user_replies() {
        let row = |id: &str, role: &str| -> Message {
            serde_json::from_value(serde_json::json!({
                "id":id,"text":id,"role":role,"status":"completed"
            }))
            .unwrap()
        };
        let mut messages = vec![
            row("brief-child", "system"),
            row("tool", "system"),
            row("answer", "assistant"),
        ];
        assert_eq!(previous_request(&messages, None), None);
        assert_eq!(previous_request(&messages, Some("brief-other")), None);
        assert_eq!(
            previous_request(&messages, Some("brief-child")),
            Some(&messages[0])
        );
        messages.push(row("follow-up", "user"));
        assert_eq!(
            previous_request(&messages, Some("brief-child")),
            messages.last()
        );
    }
}
