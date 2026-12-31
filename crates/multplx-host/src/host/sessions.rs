//! Workspace navigation is a change of projection. All sessions stay under
//! the same serialized owner with their existing queues, processes, routes,
//! approvals and replay receipts. It never dispatches or replaces a turn.
mod history;
use super::*;
use crate::coordinator::key;

impl Target {
    /// The store has one physical root writer. Session roots get independent
    /// generation-fenced leases under it, without making the first chat their
    /// reporting parent.
    pub(super) fn lease_parent<'a>(&'a self, parent: Option<&'a Target>) -> Option<&'a str> {
        parent.map(Target::lease_id).or_else(|| {
            (self.is_side_chat()
                || self.is_worker_thread()
                || self.is_main() && self.conversation_id != MAIN)
                .then_some(self.home_id.as_str())
        })
    }
}

impl Chat {
    pub(super) fn launch_defaults(&self, defaults: &settings::Defaults) -> settings::Selection {
        if let Some(saved) = &self.session_defaults {
            if saved.provider == self.agent.provider {
                return saved.clone();
            }
            // An explicit provider change cannot adopt another role's options.
            return settings::Selection::default();
        }
        settings::selected(defaults, &self.agent.role, &self.agent.provider)
    }
}

impl State {
    pub(super) fn preserve_session_defaults(
        &mut self,
        home: &Path,
        expected: &serde_json::Value,
    ) -> Result<(), String> {
        // Capture the pre-edit selection in the durable setup intent. A
        // failed or interrupted settings write cannot retarget a live turn.
        let previous = settings::defaults(home)?;
        if previous != settings::parse_defaults(expected)? {
            return Err("Model defaults changed. Refresh before editing.".into());
        }
        for chat in self.chats.values_mut() {
            if chat.agent.target.is_main() && chat.session_defaults.is_none() {
                chat.session_defaults = Some(chat.launch_defaults(&previous));
            }
        }
        Ok(())
    }

    pub(super) fn selected_session(&self) -> &str {
        self.selected_session.as_deref().unwrap_or(MAIN)
    }

    pub(super) fn session_of(&self, cid: &str) -> Option<&str> {
        // Group side chats under their source in the app only. Authority,
        // thread ownership and peer checks use the independent tree root.
        self.tree
            .session_of(self.side_chats.get(cid).map_or(cid, |b| b.source.as_str()))
    }

    pub(super) fn in_selected_session(&self, cid: &str) -> bool {
        self.session_of(cid) == Some(self.selected_session())
    }

    pub(super) fn same_session(&self, a: &Target, b: &Target) -> bool {
        self.tree.same_session(a, b)
    }

    /// Preserve a non-reversible binding when an explicit reset, handoff or
    /// recovery releases a provider thread. Clearing a target cannot free
    /// an old thread for a new session to adopt.
    pub(super) fn retain_thread(&mut self, target: &Target) {
        if let Some(thread) = &target.session_id {
            let chat = &self.chats[&target.conversation_id];
            let pin = key("thread", &[&chat.agent.provider, thread]);
            self.retained_threads
                .entry(pin)
                .or_insert_with(|| target.conversation_id.clone());
        }
    }

    pub(super) fn thread_in_other_session(
        &self,
        target: &Target,
        provider: &str,
        thread: &str,
    ) -> bool {
        let fresh_handoff = self
            .chats
            .get(&target.conversation_id)
            .is_some_and(Chat::needs_fresh_thread);
        // Peer membership grants no provider context. A direct worker
        // cannot give or take a session ID, even after a reset.
        let foreign = |cid: &str| {
            fresh_handoff
                || self.tree.authority_root(cid)
                    != self.tree.authority_root(&target.conversation_id)
                || (cid != target.conversation_id
                    && (target.is_worker_thread()
                        || self
                            .chats
                            .get(cid)
                            .is_some_and(|c| c.agent.target.is_worker_thread())))
        };
        self.retained_threads
            .get(&key("thread", &[provider, thread]))
            .is_some_and(|cid| foreign(cid))
            || self.chats.values().any(|chat| {
                chat.agent.provider == provider
                    && chat.agent.target.session_id.as_deref() == Some(thread)
                    && foreign(&chat.agent.target.conversation_id)
            })
    }

