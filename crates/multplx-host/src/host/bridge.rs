//! Multplx library operations share the authenticated provider call path.
//! Only this owner can decide which reviewed item is in scope, record a
//! one-time authorization and hand off work. I/O threads cannot mutate chat
//! state. Neither tool outputs nor raw arguments belong in durable receipts.
use super::*;
use crate::library::mcp::Output;
use crate::tools::{self, LibraryAction};
use serde_json::{Value, json};
use std::sync::atomic::{AtomicBool, Ordering};

mod access;
pub(super) use access::{Access, Scope};

const CHANGED: &str =
    "Tool access changed or is unavailable. Check the current project and library in Settings.";
const PREFIX: &str = "mx-library-";

pub(super) fn reserved(id: &str) -> bool {
    id.starts_with(PREFIX)
}

#[derive(Default)]
pub(super) struct Pending {
    reviews: BTreeMap<String, Review>,
    running: BTreeMap<String, Job>,
}

/// Session generations are issued by the stores that own credentials.
/// They are neither derived from nor interchangeable with a secret.
#[derive(Clone, Default, PartialEq)]
struct Grant {
    id: String,
    revision: String,
    oauth: u64,
    environment: u64,
}

impl Grant {
    fn capture(home: &Path, id: &str, revision: &str) -> Self {
        Self {
            id: id.into(),
            revision: revision.into(),
            oauth: crate::library::auth::generation(home, id, revision),
            environment: crate::library::secrets::generation(home, id, revision),
        }
    }

    fn current(&self, home: &Path) -> bool {
        Self::capture(home, &self.id, &self.revision) == *self
    }
}

#[derive(Clone, Default)]
pub(super) struct Listed {
    grant: Grant,
    catalog: String,
    schemas: Arc<BTreeMap<String, String>>,
}

impl Listed {
    // Retain only the schemas actually shown to this execution. A failed
    // refresh, edited catalog or account change drops all previous pages.
    fn page(previous: Option<Self>, grant: Grant, view: &Value) -> Option<Self> {
        let catalog = view["catalog_digest"].as_str()?;
        let mut listing = previous
            .filter(|p| p.grant == grant && p.catalog == catalog)
            .unwrap_or_else(|| Self {
                grant,
                catalog: catalog.into(),
                schemas: Default::default(),
            });
        let schemas = Arc::make_mut(&mut listing.schemas);
        for tool in view["tools"].as_array()? {
            schemas.insert(
                tool["name"].as_str()?.into(),
                tool["schema_digest"].as_str()?.into(),
            );
        }
        Some(listing)
    }

    fn authorize(&self, home: &Path, tool: &str, digest: &str) -> Result<Grant, Fault> {
        if !self.grant.current(home) || self.schemas.get(tool).map(String::as_str) != Some(digest) {
            return Err(Fault(
                "stale_tool",
                "List the server's current tools before requesting this call.".into(),
            ));
        }
        Ok(self.grant.clone())
    }
}

struct Review {
    grant: Grant,
    target: Target,
    call: String,
    action: LibraryAction,
    preview: String,
}

struct Job {
    integration: Option<crate::providers::common::Integration>,
    reads_skill: bool,
    grant: Option<Grant>,
    target: Target,
    call: String,
    item: Option<String>,
    listing: Option<String>,
    cancelled: Arc<AtomicBool>,
}

impl Job {
    fn result(
        &self,
        home: &Path,
        live: bool,
        result: Result<Output, String>,
    ) -> Result<Output, Fault> {
        // A rejected OAuth token also invalidates its generation. Explain
        // sign-in without returning data from the previous service account.
        if self.grant.as_ref().is_some_and(|g| !g.current(home)) {
            let mut message = String::from(
                "Service access changed. Check sign-in in the tools library, then list tools again.",
            );
            if self.listing.is_none() {
                message.push_str(" The call may have run. Check the service before retrying.");
            }
            return Err(Fault("stale_tool", message));
        }
        if !live || self.cancelled.load(Ordering::Acquire) {
            return Err(Fault(
                "interrupted",
                "Library access was interrupted. Check external effects before retrying.".into(),
            ));
        }
        result.map_err(|reason| Fault("library", reason))
    }
}

