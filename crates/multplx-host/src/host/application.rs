//! Preferences, approval requests and their audit history are part of the
//! leased owner image. Agent calls use the same transaction as other tools.
use super::*;
use crate::application::{CLI, Request as Action, Schema, Values, WORKER_MCP, WORKERS, controls};
use crate::tools::{MAX_INSPECT_BYTES, digest};
use serde_json::{Value, json};

mod inbox;
mod operations;
mod reads;
pub(super) use reads::{PendingRead, reader_id};
mod review;
pub(super) use inbox::ReviewEvent;

const CHANGED: &str = "The settings changed. Read the current values and try again.";
const FORBIDDEN: &str = "This action requires authorization from the user in the Mac app.";
const LIMIT: &str = "Configuration result too large. Choose a smaller scope.";

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Configuration {
    pub(super) revision: u64,
    schema: Schema,
    values: Values,
    pending: Vec<Proposal>,
    history: Vec<Entry>,
}

impl Default for Configuration {
    fn default() -> Self {
        let schema = controls();
        let values = schema
            .iter()
            .map(|(key, spec)| (key.clone(), spec.default.clone()))
            .collect();
        Self {
            revision: 0,
            schema,
            values,
            pending: vec![],
            history: vec![],
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
enum Caller {
    App,
    Cli,
    Agent {
        conversation: String,
        assignment: String,
    },
}

impl Caller {
    // Session and turn identifiers need not be retained or passed to the UI.
    // Assignment identity survives a normal turn boundary.
    fn agent(t: &Target) -> Self {
        Self::Agent {
            conversation: t.conversation_id.clone(),
            assignment: digest(&(
                &t.home_id,
                &t.task_id,
                &t.attempt_id,
                t.revision,
                t.generation,
            )),
        }
    }

    fn name(&self) -> String {
        match self {
            Self::App => "Mac app".into(),
            Self::Cli => "Local CLI".into(),
            Self::Agent { conversation, .. } => format!("Agent {conversation}"),
        }
    }

    fn check_size(&self, value: &Value) -> Result<(), String> {
        let limit = if *self == Self::App {
            MAX_FRAME_BYTES - 4096
        } else {
            MAX_INSPECT_BYTES
        };
        if value.to_string().len() > limit {
            return Err(LIMIT.into());
        }
        Ok(())
    }

    // The Mac and CLI address the selected root. A provider can keep working
    // after a switch and must always see its own conversation tree.
    fn session<'a>(&self, state: &'a State) -> Result<&'a str, String> {
        match self {
            Self::Agent { conversation, .. } => {
                state.session_of(conversation).ok_or_else(|| CHANGED.into())
            }
            _ => Ok(state.selected_session()),
        }
    }

    fn worker(&self, session: &str) -> bool {
        matches!(self, Self::Agent { conversation, .. } if conversation != session)
    }

    fn can_read_entry(&self, state: &State, session: &str, entry: &Entry) -> bool {
        entry.session == session
            && (!self.worker(session) || entry.caller == *self)
            && (self.requester().is_none()
                || entry
                    .caller
                    .requester()
                    .is_none_or(|cid| operations::visible(state, self, session, cid)))
    }

    fn can_propose(&self, config: &Configuration, session: &str, operation: &str) -> bool {
        !self.worker(session) || (config.worker_mcp() && operations::registration(operation))
    }

    fn authorize(&self, state: &State) -> Result<(), String> {
        let access = |key: &str| state.application.values.get(key) == Some(&Value::Bool(true));
        match self {
            Self::Cli if !access(CLI) => Err(FORBIDDEN.into()),
            Self::Agent { conversation, .. } => {
                let current = &state.chats.get(conversation).ok_or(CHANGED)?.agent.target;
                if current.is_side_chat()
                    || Self::agent(current) != *self
                    || matches!(state.tree.state(current)?, "cancelled" | "retired")
                {
                    return Err(CHANGED.into());
                }
                if !current.is_main() && !access(WORKERS) {
                    return Err(FORBIDDEN.into());
                }
                Ok(())
            }
            _ => Ok(()),
        }
    }
}

// Older owner images contain only the original workspace session. Keep
// direct edits and CLI requests bound even when there is no agent requester.
fn original_session() -> String {
    MAIN.into()
}

#[derive(Clone, Serialize, Deserialize)]
struct Proposal {
    #[serde(default = "original_session")]
    session: String,
    id: String,
    caller: Caller,
    operation: String,
    summary: String,
    arguments: Values,
    // Bind the effect to the reviewed state, never a browser or tool token.
    fingerprint: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    review: Option<inbox::Review>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    blocked: Option<String>,
    // Paths and commands may be displayed during a native review only.
    // Require a fresh proposal if the host restarted in the meantime.
    #[serde(skip)]
    reviewed_tools: Vec<Value>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Entry {
    #[serde(default = "original_session")]
    session: String,
    id: String,
    caller: Caller,
    operation: String,
    time_ms: u64,
    status: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    review: Option<inbox::Review>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    patch: Option<Patch>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    request_id: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Patch {
    before: Values,
    after: Values,
}

// Old owner images may be opened before the Mac registers its current
// catalog. Preserve dormant values and audit records without exposing them
// as writable preferences or reactivating an old pending edit.
fn retired_preference(key: &str) -> bool {
    matches!(
        key,
        "toolbar.terminal"
            | "toolbar.browser"
            | "browser.private_chat_links"
            | "terminal.text_size"
    )
}

fn active_preferences<T>(
    fields: &std::collections::BTreeMap<String, T>,
) -> std::collections::BTreeMap<&str, &T> {
    fields
        .iter()
        .filter(|(key, _)| !retired_preference(key))
        .map(|(key, value)| (key.as_str(), value))
        .collect()
}

impl Entry {
    fn undoable(&self, config: &Configuration) -> bool {
        self.patch.as_ref().is_some_and(|patch| {
            patch.before.get(WORKER_MCP) != Some(&Value::Bool(true))
                && patch.after.iter().all(|(key, value)| {
                    !retired_preference(key)
                        && config.values.get(key) == Some(value)
                        && config
                            .schema
                            .get(key)
                            .zip(patch.before.get(key))
                            .is_some_and(|(field, before)| field.validate(key, before).is_ok())
                })
        })
    }
}

impl Configuration {
    // A newly created workspace starts with ordinary worker edits enabled.
    // Keep the fail-closed defaults for legacy deserialization, missing fields
    // and explicit access resets. Neither server proposals nor CLI access follow.
    pub(super) fn new_workspace() -> Self {
        let mut initial = Self::default();
        initial.values.insert(WORKERS.into(), json!(true));
        initial
    }

    // Native controls are absent from the Mac preference registration.
    // Backfill a new control without inferring consent from an older one.
    fn native_controls(&mut self) -> Schema {
        let schema = controls();
        for (key, field) in &schema {
            if !self.schema.contains_key(key)
                || self
                    .values
                    .get(key)
                    .is_none_or(|v| field.validate(key, v).is_err())
            {
                self.values.insert(key.clone(), field.default.clone());
            }
        }
        if !self.worker_mcp() {
            self.values.insert(WORKER_MCP.into(), json!(false));
        }
        schema
    }

    fn worker_mcp(&self) -> bool {
        [WORKERS, WORKER_MCP]
            .iter()
            .all(|key| self.values.get(*key) == Some(&Value::Bool(true)))
    }

    fn register(&mut self, schema: &Schema, values: &Values) -> Result<(), String> {
        if schema.len() > 512
            || json!([schema, values]).to_string().len() > MAX_INSPECT_BYTES
            || values.keys().any(|key| !schema.contains_key(key))
        {
            return Err("Invalid preference registration.".into());
        }
        let mut next = self.native_controls();
        for (key, field) in schema {
            if retired_preference(key) {
                continue;
            }
            field.check(key)?;
            let initial = values.get(key).unwrap_or(&field.default);
            field.validate(key, initial)?;
            if self
                .values
                .get(key)
                .is_none_or(|old| field.validate(key, old).is_err())
            {
                self.values.insert(key.clone(), initial.clone());
            }
            next.insert(key.clone(), field.clone());
        }
        self.values
            .retain(|key, _| next.contains_key(key) || retired_preference(key));
        self.schema = next;
        Ok(())
    }

    fn read(&self, caller: &Caller, state: &State, session: &str) -> Value {
        let pending = self.pending.iter()
            .filter(|p| p.session == session && (*caller == Caller::App || p.caller == *caller))
            .map(|p| {
                if *caller != Caller::App {
                    return json!({"id":p.id,"actor":p.caller.name(),"operation":p.operation,"summary":p.summary});
                }
                let mut view = json!(p.event(state).action(state));
                view["arguments"] = json!(p.arguments);
                if !p.reviewed_tools.is_empty() {
                    view["arguments"]["reviewed_tools"] = json!(p.reviewed_tools);
                }
                view
            })
            .collect::<Vec<_>>();
        let mut budget = MAX_INSPECT_BYTES;
        let history = self
            .history
            .iter()
            .rev()
            .filter(|e| caller.can_read_entry(state, session, e))
            .map(|e| {
                let status = e.status(state);
                let actor = if *caller == Caller::App {
                    e.caller.label(state)
                } else {
                    e.caller.name()
                };
                let mut entry = json!({"id":e.id,"operation":e.operation,"actor":actor,"time_ms":e.time_ms,
                    "status":status,"undoable":e.undoable(self)});
                if *caller==Caller::App && let Some(patch)=&e.patch
                    && let Some(left)=budget.checked_sub(json!(patch).to_string().len()) {
                    entry["before"]=json!(patch.before);
                    entry["after"]=json!(patch.after);
                    budget=left;
                }
                entry
            })
            .collect::<Vec<_>>();
        let mut view = json!({"revision":self.revision,"values":active_preferences(&self.values),"schema":active_preferences(&self.schema),"pending":pending,"history":history});
        // A large chat catalog may fit discover and read separately.
        if *caller != Caller::App && view.to_string().len() > MAX_INSPECT_BYTES {
            view["schema"] = json!(null);
        }
        view
    }

    fn check_revision(&self, revision: u64) -> Result<(), String> {
        if self.revision != revision {
            return Err(CHANGED.into());
        }
        Ok(())
    }

    fn patch(
        &self,
        state: &State,
        request: &Action,
        caller: &Caller,
        session: &str,
    ) -> Result<Patch, String> {
        let (revision, after) = match request {
            Action::Set { revision, values } => (*revision, values.clone()),
            Action::Reset { revision, keys } => {
                let mut values = Values::new();
                for key in keys {
                    let spec = self
                        .schema
                        .get(key)
                        .ok_or("Unknown preference. Use discover.")?;
                    values.insert(key.clone(), spec.default.clone());
                }
                (*revision, values)
            }
            Action::Undo { id, revision } => {
                let entry = self
                    .history
                    .iter()
                    .find(|e| {
                        &e.id == id && caller.can_read_entry(state, session, e) && e.undoable(self)
                    })
                    .ok_or("This change is no longer undoable.")?;
                (
                    *revision,
                    entry.patch.as_ref().ok_or(CHANGED)?.before.clone(),
                )
            }
            _ => return Err("Expected set, reset or undo.".into()),
        };
        self.check_revision(revision)?;
        if after.get(WORKER_MCP) == Some(&Value::Bool(true))
            && (self.values.get(WORKERS) != Some(&Value::Bool(true))
                || after.get(WORKERS) == Some(&Value::Bool(false))
                || matches!(request, Action::Undo { .. }))
        {
            return Err("Enable Worker access first, then turn on Worker MCP proposals.".into());
        }
        if after.is_empty() || json!(after).to_string().len() > 32 * 1024 {
            return Err("Choose at least one preference and keep changes under 32 KiB.".into());
        }
        let mut before = Values::new();
        for (key, value) in &after {
            if retired_preference(key) {
                return Err("This preference is no longer available.".into());
            }
            let spec = self
                .schema
                .get(key)
                .ok_or("Unknown preference. Use discover.")?;
            if *caller != Caller::App && key.starts_with("application.") {
                return Err(FORBIDDEN.into());
            }
            spec.validate(key, value)?;
            before.insert(key.clone(), self.values.get(key).ok_or(CHANGED)?.clone());
        }
        Ok(Patch { before, after })
    }

    fn audit(
        &mut self,
        proposal: &Proposal,
        status: &str,
        patch: Option<Patch>,
        request_id: Option<String>,
    ) {
        self.history.push(Entry {
            session: proposal.session.clone(),
            id: proposal.id.clone(),
            caller: proposal.caller.clone(),
            operation: proposal.operation.clone(),
            time_ms: now(),
            status: status.into(),
            review: proposal.review.clone(),
            patch,
            request_id,
        });
        if let Some((index, _)) = self
            .history
            .iter()
            .enumerate()
            .rev()
            .filter(|(_, e)| e.session == proposal.session)
            .nth(64)
        {
            self.history.remove(index);
        }
    }

    fn apply(&mut self, p: &Proposal, patch: Patch) {
        self.values.extend(patch.after.clone());
        let cli = patch.after.get(CLI) == Some(&Value::Bool(false));
        let workers = patch.after.get(WORKERS) == Some(&Value::Bool(false));
        if workers && self.values.contains_key(WORKER_MCP) {
            self.values.insert(WORKER_MCP.into(), json!(false));
        }
        let proposals = patch.after.get(WORKER_MCP) == Some(&Value::Bool(false));
        if cli || workers || proposals {
            for proposal in std::mem::take(&mut self.pending) {
                if (cli && proposal.caller == Caller::Cli)
                    || (workers && proposal.caller.worker(&proposal.session))
                    || (proposals
                        && proposal.caller.worker(&proposal.session)
                        && operations::registration(&proposal.operation))
                {
                    self.audit(&proposal, "revoked", None, None);
                } else {
                    self.pending.push(proposal);
                }
            }
        }
        self.audit(p, "applied", Some(patch), None);
    }

    fn bump(&mut self) -> Result<(), String> {
        self.revision = self.revision.checked_add(1).ok_or(CHANGED)?;
        Ok(())
    }
}

fn check_turn(next: &State, actor: &Target) -> Result<(), String> {
    if next.chats[&actor.conversation_id]
        .execution
        .as_ref()
        .is_some_and(|run| run.completion.is_some())
    {
        return Err("Completion is already saved. End this turn.".into());
    }
    Ok(())
}

enum Outcome {
    Read(Value),
    Saved(Value),
    Approved(Box<Request>),
}

impl Host {
    pub(super) fn application(
        &mut self,
        req: &Request,
        target: &Target,
        request: &Action,
    ) -> Result<Reply, Fault> {
        let (caller, external);
        let input = if let Action::External { request } = request {
            caller = Caller::Cli;
            external = Action::untrusted(request.clone())?;
            &external
        } else {
            caller = Caller::App;
            request
        };
        if let Some(reply) = self.start_application_read(&req.id, target, &caller, input, None)? {
            return Ok(reply);
        }
        let mut next = self.store.state().clone();
        let id = req.id.clone();
        let key = format!("app:{id}");
        let result = match self.configure(&mut next, &caller, &key, input) {
            Err(reason) => {
                if let Action::Decide { id, allow: true } = input {
                    self.record_review_failure(id, &reason)?;
                }
                return Err(reason.into());
            }
            Ok(result) => result,
        };
        match result {
            Outcome::Read(value) => Ok(Reply::Settings { id, value }),
            Outcome::Approved(effect) => {
                if req.command.target() != Some(target) {
                    return Err(CHANGED.to_owned().into());
                }
                let result = self.handle_approved(&effect, req, Some(next.application));
                if let Err(Fault("blocked" | "invalid_state", reason)) = &result
                    && let Action::Decide { id, allow: true } = input
                {
                    self.record_review_failure(id, reason)?;
                }
                result
            }
            Outcome::Saved(value) => {
                let message = if value["status"] == "pending" {
                    format!(
                        "Approval requested in Inbox ({})",
                        value["id"].as_str().unwrap_or_default()
                    )
                } else {
                    "Saved".into()
                };
                let saved = self.store.accept(&key, req, next, "saved", &message)?;
                Ok(receipt(id, saved))
            }
        }
    }

    pub(super) fn authorize_application(&self, actor: &Target, args: &Value) -> Result<(), String> {
        let caller = Caller::agent(actor);
        let state = self.store.state();
        caller.authorize(state)?;
        // Revocation also applies before returning any cached tool receipt.
        if !actor.is_main() && !state.application.worker_mcp() {
            let request: Value = serde_json::from_str(args["request"].as_str().ok_or(FORBIDDEN)?)
                .map_err(|_| FORBIDDEN)?;
            if request["operation"].as_str().is_some_and(|name| {
                operations::registration(name) || name == "library_preview_local"
            }) {
                return Err(FORBIDDEN.into());
            }
        }
        Ok(())
    }

    pub(super) fn agent_application(
        &self,
        next: &mut State,
        actor: &Target,
        id: &str,
        request: &Action,
    ) -> Result<Value, String> {
        check_turn(next, actor)?;
        match self.configure(next, &Caller::agent(actor), id, request)? {
            Outcome::Read(v) | Outcome::Saved(v) => Ok(v),
            Outcome::Approved(_) => Err(FORBIDDEN.into()),
        }
    }

    fn configure(
        &self,
        next: &mut State,
        caller: &Caller,
        id: &str,
        request: &Action,
    ) -> Result<Outcome, String> {
        caller.authorize(next)?;
        let state = self.store.state();
        let session = caller.session(state)?;
        let config = &mut next.application;
        let read = |value: Value| {
            caller.check_size(&value)?;
            Ok(Outcome::Read(value))
        };
        let mut status = "applied";
        match request {
            Action::Read {} => return read(config.read(caller, state, session)),
            Action::Discover {} => return read(operations::discover(config, caller, session)),
            Action::Inspect {
                operation,
                arguments,
            } => return read(self.inspect_application(caller, session, operation, arguments)?),
            Action::Register { schema, values } if *caller == Caller::App => {
                config.register(schema, values)?
            }
            Action::Decide {
                id: proposal_id,
                allow,
            } if *caller == Caller::App => {
                let index = config
                    .pending
                    .iter()
                    .position(|p| &p.id == proposal_id && p.session == session)
                    .ok_or(CHANGED)?;
                let p = config.pending.remove(index);
                if !allow {
                    config.audit(&p, "denied", None, None);
                    status = "denied";
                } else {
                    if let Some(reason) = p.blocked {
                        return Err(reason);
                    }
                    p.caller.authorize(state)?;
                    if p.caller.session(state)? != session {
                        return Err(CHANGED.into());
                    }
                    if p.operation != "set" && !p.caller.can_propose(config, session, &p.operation)
                    {
                        return Err(FORBIDDEN.into());
                    }
                    if p.operation == "set" {
                        let patch = p.preference_patch(state, config)?;
                        config.apply(&p, patch);
                    } else if operations::handoff(
                        state,
                        &p.caller,
                        session,
                        &p.operation,
                        &p.arguments,
                    )? {
                        config.audit(&p, "handoff", None, None);
                        status = "handoff";
                    } else {
                        let request_id = id.strip_prefix("app:").ok_or(FORBIDDEN)?;
                        let (effect, binding, reviewed) = self.effect_for(
                            &p.caller,
                            session,
                            request_id,
                            &p.operation,
                            &p.arguments,
                        )?;
                        if binding != p.fingerprint || reviewed != p.reviewed_tools {
                            return Err(CHANGED.into());
                        }
                        config.audit(&p, "approved", None, Some(request_id.into()));
                        config.bump()?;
                        return Ok(Outcome::Approved(Box::new(effect)));
                    }
                }
            }
            Action::Register { .. } | Action::Decide { .. } | Action::External { .. } => {
                return Err(FORBIDDEN.into());
            }
            _ => {
                let (operation, args) = match request {
                    Action::Preview {
                        operation,
                        arguments,
                    }
                    | Action::Validate {
                        operation,
                        arguments,
                    }
                    | Action::Invoke {
                        operation,
                        arguments,
                    } => (operation.as_str(), arguments.clone()),
                    _ => ("set", Values::new()),
                };
                let mut p = Proposal {
                    session: session.into(),
                    id: id.into(),
                    caller: caller.clone(),
                    operation: operation.into(),
                    arguments: args.clone(),
                    summary: String::new(),
                    fingerprint: String::new(),
                    review: None,
                    blocked: None,
                    reviewed_tools: vec![],
                };
                let mut direct = false;
                let mut before = Value::Null;
                let mut patch = None;
                if matches!(operation, "set" | "reset" | "undo") {
                    let nested;
                    let input = if matches!(
                        request,
                        Action::Set { .. } | Action::Undo { .. } | Action::Reset { .. }
                    ) {
                        request
                    } else {
                        let mut input = json!(args);
                        input["action"] = json!(operation);
                        nested = Action::untrusted(input)?;
                        &nested
                    };
                    let change = config.patch(state, input, caller, session)?;
                    direct = *caller == Caller::App
                        || (matches!(caller, Caller::Agent { .. })
                            && change.after.keys().all(|key| !config.schema[key].sensitive));
                    p.operation = "set".into();
                    p.summary = match change.after.len() {
                        1 => "Update one preference.".into(),
                        count => format!("Update {count} preferences."),
                    };
                    p.fingerprint = config.fingerprint(&change);
                    before = json!(change.before);
                    p.arguments = change.after.clone();
                    patch = Some(change);
                } else {
                    if !caller.can_propose(config, session, operation) {
                        return Err(FORBIDDEN.into());
                    }
                    if caller.worker(session) && operation == "add_mcp" {
                        settings::validate_mcp_edit(args.get("server").ok_or(FORBIDDEN)?)?;
                    }
                    if !operations::handoff(state, caller, session, operation, &args)? {
                        let (_, binding, reviewed) =
                            match self.effect_for(caller, session, "preview", operation, &args) {
                                Err(reason)
                                    if matches!(caller, Caller::Agent { .. })
                                        && operations::lifecycle(operation) =>
                                {
                                    return read(operations::unavailable(
                                        self.store.state(),
                                        operation,
                                        &args,
                                        reason,
                                    ));
                                }
                                other => other?,
                            };
                        if json!([args, reviewed]).to_string().len() > 48 * 1024 {
                            return Err("Choose fewer tools in one review.".into());
                        }
                        p.reviewed_tools = reviewed;
                        p.fingerprint = binding;
                    }
                    p.summary = operations::summary(operation)?;
                }
                if matches!(request, Action::Preview { .. } | Action::Validate { .. }) {
                    if matches!(operation, "edit_mcp" | "library_edit_local")
                        || (caller.worker(session) && operations::registration(operation))
                    {
                        // Proposed paths, endpoints and arguments belong only in
                        // the native review. Return the resolved effect instead.
                        p.arguments.remove("server");
                    }
                    for tool in &mut p.reviewed_tools {
                        if let Some(fields) = tool.as_object_mut() {
                            fields.retain(|key, _| !key.starts_with("file_"))
                        }
                    }
                    return read(
                        json!({"operation":operation,"summary":p.summary,"before":before,"arguments":p.arguments,
                        "reviewed_tools":p.reviewed_tools,
                        "requires_approval":!direct,"validation":"request valid; owner rechecks at execution"}),
                    );
                }
                if direct {
                    config.apply(&p, patch.ok_or(FORBIDDEN)?);
                } else {
                    if config
                        .pending
                        .iter()
                        .filter(|p| p.session == session)
                        .count()
                        >= 12
                    {
                        return Err("Review pending application requests first.".into());
                    }
                    p.capture_review(state, Some(now()));
                    config.pending.push(p);
                    status = "pending";
                }
            }
        }
        config.bump()?;
        Ok(Outcome::Saved(
            json!({"id":id,"status":status,"revision":config.revision}),
        ))
    }
}

impl Configuration {
    fn fingerprint(&self, patch: &Patch) -> String {
        let definitions: Vec<_> = patch.after.keys().map(|k| &self.schema[k]).collect();
        digest(&(patch, definitions))
    }
}
