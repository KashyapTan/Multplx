//! Native render leases live only on this connection. SQLite owns catalog
//! revisions, active generations and documents independently of chat receipts.
use super::*;
use crate::widgets::{
    author::Uploads,
    broker::{self, Broker},
    store::{WidgetStore, unsupported_source},
};
use multplx_domain::project_registry::ProjectBinding;
use serde_json::{Value, json};
use std::{
    io::Read,
    sync::atomic::{AtomicBool, Ordering},
};

const EXPIRED: &str = "Widget mount expired.";
const DENIED: &str = "This widget operation is not authorized.";
const INVALID: &str = "Invalid widget request.";
const LIMIT: usize = 128;
const RECOVERY: &str =
    "The widget catalog could not be read. Check the workspace and refresh Widgets.";
const PENDING_LIFETIME: Duration = Duration::from_secs(60);
const IDLE_LIFETIME: Duration = Duration::from_secs(24 * 60 * 60);

mod private;

type ResultValue = Result<Value, String>;

pub(super) struct Runtime {
    mounts: BTreeMap<String, Mount>,
    private: private::Reads,
    broker: Option<Broker>,
    store: Option<WidgetStore>,
    uploads: Uploads,
    pub(super) revision: u64,
    pub(super) error: Option<&'static str>,
}

struct MountRequest<'a> {
    viewer: Option<&'a str>,
    id: &'a str,
    revision: u64,
    surface: &'a str,
    preview: bool,
}

struct Mount {
    viewer: Option<String>,
    ready: bool,
    target: Target,
    id: String,
    version: u64,
    generation: u64,
    revision: u64,
    preview: bool,
    surface: String,
    window: bool,
    project: Option<ProjectBinding>,
    sources: BTreeMap<String, String>,
    unsupported: Vec<String>,
    release_digest: Option<String>,
    live: Arc<AtomicBool>,
    created: Instant,
    last_used: Instant,
    interval: Instant,
    calls: u32,
}

impl Drop for Mount {
    fn drop(&mut self) {
        self.live.store(false, Ordering::Release);
    }
}

impl Mount {
    // The outer request must always match the latest target exactly. A new
    // provider turn on the same assignment need not restart visible frames.
    fn current(&self, target: &Target, now: Instant) -> bool {
        // A mount reply can be lost while the viewer stays connected.
        // Neither preview nor pre-ready reads may extend this deadline.
        let unexpired = if self.ready {
            now.duration_since(self.last_used) < IDLE_LIFETIME
        } else {
            now.duration_since(self.created) < PENDING_LIFETIME
        };
        let t = &self.target;
        unexpired
            && t.home_id == target.home_id
            && t.owner_id == target.owner_id
            && t.epoch == target.epoch
            && t.conversation_id == target.conversation_id
            && t.task_id == target.task_id
            && t.attempt_id == target.attempt_id
            && t.generation == target.generation
            && t.revision == target.revision
    }

    fn retained_by(&self, item: &Value) -> bool {
        if self.preview {
            item["state"] == "staging"
                && item["revision"] == self.revision
                && item["candidate"]["version"] == self.version
        } else {
            item["generation"] == self.generation
                && item["active"]["version"] == self.version
                && placed(item, &self.surface)
        }
    }

    fn admit(&mut self) -> Result<(), String> {
        let now = Instant::now();
        if now.duration_since(self.interval) >= Duration::from_secs(1) {
            self.interval = now;
            self.calls = 0;
        }
        if self.calls >= 64 {
            return Err("Too many widget requests. Try again shortly.".into());
        }
        self.calls += 1;
        self.last_used = now;
        Ok(())
    }
}

impl Runtime {
    pub(super) fn new(home: &Path) -> Self {
        // A missing registry must not create files on launch. An incompatible
        // one must not prevent chat recovery. Retry and surface errors on use.
        let (store, revision, error) = match WidgetStore::open_existing(home) {
            Ok(None) => (None, 0, None),
            Ok(Some(mut store)) => match store.revision() {
                Ok(revision) => (Some(store), revision, None),
                Err(_) => (None, 0, Some(RECOVERY)),
            },
            Err(_) => (None, 0, Some(RECOVERY)),
        };
        Self {
            mounts: BTreeMap::new(),
            private: Default::default(),
            broker: None,
            store,
            uploads: Default::default(),
            error,
            revision,
        }
    }

