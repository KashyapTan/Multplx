//! Library management under the existing main-target settings protocol.
use serde::{Deserialize, Serialize};

/// A workspace stdio definition accepts named session inputs only.
/// Keep even rejected command lines out of request diagnostics.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LocalServer {
    pub name: String,
    pub command: String,
    #[serde(default)]
    pub args: Vec<String>,
    pub cwd: Option<String>,
    #[serde(default)]
    pub env_vars: Vec<String>,
}

impl std::fmt::Debug for LocalServer {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[local MCP definition]")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LibraryChoice {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    pub id: String,
    pub revision: String,
    pub providers: Vec<String>, // codex, claude, cursor
    pub roles: Vec<String>, // orchestrator, coordinator, sub-orchestrator, researcher, reviewer, implementer
    pub enabled: bool,
    #[serde(default)]
    pub autostart: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub approve_env_file: Option<String>,
    #[serde(default)]
    pub approve_environment: bool, // explicit per service, after review of environment names
}

#[derive(Serialize)]
pub(crate) struct LibraryView {
    pub items: Vec<LibraryItem>,
    pub warnings: Vec<String>,
}

#[derive(Serialize)]
pub(crate) struct LibraryItem {
    #[serde(skip_serializing_if = "Option::is_none")]
    pub native: Option<super::NativeItem>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub source_path: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub plugin: Option<String>,
    /// Discovery aliases only. Approvals never cover an alternate origin.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub alternate_sources: Vec<String>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub alternate_plugins: Vec<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub conversation_id: Option<String>,
    pub id: String,
    pub revision: String,
    pub name: String,
    pub source: String,
    pub kind: String,               // skill, mcp
    pub project_id: Option<String>, // null = workspace
    pub summary: String,
    pub detail: String,
    /// Positions in the full reference list. A filename can end in the same
    /// text used to label an executable, so the suffix alone is ambiguous.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub skill_executable_indices: Option<Vec<usize>>,
    pub warnings: Vec<String>,
    pub blocked: Option<String>,
    pub conflicts: Vec<String>,
    pub incompatible: std::collections::BTreeMap<String, String>, // provider -> reason
    pub disabled: bool,                                           // disabled at source
    pub manual: bool,
    pub environment: Vec<String>,       // variable names only
    pub authentication: Option<String>, // sign-in issue on approved server
    pub service_auth: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env_file: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub env_file_external: Option<bool>,
    pub source_values: bool,
    pub autostart: bool,
    pub local_stdio: bool,
    pub startup_status: Option<String>,
    pub saved_enabled: bool,
    pub imported: bool,
    pub changed: bool,
    pub providers: Vec<String>,
    pub roles: Vec<String>,
    pub enabled: bool,
}

/// Inbound only. Do not let an accidentally routed request enter the journal,
/// a replayable operation, or a diagnostic dump.
#[derive(Clone, PartialEq, Eq, Deserialize)]
#[serde(transparent)]
pub struct SessionCredentials(pub(crate) std::collections::BTreeMap<String, String>);

impl std::fmt::Debug for SessionCredentials {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[private service credentials]")
    }
}

impl Serialize for SessionCredentials {
    fn serialize<S: serde::Serializer>(&self, _: S) -> Result<S::Ok, S::Error> {
        Err(serde::ser::Error::custom(
            "session credentials are input only",
        ))
    }
}

impl Drop for SessionCredentials {
    fn drop(&mut self) {
        use zeroize::Zeroize;
        for value in self.0.values_mut() {
            value.zeroize();
        }
    }
}
