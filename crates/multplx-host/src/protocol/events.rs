//! Read-only event projections. Markers describe the user's view only.
use super::*;

pub(super) fn default_page_size() -> u16 {
    40
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventCategory {
    Question,
    Permission,
    Result,
    Update,
    Activity,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventMarker {
    Read,
    Acknowledged,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxCounts {
    pub questions: usize,
    pub approvals: usize,
    pub unread_results: usize,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct EventSelection {
    pub id: String,
    pub origin: Target,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EventPage {
    pub owner_id: String,
    pub home_id: String,
    pub cursor: u64,
    pub counts: InboxCounts,
    pub events: Vec<InboxEvent>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub selected: Option<InboxEvent>,
    pub next_before: Option<String>,
    pub task: Option<EventTask>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct InboxEvent {
    pub id: String,
    pub origin: Target,
    pub target: Option<Target>,
    pub category: EventCategory,
    pub kind: String,
    pub status: String,
    pub text: String,
    pub timestamp_ms: Option<u64>,
    pub actor: String,
    pub actor_id: Option<String>,
    pub parent_id: Option<String>,
    pub correlation_id: Option<String>,
    pub question_id: Option<String>,
    pub evidence_id: Option<String>,
    pub verified: bool,
    pub delivered: bool,
    pub read: bool,
    pub acknowledged: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct EventTask {
    pub target: Target,
    pub parent_id: Option<String>,
    pub role: String,
    pub name: String,
    pub text: Option<String>,
    pub project_id: Option<String>,
    pub accepted_at_ms: Option<u64>,
    pub state: String,
    pub evidence_id: Option<String>,
    pub verified: bool,
    pub delivered: bool,
    pub dependencies: Vec<Target>,
}