    fn catalog(&mut self, home: &Path) -> ResultValue {
        // The app asks for the catalog on connection, even for a new home.
        // Reading an empty catalog should leave the workspace untouched.
        if self.store.is_none() {
            self.store = WidgetStore::open_existing(home)?;
        }
        match &mut self.store {
            Some(store) => store.catalog(),
            None => Ok(json!({"revision":0,"items":[]})),
        }
    }

    fn store(&mut self, home: &Path) -> Result<&mut WidgetStore, String> {
        self.author(home).map(|(store, _)| store)
    }

    pub(super) fn author(
        &mut self,
        home: &Path,
    ) -> Result<(&mut WidgetStore, &mut Uploads), String> {
        if self.store.is_none() {
            self.store = Some(WidgetStore::open(home)?);
        }
        Ok((
            self.store.as_mut().ok_or("Widget storage unavailable.")?,
            &mut self.uploads,
        ))
    }

    pub(super) fn changed(&mut self) {
        // Notify even if rereading the revision fails after a committed edit.
        if let Some(Ok(revision)) = self.store.as_mut().map(WidgetStore::revision) {
            self.revision = revision;
            self.error = None;
        } else {
            self.error = Some(RECOVERY);
        }
    }

    fn retain(&mut self, keep: impl Fn(&Mount) -> bool) {
        let before = self.mounts.len();
        self.mounts.retain(|_, m| keep(m));
        self.expire_private_reads();
        if self.mounts.len() < before
            && let Some(broker) = &mut self.broker
        {
            broker.prune();
        }
    }

    pub(super) fn reconcile(&mut self, state: &State) {
        if !self.mounts.is_empty() {
            let target = &state.chats[state.selected_session()].agent.target;
            let now = Instant::now();
            self.retain(|mount| mount.current(target, now));
        }
    }

    // Both releases are idempotent. An old token or another viewer's
    // token discloses nothing and cannot affect a replacement instance.
    pub(super) fn cleanup(&mut self, command: &Command) -> bool {
        match command {
            Command::ReleaseWidgetViewer { viewer } => self.retain(|mount| mount.viewer != *viewer),
            Command::ReleaseWidgetMount { viewer, token } => {
                if self
                    .mounts
                    .get(&token.0)
                    .is_some_and(|m| m.viewer == *viewer)
                {
                    self.unmount(&token.0);
                }
            }
            _ => return false,
        }
        true
    }

    pub(super) fn shutdown(&mut self) {
        self.retain(|_| false);
    }

    pub(super) fn expire_private_reads(&mut self) {
        self.private.prune();
    }

    fn unmount(&mut self, token: &str) {
        let removed = self.mounts.remove(token).is_some();
        self.expire_private_reads();
        if removed && let Some(broker) = &mut self.broker {
            broker.prune();
        }
    }

    fn manage(&mut self, home: &Path, request: Value) -> ResultValue {
        let id = request["id"].as_str().ok_or(INVALID)?.to_owned();
        let item = self.store(home)?.manage(request)?;
        self.retain(|m| m.id != id || m.retained_by(&item));
        self.changed();
        Ok(item)
    }

