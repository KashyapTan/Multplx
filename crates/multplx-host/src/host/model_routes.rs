//! Per-task routes come from this exact queued user input. Neither tool
//! suggestions nor a coordinator's rewritten brief can mint or replay them.
mod language;
mod picker;
use super::*;
use crate::coordinator::key;
pub(super) use picker::Pending;
use serde_json::{Value, json};
use std::collections::BTreeSet;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Grants {
    source: String,
    entries: Vec<Grant>,
    transferred: bool,
}

#[derive(Clone, Serialize, Deserialize)]
struct Grant {
    token: String,
    span: String,
    label: String,
    boundary: usize,
    // The option pins provider, verified package, identity, model and efforts.
    options: Vec<String>,
    #[serde(default)]
    efforts: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    inline_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    direction: Option<Directive>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    provider: Option<String>,
    used: bool,
}

// Only compact, fully consumed user directives can repair a missing
// reference. Existing saved grants and forwarded excerpts never acquire it.
#[derive(Clone, Serialize, Deserialize)]
enum Directive {
    Single,
    Task(String),
}

impl Directive {
    fn covers(&self, item: &BatchItem, count: usize) -> bool {
        match self {
            Self::Single => count == 1,
            Self::Task(id) => {
                let mut title = item.name.split_whitespace();
                let literal = title.next().is_some_and(|s| s.eq_ignore_ascii_case("task"));
                item.id.eq_ignore_ascii_case(id)
                    && (!literal || title.next().is_some_and(|s| s.eq_ignore_ascii_case(id)))
            }
        }
    }
}

#[derive(Default)]
pub(super) enum Decision {
    #[default]
    Role,
    Selected {
        option: ModelOption,
        effort: Option<String>,
    },
    Pending(Pending),
}

fn source(t: &Target, id: &str, text: &str) -> String {
    key(
        "input",
        &[
            &t.home_id,
            &t.conversation_id,
            &t.attempt_id,
            &t.generation.to_string(),
            &t.revision.to_string(),
            id,
            text,
        ],
    )
}

impl Grants {
    pub(super) fn bind(&mut self, target: &Target, brief: &str) {
        self.source = source(target, &format!("brief-{}", target.conversation_id), brief);
        self.transferred = true;
    }
}

impl Chat {
    fn route_key(&self) -> Option<String> {
        let active = &self.queue.active()?.message;
        Some(source(&self.agent.target, &active.id, &active.text))
    }
}

impl State {
    pub(super) fn assignment_account(
        &self,
        item: &mut BatchItem,
        assigned: Option<&AssignedEffort>,
        binding: Option<&str>,
    ) -> Result<Option<&setup::Account>, String> {
        self.require_plan(&item.provider)?;
        let account = self.verified_account(&item.provider);
        if let Some(account) = account {
            account.check_usage()?;
            account.check_model_binding(binding)?;
        }
        if item.model.is_empty() {
            item.model = account
                .ok_or("Connect the selected provider to use its default model.")?
                .models
                .first()
                .filter(|model| !model.is_empty())
                .ok_or("Choose a verified model for the selected provider.")?
                .clone();
        }
        if let Some(selection) = assigned {
            let verified =
                account.ok_or("Connect the provider saved for this role before delegating.")?;
            preferences::verify_choice(verified, &item.model, selection.effort.as_ref())?;
            preferences::verify_options(verified, &item.model, &selection.options)?;
        }
        Ok(account)
    }

    fn model_label(&self, option: &ModelOption) -> Option<&str> {
        self.verified_account(&option.provider)?
            .model_labels
            .get(&option.model)
            .map(String::as_str)
    }

    pub(super) fn capture_routes(&mut self, target: &Target) {
        let chat = &self.chats[&target.conversation_id];
        let Some(active) = chat.queue.active() else {
            return;
        };
        let Some(key) = chat.route_key() else { return };
        if chat.routes.as_ref().is_some_and(|g| g.source == key) {
            return;
        }
        let routes = if chat.routed.contains(&active.message.id) {
            None
        } else {
            let entries = language::index(&key, &active.message.text, &self.model_options(), |o| {
                self.model_label(o)
            });
            (!entries.is_empty()).then_some(Grants {
                source: key,
                entries,
                transferred: false,
            })
        };
        self.chats.get_mut(&target.conversation_id).unwrap().routes = routes;
    }