impl Drop for Job {
    fn drop(&mut self) {
        self.cancelled.store(true, Ordering::Release);
    }
}

// Only a checked instruction read is evidence of automatic skill use.
// Never copy references, arguments, paths or returned instructions into chat.
fn skill_activity(response: &Result<Value, Fault>, selected: bool) -> (String, &'static str) {
    let Ok(value) = response else {
        return ("Skill read".into(), "failed");
    };
    let label = if selected {
        "Selected skill read"
    } else {
        "Automatic skill read"
    };
    let name = value["name"].as_str().filter(|name| {
        (1..=128).contains(&name.len())
            && name
                .chars()
                .all(|c| c.is_alphanumeric() || "._-".contains(c))
            && !crate::library::skills::sensitive(name)
    });
    let text = name.map_or_else(|| label.to_owned(), |name| format!("{label} · {name}"));
    (text, "completed")
}

impl State {
    // Only the current, authorized job reaches this point. Keep originals on
    // collapsed system activity, separate from receipt text and public replies.
    fn record_library_output(
        &mut self,
        home: &Path,
        target: &Target,
        id: &str,
        output: &mut Output,
    ) -> Result<(), String> {
        let success = output.value["isError"] == false;
        let mut images = vec![];
        if success && !output.images.is_empty() {
            let originals = std::mem::take(&mut output.images);
            let count = originals.len();
            images = self
                .capture_images(home, target, originals)
                .unwrap_or_default();
            if images.len() < count {
                output.warn();
            }
        }
        if !images.is_empty() {
            output.value["images"] = Value::Array(images.iter().map(|image| {
                json!({"id":tools::image_handle(target, image),"mime":image.mime,"size":image.size})
            }).collect());
            output.value["image_hint"] = json!(
                "Use the image delivery action show with only the requested image IDs. Keep intermediate images in tool activity."
            );
        }
        // Still enforce the inline limit if the descriptor schema grows.
        if output.value.to_string().len() > tools::MAX_INSPECT_BYTES {
            output.value["content"] = json!([]);
            if let Some(fields) = output.value.as_object_mut() {
                fields.remove("structuredContent");
            }
            output.warn();
        }
        self.chat(target)?.agent.messages.push(Message {
            id: format!("{}:tool:library:{id}", target.execution_id),
            timestamp_ms: Some(now()),
            images,
            actual_model: None,
            role: "system".into(),
            text: if output.omitted {
                "Integration tool · Some result content could not be displayed".into()
            } else {
                "Integration tool".into()
            },
            status: if success { "completed" } else { "failed" }.into(),
            attachments: vec![],
        });
        Ok(())
    }
}

impl Host {
    pub(super) fn has_library_io(&self, target: Option<&Target>) -> bool {
        self.bridge
            .running
            .values()
            .any(|job| target.is_none_or(|t| t == &job.target))
    }

    pub(super) fn bridge_pending(&self, target: &Target) -> bool {
        self.secrets.waiting(target)
            || self.has_library_io(Some(target))
            || self.bridge.reviews.values().any(|r| r.target == *target)
    }

    pub(super) fn drain_library(&mut self) -> Result<(), Fault> {
        self.cancel_bridges();
        let pending = self
            .bridge
            .reviews
            .values()
            .map(|r| r.target.clone())
            .collect::<Vec<_>>();
        for target in pending {
            self.stop_library(&target)?;
        }
        Ok(())
    }