    fn dispatch(
        &mut self,
        home: &Path,
        state: &State,
        target: &Target,
        request: &WidgetRequest,
        viewer: Option<&str>,
    ) -> ResultValue {
        self.reconcile(state);
        if let Some(token) = request.token()
            && self
                .mounts
                .get(token)
                .is_none_or(|m| m.viewer.as_deref() != viewer)
        {
            return Err(EXPIRED.into());
        }
        match request {
            WidgetRequest::Catalog {} => {
                let result = self.catalog(home);
                match &result {
                    Ok(catalog) => {
                        self.revision = catalog["revision"].as_u64().ok_or(INVALID)?;
                        self.error = None;
                    }
                    Err(_) => self.error = Some(RECOVERY),
                }
                result
            }
            WidgetRequest::LiveReady { token } => {
                let mount = self
                    .mounts
                    .get(token)
                    .filter(|m| !m.preview)
                    .ok_or(EXPIRED)?;
                if !mount.ready {
                    let ready = json!({"op":"live_ready","id":mount.id,
                        "version":mount.version,"expected_generation":mount.generation});
                    self.manage(home, ready)?;
                }
                let mount = self.mounts.get_mut(token).ok_or(EXPIRED)?;
                mount.ready = true;
                mount.last_used = Instant::now();
                Ok(Value::Null)
            }
            WidgetRequest::Manage { request } => {
                // Installation and failure decisions require an issued lease.
                match request["op"].as_str() {
                    Some("select_project") => {
                        project(state, request["project_id"].as_str().ok_or(DENIED)?)
                            .ok_or("Choose a registered project.")?;
                    }
                    Some(
                        "disable" | "enable" | "remove" | "revoke" | "restore" | "place"
                        | "rollback",
                    ) => {}
                    _ => return Err(DENIED.into()),
                }
                self.manage(home, request.clone())
            }
            WidgetRequest::Mount {
                id,
                revision,
                surface,
                preview,
            } => self.mount(
                home,
                state,
                target,
                MountRequest {
                    viewer,
                    id,
                    revision: *revision,
                    surface,
                    preview: *preview,
                },
            ),
            WidgetRequest::Unmount { token } => {
                self.unmount(token);
                Ok(Value::Null)
            }
            WidgetRequest::PreviewResult { token, ok } => {
                let mount = self
                    .mounts
                    .get(token)
                    .filter(|m| m.preview)
                    .ok_or(EXPIRED)?;
                let request = json!({
                    "op": if *ok { "activate" } else { "fail" },
                    "id":mount.id, "version":mount.version,"expected_revision":mount.revision
                });
                self.unmount(token);
                self.manage(home, request)
            }
            WidgetRequest::RuntimeError { token } => {
                let m = self
                    .mounts
                    .get(token)
                    .filter(|m| !m.preview)
                    .ok_or(EXPIRED)?;
                let request = json!({"op":"runtime_error", "id":m.id,
                    "version":m.version, "expected_generation":m.generation});
                // A rejected report must not consume the only authorization
                // for reporting that this live initializer failed.
                self.manage(home, request)?;
                self.unmount(token);
                Ok(Value::Null)
            }
            WidgetRequest::PrivateRead(read) => {
                let mount = self.mounts.get_mut(&read.token.0).ok_or(EXPIRED)?;
                mount.admit()?;
                let store = self.store.as_mut().ok_or(EXPIRED)?;
                self.private.start(mount, store, read)
            }
            WidgetRequest::PrivatePoll {
                token,
                receipt,
                credential_revision,
            } => {
                let mount = self.mounts.get_mut(&token.0).ok_or(EXPIRED)?;
                mount.admit()?;
                let store = self.store.as_mut().ok_or(EXPIRED)?;
                self.private
                    .poll(mount, store, receipt, credential_revision)
            }
            WidgetRequest::Call {
                token,
                method,
                args_json,
            } => {
                let m = self.mounts.get_mut(token).ok_or(EXPIRED)?;
                m.admit()?;
                let args: Value = serde_json::from_str(args_json).map_err(|_| INVALID)?;
                let store = self.store.as_mut().ok_or(EXPIRED)?;
                let result = call(state, m, store, &mut self.broker, method, args)?;
                let encoded = result.to_string();
                if encoded.len() > 128 * 1024 {
                    return Err("Widget result too large.".into());
                }
                Ok(json!({"result_json":encoded}))
            }
        }
    }

