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
#[serde(deny_unknown_fields)]
pub struct SearchSelection {
    pub id: String,
    #[serde(default)]
    pub source_id: Option<String>,
    pub conversation_id: String,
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
    /// Saved human response for the exact ordinary question. Provider forms
    /// and approval choices never populate this field.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub answer: Option<String>,
    /// Last completed assistant message in the result's original execution.
    /// Older histories, timers and results without a transcript omit the link.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub final_message_id: Option<String>,
    pub evidence_id: Option<String>,
    pub verified: bool,
    pub delivered: bool,
    pub read: bool,
    pub acknowledged: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub accepted_by_user: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub permission_audit: Option<PermissionAudit>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_action: Option<ApplicationAction>,
}

/// The gate that still needs a human decision. Legacy events have no reason.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ReviewReason {
    Multplx,
    User,
    Provider,
    Organization,
    Source,
    Authentication,
    Input,
}

/// A human decision and closure of its request are separate observations.
/// Neither establishes that the provider executed the operation.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct PermissionAudit {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reason: Option<ReviewReason>,
    pub choice: Option<PermissionChoice>,
    pub decided_at_ms: Option<u64>,
    pub closed_at_ms: Option<u64>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PermissionChoice {
    Approved,
    Denied,
    Once,
    Session,
}

/// The private review reads arguments from the original proposal by ID.
/// Events carry only labels and the current decision state.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ApplicationAction {
    pub id: String,
    pub actor: String,
    pub requester_id: Option<String>,
    pub conversation_id: String,
    pub operation: String,
    pub summary: String,
    pub reason: String,
    pub target_name: Option<String>,
    pub created_at_ms: Option<u64>,
    pub decided_at_ms: Option<u64>,
    pub validation: Option<String>,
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

/// Read-only records for one immutable workspace cursor. No chat payloads,
/// account labels, paths or authorization travel with dependency pins.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct RecordPage<T> {
    pub owner_id: String,
    pub home_id: String,
    pub cursor: u64,
    pub project_id: Option<String>,
    pub rows: Vec<T>,
    pub next_before: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum DependencyStatus {
    Satisfied,
    Pending,
    Stale,
    Unknown,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct Dependency {
    pub pin: Option<Target>,
    pub status: DependencyStatus,
    pub current_state: Option<String>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AdmissionGate {
    Execution,
    Closed,
    Decision,
    Dependencies,
    Capacity,
    BackgroundCapacity,
    CoordinatorCapacity,
    ProviderCapacity,
    ProjectCapacity,
    None,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DependencyRow {
    pub target: Target,
    pub project_id: Option<String>,
    pub prerequisites: Vec<Dependency>,
    pub gate: AdmissionGate,
    pub paused: bool,
    pub queue_ready: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct DecisionRow {
    pub question: InboxEvent,
    pub decision: InboxEvent,
    pub reply: Option<InboxEvent>,
    pub submitted: bool,
    pub choices: Vec<String>,
    pub project_id: Option<String>,
    pub task_name: String,
}