    fn access(&self, target: &Target) -> Result<&Arc<Access>, String> {
        let state = self.store.state();
        let chat = state.chats.get(&target.conversation_id).ok_or(CHANGED)?;
        let run = self.runs.get(&target.execution_id).ok_or(CHANGED)?;
        let dispatch = chat.execution.as_ref().ok_or(CHANGED)?;
        let account = chat.launch_account(state)?;
        if self.quitting
            || target.is_side_chat()
            || chat.agent.target != *target
            || run.target != *target
            || run.probe.is_some()
            || run.provider != chat.agent.provider
            || run.seen_account.as_ref() != Some(&account.identity)
            || !matches!(chat.queue.state(), "busy" | "blocked")
            || !dispatch.submitted
            || dispatch.failure.is_some()
            || dispatch.terminal.is_some()
            || dispatch.completion.is_some()
        {
            return Err(CHANGED.into());
        }
        dispatch
            .library
            .as_ref()
            .filter(|access| access.matches(chat))
            .ok_or_else(|| CHANGED.into())
    }

    pub(super) fn decorate_bridge_prompts(&self, questions: &mut [Question]) {
        for q in questions {
            if q.kind == "permission"
                && q.status == "pending"
                && let Some(review) = self.bridge.reviews.get(&q.id)
                && review.target == q.target
            {
                q.text.clone_from(&review.preview);
            }
        }
    }

    pub(super) fn request_library(
        &mut self,
        mut state: State,
        target: &Target,
        call: &str,
        intent: &(&str, &Value),
        action: LibraryAction,
    ) -> Result<(), Fault> {
        let access = self.access(target)?;
        let id = state.chats[&target.conversation_id].tool_receipt(call);
        let key = format!("tool:{id}");
        if self.bridge.running.len() + self.bridge.reviews.len() >= 32
            || self.has_library_io(Some(target))
        {
            return Err(Fault(
                "busy",
                "Wait for the current library operation to finish.".into(),
            ));
        }
        // Do not send an unlisted tool or a fabricated schema to the human as
        // if it were verified. The client checks the fresh schema again.
        if let LibraryAction::Call {
            id: server,
            tool,
            arguments,
            schema_digest,
        } = &action
        {
            let dispatch = state
                .chat(target)?
                .execution
                .as_ref()
                .ok_or(CHANGED.to_owned())?;
            let grant = dispatch
                .listed
                .get(server)
                .ok_or_else(|| {
                    Fault(
                        "stale_tool",
                        "List this server’s tools before requesting a call.".into(),
                    )
                })?
                .authorize(&self.home, tool, schema_digest)?;
            let Some((reason, preview)) =
                access.review(&state.chat(target)?.agent.name, server, tool, arguments)?
            else {
                // Authorization comes from this execution's effective grant.
                // Commit the same durable receipt and revalidate the listing,
                // credentials, checkout, source and schema before dispatch.
                self.store.accept(&key, intent, state, "library", "")?;
                return self.run_library(target, call, action, Some(grant));
            };
            let prompt = format!("{PREFIX}{id}");
            if !state.request_permission_with_reason(Question {
                id: prompt.clone(),
                target: target.clone(),
                kind: "permission".into(),
                choices: vec![],
                text:
                    "One MCP tool call through Multplx. Arguments are available only during review."
                        .into(),
                status: "pending".into(),
            }, Some(reason))? {
                return Err(Fault(
                    "duplicate",
                    "This request is already pending.".into(),
                ));
            }
            state.check_space_for(&target.conversation_id)?;
            self.store.accept(&key, intent, state, "library", "")?;
            self.bridge.reviews.insert(
                prompt,
                Review {
                    grant,
                    target: target.clone(),
                    call: call.into(),
                    action,
                    preview,
                },
            );
        } else {
            self.store.accept(&key, intent, state, "library", "")?;
            self.run_library(target, call, action, None)?;
        }
        Ok(())
    }