    fn mount(
        &mut self,
        home: &Path,
        state: &State,
        target: &Target,
        request: MountRequest<'_>,
    ) -> ResultValue {
        let MountRequest {
            viewer,
            id,
            revision,
            surface,
            preview,
        } = request;
        if self.mounts.len() >= LIMIT {
            return Err("Too many visible widgets.".into());
        }
        let store = self.store(home)?;
        let item = store.status(id)?;
        if item["revision"] != revision {
            return Err("Widget changed. Refresh before opening.".into());
        }
        let release = if preview {
            if item["enabled"] != true || item["state"] != "staging" {
                return Err(DENIED.into());
            }
            &item["candidate"]
        } else {
            if !placed(&item, surface) {
                return Err(DENIED.into());
            }
            &item["active"]
        };
        let version = release["version"].as_u64().ok_or(DENIED)?;
        let generation = item["generation"].as_u64().ok_or(DENIED)?;
        let manifest = &release["manifest"];
        if manifest["id"] != id || !contains(&manifest["surfaces"], surface) {
            return Err(DENIED.into());
        }
        let bundle = store.read(id, version)?;
        if bundle["version"] != version
            || bundle["manifest"] != *manifest
            || bundle["release_digest"] != release["release_digest"]
            || !bundle["html"].is_string()
        {
            return Err("Widget code unavailable.".into());
        }
        let grants = if preview {
            // Every release has a private document. Preview can only read it.
            json!(["storage"])
        } else {
            item["grants"].clone()
        };
        // A missing checkout leaves only Git disconnected. Never substitute
        // the current conversation's project or another available checkout.
        let project = if contains(&grants, "git.changes") {
            item["project_id"]
                .as_str()
                .and_then(|id| project(state, id))
        } else {
            None
        };
        // Only validated, named sources from the exact immutable release
        // may supply a URL. Frame arguments can never change it.
        let mut sources = BTreeMap::new();
        if let Some(entries) = manifest["sources"].as_array() {
            for source in entries {
                let name = source["name"].as_str().ok_or(INVALID)?;
                if name.starts_with("public.") && contains(&grants, name) {
                    sources.insert(
                        name.to_owned(),
                        source["url"].as_str().ok_or(INVALID)?.to_owned(),
                    );
                }
            }
        }
        // An older release may reference an unavailable source. Preserve the
        // name only to distinguish that case from undeclared frame input.
        let unsupported = manifest["permissions"]
            .as_array()
            .ok_or(INVALID)?
            .iter()
            .filter_map(Value::as_str)
            .filter(|name| {
                unsupported_source(name)
                    && !manifest["privateSources"]
                        .as_array()
                        .is_some_and(|sources| sources.iter().any(|source| source["name"] == *name))
            })
            .map(str::to_owned)
            .collect();
        let token = opaque_token()?;
        let release_digest = bundle["release_digest"].as_str();
        let now = Instant::now();
        self.mounts.insert(
            token.clone(),
            Mount {
                viewer: viewer.map(str::to_owned),
                ready: false,
                target: target.clone(),
                id: id.into(),
                version,
                generation,
                revision,
                preview,
                project,
                sources,
                unsupported,
                release_digest: release_digest.map(str::to_owned),
                surface: surface.into(),
                window: contains(&manifest["surfaces"], "window"),
                live: Arc::new(AtomicBool::new(true)),
                created: now,
                last_used: now,
                interval: now,
                calls: 0,
            },
        );
        let mut mounted = json!({"token":token, "id":id, "version":version, "revision":revision,
            "generation":generation, "manifest":manifest, "html":bundle["html"],
            "preview":preview, "grants":grants});
        if let Some(digest) = release_digest {
            mounted["release_digest"] = digest.into();
        }
        Ok(mounted)
    }
}

