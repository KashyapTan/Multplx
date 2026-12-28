//! Only public capability metadata crosses the adapter boundary.
//! Keep credentials, provider payloads and local configuration out of the wire model.
use serde::{Deserialize, Serialize};

#[derive(Default, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct NativeCapability {
    /// Opaque key within a provider and kind. Never used as a public handle.
    pub id: String,
    /// Provider-local dependencies, resolved into account-scoped IDs by the host.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub parents: Vec<String>,
    pub kind: String,
    pub name: String,
    pub description: String,
    pub installed: Option<bool>,
    pub enabled: Option<bool>,
    pub authenticated: Option<bool>,
    pub accessible: Option<bool>,
    pub restricted: bool,
    /// Only set for explicit provider-managed organization sources.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub organization: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub project_scoped: bool,
    /// Display hint for a provisional label only. Never persisted or accepted
    /// as provider evidence for an assignment, connection or invocation.
    #[serde(skip)]
    pub registration_hint: bool,
    /// True only where the adapter gates use by assignment.
    pub selectable: bool,
    pub excludable: bool,
    pub invocation: Option<String>,
    pub partial: bool,
}

impl NativeCapability {
    /// Per-provider metadata ceiling, independent of assignment limits.
    pub const MAX_ITEMS: usize = 32_768;
}

#[derive(Clone, Serialize)]
pub struct NativeExclusion {
    pub roles: Vec<String>,
    pub conversation_id: Option<String>,
    pub except_roles: Option<Vec<String>>,
    pub except_conversation_id: Option<String>,
}

#[derive(Serialize)]
pub struct NativeItem {
    /// Unverified discovery metadata cannot be assigned or invoked.
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    pub preview: bool,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub exclusions: Vec<NativeExclusion>,
    pub provider: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requires_installation: Option<bool>,
    pub installed: Option<bool>,
    pub enabled: Option<bool>,
    pub authenticated: Option<bool>,
    pub accessible: Option<bool>,
    pub restricted: bool,
    pub selectable: bool,
    pub excludable: bool,
    pub invocation: Option<String>,
    pub partial: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct NativeChoice {
    pub id: String,
    pub revision: String,
    pub providers: Vec<String>,
    pub roles: Vec<String>,
    pub enabled: bool,
    pub conversation_id: Option<String>,
    #[serde(default)]
    pub remove: bool,
}

impl NativeChoice {
    pub(crate) fn validate(choices: &[Self]) -> Result<(), String> {
        const ROLES: [&str; 7] = [
            "orchestrator",
            "coordinator",
            "sub-orchestrator",
            "researcher",
            "reviewer",
            "implementer",
            "worker",
        ];
        let error = "Review native selections, roles and provider.";
        if choices.is_empty() || choices.len() > 2048 {
            return Err(error.into());
        }
        let mut seen = std::collections::BTreeSet::new();
        for choice in choices {
            super::archive_digest(&choice.id)?;
            super::archive_digest(&choice.revision)?;
            if let Some(id) = &choice.conversation_id {
                super::identifier(id)?;
            }
            if !seen.insert(&choice.id)
                || !matches!(choice.providers.as_slice(), [p] if matches!(p.as_str(), "codex"|"claude"|"cursor"))
                || choice.roles.len() > ROLES.len()
                || choice.roles.iter().enumerate().any(|(i, role)| {
                    !ROLES.contains(&role.as_str()) || choice.roles[..i].contains(role)
                })
                || choice.enabled && (choice.roles.is_empty() || choice.remove)
            {
                return Err(error.into());
            }
        }
        Ok(())
    }
}
