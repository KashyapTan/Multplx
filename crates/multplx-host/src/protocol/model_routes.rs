//! The picker lives on the authenticated app pipe. Tool arguments cannot
//! answer these questions. IDs contain no raw account or provider secrets.
use super::*;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelRequest {
    pub id: String,
    pub revision: String,
    pub target: Target,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub created_at_ms: Option<u64>,
    pub items: Vec<UnresolvedModel>,
    pub options: Vec<ModelOption>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct UnresolvedModel {
    pub task_id: String,
    pub name: String,
    pub role: String,
    pub reason: String,
    pub suggested: Vec<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub suggested_effort: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_name: Option<String>,
}

/// The id is authoritative. Categories and nested group names are
/// presentation hints only. An empty list retains the provider default.
#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelControl {
    pub id: String,
    pub name: String,
    pub category: Option<String>,
    pub current: Option<String>,
    pub values: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub groups: BTreeMap<String, Vec<String>>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelOption {
    pub id: String,
    pub provider: String,
    pub model: String,
    pub efforts: Vec<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub controls: Vec<ModelControl>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ModelChoice {
    pub task_id: String,
    pub option_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub options: BTreeMap<String, String>,
}
