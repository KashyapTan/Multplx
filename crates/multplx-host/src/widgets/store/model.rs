use super::{DENIED, INVALID, Result, STALE, Safe, UNAVAILABLE};
use serde::{Deserialize, Serialize};
use serde_json::Value;

const SURFACES: &[&str] = &[
    "widget",
    "expanded",
    "sidebar",
    "chat",
    "composer",
    "workspace",
    "window",
    "inspector",
];
const PERMISSIONS: &[&str] = &[
    "storage",
    "git.changes",
    "workspace.summary",
    "agent.draft",
    "window.open",
    "notifications.propose",
];

pub(super) fn text(s: &str, max: usize) -> bool {
    !s.is_empty() && s.trim() == s && s.len() <= max && !s.chars().any(char::is_control)
}

fn unique(values: &[String], allowed: &[&str]) -> bool {
    values.len() <= allowed.len()
        && values
            .iter()
            .enumerate()
            .all(|(i, v)| allowed.contains(&v.as_str()) && !values[..i].contains(v))
}

pub(super) fn includes(values: &[String], value: &str) -> bool {
    values.iter().any(|v| v == value)
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct Source {
    name: String,
    url: String,
}

impl Source {
    fn valid(&self) -> bool {
        self.name
            .strip_prefix("public.")
            .is_some_and(|slug| valid_slug(slug, 32))
            && self.url.is_ascii()
            && self.url.len() <= 256
            && crate::widgets::broker::validate_source(&self.url).is_ok()
    }
}

// These names cannot have a stored, generic grant. A private read requires
// a separate native grant even when the new manifest declares a projection.
// A retired name alone never gains authority when a feature is introduced.
pub(crate) fn unsupported_source(name: &str) -> bool {
    !PERMISSIONS.contains(&name) && !name.starts_with("public.")
}

fn automatic(permission: &str) -> bool {
    matches!(
        permission,
        "agent.draft" | "notifications.propose" | "window.open" | "workspace.summary"
    ) || permission.starts_with("public.")
}

fn valid_slug(id: &str, limit: usize) -> bool {
    id.len() <= limit
        && id.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && id
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

fn with_storage(mut permissions: Vec<String>) -> Vec<String> {
    if !includes(&permissions, "storage") {
        permissions.push("storage".into());
    }
    permissions
}

fn local_storage() -> Vec<String> {
    with_storage(Vec::new())
}

// Normalize both old immutable releases and newly submitted manifests. The
// persisted artifact checksum is always verified before this projection.
fn permissions<'de, D: serde::Deserializer<'de>>(
    d: D,
) -> std::result::Result<Vec<String>, D::Error> {
    Vec::<String>::deserialize(d).map(with_storage)
}

pub(crate) fn private_name(name: &str) -> bool {
    name.strip_prefix("private.")
        .is_some_and(|slug| valid_slug(slug, 32))
}

// A declaration describes a projection only. The native vault owns the
// endpoint, credential and grant. None belongs in a widget release.
#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
struct PrivateSource {
    name: String,
    fields: Vec<String>,
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Manifest {
    pub id: String,
    name: String,
    #[serde(rename = "sdkVersion")]
    sdk_version: u32,
    surfaces: Vec<String>,
    #[serde(default = "local_storage", deserialize_with = "permissions")]
    pub permissions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    sources: Vec<Source>,
    #[serde(
        rename = "privateSources",
        default,
        skip_serializing_if = "Vec::is_empty"
    )]
    private_sources: Vec<PrivateSource>,
}

pub(super) enum Origin {
    Proposed,
    Installed,
}

impl Manifest {
    pub(super) fn declares_private(&self, name: &str, fields: &[String]) -> bool {
        includes(&self.permissions, name)
            && self
                .private_sources
                .iter()
                .any(|s| s.name == name && s.fields == fields)
    }

    fn valid(&self, origin: Origin) -> bool {
        if self.sources.len() > 3 || self.private_sources.len() > 3 || self.permissions.len() > 16 {
            return false;
        }
        let mut allowed = PERMISSIONS.to_vec();
        for source in &self.sources {
            if allowed.contains(&source.name.as_str())
                || !source.valid()
                || !includes(&self.permissions, &source.name)
            {
                return false;
            }
            allowed.push(&source.name);
        }
        for source in &self.private_sources {
            if allowed.contains(&source.name.as_str())
                || !private_name(&source.name)
                || !crate::widgets::private_feed::valid_fields(&source.fields)
                || !includes(&self.permissions, &source.name)
            {
                return false;
            }
            allowed.push(&source.name);
        }
        // An installed release may name an obsolete source. Preserve the
        // name for editing without granting data access. New releases must
        // declare every private source and its complete projection.
        if matches!(origin, Origin::Installed) {
            for name in &self.permissions {
                if unsupported_source(name) && text(name, 64) && !allowed.contains(&name.as_str()) {
                    allowed.push(name);
                }
            }
        }
        valid_slug(&self.id, 48)
            && text(&self.name, 96)
            && self.sdk_version == 1
            && !self.surfaces.is_empty()
            && unique(&self.surfaces, SURFACES)
            && unique(&self.permissions, &allowed)
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Stage {
    pub request_id: String,
    pub expected_revision: u64,
    pub manifest: Manifest,
    pub html: String,
    pub source: Option<String>,
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Release {
    pub version: u64,
    pub manifest: Manifest,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub release_digest: Option<String>,
}

impl Release {
    // Attach the validated immutable code checksum only to catalog metadata.
    // Old releases and manifests without private reads keep their exact shape.
    pub(super) fn with_digest(mut self, checksum: String) -> Result<Self> {
        if self.release_digest.is_some() {
            return Err(UNAVAILABLE.into());
        }
        if !self.manifest.private_sources.is_empty() {
            self.release_digest = Some(checksum);
        }
        Ok(self)
    }
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Code {
    pub release: Release,
    pub html: String,
    pub source: Option<String>,
}

impl Code {
    pub fn validate(&self, origin: Origin) -> Result<()> {
        fn bounded(field: &str) -> bool {
            field.len() <= 192 * 1024
                && !field.trim().is_empty()
                && !field.contains('\0')
                && serde_json::to_vec(field).is_ok_and(|bytes| bytes.len() <= 384 * 1024)
        }
        if !self.release.manifest.valid(origin)
            || !bounded(&self.html)
            || !self.source.as_deref().is_none_or(bounded)
        {
            return Err(INVALID.into());
        }
        Ok(())
    }
    pub fn value(self) -> Result<Value> {
        let mut value = serde_json::to_value(self.release).safe()?;
        value["html"] = self.html.into();
        if let Some(source) = self.source {
            value["source"] = source.into();
        }
        Ok(value)
    }
}

#[derive(Serialize, Deserialize, PartialEq, Clone, Copy)]
#[serde(rename_all = "snake_case")]
pub(super) enum State {
    Pending,
    Staging,
    Active,
    Rejected,
    Failed,
    Disabled,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Item {
    pub id: String,
    pub revision: u64,
    pub generation: u64,
    pub enabled: bool,
    pub shared: bool,
    pub state: State,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub active: Option<Release>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub candidate: Option<Release>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub previous: Option<u64>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub error: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    project_id: Option<String>,
    pub grants: Vec<String>,
    placements: Vec<String>,
}

// Entry and Verified are internal snapshots. Ignore obsolete fields in
// old snapshots while keeping all submitted request types strict.
// Keep the last verified version and its exact grants until a real, visible
// instance confirms readiness. The document itself stays put and read-only.
#[derive(Clone, Serialize, Deserialize)]
struct Verified {
    release: Release,
    grants: Vec<String>,
    project: Option<String>,
    placements: Vec<String>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Startup {
    fallback: Option<Verified>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct Entry {
    owner: String,
    contributor: String,
    // A v1 candidate could have an explicit target different from the
    // current release. Its selection expires with that exact candidate.
    #[serde(skip_serializing_if = "Option::is_none")]
    approved_project: Option<String>,
    selected_project: Option<String>,
    #[serde(default)]
    revoked: bool,
    #[serde(default, alias = "private_revoked")]
    project_revoked: bool,
    startup: Option<Startup>,
    pub item: Item,
}

impl Entry {
    pub fn new(owner: &str, manifest: &Manifest) -> Self {
        let mut placements = Vec::new();
        if includes(&manifest.surfaces, "widget") {
            placements.push("widget".into())
        }
        Self {
            owner: owner.into(),
            contributor: owner.into(),
            approved_project: None,
            selected_project: None,
            revoked: false,
            project_revoked: false,
            startup: None,
            item: Item {
                id: manifest.id.clone(),
                revision: 0,
                generation: 0,
                enabled: true,
                shared: true,
                state: State::Staging,
                active: None,
                candidate: None,
                previous: None,
                error: None,
                project_id: None,
                grants: vec![],
                placements,
            },
        }
    }
    pub fn stage(&mut self, actor: &str, project_id: Option<&str>, release: Release) {
        self.contributor = actor.into();
        self.approved_project = None;
        // Changing the editing chat must never retarget the widget.
        if !self.project_revoked
            && self.selected_project.is_none()
            && includes(&release.manifest.permissions, "git.changes")
            && self
                .item
                .active
                .as_ref()
                .is_none_or(|r| !includes(&r.manifest.permissions, "git.changes"))
            && self
                .item
                .candidate
                .as_ref()
                .is_none_or(|r| !includes(&r.manifest.permissions, "git.changes"))
        {
            self.selected_project = project_id.map(str::to_owned);
        }
        self.item.state = State::Staging;
        self.item.error = None;
        self.item.candidate = Some(release);
    }

    // Filter old grants before use, after the v1 migration has examined the
    // original grants to distinguish withdrawals from retired providers.
    pub fn without_retired_grants(mut self) -> Self {
        self.item.grants.retain(|p| !unsupported_source(p));
        if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut()) {
            saved.grants.retain(|p| !unsupported_source(p));
        }
        self
    }

    pub fn migrate(&mut self, revoked: bool) {
        self.item.shared = true;
        // Older entries tracked a revocation by removing the approved
        // permissions, even if its audit event has since aged out. A hidden
        // local update may leave the evidence only on the verified release.
        let sensitive = |r: &Release| r.manifest.permissions.iter().any(|p| p != "storage");
        let local_only = |grants: &[String]| grants.iter().all(|p| p == "storage");
        self.revoked = revoked
            || (local_only(&self.item.grants)
                && (self.item.active.as_ref().is_some_and(sensitive)
                    || self
                        .startup
                        .as_ref()
                        .and_then(|s| s.fallback.as_ref())
                        .is_some_and(|saved| {
                            sensitive(&saved.release) && local_only(&saved.grants)
                        })));
        if self.item.project_id.is_some() {
            self.selected_project = self.item.project_id.clone();
        }
        if self.item.active.is_some() {
            self.item.generation += 1;
            self.item.grants = with_storage(std::mem::take(&mut self.item.grants));
        }
        if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut()) {
            saved.grants = with_storage(std::mem::take(&mut saved.grants));
            // A hidden update may omit the project used by the last good
            // release. Retain it so a later edit cannot switch projects.
            if self.selected_project.is_none() {
                self.selected_project = saved.project.clone();
            }
            // Older provisional updates could have changed the project
            // while retaining the old one on their fallback.
            if saved.project != self.selected_project {
                saved.project = None;
                saved.grants.retain(|p| p != "git.changes");
            }
        }
        // Do not revive a failed or dismissed candidate. Staging while
        // disabled remains dormant until an explicit enable.
        if self.item.state == State::Pending {
            self.item.state = State::Staging;
        }
        if self.revoked {
            self.revoke();
        }
    }

    fn revoke(&mut self) {
        self.revoked = true;
        self.project_revoked = true;
        self.approved_project = None;
        self.selected_project = None;
        self.item.project_id = None;
        self.item.grants.retain(|p| p == "storage");
        if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut()) {
            saved.grants.retain(|p| p == "storage");
            saved.project = None;
        }
    }

    pub fn value(&self, agent: bool) -> Result<Value> {
        let mut v = serde_json::to_value(&self.item).safe()?;
        if self.revoked
            && self
                .item
                .active
                .as_ref()
                .is_some_and(|r| r.manifest.permissions.iter().any(|p| automatic(p)))
        {
            v["revoked"] = true.into();
        }
        if agent {
            v.as_object_mut().ok_or(UNAVAILABLE)?.remove("project_id");
            for key in ["active", "candidate"] {
                if let Some(metadata) = v.get_mut(key).and_then(Value::as_object_mut) {
                    metadata.remove("release_digest");
                }
            }
            v["provisional"] = Value::Bool(self.starting());
        }
        Ok(v)
    }

    pub fn apply(&mut self, change: Manage, release: Option<Release>) -> Result<()> {
        let item = &mut self.item;
        let candidate = || {
            item.candidate
                .as_ref()
                .filter(|r| Some(r.version) == change.version)
                .ok_or(STALE)
        };
        match change.op.as_str() {
            "restore" if self.revoked => {
                let active = item
                    .active
                    .as_ref()
                    .filter(|r| Some(r.version) == change.version)
                    .ok_or(STALE)?;
                if !active.manifest.permissions.iter().any(|p| automatic(p)) {
                    return Err(INVALID.into());
                }
                item.grants.extend(
                    active
                        .manifest
                        .permissions
                        .iter()
                        .filter(|p| automatic(p))
                        .cloned(),
                );
                self.revoked = false;
                item.generation += 1;
            }
            "select_project" if item.enabled => {
                let current = item
                    .active
                    .as_ref()
                    .filter(|r| Some(r.version) == change.version)
                    .ok_or(STALE)?;
                if !includes(&current.manifest.permissions, "git.changes") {
                    return Err(INVALID.into());
                }
                let project = change.project_id.filter(|p| text(p, 256)).ok_or(INVALID)?;
                if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut())
                    && saved.project.as_deref() != Some(&project)
                {
                    saved.grants.retain(|g| g != "git.changes");
                    saved.project = None;
                }
                self.approved_project = None;
                self.selected_project = Some(project.clone());
                item.project_id = Some(project);
                if !includes(&item.grants, "git.changes") {
                    item.grants.push("git.changes".into());
                }
                item.generation += 1;
            }
            "fail" if item.enabled && item.state == State::Staging => {
                candidate()?;
                item.state = State::Failed;
                item.error = Some("Preview failed.".into());
                self.approved_project = None;
            }
            "activate" if item.enabled && item.state == State::Staging => {
                if release.as_ref() != Some(candidate()?) {
                    return Err(STALE.into());
                }
                self.activate()?;
            }
            "rollback" if item.previous.is_some() && item.previous == change.version => {
                self.stage(&self.owner.clone(), None, release.ok_or(STALE)?);
            }
            "enable" | "disable" if item.enabled == (change.op == "disable") => {
                item.enabled = !item.enabled;
                if matches!(item.state, State::Disabled | State::Active) {
                    item.state = if item.enabled {
                        State::Active
                    } else {
                        State::Disabled
                    };
                }
                item.generation += 1;
            }
            "place" => {
                let surfaces = &item.active.as_ref().ok_or(INVALID)?.manifest.surfaces;
                let placements = change.placements.ok_or(INVALID)?;
                if !unique(&placements, SURFACES)
                    || !placements.iter().all(|p| surfaces.contains(p))
                {
                    return Err(INVALID.into());
                }
                if let Some(previous) = self.startup.as_mut().and_then(|s| s.fallback.as_mut()) {
                    previous.placements = placements
                        .iter()
                        .filter(|p| previous.release.manifest.surfaces.contains(p))
                        .cloned()
                        .collect();
                }
                item.placements = placements;
                item.generation += 1;
            }
            "revoke" => {
                item.generation += 1;
                self.revoke();
            }
            _ => return Err(INVALID.into()),
        }
        Ok(())
    }

    fn activate(&mut self) -> Result<()> {
        let item = &mut self.item;
        let next = item.candidate.take().ok_or(STALE)?;
        let project = self
            .approved_project
            .take()
            .or_else(|| self.selected_project.clone());
        // Replacing a release before any real mount succeeded must never
        // promote that release to the last known good version.
        if self.startup.is_none() {
            let fallback = item.active.take().map(|release| Verified {
                release,
                grants: std::mem::take(&mut item.grants),
                project: item.project_id.take(),
                placements: item.placements.clone(),
            });
            item.previous = fallback.as_ref().map(|f| f.release.version);
            self.startup = Some(Startup { fallback });
        }
        if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut())
            && saved.release.version == next.version
        {
            item.previous = None;
            // A user may have replaced the project. Never
            // recover under a superseded or unverified scope.
            if project != saved.project {
                saved.project = None;
                saved.grants.retain(|g| g != "git.changes");
            }
        }
        item.grants = next
            .manifest
            .permissions
            .iter()
            .filter(|p| match p.as_str() {
                "storage" => true,
                "git.changes" => !self.project_revoked || project.is_some(),
                p if automatic(p) => !self.revoked,
                _ => false,
            })
            .cloned()
            .collect();
        item.placements
            .retain(|p| next.manifest.surfaces.contains(p));
        item.project_id = project.filter(|_| includes(&item.grants, "git.changes"));
        item.active = Some(next);
        item.generation += 1;
        item.error = None;
        item.state = State::Active;
        Ok(())
    }

    pub fn fallback_version(&self) -> Option<u64> {
        Some(self.startup.as_ref()?.fallback.as_ref()?.release.version)
    }

    pub fn starting(&self) -> bool {
        self.startup.is_some()
    }

    pub fn ready(&mut self) -> bool {
        if self.startup.take().is_none() {
            return false;
        }
        // Only adopt a migrated candidate's choice after real startup.
        if let Some(project) = &self.item.project_id {
            self.selected_project = Some(project.clone());
        }
        true
    }

    pub fn runtime_error(&mut self, verified: impl FnOnce(&Release) -> bool) -> bool {
        let item = &mut self.item;
        let Some(startup) = self.startup.take() else {
            if item.error.is_some() {
                return false;
            }
            item.error = Some("Widget encountered a runtime error.".into());
            return true;
        };
        let failed = item.active.take();
        if let Some(previous) = startup.fallback.filter(|saved| {
            failed
                .as_ref()
                .is_none_or(|r| r.version != saved.release.version)
                && verified(&saved.release)
        }) {
            // Restoring access on the failed release did not grant it to
            // the older code. Keep the user's recovery action available.
            if previous
                .release
                .manifest
                .permissions
                .iter()
                .any(|p| automatic(p) && !includes(&previous.grants, p))
            {
                self.revoked = true;
            }
            item.active = Some(previous.release);
            item.grants = previous.grants;
            item.project_id = previous.project;
            item.placements = previous.placements;
        } else {
            item.grants.clear();
            item.project_id = None;
        }
        item.previous = None;
        item.generation += 1;
        if item.candidate.is_none() {
            item.candidate = failed;
            item.state = State::Failed;
        }
        item.error = Some(
            if item.active.is_some() {
                "Widget startup failed. Restored the previous version."
            } else {
                "Widget startup failed."
            }
            .into(),
        );
        true
    }

    pub fn authorize(&self, version: u64, generation: u64, permission: &str) -> Result<()> {
        let item = &self.item;
        if !item.enabled
            || unsupported_source(permission)
            || (self.starting() && permission != "storage")
            || item.generation != generation
            || !includes(&item.grants, permission)
            || !item.active.as_ref().is_some_and(|r| {
                r.version == version && includes(&r.manifest.permissions, permission)
            })
        {
            return Err(DENIED.into());
        }
        Ok(())
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Manage {
    pub id: String,
    pub op: String,
    pub expected_revision: u64,
    pub version: Option<u64>,
    project_id: Option<String>,
    placements: Option<Vec<String>>,
}

impl Manage {
    pub fn parse(value: Value) -> Result<Self> {
        let request: Self = serde_json::from_value(value).map_err(|_| INVALID)?;
        let op = request.op.as_str();
        if request.version.is_some()
            != matches!(
                op,
                "activate" | "fail" | "rollback" | "select_project" | "restore"
            )
            || request.project_id.is_some() != (op == "select_project")
            || request.placements.is_some() != (op == "place")
        {
            return Err(INVALID.into());
        }
        Ok(request)
    }
}
