//! A provider cannot answer a model picker or authorize a billing change.
//! All awaiting children are existing, unstarted assignments. Resolve the
//! whole displayed selection, including its live catalog, in one transaction.
use super::*;

const STALE: &str = "The assignment or available models changed. Refresh the choices.";
const BLOCKED: &str = "Choose a verified model and reasoning effort for each pending assignment.";

#[derive(Clone, Serialize, Deserialize)]
pub(in crate::host) struct Pending {
    pub(super) group: String,
    pub(super) reason: String,
    pub(super) suggested: Vec<String>,
    pub(in crate::host) preferred_effort: Option<String>,
}

impl Pending {
    pub(in crate::host) fn unavailable(group: &str, provider: &str, reason: &str) -> Self {
        Self {
            group: group.into(),
            reason: format!("The saved {provider} route is unavailable. {reason}"),
            suggested: vec![],
            preferred_effort: None,
        }
    }
}

impl State {
    pub(in crate::host) fn model_options(&self) -> Vec<ModelOption> {
        let mut options = Vec::new();
        for provider in ["codex", "claude", "cursor"] {
            let Some(account) = self.verified_account(provider) else {
                continue;
            };
            if self.require_plan(provider).is_err()
                || account.check_usage().is_err()
                || self.upgrades.blocked(provider).is_some()
            {
                continue;
            }
            for model in &account.models {
                let efforts = account.efforts.get(model).cloned().unwrap_or_default();
                let controls = account.controls.get(model).cloned().unwrap_or_default();
                let mut id = key(
                    "model",
                    &[
                        provider,
                        &account.identity,
                        account.connection_id.as_deref().unwrap_or_default(),
                        &account.digest,
                        model,
                        &efforts.join("\n"),
                    ],
                );
                // Preserve references issued before dynamic controls existed.
                if !controls.is_empty() {
                    id = key(
                        "model",
                        &[
                            &id,
                            &serde_json::to_string(&controls).expect("control schema"),
                        ],
                    );
                }
                options.push(ModelOption {
                    controls,
                    id,
                    provider: provider.into(),
                    model: model.clone(),
                    efforts,
                });
            }
        }
        options
    }

    /// Count each group once for History without expanding the full model
    /// catalog or task descriptions for sessions outside the current view.
    pub(in crate::host) fn pending_model_parents(&self) -> impl Iterator<Item = &Target> {
        let mut groups = BTreeSet::new();
        self.chats.values().filter_map(move |chat| {
            let pending = chat.awaiting_model.as_ref()?;
            let parent = self.tree.parent(&chat.agent.target).ok()??;
            groups
                .insert((&parent.conversation_id, &pending.group))
                .then_some(parent)
        })
    }

    #[cfg(test)]
    pub(in crate::host) fn model_requests(&self) -> Vec<ModelRequest> {
        self.model_requests_for(self.selected_session())
    }

    pub(in crate::host) fn model_requests_for(&self, session: &str) -> Vec<ModelRequest> {
        let mut groups = BTreeMap::<_, Vec<_>>::new();
        for chat in self.chats.values() {
            if let Some(pending) = &chat.awaiting_model
                && self.session_of(&chat.agent.target.conversation_id) == Some(session)
            {
                groups
                    .entry((&chat.agent.parent_id, pending.group.as_str()))
                    .or_default()
                    .push((chat, pending));
            }
        }
        if groups.is_empty() {
            return vec![];
        }
        let options = self.model_options();
        let projects = self.projects.list();
        groups
            .into_iter()
            .filter_map(|((_, id), children)| {
                let target = self.tree.parent(&children[0].0.agent.target).ok()??.clone();
                let mut keys = vec![id];
                keys.extend(options.iter().map(|o| o.id.as_str()));
                keys.extend(
                    children
                        .iter()
                        .map(|(c, _)| c.agent.target.conversation_id.as_str()),
                );
                let revision = key("choices", &keys);
                let created_at_ms = self
                    .tree
                    .accepted_at(&children[0].0.agent.target)
                    .ok()
                    .flatten();
                let items = children
                    .into_iter()
                    .map(|(chat, choice)| {
                        let agent = &chat.agent;
                        UnresolvedModel {
                            task_id: agent.target.task_id.clone(),
                            name: agent.name.clone(),
                            role: agent.role.clone(),
                            reason: choice.reason.clone(),
                            suggested_effort: choice.preferred_effort.clone(),
                            project_name: agent
                                .project_id
                                .as_ref()
                                .and_then(|p| projects.iter().find(|s| s.id == *p))
                                .map(|p| p.name.clone()),
                            suggested: choice
                                .suggested
                                .iter()
                                .filter(|id| options.iter().any(|o| o.id == **id))
                                .cloned()
                                .collect(),
                        }
                    })
                    .collect();
                Some(ModelRequest {
                    id: id.into(),
                    revision,
                    target,
                    created_at_ms,
                    items,
                    options: options.clone(),
                })
            })
            .collect()
    }

    pub(in crate::host) fn choose_models(
        &mut self,
        parent: &Target,
        request: &str,
        revision: &str,
        choices: &[ModelChoice],
        cancel: bool,
    ) -> Result<(), Fault> {
        let stale = || Fault("stale_target", STALE.into());
        let bad = || Fault("blocked", BLOCKED.into());
        let session = self.session_of(&parent.conversation_id).ok_or_else(stale)?;
        let pending = self
            .model_requests_for(session)
            .into_iter()
            .find(|r| r.id == request && r.target == *parent && r.revision == revision)
            .ok_or_else(stale)?;
        if (cancel && !choices.is_empty()) || (!cancel && choices.len() != pending.items.len()) {
            return Err(bad());
        }
        let children: Vec<_> = self
            .tree
            .children(parent)?
            .into_iter()
            .filter(|target| {
                self.chats
                    .get(&target.conversation_id)
                    .and_then(|c| c.awaiting_model.as_ref())
                    .is_some_and(|p| p.group == request)
            })
            .collect();
        if children.len() != pending.items.len() {
            return Err(stale());
        }
        for target in children {
            let chat = &self.chats[&target.conversation_id];
            let Some(_) = &chat.awaiting_model else {
                return Err(stale());
            };
            if chat.execution.is_some()
                || target.session_id.is_some()
                || chat.account.is_some()
                || chat.agent.target != target
                || chat.queue.active().is_some()
            {
                return Err(stale());
            }
            if cancel {
                self.cancel(&target, request)?;
                continue;
            }
            let selected = choices
                .iter()
                .find(|c| c.task_id == target.task_id)
                .ok_or_else(bad)?;
            let option = pending
                .options
                .iter()
                .find(|o| o.id == selected.option_id)
                .ok_or_else(stale)?;
            let effort = selected.effort.clone();
            let account = self.verified_account(&option.provider).ok_or_else(stale)?;
            preferences::verify_choice(account, &option.model, effort.as_ref())
                .map_err(|_| bad())?;
            preferences::verify_options(account, &option.model, &selected.options)?;
            let account = account.identity.clone();
            self.tree
                .resolve_model(&target, &option.provider, &option.model)?;
            let chat = self.chat(&target)?;
            chat.agent.provider.clone_from(&option.provider);
            chat.agent.requested_model = Some(option.model.clone());
            chat.assigned_effort = Some(AssignedEffort {
                implicit_model: false,
                effort,
                options: selected.options.clone(),
            });
            chat.awaiting_model = None;
            chat.account = Some(account);
        }
        Ok(())
    }
}