    pub(super) fn task_routes(&self, target: &Target) -> Option<Value> {
        let chat = self.chats.get(&target.conversation_id)?;
        let grants = chat.routes.as_ref()?;
        if grants.source != chat.route_key()? {
            return None;
        }
        let options = self.model_options();
        let names = language::names(&options, |o| self.model_label(o));
        let mut rows = Vec::new();
        for grant in &grants.entries {
            if grant.used {
                continue;
            }
            let mut data = json!({"ref":grant.token,"task":if grants.transferred {&grant.label}else{&grant.span}});
            if let [o] = language::current(grant, &names).as_slice()
                && grant.options.len() == 1
            {
                data["provider"] = json!(o.provider);
                data["model"] = json!(o.model);
                let efforts: Vec<_> = o
                    .efforts
                    .iter()
                    .filter(|e| grant.efforts.contains(e))
                    .collect();
                if !efforts.is_empty() {
                    data["efforts"] = json!(efforts);
                }
                if let Some(level) = grant
                    .inline_effort
                    .as_deref()
                    .and_then(|e| language::effort(grant, o, e))
                {
                    data["effort"] = json!(level);
                }
            }
            rows.push(data);
        }
        (!rows.is_empty()).then_some(Value::Array(rows))
    }

    pub(super) fn decide_routes(
        &mut self,
        parent: &Target,
        batch: &str,
        items: &[BatchItem],
        schedule: &[crate::tools::Schedule],
    ) -> Result<Vec<(Decision, Option<Grants>)>, String> {
        const EXPIRED: &str = "That model reference changed or was already used. Inspect this turn and check existing assignments.";
        let catalog = self.model_options();
        let names = language::names(&catalog, |o| self.model_label(o));
        let chat = self.chat(parent)?;
        let active = chat.route_key();
        let grants = chat
            .routes
            .as_mut()
            .filter(|g| Some(&g.source) == active.as_ref());
        let entries = grants
            .as_ref()
            .map(|g| g.entries.as_slice())
            .unwrap_or_default();
        let mut direct = BTreeSet::new();
        let mut reserved = BTreeSet::new();
        let mut forwarded = BTreeSet::new();
        let mut conflict = BTreeSet::new();
        let mut routes = Vec::new();
        let mut named = Vec::new();
        // Detect both ends of a conflicting assignment before committing
        // any child. Do not spend the other side of a swap automatically.
        for (index, item) in items.iter().enumerate() {
            let plan = schedule.get(index);
            let legacy = item
                .model
                .starts_with("route-")
                .then_some(item.model.as_str());
            let (old_ref, old_effort) = legacy.map_or((None, None), |s| {
                let mut parts = s.splitn(2, ':');
                (parts.next(), parts.next())
            });
            let supplied = plan.and_then(|p| p.task_route.as_deref()).or(old_ref);
            // A generic ask can be the orchestrator's inability to map a
            // display name. Never override an explicit choice request,
            // forwarded route, conflicting task binding or competing match.
            let reference = if matches!(supplied, None | Some("ask" | "route-ask"))
                && grants.as_ref().is_some_and(|g| !g.transferred)
                && plan.is_none_or(|p| p.forward_routes.is_empty())
                && let [grant] = entries
                && !grant.used
                && let Some(direction) = &grant.direction
                && direction.covers(item, items.len())
                && items
                    .iter()
                    .filter(|i| direction.covers(i, items.len()))
                    .count()
                    == 1
            {
                Some(grant.token.as_str())
            } else {
                supplied
            };
            let effort = plan.and_then(|p| p.effort.as_deref()).or(old_effort);
            let legacy = if old_ref == Some("route-ask") && reference != supplied {
                reference
            } else {
                old_ref
            };
            if effort.is_some() && reference.is_none() {
                return Err("Link an explicit effort to this task's user model choice, or omit it to use role defaults.".into());
            }
            if let Some(reference) = reference {
                let labels = language::labels(item, entries);
                if matches!(reference, "ask" | "route-ask") {
                    // An unresolved choice can mention several alternatives.
                    // Reserve the whole referenced clause, including alternatives
                    // preceding the task name. Clear siblings can still start.
                    let clauses: BTreeSet<_> = entries
                        .iter()
                        .filter(|g| labels.contains(&g.token))
                        .map(|g| g.boundary)
                        .collect();
                    reserved.extend(
                        entries
                            .iter()
                            .filter(|g| clauses.is_empty() || clauses.contains(&g.boundary))
                            .map(|g| g.token.clone()),
                    );
                } else {
                    named.push((reference, labels));
                }
            }
            routes.push((item, plan, reference, legacy, effort, old_effort));
        }
        for (reference, labels) in &named {
            // A caller can submit one item at a time. If its literal
            // label is confined to another sentence, hold the choice
            // even before the other assignment is submitted. Within
            // one sentence a user correction may cite both alternatives.
            let different_clause =
                entries
                    .iter()
                    .find(|g| g.token == *reference)
                    .is_some_and(|selected| {
                        !entries
                            .iter()
                            .any(|g| g.boundary == selected.boundary && labels.contains(&g.token))
                    });
            let swapped = !labels.is_empty()
                && !labels.iter().any(|token| token == reference)
                && (different_clause
                    || named
                        .iter()
                        .any(|(other, _)| labels.iter().any(|token| token == other)));
            // One reference may intentionally serve several tasks.
            // Hold it only when the same literal task also has a
            // competing reference and another task claimed this one.
            let reused = labels.iter().any(|token| token != reference)
                && named.iter().filter(|(r, _)| r == reference).count() > 1;
            if swapped || reused {
                conflict.extend(labels.iter().cloned());
                conflict.insert((*reference).to_owned());
            }
        }
        let mut result = Vec::new();
        for (item, plan, reference, legacy, effort, old_effort) in routes {
            let mut transfer = None;
            if let Some(plan) = plan.filter(|p| !p.forward_routes.is_empty()) {
                if !matches!(item.role.as_str(), "coordinator" | "sub-orchestrator")
                    || grants.as_ref().is_none_or(|g| g.transferred)
                    || chat
                        .agent
                        .project_id
                        .as_ref()
                        .is_some_and(|p| item.project_id.as_ref().is_some_and(|id| id != p))
                {
                    return Err(
                        "Only an in-scope coordinator can receive delegated model references."
                            .into(),
                    );
                }
                let mut subset = Vec::new();
                for token in &plan.forward_routes {
                    let grant = entries
                        .iter()
                        .find(|g| g.token == *token && !g.used)
                        .ok_or(EXPIRED)?;
                    if !forwarded.insert(token.clone()) || direct.contains(token) {
                        return Err(EXPIRED.into());
                    }
                    subset.push(grant.clone());
                }
                transfer = Some(Grants {
                    source: String::new(),
                    transferred: true,
                    entries: subset,
                });
            }
            let choice = match reference {
                None => Decision::Role,
                Some("ask" | "route-ask") => Decision::Pending(Pending {
                    group: batch.into(),
                    reason: "Choose the model for this assignment.".into(),
                    suggested: vec![],
                    preferred_effort: effort
                        .filter(|e| entries.iter().any(|g| g.efforts.iter().any(|f| f == e)))
                        .map(str::to_owned),
                }),
                Some(reference) => {
                    let grant = entries
                        .iter()
                        .find(|g| g.token == reference && !g.used)
                        .ok_or(EXPIRED)?;
                    if forwarded.contains(reference) {
                        return Err(EXPIRED.into());
                    }
                    direct.insert(reference.to_owned());
                    let matches = language::current(grant, &names);
                    let conflict =
                        conflict.contains(reference) || legacy.is_some_and(|r| r != reference);
                    let requested = effort.or(grant.inline_effort.as_deref());
                    let level =
                        requested.and_then(|e| language::effort(grant, matches.first()?, e));
                    if let [option] = matches.as_slice()
                        && grant.options.len() == 1
                        && !conflict
                        && language::matches_provider(&item.provider, &option.provider)
                        && (language::matches_model(&item.model, grant, option) || legacy.is_some())
                        && (requested.is_none() || level.is_some())
                        && old_effort.is_none_or(|e| language::effort(grant, option, e) == level)
                    {
                        Decision::Selected {
                            option: (*option).clone(),
                            effort: level.map(str::to_owned),
                        }
                    } else {
                        let reason = if matches.is_empty() {
                            "The requested model is unavailable. Choose a verified alternative or cancel."
                        } else if matches.len() > 1 {
                            "Several available models match this request."
                        } else {
                            "Confirm which model and effort to use for this assignment."
                        };
                        Decision::Pending(Pending {
                            group: batch.into(),
                            reason: reason.into(),
                            suggested: grant.options.clone(),
                            preferred_effort: level.map(str::to_owned),
                        })
                    }
                }
            };
            result.push((choice, transfer));
        }
        // A shared request may cover siblings in this one batch. No later
        // call can spend it, even after a picker cancellation or restart.
        if let Some(grants) = grants {
            for g in &mut grants.entries {
                if direct.contains(&g.token)
                    || forwarded.contains(&g.token)
                    || reserved.contains(&g.token)
                    || conflict.contains(&g.token)
                {
                    g.used = true;
                }
            }
        }
        Ok(result)
    }
}

#[cfg(test)]
mod tests;