    /// Before showing a restored session, reconcile its identities against
    /// the authoritative assignment tree. Never reconstruct by replaying input.
    pub(super) fn validate_sessions(&self) -> Result<(), String> {
        let first = self.chats.get(MAIN).ok_or("Missing main conversation")?;
        let selected = self.selected_session();
        if !self.chats.contains_key(selected) || self.session_of(selected) != Some(selected) {
            return Err("Missing selected session.".into());
        }
        if self.side_chats.iter().any(|(cid, binding)| {
            !self.chats.contains_key(cid)
                || self
                    .chats
                    .get(&binding.source)
                    .is_none_or(|c| c.agent.target.is_side_chat())
        }) {
            return Err("Missing side chat or source.".into());
        }
        let mut roots = std::collections::BTreeSet::new();
        for id in self.tree.session_roots() {
            if !roots.insert(id) || self.session_of(id) != Some(id) || !self.chats.contains_key(id)
            {
                return Err("Invalid session history.".into());
            }
        }
        for (cid, chat) in &self.chats {
            let target = &chat.agent.target;
            let parent = self.tree.parent(target)?;
            let root = target.is_main() || target.is_side_chat() || target.is_worker_thread();
            if cid != &target.conversation_id
                || chat.queue.conversation_id() != cid
                || parent.map(|p| &p.conversation_id) != chat.agent.parent_id.as_ref()
                || self.session_of(cid).is_none()
                || parent.is_none() != root
                || (chat.agent.role == "worker") != target.is_worker_thread()
                || (target.is_worker_thread()
                    && (self.session_of(cid).is_none_or(|s| !roots.contains(s))
                        || self.projects.bound_project(target)?
                            != chat.agent.project_id.as_deref()))
                || self.side_chats.contains_key(cid) != target.is_side_chat()
                || (chat.agent.role == "side_chat") != target.is_side_chat()
                || target.is_main() != roots.contains(cid.as_str())
                || (root && target.home_id != first.agent.target.home_id)
            {
                return Err("Session ownership changed. Reconnect to the workspace.".into());
            }
        }
        Ok(())
    }

    pub(super) fn verify_session_inputs(&self, command: &Command) -> Result<(), Fault> {
        let foreign = |choice: &LibraryChoice| {
            choice
                .conversation_id
                .as_deref()
                .is_some_and(|cid| !self.in_selected_session(cid))
        };
        let mismatch = match command {
            Command::Transfer { target, parent } if !self.tree.same_authority(target, parent) => {
                return Err(Fault(
                    "stale_target",
                    "Choose a parent under the same top-level conversation.".into(),
                ));
            }
            Command::Settings { action, .. } => match action {
                SettingsAction::LibraryApply { choices, .. } => choices.iter().any(foreign),
                SettingsAction::LibraryEditLocal { choice, .. }
                | SettingsAction::LibraryAddLocal { choice, .. } => foreign(choice),
                SettingsAction::NativeApply { choices, .. } => choices.iter().any(|choice| {
                    choice
                        .conversation_id
                        .as_deref()
                        .is_some_and(|cid| !self.in_selected_session(cid))
                }),
                _ => false,
            },
            _ => false,
        };
        if mismatch {
            return Err(Fault(
                "stale_target",
                "Choose a conversation in this session.".into(),
            ));
        }
        Ok(())
    }

