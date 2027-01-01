//! Provider hints belong to the foreground client only. Keeping them outside
//! State and Run means no transcript, disk image, receipt or extra execution.
use super::*;
mod prediction;

#[derive(Default)]
pub(super) struct Offers {
    entries: BTreeMap<String, Offer>,
    pub(super) attempted: BTreeMap<String, String>,
    predicting: BTreeMap<String, Arc<Target>>,
    pub(super) refresh: bool,
}

struct Offer {
    source: Target,
    provider: String,
    account: String,
    connection: Option<String>,
    preferences: Option<Preferences>,
    model: Option<String>,
    suggestion: PromptSuggestion,
}

impl State {
    pub(super) fn prompt_suggestions_for(&self, chat: &Chat) -> bool {
        self.prompt_suggestions_enabled
            && chat.agent.target.is_main()
            && self.sample_eligible(chat)
            && chat
                .queue
                .active()
                .is_some_and(|a| !titles::private_input(&a.message.text))
    }

    pub(super) fn sample_eligible(&self, chat: &Chat) -> bool {
        // The queue's durable origin handles both main and direct worker
        // messages. Delegations, reports, schedules and replies are routed.
        matches!(chat.agent.provider.as_str(), "claude" | "codex" | "cursor")
            && self.in_selected_session(&chat.agent.target.conversation_id)
            && !chat.agent.archived
            && !chat.compacting()
            && chat.permissions.is_empty()
            && !chat.queue.paused()
            && !chat.queue.has_pending()
            && chat.queue.active().is_some_and(|a| {
                chat.queue.accepted_send(&a.message.id)
                    && !chat.routed.contains(&a.message.id)
                    && !a.message.text.trim().is_empty()
                    && a.message.attachments.is_empty()
            })
    }
}

impl Offer {
    fn current(&self, state: &State, chat: &Chat) -> bool {
        let agent = &chat.agent;
        if !state.prompt_suggestions_enabled
            || !state.in_selected_session(&agent.target.conversation_id)
            || agent.archived
            || chat.queue.paused()
            || chat.queue.has_pending()
            || chat.compacting()
            || !chat.permissions.is_empty()
            || agent.provider != self.provider
            || agent.preferences != self.preferences
            || agent.actual_model != self.model
            || !chat
                .launch_account(state)
                .is_ok_and(|a| a.identity == self.account && a.connection_id == self.connection)
        {
            return false;
        }
        if let Some(active) = chat.queue.active() {
            return agent.target == self.source
                && active.provider_turn_id == self.source.turn_id
                && chat
                    .execution
                    .as_ref()
                    .is_some_and(|d| d.submitted && d.failure.is_none() && d.lost.is_none())
                && (chat.queue.state() == "busy" || active.completed_cleanly());
        }
        let mut idle = self.source.clone();
        idle.turn_id = None;
        agent.target == idle
            && chat.no_execution_effects()
            && state.history.completed_turn(&self.source)
            && matches!(state.tree.state(&idle), Ok("idle" | "completed"))
            && !state.timing.active(&idle)
    }
}

impl Offers {
    pub(super) fn project(&self, state: &State, snapshot: &mut Snapshot) {
        if !state.prompt_suggestions_enabled || self.entries.is_empty() {
            return;
        }
        for agent in &mut snapshot.agents {
            let cid = &agent.target.conversation_id;
            if matches!(
                (agent.state.as_str(), agent.target.turn_id.as_ref()),
                ("idle" | "completed", None)
            ) && agent.pending_application_approval != Some(true)
                && !agent.needs_session_recovery
                && let Some(offer) = self.entries.get(cid)
                && state
                    .chats
                    .get(cid)
                    .is_some_and(|chat| offer.current(state, chat))
            {
                agent.prompt_suggestion = Some(offer.suggestion.clone());
            }
        }
    }
}

impl Host {
    // Last, on the app-facing clone only. The answer is finished and the
    // user may queue more input immediately. Keep the live turn ID, pending
    // rows, verification and every capability gate until verified exit.
    pub(super) fn project_suggestion_reads(&self, snapshot: &mut Snapshot) {
        for agent in &mut snapshot.agents {
            if agent.state == "uncertain"
                && agent.turn_verification == Some(TurnVerification::AwaitingExit)
                && !agent.paused
                && self
                    .runs
                    .get(&agent.target.execution_id)
                    .is_some_and(|run| {
                        (run.prompt_suggestions || run.thread_title)
                            && run.target == agent.target
                            && run.execution.awaiting_prompt_suggestion()
                    })
                && self.store.state().chats[&agent.target.conversation_id]
                    .queue
                    .active()
                    .is_some_and(|a| a.completed_cleanly())
            {
                agent.state = "idle".into();
            }
        }
    }

