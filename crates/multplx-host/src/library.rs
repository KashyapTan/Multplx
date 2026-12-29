//! Reviewed copies of explicitly selected tools in the private workspace.
use crate::protocol::{LibraryChoice, LibraryItem, LibraryView, SettingsAction};
use crate::settings;
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};

mod catalog;
mod disk;
pub(crate) use disk::watch_catalog;
mod envfile;
mod integrations;
mod local;
pub(crate) use integrations::IntegrationCache;
mod review;
#[cfg(test)]
mod tests;
#[cfg(test)]
pub(crate) use catalog::{approved, approved_in_checkout};
pub(crate) use catalog::{
    approved_for_conversation, auth_scope, auth_target, conflicts_bridge_codex, skill_rows,
    widget_jira,
};
pub(crate) use review::{execute, validate_choices, view_skill};

pub(crate) mod auth;
pub(crate) mod discovery;
pub(crate) mod mcp;
pub(crate) mod secrets;
pub(crate) mod skills;

/// Source is codex/claude/cursor/shared/multplx, origin a stable opaque locator (never
/// a file's contents), project refers only to the supplied project root.
/// Summary, detail and warnings are safe display text. blocked gives a reason
/// to keep this entry off for all destinations. No raw secrets in any field.
#[derive(Clone, Serialize, Deserialize, Default)]
pub(crate) struct Candidate {
    // Display only in the desktop review. Never persist paths, pass them
    // to a provider, or trust a path supplied by a settings client.
    #[serde(skip)]
    pub source_path: Option<String>,
    // Passive inventory only. Not a transport or part of a reviewed grant.
    #[serde(skip)]
    configuration: Option<multplx_core::mcp::ConfigurationPreview>,
    // Validated relative member for source remediation, never a read request.
    #[serde(skip)]
    recovery_file: Option<String>,
    /// Full package digest before link routing and plugin provenance are
    /// added to the fingerprint. Used only to group discovery results.
    #[serde(skip)]
    bundle_digest: Option<String>,
    #[serde(skip)]
    pub plugin: Option<String>,
    pub source: String,
    pub origin: String,
    pub project: bool,
    pub name: String,
    pub kind: String, // skill or mcp
    pub summary: String,
    pub detail: String,
    pub warnings: Vec<String>,
    pub blocked: Option<String>,
    pub disabled: bool,
    pub manual: bool,
    pub fingerprint: String, // digest to detect edits incl. omitted material
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub(in crate::library) env_file: Option<envfile::Reference>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    binding_digest: Option<String>,
    pub payload: Option<Payload>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) enum Payload {
    Skill(Skill),
    Mcp(Server),
}

#[derive(Clone, Serialize, Deserialize, Default)]
pub(crate) struct Skill {
    // Preserve exact frontmatter and line endings only in the live read.
    // Never change the approval digest or persist extra document copies.
    #[serde(skip)]
    pub preview_document: Option<String>,
    #[serde(skip)]
    pub policy: Option<String>,
    pub instructions: String,
    pub references: BTreeMap<String, String>, // relative path to safe text
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub executable: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub document: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub assets: BTreeMap<String, String>,
    #[serde(skip)]
    pub asset_bytes: BTreeMap<String, Vec<u8>>,
}

#[derive(Clone, Serialize, Deserialize)]
pub(crate) enum Server {
    Stdio {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        cwd: Option<String>,
        #[serde(skip)]
        literals: BTreeMap<String, String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        automatic: bool,
        // Available only on a freshly verified source definition.
        #[serde(skip)]
        options: mcp::Options,
        command: String,
        args: Vec<String>,
        sha256: String,
        env: BTreeMap<String, String>,
        allow: Option<Vec<String>>,
        deny: Vec<String>,
    },
    Http {
        #[serde(skip)]
        query: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        query_digest: Option<String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        legacy_sse: bool,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        headers: BTreeMap<String, String>,
        #[serde(skip)]
        literals: BTreeMap<String, String>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        automatic: bool,
        // Available only on a freshly verified source definition.
        #[serde(skip)]
        options: mcp::Options,
        url: String,
        bearer_env: Option<String>,
        allow: Option<Vec<String>>,
        deny: Vec<String>,
    },
}

