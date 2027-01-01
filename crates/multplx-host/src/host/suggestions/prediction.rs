//! On-demand predictions for a completed chat. The client only names the
//! answer. The host selects the account, model and context, never a draft.
use super::*;
use crate::providers::{Config, PREDICT, driver::CursorPreparation};

pub(in crate::host) struct Prediction {
    // Released after predict() closes the driver, even when its result is stale.
    _checkout: Option<mpsc::Sender<()>>,
    config: Config,
    preparation: Option<CursorPreparation>,
    source: String,
    current: std::sync::Weak<Target>,
    dispatched: Arc<AtomicBool>,
    completed: u64,
    main: bool,
}

impl Prediction {
    pub(in crate::host) fn run(self) -> (Option<String>, bool) {
        let current =
            || self.current.strong_count() != 0 && fresh(self.main, self.completed, now());
        let text = crate::providers::driver::predict(
            self.config,
            self.preparation,
            &self.source,
            current,
            &self.dispatched,
        );
        let retryable = matches!(text, Err(crate::providers::Error::Transport))
            && current()
            && !self.dispatched.load(Ordering::Acquire);
        (text.ok().flatten(), retryable)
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

impl Offers {
    fn checkout_guard(&mut self, state: &State, target: &Target) -> Option<mpsc::Sender<()>> {
        let owner = state.workspace_target(target).ok()?;
        let chat = state.chats.get(&owner.conversation_id)?;
        (!owner.is_main() && chat.agent.project_id.is_some())
            .then(|| self.borrow_checkout(&owner.conversation_id, &target.conversation_id))
    }
}

impl Host {
    pub(in crate::host) fn prepare_cursor(&mut self, target: &Target) {
        let state = self.store.state();
        let cid = &target.conversation_id;
        let Some(chat) = state.chats.get(cid) else {
            return;
        };
        if self.quitting
            || !self.connected
            || chat.agent.target != *target
            || target.session_id.is_none()
            || chat.agent.provider != "cursor"
            || state.preparing_side_checkout(target)
            || !state.prompt_suggestions_for(chat)
            || target.is_side_chat() && state.side_source(target).is_err()
            || state.upgrades.blocked("cursor").is_some()
            || chat
                .execution
                .as_ref()
                .is_none_or(|d| !d.submitted || d.failure.is_some() || d.lost.is_some())
            || chat.queue.state() != "busy"
            || self
                .suggestions
                .preparing
                .as_ref()
                .is_some_and(|(_, p)| !p.expired())
            || self.suggestions.entries.contains_key(cid)
            || self
                .suggestions
                .attempted
                .get(cid)
                .is_some_and(|a| a.execution == target.execution_id)
        {
            return;
        }
        if let Ok(Some(config)) = self.prediction_config(chat)
            && let Some(prepared) =
                CursorPreparation::start(config, self.suggestions.checkout_guard(state, target))
        {
            self.suggestions.preparing = Some((target.clone(), prepared));
        }
    }

    // Construct the full configuration again at use time. A changed account,
    // model, working copy or CLI cannot inherit a speculative connection.
    fn prediction_config(&self, chat: &Chat) -> Result<Option<Config>, Fault> {
        let state = self.store.state();
        let agent = &chat.agent;
        let target = &agent.target;
        let mut idle = target.clone();
        idle.turn_id = None;
        let cursor = agent.provider == "cursor";
        let Ok(account) = chat.launch_account(state) else {
            return Ok(None);
        };
        let Some(model) = agent.actual_model.as_deref().filter(|m| !m.is_empty()) else {
            return Ok(None);
        };
        let (cwd, checkout) = self.saved_workspace(state, target)?;
        let codex = agent.provider == "codex";
        let mut config = self
            .registry
            .prepare(
                &idle,
                &agent.provider,
                &agent.role,
                // For Cursor the verbatim instruction is a separate ACP text
                // block or system append. Codex receives it in thread/sample.
                if cursor { PREDICT } else { "" },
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
            // Keep the model, effort and speed that actually worked.
            // Advertised effort levels need not be available on this plan.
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
        let Some(profile) = account.cli_profile.as_deref() else {
            return Ok(None);
        };
        self.registry
            .use_cli_profile(&mut config, Some(profile))
            .map_err(|e| e.to_string())?;
        servers::prepare(&self.home, &mut config, servers::Purpose::Verification)?;
        self.check_workspace_identity(&config)?;
        Ok(Some(config))
    }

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
            || !matches!(agent.provider.as_str(), "cursor" | "codex")
            || state.preparing_side_checkout(target)
            || target.is_side_chat() && state.side_source(target).is_err()
            || target.session_id.is_none()
            || agent.archived
            || chat.queue.paused()
            || chat.queue.has_pending()
            || !chat.no_execution_effects()
            || state.timing.active(target)
            || !matches!(state.tree.state(target), Ok("idle" | "completed"))
            || state.upgrades.blocked(&agent.provider).is_some()
            || self.suggestions.entries.contains_key(cid)
            || self.suggestions.attempted.get(cid).is_some_and(|a| {
                a.execution == target.execution_id && a.dispatched.load(Ordering::Acquire)
            })
            || self
                .suggestions
                .predicting
                .get(cid)
                .is_some_and(|t| **t == *target && Arc::weak_count(t) > 0)
        {
            return Ok(None);
        }
        let Some((turn, completed)) = state.history.completed_reply(target) else {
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
            || !fresh(target.is_main(), completed, now())
            || titles::private_input(&answer.text)
        {
            return Ok(None);
        }
        let cursor = agent.provider == "cursor";
        let brief = (!target.is_main() && !target.is_side_chat() && target.revision == 1)
            .then(|| format!("brief-{cid}"));
        let user = previous_request(&agent.messages, brief.as_deref());
        if user.is_none_or(|m| {
            !m.attachments.is_empty()
                || titles::private_input(&m.text)
                || m.text.trim_start().starts_with(['/', '$', '!'])
        }) {
            return Ok(None);
        }
        let source = if !cursor {
            turn.to_owned()
        } else {
            if crate::providers::cursor::plan_notice(&answer.text) {
                return Ok(None);
            }
            serde_json::json!({
                "previous_request":user.map(|m| excerpt(&m.text)),
                "completed_answer":excerpt(&answer.text)
            })
            .to_string()
        };
        let Some(config) = self.prediction_config(chat)? else {
            return Ok(None);
        };
        let preparation = self
            .suggestions
            .preparing
            .take_if(|(t, _)| {
                t.execution_id == target.execution_id && t.conversation_id == target.conversation_id
            })
            .map(|(_, p)| p);
        let dispatched = Arc::new(AtomicBool::new(false));
        self.suggestions.attempted.insert(
            cid.clone(),
            Attempt {
                execution: target.execution_id.clone(),
                dispatched: dispatched.clone(),
            },
        );
        let current = Arc::new(target.clone());
        let prediction = Prediction {
            _checkout: self.suggestions.checkout_guard(state, target),
            config,
            preparation,
            source,
            current: Arc::downgrade(&current),
            dispatched,
            completed,
            main: target.is_main(),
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