fn opaque_token() -> Result<String, String> {
    let mut bytes = [0u8; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(|_| "Could not issue widget access.")?;
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}

fn placed(item: &Value, surface: &str) -> bool {
    item["enabled"] == true
        && (matches!(surface, "expanded" | "window") || contains(&item["placements"], surface))
}

fn contains(list: &Value, value: &str) -> bool {
    list.as_array()
        .is_some_and(|items| items.iter().any(|item| item == value))
}

fn project(state: &State, id: &str) -> Option<ProjectBinding> {
    state
        .projects
        .bindings()
        .into_iter()
        .find(|p| p.checkout_id == id)
}

fn summary(state: &State) -> Value {
    let session = state.selected_session();
    let counts = state.session_counts(session, &state.session_questions(session));
    let mut agents = 0;
    let mut active = 0;
    for chat in state.chats.values() {
        let target = &chat.agent.target;
        if !target.is_side_chat()
            && !chat.agent.archived
            && state.in_selected_session(&target.conversation_id)
        {
            agents += 1;
            active += usize::from(chat.execution.is_some());
        }
    }
    json!({"agents":agents, "active":active, "projects":state.projects.list().len(),
        "pending":counts.questions + counts.approvals})
}

fn call(
    state: &State,
    mount: &Mount,
    store: &mut WidgetStore,
    broker: &mut Option<Broker>,
    method: &str,
    args: Value,
) -> ResultValue {
    let fields = args.as_object().ok_or(INVALID)?.len();
    let id = &mount.id;
    let version = mount.version;
    let generation = mount.generation;
    if mount.preview {
        if method == "storage.read" && fields == 0 {
            return store.preview_storage(id, version, mount.revision);
        }
        return Err(DENIED.into());
    }
    if !mount.ready && method != "storage.read" {
        return Err("Wait for this widget to finish opening.".into());
    }
    match method {
        "storage.read" | "storage.write" => store.storage(id, version, generation, method, args),
        "data.read" if fields == 1 => {
            let name = args["name"].as_str().ok_or(INVALID)?;
            let source_url = mount.sources.get(name).map(String::as_str);
            if source_url.is_none() && !matches!(name, "workspace.summary" | "git.changes") {
                if mount.unsupported.iter().any(|source| source == name) {
                    return Ok(broker::unknown_source());
                }
                return Err(DENIED.into());
            }
            store.authorize(id, version, generation, name)?;
            let binding = if name == "git.changes" {
                // Eligibility alone never supplies a checkout. A missing or
                // replaced registration yields a data-free setup hint.
                let Some(bound) = mount.project.as_ref() else {
                    return Ok(broker::missing_project());
                };
                if project(state, &bound.checkout_id).as_ref() != Some(bound) {
                    return Ok(broker::missing_project());
                }
                Some(bound)
            } else {
                None
            };
            let counts = (name == "workspace.summary").then(|| summary(state));
            Ok(broker.get_or_insert_with(Broker::default).read(
                id,
                name,
                binding,
                counts,
                source_url,
                &mount.live,
            ))
        }
        // These are proposals. Only native UI can present them and apply a
        // decision, after repeating this check against the live mount.
        "window.open" if fields == 0 && mount.window => {
            store.authorize(id, version, generation, method)?;
            Ok(args)
        }
        "agent.draft" | "notifications.propose" if fields == 1 => {
            let text = args["text"].as_str().ok_or(INVALID)?;
            let limit = if method == "agent.draft" { 4096 } else { 1024 };
            if text.trim().is_empty()
                || text.len() > limit
                || text
                    .chars()
                    .any(|c| c.is_control() && !matches!(c, '\n' | '\t'))
            {
                return Err(INVALID.into());
            }
            store.authorize(id, version, generation, method)?;
            Ok(args)
        }
        _ => Err(DENIED.into()),
    }
}

impl Host {
    pub(super) fn widget_request(
        &mut self,
        id: String,
        target: &Target,
        request: &WidgetRequest,
        viewer: Option<&str>,
    ) -> Reply {
        let result = self
            .widgets
            .dispatch(&self.home, self.store.state(), target, request, viewer)
            .and_then(settings::bounded);
        let value = match result {
            Ok(value) => json!({"ok":true,"value":value}),
            Err(message) => json!({"ok":false,"error":message}),
        };
        Reply::Settings { id, value }
    }
}

#[cfg(test)]
mod tests;
