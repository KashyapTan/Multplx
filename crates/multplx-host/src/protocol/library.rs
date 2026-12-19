//! Library management under the existing main-target settings protocol.
use serde::{Deserialize, Serialize};

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct LibraryChoice {
    pub id: String,
    pub revision: String,
    pub providers: Vec<String>, // codex, claude, cursor
    pub roles: Vec<String>, // orchestrator, coordinator, sub-orchestrator, researcher, reviewer, implementer
    pub enabled: bool,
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
    pub id: String,
    pub revision: String,
    pub name: String,
    pub source: String,
    pub kind: String,               // skill, mcp
    pub project_id: Option<String>, // null = workspace
    pub summary: String,
    pub detail: String,
    pub warnings: Vec<String>,
    pub blocked: Option<String>,
    pub conflicts: Vec<String>,
    pub incompatible: std::collections::BTreeMap<String, String>, // provider -> reason
    pub disabled: bool,                                           // disabled at source
    pub manual: bool,
    pub environment: Vec<String>,       // variable names only
    pub authentication: Option<String>, // sign-in issue on approved server
    pub service_auth: Option<String>,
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
