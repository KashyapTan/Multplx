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
    "nba.liveScores",
    "jira.assigned",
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

fn valid_slug(id: &str, limit: usize) -> bool {
    id.len() <= limit
        && id.as_bytes().first().is_some_and(u8::is_ascii_lowercase)
        && id
            .bytes()
            .all(|c| c.is_ascii_lowercase() || c.is_ascii_digit() || c == b'-')
}

#[derive(Clone, Deserialize, Serialize, PartialEq)]
#[serde(deny_unknown_fields)]
pub(super) struct Manifest {
    pub id: String,
    name: String,
    #[serde(rename = "sdkVersion")]
    sdk_version: u32,
    surfaces: Vec<String>,
    pub permissions: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    sources: Vec<Source>,
}

impl Manifest {
    fn valid(&self) -> bool {
        if self.sources.len() > 3 {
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
        valid_slug(&self.id, 48)
            && text(&self.name, 96)
            && self.sdk_version == 1
            && !self.surfaces.is_empty()
            && unique(&self.surfaces, SURFACES)
            && unique(&self.permissions, &allowed)
    }
    fn sensitive(&self) -> bool {
        self.permissions.iter().any(|p| p != "storage")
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
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Code {
    pub release: Release,
    pub html: String,
    pub source: Option<String>,
}

impl Code {
    pub fn validate(&self) -> Result<()> {
        fn bounded(field: &str) -> bool {
            field.len() <= 192 * 1024
                && !field.trim().is_empty()
                && !field.contains('\0')
                && serde_json::to_vec(field).is_ok_and(|bytes| bytes.len() <= 384 * 1024)
        }
        if !self.release.manifest.valid()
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

// Keep the last verified version and its exact grants until a real, visible
// instance confirms readiness. The document itself stays put and read-only.
#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Verified {
    release: Release,
    grants: Vec<String>,
    project: Option<String>,
    jira: Option<String>,
    placements: Vec<String>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Startup {
    fallback: Option<Verified>,
}

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Entry {
    owner: String,
    contributor: String,
    approved_project: Option<String>,
    approved_jira: Option<String>,
    pub jira: Option<String>,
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
            approved_jira: None,
            jira: None,
            startup: None,
            item: Item {
                id: manifest.id.clone(),
                revision: 0,
                generation: 0,
                enabled: true,
                shared: false,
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
    pub fn editable(&self, actor: &str) -> bool {
        self.owner == actor || self.item.shared
    }
    pub fn stage(&mut self, actor: &str, release: Release) {
        self.contributor = actor.into();
        self.approved_project = None;
        self.approved_jira = None;
        self.item.state = if release.manifest.sensitive() {
            State::Pending
        } else {
            State::Staging
        };
        self.item.error = None;
        self.item.candidate = Some(release);
    }
    pub fn value(&self, agent: bool) -> Result<Value> {
        let mut v = serde_json::to_value(&self.item).safe()?;
        if agent {
            v.as_object_mut().ok_or(UNAVAILABLE)?.remove("project_id");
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
            "approve" if item.state == State::Pending => {
                change.validate_grants(&candidate()?.manifest)?;
                self.approved_project = change.project_id;
                self.approved_jira = change.jira;
                item.state = State::Staging;
            }
            "approve" if item.state != State::Staging => {
                let active = item
                    .active
                    .as_ref()
                    .filter(|r| Some(r.version) == change.version)
                    .ok_or(STALE)?;
                change.validate_grants(&active.manifest)?;
                if item.grants == active.manifest.permissions {
                    return Err(INVALID.into());
                }
                item.grants = active.manifest.permissions.clone();
                item.project_id = change.project_id;
                self.jira = change.jira;
                item.generation += 1;
            }
            "reject" if matches!(item.state, State::Pending | State::Staging) => {
                candidate()?;
                item.state = State::Rejected;
                self.approved_project = None;
                self.approved_jira = None;
            }
            "fail" if item.enabled && item.state == State::Staging => {
                candidate()?;
                item.state = State::Failed;
                item.error = Some("Preview failed.".into());
                self.approved_project = None;
                self.approved_jira = None;
            }
            "activate" if item.enabled && item.state == State::Staging => {
                if release.as_ref() != Some(candidate()?) {
                    return Err(STALE.into());
                }
                self.activate()?;
            }
            "rollback" if item.previous.is_some() && item.previous == change.version => {
                self.stage(&self.owner.clone(), release.ok_or(STALE)?);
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
                item.grants.retain(|p| p == "storage");
                item.project_id = None;
                self.jira = None;
                if let Some(previous) = self.startup.as_mut().and_then(|s| s.fallback.as_mut()) {
                    previous.grants.retain(|p| p == "storage");
                    previous.project = None;
                    previous.jira = None;
                }
                item.generation += 1;
                if item.state == State::Staging
                    && item
                        .candidate
                        .as_ref()
                        .is_some_and(|r| r.manifest.sensitive())
                {
                    item.state = State::Pending;
                    self.approved_project = None;
                    self.approved_jira = None;
                }
            }
            "share" => {
                item.shared = change.shared.ok_or(INVALID)?;
                if !item.shared
                    && self.contributor != self.owner
                    && matches!(item.state, State::Pending | State::Staging)
                {
                    item.state = State::Rejected;
                    self.approved_project = None;
                    self.approved_jira = None;
                }
            }
            _ => return Err(INVALID.into()),
        }
        Ok(())
    }

    fn activate(&mut self) -> Result<()> {
        let item = &mut self.item;
        let next = item.candidate.take().ok_or(STALE)?;
        // Replacing a release before any real mount succeeded must never
        // promote that release to the last known good version.
        if self.startup.is_none() {
            let fallback = item.active.take().map(|release| Verified {
                release,
                grants: std::mem::take(&mut item.grants),
                project: item.project_id.take(),
                jira: self.jira.take(),
                placements: item.placements.clone(),
            });
            item.previous = fallback.as_ref().map(|f| f.release.version);
            self.startup = Some(Startup { fallback });
        }
        if let Some(saved) = self.startup.as_mut().and_then(|s| s.fallback.as_mut())
            && saved.release.version == next.version
        {
            item.previous = None;
            // A fresh review of the same code can replace its project or
            // account. Neither a superseded scope nor an unverified new
            // one is eligible for silent recovery.
            if self.approved_project != saved.project {
                saved.project = None;
                saved.grants.retain(|g| g != "git.changes");
            }
            if self.approved_jira != saved.jira {
                saved.jira = None;
                saved.grants.retain(|g| g != "jira.assigned");
            }
        }
        item.grants = next.manifest.permissions.clone();
        item.placements
            .retain(|p| next.manifest.surfaces.contains(p));
        item.project_id = self.approved_project.take();
        self.jira = self.approved_jira.take();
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
        self.startup.take().is_some()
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
            item.active = Some(previous.release);
            item.grants = previous.grants;
            item.project_id = previous.project;
            self.jira = previous.jira;
            item.placements = previous.placements;
        } else {
            item.grants.clear();
            item.project_id = None;
            self.jira = None;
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
            || (self.starting() && permission != "storage")
            || (permission == "jira.assigned" && self.jira.is_none())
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
    grants: Option<Vec<String>>,
    project_id: Option<String>,
    #[serde(rename = "_jira_binding")]
    jira: Option<String>,
    placements: Option<Vec<String>>,
    shared: Option<bool>,
}

impl Manage {
    fn validate_grants(&self, m: &Manifest) -> Result<()> {
        let grants = self.grants.as_deref().ok_or(INVALID)?;
        if grants.len() != m.permissions.len()
            || !m.permissions.iter().all(|p| grants.contains(p))
            || includes(grants, "git.changes") != self.project_id.is_some()
            || !self.project_id.as_deref().is_none_or(|s| text(s, 256))
            || includes(grants, "jira.assigned") != self.jira.is_some()
            || self.jira.as_deref().is_some_and(|s| {
                s.len() != 64
                    || !s
                        .bytes()
                        .all(|c| c.is_ascii_hexdigit() && !c.is_ascii_uppercase())
            })
        {
            return Err(INVALID.into());
        }
        Ok(())
    }

    pub fn parse(value: Value) -> Result<Self> {
        let request: Self = serde_json::from_value(value).map_err(|_| INVALID)?;
        let op = request.op.as_str();
        if request.version.is_some()
            != matches!(op, "approve" | "reject" | "activate" | "fail" | "rollback")
            || request.grants.is_some() != (op == "approve")
            || ((request.project_id.is_some() || request.jira.is_some()) && op != "approve")
            || request.placements.is_some() != (op == "place")
            || request.shared.is_some() != (op == "share")
        {
            return Err(INVALID.into());
        }
        Ok(request)
    }
}