    /// A pristine queue includes no prior acceptance, even a removed message.
    /// Never infer this from clipped history or a generated display title.
    pub(super) fn empty_worker_thread(&self, chat: &Chat) -> bool {
        let agent = &chat.agent;
        let t = &agent.target;
        t.is_worker_thread()
            && t.execution_id == key("pending", &[&t.conversation_id])
            && t.session_id.is_none() && t.turn_id.is_none()
            && t.generation == 1 && t.revision == 1
            && !agent.archived && !agent.graph_hidden
            && agent.messages.is_empty() && agent.actual_model.is_none()
            && agent.reason.is_none() && agent.state == "idle"
            && chat.queue == QueueState::new(&t.conversation_id)
            && !chat.has_pending_effects() && chat.execution.is_none()
            && chat.handoff.is_none() && chat.permissions.is_empty()
            && chat.references.is_empty() && chat.exits.is_empty()
            && !self.timing.active(t)
            && self.tree.quiescent(t).is_ok()
            && self.tree.children(t).is_ok_and(|children| children.is_empty())
            && !self.ledger.recorded_by_assignment(t)
            && !self.side_chats.values().any(|s| s.source == t.conversation_id)
            && self.attachments.has_drafts(t) == Ok(false)
            // A user who configured an existing thread should still find it.
            && (t.conversation_id.starts_with("thread-draft-") || chat.preference_revision() == 0)
    }

    fn prepare_worker_thread(
        &self,
        lease: &Lease,
        home: &Path,
        session: &Target,
        request: &str,
        project_id: Option<&str>,
    ) -> Result<Chat, String> {
        let cid = format!("thread-{request}");
        if self.chats.contains_key(&cid) {
            return Err("The thread changed. Review the current session.".into());
        }
        let number = 1 + self
            .chats
            .values()
            .filter(|c| {
                c.agent.target.is_worker_thread() && self.same_session(session, &c.agent.target)
            })
            .count();
        let mut chat = Self::new_main(lease);
        chat.queue = QueueState::new(&cid);
        let agent = &mut chat.agent;
        agent.target.conversation_id.clone_from(&cid);
        agent.target.task_id.clone_from(&cid);
        agent.target.attempt_id = key("attempt", &[&cid]);
        agent.target.execution_id = key("pending", &[&cid]);
        agent.role = "worker".into();
        agent.name = format!("Thread {number}");
        agent.project_id = project_id.map(str::to_owned);

        // Freeze the user's worker defaults. Account, plan, model and effort
        // verification still occur at intake and launch, never by starting a
        // provider merely to open an empty chat.
        let mut choice = settings::selection(home, &agent.role, "")?;
        if choice.provider.is_empty() {
            choice
                .provider
                .clone_from(&self.chats[&session.conversation_id].agent.provider);
        }
        agent.provider.clone_from(&choice.provider);
        agent.requested_model.clone_from(&choice.model);
        chat.session_defaults = Some(choice);
        chat.assigned_permission = Some(
            self.default_permission
                .ok_or("Workspace permissions are unavailable.")?,
        );
        Ok(chat)
    }

    fn create_worker_thread(
        &mut self,
        lease: &Lease,
        home: &Path,
        session: &Target,
        request: &str,
        project_id: Option<&str>,
    ) -> Result<String, String> {
        let chat = self.prepare_worker_thread(lease, home, session, request, project_id)?;
        let agent = &chat.agent;
        let cid = agent.target.conversation_id.clone();
        self.tree.add_worker_thread(&agent.target, session, now())?;
        self.projects
            .bind_worker_thread(home, &agent.target, project_id)?;
        self.chats.insert(cid.clone(), chat);
        Ok(cid)
    }