    pub(super) fn library_decision(
        &mut self,
        target: &Target,
        id: &str,
        allow: bool,
    ) -> Result<(), Fault> {
        // Called only after Command::Decide has committed the human choice.
        let mut state = self.store.state().clone();
        if !state
            .chat(target)?
            .permissions
            .iter()
            .any(|q| q.id == id && q.target == *target && q.status == "saved")
            || !state.resolve_permission(target, id)?
        {
            return Err(Fault("stale_target", CHANGED.into()));
        }
        self.store.commit(state)?;
        let review = self
            .bridge
            .reviews
            .remove(id)
            .filter(|review| review.target == *target)
            .ok_or_else(|| Fault("stale_target", CHANGED.into()))?;
        let failure = if allow {
            match self.run_library(target, &review.call, review.action, Some(review.grant)) {
                Ok(()) => return Ok(()),
                Err(e) => e,
            }
        } else {
            Fault(
                "denied",
                "The user declined this MCP call. Do not retry.".into(),
            )
        };
        self.reply_library(target, &review.call, Err(failure))
    }

    fn run_library(
        &mut self,
        target: &Target,
        call: &str,
        action: LibraryAction,
        approved: Option<Grant>,
    ) -> Result<(), Fault> {
        let access = self.access(target)?.clone();
        let state = self.store.state();
        let home = self.home.clone();
        let projects = state.projects.clone();
        let updates = self.updates.clone();
        let id = state.chats[&target.conversation_id].tool_receipt(call);
        let item = access.original(&action)?.map(str::to_owned);
        let integration = access.integration(&action);
        let (listing, grant) = match &action {
            LibraryAction::List { id, .. } => (Some(id.clone()), Some(access.grant(&home, id)?)),
            LibraryAction::Call { id, .. } => {
                let grant = access.grant(&home, id)?;
                if approved.as_ref() != Some(&grant) {
                    return Err(Fault(
                        "stale_tool",
                        "Service sign-in changed. List tools again and request new approval."
                            .into(),
                    ));
                }
                (None, Some(grant))
            }
            _ => (None, None),
        };
        let reads_skill = matches!(&action, LibraryAction::Read { reference, .. }
            if reference.as_deref().is_none_or(|path| path == "SKILL.md"));
        let binding = grant.clone();
        let cancelled = Arc::new(AtomicBool::new(false));
        let signal = cancelled.clone();
        let key = id.clone();
        let actor = target.clone();
        std::thread::Builder::new()
            .name("multplx-library".into())
            .spawn(move || {
                let result = access
                    .execute(&home, &projects, &actor, action, &|| {
                        signal.load(Ordering::Acquire)
                            || binding.as_ref().is_some_and(|g| !g.current(&home))
                    })
                    .and_then(|v| {
                        if v.value.to_string().len() <= tools::MAX_INSPECT_BYTES {
                            Ok(v)
                        } else {
                            Err("Library response is too large.".into())
                        }
                    });
                let _ = updates.send(Update::Library(key, result));
            })
            .map_err(|_| Fault("busy", "Unable to start the library operation.".into()))?;
        self.bridge.running.insert(
            id,
            Job {
                integration,
                reads_skill,
                grant,
                target: target.clone(),
                call: call.into(),
                item,
                listing,
                cancelled,
            },
        );
        Ok(())
    }

    fn reply_library(
        &mut self,
        target: &Target,
        call: &str,
        response: Result<Value, Fault>,
    ) -> Result<(), Fault> {
        let error = response.is_err() || response.as_ref().is_ok_and(|v| v["isError"] == true);
        let result =
            response.unwrap_or_else(|Fault(code, message)| json!({"code":code,"message":message}));
        self.submit(
            target,
            Control::ToolResult {
                id: call.into(),
                result,
                error,
            },
        )
    }

