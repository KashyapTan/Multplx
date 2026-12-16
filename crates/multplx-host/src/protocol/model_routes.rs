//! The picker lives on the authenticated app pipe. Tool arguments cannot
//! answer these questions. IDs contain no raw account or provider secrets.
use super::*;

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelRequest {
    pub id: String,
    pub revision: String,
    pub target: Target,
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

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
pub struct ModelOption {
    pub id: String,
    pub provider: String,
    pub model: String,
    pub efforts: Vec<String>,
}

#[derive(Clone, Debug, Serialize, Deserialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ModelChoice {
    pub task_id: String,
    pub option_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub effort: Option<String>,
}