    fn create_session(
        &mut self,
        lease: &Lease,
        request: &str,
        home: &Path,
    ) -> Result<String, String> {
        let cid = key("session", &[&lease.root_id, request]);
        let current = &self.chats[self.selected_session()];
        let mut chat = Self::new_main(lease);
        // The project carries over. The previous chat's overrides, grants,
        // context, messages, attachments and drafts do not.
        chat.agent.target.conversation_id.clone_from(&cid);
        chat.agent.target.attempt_id = key("attempt", &[&cid]);
        chat.queue = QueueState::new(&cid);
        chat.agent.project_id.clone_from(&current.agent.project_id);
        let mut choice = settings::selection(home, &chat.agent.role, "")?;
        if choice.provider.is_empty() {
            // Automatic retains the provider, with its verified default at
            // launch. Do not select an unrelated provider or copy overrides.
            choice.provider.clone_from(&current.agent.provider);
        } else {
            self.require_plan(&choice.provider)?;
            let account = self.verified_account(&choice.provider).ok_or(
                "Connect the saved orchestrator provider or change its default in Models & accounts.",
            )?;
            account.check_usage()?;
            // Verify model, effort, controls and the saved account binding
            // before accepting navigation. Launch repeats these checks.
            chat.agent.launch_preferences(account, &choice, None)?;
            chat.agent.requested_model.clone_from(&choice.model);
            chat.account = Some(account.identity.clone());
        }
        chat.agent.provider.clone_from(&choice.provider);
        chat.session_defaults = Some(choice);
        chat.assigned_permission = Some(
            self.default_permission
                .ok_or("Workspace permissions are unavailable.")?,
        );
        self.tree.add_session(&chat.agent.target, now())?;
        self.chats.insert(cid.clone(), chat);
        Ok(cid)
    }
}

impl Host {
    pub(super) fn navigate_session(
        &mut self,
        req: &Request,
        target: &Target,
        key: &str,
    ) -> Result<Reply, Fault> {
        let (expected, destination) = match &req.command {
            Command::CreateWorkspaceSession {
                expected_workspace_session_id,
                ..
            }
            | Command::PreviewWorkerThread {
                expected_workspace_session_id,
                ..
            }
            | Command::CreateWorkerThread {
                expected_workspace_session_id,
                ..
            } => (expected_workspace_session_id, None),
            Command::SelectWorkspaceSession {
                expected_workspace_session_id,
                workspace_session_id,
                ..
            } => (expected_workspace_session_id, Some(workspace_session_id)),
            _ => unreachable!(),
        };
        let state = self.store.state();
        if !target.is_main()
            || expected != state.selected_session()
            || *expected != target.conversation_id
        {
            return Err(Fault(
                "stale_target",
                "The current session changed. Refresh history.".into(),
            ));
        }
        // A previous owner may have stopped before it could settle all
        // executions. Keep every retained graph reachable for reconciliation.
        if self.quitting
            || (destination.is_none()
                && !state.pending_quits.is_empty()
                && state.chats.values().any(|c| c.execution.is_some()))
        {
            return Err(Fault(
                "blocked",
                "Resolve the interrupted shutdown in session history first.".into(),
            ));
        }
        if let Command::PreviewWorkerThread { project_id, .. } = &req.command {
            let chat = state.prepare_worker_thread(
                self.store.lease(),
                &self.home,
                target,
                &req.id,
                project_id.as_deref(),
            )?;
            let agent = self.preview_worker_preferences(chat);
            return Ok(Reply::Settings {
                id: req.id.clone(),
                value: serde_json::json!({"agent": agent, "workspace_session_id": expected}),
            });
        }
        let mut next = state.clone();
        let id = if let Command::CreateWorkerThread {
            project_id, choice, ..
        } = &req.command
        {
            let id = next.create_worker_thread(
                self.store.lease(),
                &self.home,
                target,
                &req.id,
                project_id.as_deref(),
            )?;
            if let Some(choice) = choice {
                let target = next.chats[&id].agent.target.clone();
                self.apply_worker_choice(&mut next, &target, choice, &self.provider_info())?;
            }
            id
        } else if let Some(id) = destination {
            if state.session_of(id) != Some(id.as_str()) || !state.chats.contains_key(id) {
                return Err(Fault(
                    "stale_target",
                    "Session unavailable. Refresh history.".into(),
                ));
            }
            id.clone()
        } else {
            next.create_session(self.store.lease(), &req.id, &self.home)?
        };
        if !matches!(req.command, Command::CreateWorkerThread { .. }) {
            next.selected_session = Some(id.clone());
        }
        next.validate_sessions()?;
        if destination.is_none() {
            next.check_space()?;
        }
        let saved = self.store.accept(key, req, next, "saved", &id)?;
        Ok(receipt(req.id.clone(), saved))
    }
}