    pub(super) fn finish_library(
        &mut self,
        id: &str,
        result: Result<Output, String>,
    ) -> Result<(), Fault> {
        let Some(job) = self.bridge.running.remove(id) else {
            return Ok(());
        };
        self.store.verify()?;
        if self.store.state().check(&job.target).is_err()
            || !self.runs.contains_key(&job.target.execution_id)
        {
            return Ok(());
        }
        let mut response = job.result(&self.home, self.access(&job.target).is_ok(), result);
        if let (Some(grant), Ok(output)) = (&job.grant, &mut response)
            && job.listing.is_none()
        {
            let mut state = self.store.state().clone();
            let mut changed = false;
            if let Some(source) = &job.integration
                && output.value["isError"] == false
            {
                if let Some(pull) =
                    crate::pull_requests::CreatedPull::integration(&source.tool, &output.value)
                {
                    state
                        .chat(&job.target)?
                        .created_pulls
                        .insert(pull.url(), now());
                }
                let account = self.runs[&job.target.execution_id].seen_account.as_deref();
                state.observe_integration(
                    &job.target,
                    account,
                    source,
                    Some(observations::LibraryUse {
                        id: grant.id.clone(),
                        revision: grant.revision.clone(),
                        credentials: (grant.oauth, grant.environment),
                    }),
                );
                changed = true;
            }
            if output.omitted || !output.images.is_empty() {
                state.record_library_output(&self.home, &job.target, id, output)?;
                changed = true;
            }
            if changed {
                self.store.commit(state)?;
            }
        }
        let response = response.map(|output| output.value);
        if job.reads_skill {
            let mut state = self.store.state().clone();
            let chat = state.chat(&job.target)?;
            if let Some(active) = chat.queue.active() {
                let selected = job.item.as_ref().is_some_and(|item| {
                    let prefix = format!("skill_{item}_");
                    active
                        .message
                        .attachments
                        .iter()
                        .any(|r| r.starts_with(&prefix))
                });
                let (text, status) = skill_activity(&response, selected);
                chat.agent.messages.push(Message {
                    id: format!("{}:tool:skill-read:{id}", job.target.execution_id),
                    timestamp_ms: Some(now()),
                    images: vec![],
                    actual_model: None,
                    role: "system".into(),
                    text,
                    status: status.into(),
                    attachments: vec![],
                });
                self.store.commit(state)?;
            }
        }
        if let Some(server) = &job.listing {
            let mut state = self.store.state().clone();
            if let Some(dispatch) = state.chat(&job.target)?.execution.as_mut() {
                let previous = dispatch.listed.remove(server);
                if let Ok(view) = &response
                    && let Some(grant) = job.grant.clone()
                    && let Some(listing) = Listed::page(previous, grant, view)
                {
                    dispatch.listed.insert(server.clone(), listing);
                }
                self.store.commit(state)?;
            }
        }
        self.reply_library(&job.target, &job.call, response)
    }

    pub(super) fn interrupt_library_io(&self, action: &SettingsAction) {
        for job in self.bridge.running.values() {
            let touched = job.item.as_ref().is_none_or(|item| match action {
                SettingsAction::LibraryApply { choices, .. } => {
                    choices.iter().any(|choice| &choice.id == item)
                }
                SettingsAction::LibraryEditLocal { id, .. }
                | SettingsAction::LibraryRemove { id, .. }
                | SettingsAction::LibraryForgetEnvironment { id, .. } => id == item,
                _ => false,
            });
            if touched {
                job.cancelled.store(true, Ordering::Release);
            }
        }
    }

    pub(super) fn cancel_bridges(&mut self) {
        for job in self.bridge.running.values() {
            if self.access(&job.target).is_err() {
                job.cancelled.store(true, Ordering::Release);
            }
        }
        self.bridge
            .reviews
            .retain(|_, review| self.runs.contains_key(&review.target.execution_id));
    }

    pub(super) fn stop_library(&mut self, target: &Target) -> Result<(), Fault> {
        for job in self
            .bridge
            .running
            .values()
            .filter(|job| job.target == *target)
        {
            job.cancelled.store(true, Ordering::Release);
        }
        if let Some(id) = self
            .bridge
            .reviews
            .iter()
            .find(|(_, r)| r.target == *target)
            .map(|(id, _)| id.clone())
        {
            let mut state = self.store.state().clone();
            state.resolve_permission(target, &id)?;
            self.store.commit(state)?;
            self.bridge.reviews.remove(&id);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests;