    pub(super) fn prompt_suggestion(&mut self, id: &str, turn: &str, text: String) {
        let Some(run) = self.runs.get(id) else { return };
        let source = &run.target;
        let state = self.store.state();
        if self.quitting
            || !self.connected
            || !run.prompt_suggestions
            || run.suggestion_cancelled
            || run.probe.is_some()
            || source.turn_id.as_deref() != Some(turn)
            || source.session_id.as_deref().is_none_or(str::is_empty)
            || source.execution_id != id
            || turn.is_empty()
        {
            return;
        }
        let cid = &source.conversation_id;
        let Some(chat) = state.chats.get(cid) else {
            return;
        };
        let Ok(account) = chat.launch_account(state) else {
            return;
        };
        if chat.agent.target != *source
            || chat.agent.provider != run.provider
            || run.seen_account.as_ref() != Some(&account.identity)
            || !state.prompt_suggestions_for(chat)
            || chat
                .execution
                .as_ref()
                .is_none_or(|d| !d.submitted || d.failure.is_some() || d.lost.is_some())
            || chat.queue.active().is_none_or(|a| {
                a.provider_turn_id != source.turn_id
                    || !(chat.queue.state() == "busy" || a.completed_cleanly())
            })
        {
            return;
        }
        let Some(text) = crate::providers::suggestion_text(&text) else {
            return;
        };
        let suggestion = PromptSuggestion {
            id: crate::coordinator::key("suggestion", &[&source.owner_id, cid, id, turn]),
            text: text.to_owned(),
        };
        if self.suggestions.entries.contains_key(cid) {
            return;
        }
        self.suggestions.refresh |= chat.queue.state() == "busy";
        self.suggestions.entries.insert(
            cid.clone(),
            Offer {
                source: source.clone(),
                provider: run.provider.clone(),
                account: account.identity.clone(),
                connection: account.connection_id.clone(),
                preferences: chat.agent.preferences.clone(),
                model: chat.agent.actual_model.clone(),
                suggestion,
            },
        );
    }

    // Queue replacement and Steer can change the user's intent while
    // leaving the live provider turn ID unchanged.
    pub(super) fn clear_suggestion(&mut self, target: &Target) {
        self.suggestions.entries.remove(&target.conversation_id);
        if let Some(run) = self.runs.get_mut(&target.execution_id)
            && (run.prompt_suggestions || run.thread_title)
            && !run.suggestion_cancelled
        {
            run.suggestion_cancelled = true;
            run.execution.cancel_prompt_suggestion();
        }
    }