#[derive(Default)]
pub(crate) struct Scan {
    pub items: Vec<Candidate>,
    pub warnings: Vec<String>,
}

pub(crate) struct Approved {
    pub autostart: bool,
    pub id: String,
    pub revision: String,
    pub name: String,
    pub summary: String,
    pub manual: bool,
    pub payload: Payload,
}

pub(crate) struct SkillRow {
    pub conversation_id: Option<String>,
    pub id: String,
    pub revision: String,
    pub name: String,
    pub summary: String,
    pub enabled: bool,
    pub manual: bool,
    pub providers: Vec<String>,
    pub project: Option<PathBuf>,
    pub roles: Vec<String>,
}

const LIMIT: usize = 128;
const PROVIDERS: [&str; 3] = ["codex", "claude", "cursor"];
const ROLES: [&str; 7] = [
    "orchestrator",
    "coordinator",
    "sub-orchestrator",
    "researcher",
    "implementer",
    "worker",
    "reviewer",
];
const STALE: &str = "The selection changed. Find tools again and review your choices.";
const INVALID: &str = "This selection is unavailable. Review the source and destinations.";
const UNSAFE: &str = "The private tool library is unavailable or has changed unexpectedly.";

type LibraryResult<T> = std::result::Result<T, String>;

fn digest(data: &impl Serialize) -> LibraryResult<String> {
    let mut hash = Sha256::new();
    serde_json::to_writer(&mut hash, data).map_err(|_| UNSAFE)?;
    Ok(format!("{:x}", hash.finalize()))
}

fn user_home(root: &Path) -> LibraryResult<PathBuf> {
    if cfg!(test) {
        // A live host fences unknown siblings of host.state. Use the
        // designated artifacts directory for synthetic host sessions.
        let fixture = root.join("artifacts/test-user");
        return Ok(if fixture.exists() {
            fixture
        } else {
            root.join("test-user")
        });
    }
    if cfg!(all(feature = "host-fixtures", debug_assertions)) {
        return std::env::var_os("MULTPLX_LIBRARY_FIXTURE_HOME")
            .map(PathBuf::from)
            .filter(|p| p.is_absolute() && p.parent().is_some())
            .ok_or_else(|| INVALID.into());
    }
    crate::providers::registry::standard_home()
        .map_err(|_| "Your home folder is unavailable.".into())
}

#[derive(Serialize, Deserialize, PartialEq, Eq, Clone)]
#[serde(deny_unknown_fields)]
pub(crate) struct Scope {
    id: String,
    path: PathBuf,
    identity: Option<(u64, u64)>,
}

impl Scope {
    pub(crate) fn registered(binding: &multplx_domain::project_registry::ProjectBinding) -> Self {
        Self::new(
            &binding.checkout_id,
            &binding.canonical_path,
            binding.at_registered_location(),
        )
    }

    fn new(id: &str, path: &Path, registered: bool) -> Self {
        let identity = registered
            .then(|| path.symlink_metadata().ok())
            .flatten()
            .filter(|m| m.is_dir())
            .map(|m| (m.dev(), m.ino()));
        Self {
            id: id.to_owned(),
            path: path.to_owned(),
            identity,
        }
    }

    fn same_registration(&self, other: Option<&Scope>) -> bool {
        other.is_some_and(|scope| self.id == scope.id)
    }

    fn matches(&self, path: Option<&Path>) -> bool {
        path == Some(self.path.as_path())
            && self
                .path
                .symlink_metadata()
                .is_ok_and(|m| m.is_dir() && Some((m.dev(), m.ino())) == self.identity)
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Record {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    conversation_id: Option<String>,
    project: Option<Scope>,
    copy: Candidate,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    env_file: Option<envfile::Pin>,
    providers: Vec<String>,
    roles: Vec<String>,
    enabled: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    autostart: bool,
    nonce: String,
    revision: String,
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Catalog {
    workspace: String,
    saved: BTreeMap<String, Record>,
}