    pub(super) fn prune_suggestions(&mut self) {
        let state = self.store.state();
        self.suggestions.predicting.retain(|cid, target| {
            !self.quitting
                && self.connected
                && state.prompt_suggestions_enabled
                && Arc::weak_count(target) > 0
                && state.in_selected_session(cid)
                && state.chats.get(cid).is_some_and(|chat| {
                    chat.agent.target == **target
                        && !chat.agent.archived
                        && chat.no_execution_effects()
                        && !chat.queue.has_pending()
                        && !chat.queue.paused()
                        && chat.launch_account(state).is_ok()
                })
        });
        self.suggestions.attempted.retain(|cid, execution| {
            state
                .chats
                .get(cid)
                .is_some_and(|chat| chat.agent.target.execution_id == *execution)
        });
        self.suggestions.entries.retain(|cid, hint| {
            !self.quitting
                && state
                    .chats
                    .get(cid)
                    .is_some_and(|chat| hint.current(state, chat))
        });
        for run in self
            .runs
            .values_mut()
            .filter(|r| (r.prompt_suggestions || r.thread_title) && !r.suggestion_cancelled)
        {
            let chat = state.chats.get(&run.target.conversation_id);
            if self.quitting
                || chat.is_none_or(|c| {
                    !state.sample_eligible(c)
                        || (run.prompt_suggestions && !state.prompt_suggestions_enabled)
                        || c.agent.target != run.target
                        || c.launch_account(state).is_err()
                        || c.execution
                            .as_ref()
                            .is_none_or(|d| d.failure.is_some() || d.lost.is_some())
                        || matches!(c.queue.state(), "stopping" | "blocked")
                        || (c.queue.state() == "uncertain"
                            && !c.queue.active().is_some_and(|a| a.completed_cleanly()))
                })
            {
                run.suggestion_cancelled = true;
                run.execution.cancel_prompt_suggestion();
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offers_are_foreground_only_and_fenced_by_live_identity_and_turn() {
        let tmp = tempfile::tempdir().unwrap();
        let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
        assert_eq!(host.snapshot().prompt_suggestions_enabled, Some(true));
        let mut state = host.store.state().clone();
        // A prior host omitted the field for both untouched and opted-out
        // workspaces. Never reinterpret an ambiguous value as permission.
        let key = "prompt_suggestions_enabled";
        let mut old = serde_json::to_value(&state).unwrap();
        assert_eq!(old[key], true);
        old.as_object_mut().unwrap().remove(key);
        let restored = serde_json::from_value::<State>(old).unwrap();
        assert!(!restored.prompt_suggestions_enabled);
        let persisted = serde_json::to_value(&restored).unwrap();
        assert_eq!(persisted[key], false);
        assert!(
            !serde_json::from_value::<State>(persisted)
                .unwrap()
                .prompt_suggestions_enabled
        );
        state.providers.insert(
            "codex".into(),
            setup::Account {
                identity: "cli:fixture".into(),
                cli_profile: Some("a".repeat(64)),
                digest: "build".into(),
                connection_id: Some("connection".into()),
                ..Default::default()
            },
        );
        let chat = state.chats.get_mut(MAIN).unwrap();
        chat.account = Some("cli:fixture".into());
        chat.apply(
            "direct",
            &Command::Send {
                chat_reference_ids: vec![],
                target: chat.agent.target.clone(),
                text: "Review".into(),
                attachments: vec![],
                mode: BusyMode::Queue,
            },
        )
        .unwrap_or_else(|e| panic!("{}", e.1));
        let Some(QueueEffect::Start { turn_id, .. }) = chat.queue.release().unwrap() else {
            panic!()
        };
        chat.queue
            .observe(
                &turn_id,
                TurnEvent::Started {
                    provider_turn_id: "turn".into(),
                },
            )
            .unwrap();
        chat.agent.target.turn_id = Some("turn".into());
        chat.agent.target.session_id = Some("session".into());
        chat.agent.target.execution_id = "execution".into();
        chat.execution = Some(provider::Dispatch {
            submitted: true,
            ..Default::default()
        });
        let source = chat.agent.target.clone();
        state.tree.update_target(&source).unwrap();
        assert!(state.prompt_suggestions_for(&state.chats[MAIN]));
        state.prompt_suggestions_enabled = false;
        assert!(!state.prompt_suggestions_for(&state.chats[MAIN]));
        state.prompt_suggestions_enabled = true;
        assert!(state.prompt_suggestions_for(&state.chats[MAIN]));
        let offer = Offer {
            source,
            provider: "codex".into(),
            account: "cli:fixture".into(),
            connection: Some("connection".into()),
            preferences: None,
            model: None,
            suggestion: PromptSuggestion {
                id: "example".into(),
                text: "fixture-only text".into(),
            },
        };
        assert!(offer.current(&state, &state.chats[MAIN]));
        assert!(!format!("{:?}", offer.suggestion).contains("fixture-only text"));
        for mutate in [
            (|s: &mut State| s.providers.get_mut("codex").unwrap().identity = "cli:other".into())
                as fn(&mut State),
            |s| s.providers.get_mut("codex").unwrap().connection_id = Some("other".into()),
            |s| s.providers.get_mut("codex").unwrap().verification_required = true,
            |s| s.chats.get_mut(MAIN).unwrap().agent.provider = "claude".into(),
            |s| s.chats.get_mut(MAIN).unwrap().agent.actual_model = Some("other".into()),
            |s| s.chats.get_mut(MAIN).unwrap().agent.target.session_id = Some("other".into()),
            |s| s.chats.get_mut(MAIN).unwrap().agent.target.turn_id = Some("other".into()),
            |s| s.chats.get_mut(MAIN).unwrap().agent.target.execution_id = "other".into(),
            |s| {
                s.chats
                    .get_mut(MAIN)
                    .unwrap()
                    .execution
                    .as_mut()
                    .unwrap()
                    .failure = Some("failed".into())
            },
        ] {
            let mut invalid = state.clone();
            mutate(&mut invalid);
            assert!(!offer.current(&invalid, &invalid.chats[MAIN]));
        }
        host.store.commit(state).unwrap();
        host.suggestions.entries.insert(MAIN.into(), offer);
        let client = host.snapshot();
        assert_eq!(client.prompt_suggestions_enabled, Some(true));
        assert!(client.agents[0].prompt_suggestion.is_none());
        let provider = host.snapshot_for(MAIN);
        assert_eq!(provider.prompt_suggestions_enabled, None);
        assert!(provider.agents[0].prompt_suggestion.is_none());
        assert!(
            !serde_json::to_string(host.store.state())
                .unwrap()
                .contains("fixture-only text")
        );
    }
}
