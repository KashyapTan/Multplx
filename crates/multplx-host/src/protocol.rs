//! Versioned NDJSON messages for the app's private, inherited pipes.
//!
//! Targets are comparisons against a current binding, never bearer credentials.
//! Resolve process authority inside the owner and recheck it at the effect.
//! Receipts acknowledge a durable disposition, not provider completion. Events
//! invalidate the read model; a missing cursor calls for a new snapshot.

use serde::{Deserialize, Serialize};
use std::collections::{BTreeMap, BTreeSet, HashSet};
use std::path::Path;

mod events;
mod library;
pub use library::{LibraryChoice, LocalServer, SessionCredentials};
pub(crate) use library::{LibraryItem, LibraryView};
mod model_routes;
mod native;
mod private_https;
mod secret_use;
pub use private_https::PrivateHttpsExecute;
pub use secret_use::{SecretPhase, SecretReview, SecretRoute, SecretStatus, SecretUse};
mod widgets;
pub use events::*;
pub use model_routes::*;
pub use native::*;
pub use widgets::{WidgetMountToken, WidgetPrivateRead, WidgetRequest};

pub const VERSION: u32 = 1;
/// Shared background capacity. Main conversations are admitted separately.
pub const MIN_ACTIVE_TURNS: usize = 1;
pub const DEFAULT_ACTIVE_TURNS: usize = 8;
pub(crate) const INVALID_CONCURRENCY: &str =
    "Enter a positive whole number. If it’s too large for this device, use fewer digits.";

fn concurrency_number<'de, D: serde::Deserializer<'de>>(input: D) -> Result<usize, D::Error> {
    usize::deserialize(input).map_err(|_| serde::de::Error::custom(INVALID_CONCURRENCY))
}

pub(crate) const MAX_CHAT_REFERENCES: usize = 4;
pub const MAX_FRAME_BYTES: usize = 1024 * 1024;
pub const MAX_ARTIFACT_BYTES: usize = 512 * 1024;

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Request {
    pub v: u32,
    pub id: String,
    #[serde(flatten)]
    pub command: Command,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BusyMode {
    Queue,
    Steer,
    InterruptAndFollowUp,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ServiceMode {
    Foreground,
    Background,
    Recovery,
}

/// An explicit choice made in an unsent editor. Creation validates it against
/// the same account, capabilities and project as a normal settings change.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct WorkerThreadChoice {
    pub provider: String,
    pub account: String,
    pub model: String,
    pub effort: Option<String>,
    #[serde(default)]
    pub options: BTreeMap<String, String>,
    pub permission: FileAccess,
    #[serde(default)]
    pub pin_read_only: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "op", rename_all = "snake_case", deny_unknown_fields)]
pub enum Command {
    Hello,
    Health,
    Snapshot,
    // An authenticated transport may discard its own ephemeral viewer. It
    // must be possible to do this after a session switch or a lost snapshot.
    ReleaseWidgetViewer {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewer: Option<String>,
    },
    /// Discard only one of this viewer's leases during projection lag.
    ReleaseWidgetMount {
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewer: Option<String>,
        token: WidgetMountToken,
    },
    // Accepted on the inherited app channel only. This variant must
    // never enter a receipt, journal or serializable application action.
    #[serde(skip_serializing)]
    PrivateHttpsExecute {
        target: Target,
        request: Box<PrivateHttpsExecute>,
        #[serde(default)]
        viewer: Option<String>,
    },
    /// Create a new root conversation without replacing a provider thread.
    CreateWorkspaceSession {
        target: Target,
        expected_workspace_session_id: String,
    },
    /// Read the future address and defaults without allocating a chat or lease.
    PreviewWorkerThread {
        target: Target,
        expected_workspace_session_id: String,
        project_id: Option<String>,
    },
    /// Add a user-directed worker to the current workspace session.
    CreateWorkerThread {
        target: Target,
        expected_workspace_session_id: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        project_id: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        choice: Option<Box<WorkerThreadChoice>>,
    },
    SelectWorkspaceSession {
        target: Target,
        expected_workspace_session_id: String,
        workspace_session_id: String,
    },
    ReadWorkspaceSessions {
        target: Target,
        before: String,
    },
    /// App-only, ephemeral lookup. Never give a result the authority of a target.
    SearchWorkspace {
        target: Target,
        query: PersonalText,
        #[serde(default)]
        before: Option<String>,
        #[serde(default = "events::default_page_size")]
        limit: u16,
        #[serde(default)]
        selected: Option<SearchSelection>,
    },
    /// Metadata-only app picker. Addresses confer no provider access.
    SearchChatReferences {
        target: Target,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        draft: bool,
        query: PersonalText,
        #[serde(default)]
        before: Option<String>,
        #[serde(default = "default_reference_limit")]
        limit: u16,
    },
    /// Atomically start a separate conversation with one human question.
    StartSideChat {
        target: Target,
        text: String,
    },
    /// Request.id is also the stable client message ID.
    Send {
        target: Target,
        text: String,
        mode: BusyMode,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        chat_reference_ids: Vec<String>,
    },
    /// Settle a missing Send receipt. A negative result fences the ID.
    InspectSend {
        target: Target,
        request_id: String,
    },
    InspectEdit {
        target: Target,
        request_id: String,
    },
    Compact {
        target: Target,
    },
    Stop {
        target: Target,
    },
    /// Unlike a reviewed queue resume, this cannot release any saved work.
    ResumeChat {
        target: Target,
        account: String,
    },
    Resume {
        target: Target,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        account: Option<String>,
    },
    Hold {
        target: Target,
        item_id: String,
    },
    Edit {
        target: Target,
        item_id: String,
        text: String,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        attachments: Vec<String>,
        #[serde(default, skip_serializing_if = "Vec::is_empty")]
        chat_reference_ids: Vec<String>,
    },
    CancelEdit {
        target: Target,
        item_id: String,
    },
    Delete {
        target: Target,
        item_id: String,
    },
    ChooseModels {
        target: Target,
        request_id: String,
        revision: String,
        cancel: bool,
        choices: Vec<ModelChoice>,
    },
    Answer {
        target: Target,
        question_id: String,
        text: String,
    },
    Decide {
        target: Target,
        question_id: String,
        allow: bool,
    },
    HideFromGraph {
        target: Target,
    },
    RestoreToGraph {
        target: Target,
    },
    Complete {
        target: Target,
    },
    Archive {
        target: Target,
    },
    Open {
        target: Target,
    },
    Cleanup {
        target: Target,
    },
    Retire {
        target: Target,
    },
    Cancel {
        target: Target,
    },
    /// App-only reads resolve an existing row in the selected conversation.
    ReadChatImage {
        target: Target,
        image_id: String,
        offset: u64,
    },
    ReadSentAttachment {
        target: Target,
        message_id: String,
        attachment_id: String,
    },
    SaveChatImage {
        target: Target,
        image_id: String,
    },
    AddAttachment {
        target: Target,
        path: String,
    },
    RemoveAttachment {
        target: Target,
        attachment_id: String,
    },
    /// Advance one safe step for an already connected CLI. Neither an
    /// executable path nor permission changes are accepted from the caller.
    SyncProvider {
        target: Target,
        provider: String,
        account: String,
    },
    UpdateProviderCli {
        target: Target,
        provider: String,
        expected: String,
    },
    AdoptProvider {
        target: Target,
        provider: String,
        path: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        install_with_homebrew: bool,
        /// Only set when the user picked a detected installation.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_version: Option<String>,
    },
    CreateGroup {
        target: Target,
        name: String,
    },
    RenameGroup {
        target: Target,
        group_id: String,
        name: String,
    },
    DeleteGroup {
        target: Target,
        group_id: String,
    },
    SetGroupMember {
        target: Target,
        group_id: String,
        project_id: String,
        member: bool,
    },
    RenameProject {
        target: Target,
        project_id: String,
        name: String,
    },
    ReviewProject {
        target: Target,
        project_id: String,
    },
    LocateProject {
        target: Target,
        project_id: String,
        path: String,
    },
    AddProject {
        target: Target,
        path: String,
    },
    SelectProject {
        target: Target,
        project_id: String,
    },
    Connect {
        target: Target,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        preview: bool,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        expected_account: Option<String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        migrate_from: Option<String>,
        provider: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        auth_source: Option<AuthSource>,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        inherit_personal_instructions: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        approve_codex_hooks: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        approve_codex_workspace: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        retry_private_login: bool,
    },
    ApprovePlan {
        target: Target,
        provider: String,
        account: String,
        auth_source: AuthSource,
        approved: bool,
    },
    Disconnect {
        target: Target,
        provider: String,
        account: String,
    },
    VerifyAccount {
        target: Target,
        provider: String,
        account: String,
    },
    RefreshUsage {
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        discovery: bool,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        installed_only: bool,
        target: Target,
        provider: String,
        account: String,
    },
    SignOut {
        target: Target,
        provider: String,
        account: String,
    },
    Reconcile {
        target: Target,
    },
    CancelLogin {
        target: Target,
        provider: String,
        connect_id: String,
    },
    Update {
        target: Target,
        action: UpdateAction,
    },
    Settings {
        target: Target,
        action: SettingsAction,
    },
    SetPreferences {
        target: Target,
        provider: String,
        account: String,
        model: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        options: BTreeMap<String, String>,
        permission: FileAccess,
        /// An explicit Read only choice also limits future delegations when
        /// the actor already reads only. Preserve older receipt identities.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        pin_read_only: bool,
        /// The Settings access sheet echoes the model for validation only.
        /// Older clients still submit an explicit model and account choice.
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        permission_only: bool,
        revision: u64,
    },
    SetModel {
        target: Target,
        provider: String,
        model: String,
    },
    /// The user's confirmation applies to this source execution and exactly
    /// one verified destination. File permissions cannot be changed here.
    Handoff {
        target: Target,
        revision: u64,
        provider: String,
        account: String,
        model: String,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        effort: Option<String>,
        #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
        options: BTreeMap<String, String>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        note: Option<String>,
    },
    ReadSessionPullRequests {
        target: Target,
        revision: String,
        offset: usize,
    },
    ReadDependencies {
        target: Target,
        project_id: Option<String>,
        before: Option<String>,
        #[serde(default = "default_page_size")]
        limit: u16,
    },
    ReadDecisions {
        target: Target,
        project_id: Option<String>,
        before: Option<String>,
        #[serde(default = "default_page_size")]
        limit: u16,
    },
    ReadEvents {
        target: Target,
        scoped: bool,
        before: Option<String>,
        #[serde(default = "default_page_size")]
        limit: u16,
        category: Option<EventCategory>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        selected: Option<EventSelection>,
    },
    MarkEvent {
        target: Target,
        event_id: String,
        origin: Target,
        marker: EventMarker,
    },
    InspectBatch {
        target: Target,
        request_id: String,
        original_target: Target,
        items: Vec<BatchItem>,
    },
    Batch {
        target: Target,
        items: Vec<BatchItem>,
    },
    /// Exact main snapshot on which the user confirmed a foreground stop.
    QuitConfirmed {
        target: Target,
        cursor: u64,
    },
    /// Refuse an update whenever the snapshot changed or any work remains.
    QuitForUpdate {
        target: Target,
        cursor: u64,
    },
    /// A single counters read from this owner. No foreign process selector.
    ReadPerformance {
        target: Target,
    },
    ReplaceSession {
        target: Target,
    },
    EndSession {
        target: Target,
    },
    Transfer {
        target: Target,
        parent: Target,
    },
    Quit {
        target: Target,
    },
    /// An open composer can request a connection handshake, never inference.
    PreparePromptSuggestion {
        target: Target,
    },
    /// Only the host may choose a prediction source and provider.
    ReadPromptSuggestion {
        target: Target,
        answer_id: String,
    },
    /// Project checkout preview. The owner returns an Artifact with evidence_id "work".
    ReadWork {
        target: Target,
    },
    ReadChanges {
        target: Target,
        project_id: String,
        comparison: crate::projects::changes::Comparison,
        file: Option<String>,
    },
    SetCommitIdentity {
        target: Target,
        project_id: String,
        name: String,
        email: String,
    },
    ReadEvidence {
        target: Target,
        evidence_id: String,
    },
}

/// Carries the explicit editor request only. Keep debug diagnostics content-free.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(transparent)]
pub struct PersonalText(pub String);

impl std::fmt::Debug for PersonalText {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[personal instructions]")
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum SettingsAction {
    #[serde(skip_serializing)]
    SecretUse {
        request: Box<SecretUse>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewer: Option<String>,
    },
    Widgets {
        request: Box<WidgetRequest>,
        #[serde(default, skip_serializing_if = "Option::is_none")]
        viewer: Option<String>,
    },
    SetPromptSuggestions {
        enabled: bool,
        expected: bool,
    },
    Application {
        request: Box<crate::application::Request>,
    },
    ReviewWorkspace {
        provider: String,
        conversation_id: String,
    },
    TrustWorkspace {
        provider: String,
        conversation_id: String,
        token: String,
    },
    ProviderDiagnostics {
        provider: String,
    },
    NativeProgress {},
    NativePage {
        project_id: Option<String>,
        cursor: String,
    },
    NativeApply {
        project_id: Option<String>,
        choices: Vec<NativeChoice>,
    },
    PersonalInstructions {
        auth_source: AuthSource,
    },
    SavePersonalInstructions {
        auth_source: AuthSource,
        expected: String,
        text: PersonalText,
    },
    DetectProvider {
        provider: String,
    },
    HistoryReview {
        provider: HistoryProvider,
        path: String,
    },
    HistoryImport {
        provider: HistoryProvider,
        path: String,
        digest: String,
    },
    HistoryList {
        query: PersonalText,
    },
    HistoryRead {
        digest: String,
    },
    HistoryRemove {
        digest: String,
    },
    InspectLegacy {
        path: String,
    },
    ImportLegacy {
        path: String,
        digest: String,
    },
    RollbackLegacy {
        digest: String,
    },
    LegacyStatus {
        digest: String,
    },
    Permissions,
    SavePermissions {
        expected: FileAccess,
        permission: FileAccess,
    },
    Concurrency,
    SaveConcurrency {
        #[serde(deserialize_with = "concurrency_number")]
        expected: usize,
        #[serde(deserialize_with = "concurrency_number")]
        limit: usize,
    },
    Models,
    SaveModels {
        defaults: serde_json::Value,
        expected: serde_json::Value,
    },
    LibraryEnvironment {
        id: String,
        revision: String,
        values: SessionCredentials,
    },
    LibraryForgetEnvironment {
        id: String,
        revision: String,
    },
    LibraryAuth {
        id: String,
        revision: String,
        step: ServiceSignIn,
    },
    LibraryList {
        project_id: Option<String>,
    },
    LibraryScan {
        project_id: Option<String>,
    },
    LibraryReadLocal {
        id: String,
        revision: String,
    },
    LibraryPreviewEditLocal {
        id: String,
        revision: String,
        server: Box<LocalServer>,
    },
    LibraryEditLocal {
        id: String,
        revision: String,
        server: Box<LocalServer>,
        choice: LibraryChoice,
    },
    LibraryPreviewLocal {
        server: Box<LocalServer>,
    },
    LibraryAddLocal {
        server: Box<LocalServer>,
        choice: LibraryChoice,
    },
    LibraryApply {
        project_id: Option<String>,
        choices: Vec<LibraryChoice>,
    },
    LibraryRemove {
        project_id: Option<String>,
        id: String,
        revision: String,
    },
    Skills,
    ImportSkill {
        path: String,
    },
    ViewSkill {
        skill_id: String,
        revision: Option<String>,
        library: bool,
        project_id: Option<String>,
    },
    ReviewSkill {
        skill_id: String,
        revision: String,
    },
    EditSkill {
        skill_id: String,
        revision: String,
        instructions: PersonalText,
    },
    RemoveSkill {
        skill_id: String,
        revision: String,
    },
    SetSkill {
        skill_id: String,
        enabled: bool,
    },
    Mcp,
    McpRefresh {},
    McpPage {
        cursor: String,
    },
    AddMcp {
        server: serde_json::Value,
    },
    ReadMcp {
        name: String,
        revision: String,
    },
    EditMcp {
        name: String,
        revision: String,
        server: serde_json::Value,
    },
    ReviewMcp {
        name: String,
        revision: String,
    },
    SetMcpEnabled {
        name: String,
        revision: String,
        enabled: bool,
    },
    RemoveMcp {
        name: String,
        revision: String,
    },
    DeviceUsage {
        days: u16,
    },
    UsageSummary {
        days: u16,
    },
    Usage {
        days: u16,
        cursor_csv: Option<String>,
    },
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case", deny_unknown_fields)]
pub enum UpdateAction {
    Status,
    ConfirmHomebrew {
        expected: String,
        handoff_id: String,
        app_sha256: String,
        runtime_sha256: String,
    },
    Recheck,
    Defer {
        component: String,
        expected: String,
    },
    Recover {
        component: String,
        expected: String,
        #[serde(default, skip_serializing_if = "std::ops::Not::not")]
        approve_codex_hooks: bool,
    },
    Rollback {
        component: String,
        expected: String,
    },
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum HistoryProvider {
    Codex,
    Claude,
    Cursor,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum ServiceSignIn {
    Confirm {
        attempt: String,
    },
    Review,
    Authorize {
        attempt: String,
        client_id: Option<String>,
    },
    Poll {
        attempt: String,
    },
    Cancel {
        attempt: String,
    },
    Disconnect,
}

impl SettingsAction {
    pub fn is_read(&self) -> bool {
        matches!(
            self,
            Self::Permissions
                | Self::Concurrency
                | Self::PersonalInstructions { .. }
                | Self::DetectProvider { .. }
                | Self::ReviewWorkspace { .. }
                | Self::ProviderDiagnostics { .. }
                | Self::NativeProgress {}
                | Self::NativePage { .. }
                | Self::Models
                // Service sign-in only changes a short-lived host session.
                // Like inspections it must never be journaled or replayed.
                | Self::LibraryEnvironment { .. }
                | Self::LibraryForgetEnvironment { .. }
                | Self::LibraryAuth { .. }
                | Self::LibraryList { .. }
                | Self::LibraryScan { .. }
                | Self::LibraryPreviewLocal { .. }
                | Self::LibraryReadLocal { .. }
                | Self::LibraryPreviewEditLocal { .. }
                | Self::ReadMcp { .. }
                | Self::Skills
                | Self::ViewSkill { .. }
                | Self::ReviewSkill { .. }
                | Self::Mcp
                | Self::McpRefresh {}
                | Self::McpPage { .. }
                | Self::ReviewMcp { .. }
                | Self::DeviceUsage { .. }
                | Self::UsageSummary { .. }
                | Self::Usage { .. }
                | Self::HistoryReview { .. }
                | Self::HistoryList { .. }
                | Self::HistoryRead { .. }
                | Self::InspectLegacy { .. }
                | Self::LegacyStatus { .. }
        )
    }
}

impl Command {
    pub fn target(&self) -> Option<&Target> {
        match self {
            Self::Hello
            | Self::Health
            | Self::Snapshot
            | Self::ReleaseWidgetViewer { .. }
            | Self::ReleaseWidgetMount { .. } => None,
            Self::PrivateHttpsExecute { target, .. }
            | Self::CreateWorkspaceSession { target, .. }
            | Self::PreviewWorkerThread { target, .. }
            | Self::CreateWorkerThread { target, .. }
            | Self::SelectWorkspaceSession { target, .. }
            | Self::ReadWorkspaceSessions { target, .. }
            | Self::SearchChatReferences { target, .. }
            | Self::SearchWorkspace { target, .. }
            | Self::StartSideChat { target, .. }
            | Self::Send { target, .. }
            | Self::InspectSend { target, .. }
            | Self::InspectEdit { target, .. }
            | Self::Compact { target }
            | Self::Stop { target }
            | Self::ResumeChat { target, .. }
            | Self::Resume { target, .. }
            | Self::Hold { target, .. }
            | Self::Edit { target, .. }
            | Self::CancelEdit { target, .. }
            | Self::Delete { target, .. }
            | Self::ChooseModels { target, .. }
            | Self::Answer { target, .. }
            | Self::Decide { target, .. }
            | Self::HideFromGraph { target }
            | Self::RestoreToGraph { target }
            | Self::Complete { target }
            | Self::Archive { target }
            | Self::Open { target }
            | Self::Cleanup { target }
            | Self::Retire { target }
            | Self::Cancel { target }
            | Self::ReadChatImage { target, .. }
            | Self::ReadSentAttachment { target, .. }
            | Self::SaveChatImage { target, .. }
            | Self::AddAttachment { target, .. }
            | Self::RemoveAttachment { target, .. }
            | Self::SyncProvider { target, .. }
            | Self::UpdateProviderCli { target, .. }
            | Self::AdoptProvider { target, .. }
            | Self::CreateGroup { target, .. }
            | Self::RenameGroup { target, .. }
            | Self::DeleteGroup { target, .. }
            | Self::SetGroupMember { target, .. }
            | Self::RenameProject { target, .. }
            | Self::ReviewProject { target, .. }
            | Self::LocateProject { target, .. }
            | Self::AddProject { target, .. }
            | Self::SelectProject { target, .. }
            | Self::Connect { target, .. }
            | Self::VerifyAccount { target, .. }
            | Self::RefreshUsage { target, .. }
            | Self::SignOut { target, .. }
            | Self::ApprovePlan { target, .. }
            | Self::Disconnect { target, .. }
            | Self::Reconcile { target }
            | Self::CancelLogin { target, .. }
            | Self::Update { target, .. }
            | Self::Settings { target, .. }
            | Self::SetPreferences { target, .. }
            | Self::SetModel { target, .. }
            | Self::Handoff { target, .. }
            | Self::ReadSessionPullRequests { target, .. }
            | Self::ReadDependencies { target, .. }
            | Self::ReadDecisions { target, .. }
            | Self::ReadEvents { target, .. }
            | Self::MarkEvent { target, .. }
            | Self::InspectBatch { target, .. }
            | Self::Batch { target, .. }
            | Self::QuitConfirmed { target, .. }
            | Self::QuitForUpdate { target, .. }
            | Self::ReadPerformance { target }
            | Self::ReplaceSession { target }
            | Self::EndSession { target }
            | Self::Transfer { target, .. }
            | Self::Quit { target }
            | Self::PreparePromptSuggestion { target }
            | Self::ReadPromptSuggestion { target, .. }
            | Self::ReadWork { target }
            | Self::ReadChanges { target, .. }
            | Self::SetCommitIdentity { target, .. }
            | Self::ReadEvidence { target, .. } => Some(target),
        }
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Frame {
    pub v: u32,
    #[serde(flatten)]
    pub body: Reply,
}

/// Current disposition of an accepted composer Send. Settlement marks a
/// terminal turn outcome, or an explicit acceptance or rejection of guidance.
/// The steered turn itself may continue after its guidance has settled.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum SubmissionState {
    Queued,
    Active,
    Settled,
    Uncertain,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum Reply {
    Dependencies {
        id: String,
        page: Box<RecordPage<DependencyRow>>,
    },
    Decisions {
        id: String,
        page: Box<RecordPage<DecisionRow>>,
    },
    Performance {
        id: String,
        owner_id: String,
        observed_at_ms: u64,
        monotonic_ns: u64,
        cpu_ns: u64,
        footprint_bytes: u64,
    },
    Events {
        id: String,
        page: Box<EventPage>,
    },
    Settings {
        id: String,
        value: serde_json::Value,
    },
    Snapshot {
        id: String,
        snapshot: Box<Snapshot>,
    },
    Receipt {
        id: String,
        cursor: u64,
        status: String,
        message: String,
        #[serde(skip_serializing_if = "Option::is_none")]
        attachment_id: Option<String>,
        /// Only InspectSend projects this at the returned cursor.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        submission_state: Option<SubmissionState>,
    },
    Error {
        id: String,
        code: String,
        message: String,
        retryable: bool,
    },
    Event {
        cursor: u64,
        owner_id: String,
        kind: String,
    },
    Changes {
        id: String,
        changes: Box<crate::projects::changes::Changes>,
    },
    SentAttachment {
        id: String,
        message_id: String,
        attachment_id: String,
        mime: String,
        data: String,
    },
    ChatImage {
        id: String,
        image_id: String,
        offset: u64,
        data: String,
        size: u64,
        sha256: String,
    },
    Artifact {
        id: String,
        evidence_id: String,
        text: String,
        truncated: bool,
    },
}

// Settings can contain an on-demand personal document. Keep payloads off
// diagnostics, including error paths that format a complete frame.
impl std::fmt::Debug for Reply {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Performance { .. } => "Performance",
            Self::Settings { .. } => "Settings",
            Self::Snapshot { .. } => "Snapshot",
            Self::Dependencies { .. } => "Dependencies",
            Self::Decisions { .. } => "Decisions",
            Self::Events { .. } => "Events",
            Self::Event { .. } => "Event",
            Self::Receipt { .. } => "Receipt",
            Self::Error { .. } => "Error",
            Self::ChatImage { .. } => "ChatImage",
            Self::SentAttachment { .. } => "SentAttachment",
            Self::Artifact { .. } => "Artifact",
            Self::Changes { .. } => "Changes",
        })
    }
}

impl Frame {
    pub fn new(body: Reply) -> Self {
        Self { v: VERSION, body }
    }

    /// Encode a single bounded record without the line terminator.
    pub fn encode(&self) -> Result<Vec<u8>, String> {
        if self.v != VERSION {
            return Err("unsupported version".into());
        }
        if matches!(&self.body, Reply::Artifact{text,..} if text.len() > MAX_ARTIFACT_BYTES) {
            return Err("artifact too large".into());
        }
        let bytes = serde_json::to_vec(self).map_err(|e| e.to_string())?;
        if bytes.len() > MAX_FRAME_BYTES {
            return Err("frame too large".into());
        }
        Ok(bytes)
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Target {
    pub home_id: String,
    pub owner_id: String,
    pub epoch: u64,
    pub conversation_id: String,
    pub task_id: String,
    pub attempt_id: String,
    pub generation: u64,
    pub revision: u64,
    pub execution_id: String,
    pub session_id: Option<String>,
    pub turn_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BatchItem {
    pub id: String,
    pub name: String,
    pub role: String,
    pub text: String,
    pub provider: String,
    pub model: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(default)]
    pub hold_seconds: u64,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkspaceSession {
    pub id: String,
    pub title: String,
    pub updated_at_ms: u64,
    pub active_count: usize,
    pub pending_count: usize,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct SessionPullRequest {
    pub url: String,
    pub conversation_id: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message_id: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Snapshot {
    /// Absent on legacy frames. App snapshots advertise even an explicit opt-out.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_suggestions_enabled: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_session_id: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub workspace_sessions: Vec<WorkspaceSession>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_sessions_before: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_background_active_count: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub workspace_background_pending_count: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub application_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub native_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub usage_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub widget_revision: Option<u64>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub widget_error: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub secret_requests: Vec<SecretReview>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub session_pull_requests: Vec<SessionPullRequest>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_pull_request_count: Option<usize>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_pull_request_revision: Option<String>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub model_requests: Vec<ModelRequest>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub inbox_counts: Option<InboxCounts>,
    pub owner_id: String,
    pub home_id: String,
    pub cursor: u64,
    pub service: ServiceMode,
    pub read_only: bool,
    pub observed_at_ms: u64,
    #[serde(default)]
    pub agents: Vec<Agent>,
    /// Unstarted individual chats only. The app still owns any unsent input.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub empty_worker_threads: Vec<String>,
    /// App-only conversations outside the assignment graph and Inbox.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub side_chats: Vec<Agent>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub side_questions: Vec<Question>,
    #[serde(default)]
    pub questions: Vec<Question>,
    #[serde(default)]
    pub evidence: Vec<Evidence>,
    #[serde(default)]
    pub providers: Vec<ProviderInfo>,
    #[serde(default)]
    pub projects: Vec<Project>,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub groups: Vec<ProjectGroup>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProjectGroup {
    pub id: String,
    pub name: String,
    pub project_ids: Vec<String>,
}

#[derive(Debug, Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum FileAccess {
    ReadOnly,
    WorkspaceEdit,
    #[default]
    FullAccess,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Preferences {
    /// Selection is scoped to the current identity and execution. Saving
    /// these preferences rechecks policy, even if this projection is stale.
    #[serde(default)]
    pub providers: Vec<String>,
    pub model: Option<String>,
    pub effort: Option<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub options: BTreeMap<String, String>,
    pub permission: FileAccess,
    pub permissions: Vec<FileAccess>,
    /// Projected ceilings on agent-issued delegations. The first includes
    /// the workspace default. The second reflects this chat alone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker_permission: Option<FileAccess>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub worker_permission_limit: Option<FileAccess>,
    /// A paused launch can be retried under narrower permissions only.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_reduce_access: bool,
    pub editable: bool,
    pub revision: u64,
    pub reason: Option<String>,
}

/// Snapshot-only detail. No variant authorizes a write or establishes idle.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum TurnVerification {
    AwaitingExit,
    /// A matching local exit followed an interrupt or failure. The outcome
    /// remains unknown. The host still has to prove absence on confirmation.
    ExitedUnconfirmed,
    /// The provider exited after submission but before acknowledging a turn.
    /// Only explicit reconciliation can retire this local reservation.
    ExitedBeforeAck,
    Unverified,
    OwnerLost,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Compaction {
    pub id: String,
    pub status: CompactionStatus,
    pub message: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub session_id: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CompactionStatus {
    Running,
    Completed,
    Failed,
    Unconfirmed,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct PromptSuggestion {
    pub id: String,
    pub text: String,
}

impl std::fmt::Debug for PromptSuggestion {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("PromptSuggestion")
            .field("id", &self.id)
            .finish_non_exhaustive()
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatReference {
    pub id: String,
    pub name: String,
    pub role: String,
    pub session_title: String,
    pub state: String,
    pub updated_at_ms: u64,
    pub current_session: bool,
}

fn default_reference_limit() -> u16 {
    20
}

/// Bounded display metadata, keyed by public message ID only in the app projection.
#[derive(Debug, Clone, Default, PartialEq, Eq, Serialize, Deserialize)]
pub struct WorkDetail {
    pub name: String,
    pub input: Option<String>,
    pub output: Option<String>,
    pub started: u64,
    pub ended: Option<u64>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Agent {
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub work_log: BTreeMap<String, WorkDetail>,
    /// Keep stale side history readable, with stop and recovery still available.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub side_source_unavailable: bool,
    // App projection only. Never include source metadata in a provider snapshot.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub chat_reference: Option<ChatReference>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub chat_references: BTreeMap<String, Vec<ChatReference>>,
    /// Current app-only display hint. Each read independently checks the live row.
    #[serde(default, skip_serializing_if = "BTreeSet::is_empty")]
    pub sent_file_previews: BTreeSet<String>,
    /// Saved originals remain discoverable when transcript rows are clipped.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub saved_images: Vec<ChatImage>,
    /// Ephemeral, populated only on the client-facing snapshot clone.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_suggestion: Option<PromptSuggestion>,
    /// Settlement time for this exact reply, never the first streamed token.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub prompt_reply_at_ms: Option<u64>,
    pub target: Target,
    pub name: String,
    pub role: String,
    pub provider: String,
    pub state: String,
    #[serde(default)]
    pub queue: Vec<QueueItem>,
    #[serde(default)]
    pub messages: Vec<Message>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub parent_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub project_id: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub requested_model: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preferences: Option<Preferences>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub actual_model: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<Usage>,
    /// Latest provider measurement for this conversation's current execution.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub context_window: Option<ContextWindow>,
    /// Current assignment only. Older snapshots and stored chats omit the
    /// parent disposition. Verification still requires the scoped event page.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub parent_delivered: Option<bool>,
    /// Timestamp of the current assignment’s Done report, independent of
    /// later delivery, acknowledgment and transcript clipping.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completed_at_ms: Option<u64>,
    /// Snapshot-only signals. Missing on older hosts and in stored chats.
    /// Neither confers authority to respond or alters scheduler state.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reported_blocker: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub pending_application_approval: Option<bool>,
    /// A local failure before submission. Never enables any provider action.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub project_profile_overlap: Option<bool>,
    /// A saved session failed to reopen or cannot be verified with this installation.
    /// This display hint never authorizes a replacement.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub needs_session_recovery: bool,
    /// Direct Send that opened this exact revision after completion or failure.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub follow_up_message_id: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_compact: bool,
    /// App-only projections. A fresh check at confirmation owns authority.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_handoff: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff_unavailable: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub handoff_pending: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub handoff_account_changed: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub handoff_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compact_unavailable: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub compaction: Option<Compaction>,
    /// This exact live provider turn can receive additional input.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_steer: bool,
    /// Requires distinct consent to interrupt and resume this exact session.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_interrupt_and_follow_up: bool,
    /// Snapshot only. Older hosts omit the guarded chat resume action.
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_resume_chat: bool,
    #[serde(default)]
    pub paused: bool,
    #[serde(default)]
    pub archived: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub graph_hidden: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub accepted_by_user: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_archive: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub archive_blocker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub reporting_blocker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub retirement_blocker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub completion_blocker: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cancellation_blocker: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub history_truncated: bool,
    /// Computed from the full chat and its isolation receipts before clipping.
    /// Absent on older frames and stored chat records, never proof of idleness.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub has_pending_effects: Option<bool>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub turn_verification: Option<TurnVerification>,
    /// Only the host can compare the bound recipient with the verified account.
    /// Absence on older snapshots or chat records does not establish a match.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub question_account_matches: Option<bool>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct QueueItem {
    /// Direct composer submission. The separate id changes on every edit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub client_message_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub routed: Option<bool>,
    pub id: String,
    pub text: String,
    pub held: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ChatImage {
    pub id: String,
    pub mime: String,
    pub size: u64,
    pub sha256: String,
    pub saved: bool,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Message {
    pub id: String,
    /// Host-issued references only. Assistant rows carry explicit outputs.
    /// System tool rows keep intermediate captures inside their activity.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub images: Vec<ChatImage>,
    /// Time this row first entered the conversation, in Unix milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub timestamp_ms: Option<u64>,
    /// Verified generator of an assistant item. Older or unattributed rows omit it.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub actual_model: Option<String>,
    pub role: String,
    pub text: String,
    pub status: String,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub attachments: Vec<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Usage {
    pub input_tokens: u64,
    pub output_tokens: u64,
}

/// Occupancy and capacity must come from the same provider update. Neither
/// cumulative token totals nor account quotas measure the current context.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub struct ContextWindow {
    pub used_tokens: u64,
    pub capacity_tokens: u64,
}

impl ContextWindow {
    pub(crate) fn measured(used: &serde_json::Value, capacity: &serde_json::Value) -> Option<Self> {
        let used_tokens = used.as_u64()?;
        let capacity_tokens = capacity.as_u64()?;
        (capacity_tokens > 0 && used_tokens <= capacity_tokens).then_some(Self {
            used_tokens,
            capacity_tokens,
        })
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Question {
    pub id: String,
    pub target: Target,
    pub kind: String,
    pub text: String,
    pub status: String,
    /// Suggested answer text only. Permission controls never use choices.
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub choices: Vec<String>,
}

impl Question {
    pub(crate) const MAX_CHOICES: usize = 6;
    pub(crate) const MAX_LABEL_BYTES: usize = 128;

    pub(crate) fn validate_choices(choices: &[String]) -> Result<(), String> {
        if choices.is_empty() {
            return Ok(());
        }
        let mut labels = HashSet::new();
        if !(2..=Self::MAX_CHOICES).contains(&choices.len()) || choices.iter().any(|label| {
            label.trim().is_empty() || label.trim() != label
                || label.len() > Self::MAX_LABEL_BYTES
                || label.chars().any(|c| c.is_control() || matches!(c, '\u{2028}'..='\u{202e}' | '\u{2066}'..='\u{2069}' | '\u{200b}'))
                || !labels.insert(label.split_whitespace().collect::<Vec<_>>().join(" ").to_lowercase())
        }) {
            return Err("Offer 2–6 distinct single-line answers of at most 128 bytes each.".into());
        }
        Ok(())
    }
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Evidence {
    pub id: String,
    pub summary: String,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub path: Option<String>,
    pub verified: bool,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub target: Option<Target>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct UsageDetails {
    pub organization: Option<String>,
    pub subscription: Option<String>,
    pub billing_model: Option<String>,
    pub currency: Option<String>,
    pub spending_limit: Option<String>,
    pub consumed: Option<String>,
    pub remaining: Option<String>,
    pub credit_balance: Option<String>,
    pub scope: Option<String>,
    pub remaining_percent: Option<u64>,
    pub spend_limit_reached: Option<bool>,
    pub rate_limit_reached: Option<bool>,
    pub has_credits: Option<bool>,
    pub unlimited: Option<bool>,
    pub extra_usage_enabled: Option<bool>,
    /// Verified account totals, keyed by UTC epoch day. Separate from workspace activity.
    #[serde(skip_serializing_if = "Vec::is_empty")]
    pub daily_tokens: Vec<(i64, u64)>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub daily_tokens_observed_at_ms: Option<u64>,
}

impl UsageDetails {
    fn is_empty(&self) -> bool {
        self == &Self::default()
    }
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct AccountUsage {
    #[serde(default, skip_serializing_if = "UsageDetails::is_empty")]
    pub details: UsageDetails,
    pub observed_at_ms: u64,
    pub allowed: Option<bool>,
    pub primary: Option<u64>,
    pub secondary: Option<u64>,
    pub primary_reset_at: Option<u64>,
    pub secondary_reset_at: Option<u64>,
    pub primary_minutes: Option<u64>,
    pub secondary_minutes: Option<u64>,
}

#[derive(Clone, Copy, Default, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AuthSource {
    #[default]
    Private,
    Cli,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ConnectionPreview {
    pub account: String,
    pub account_display: Option<String>,
    pub organization: Option<String>,
    pub matches_legacy: Option<bool>,
    pub verified_at_ms: u64,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderUpdate {
    pub channel: String,
    pub expected: String,
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProviderInfo {
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub automatic_update: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub provider_update: Option<ProviderUpdate>,
    /// Original opaque account binding after a verified identity upgrade.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified_from: Option<String>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub execution_blocked: bool,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub execution_block_reason: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recovery_expected: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub preview: Option<ConnectionPreview>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub verified_at_ms: Option<u64>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub controls: BTreeMap<String, Vec<ModelControl>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub auth_source: Option<AuthSource>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub personal_instructions_approved: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub manual_approvals_unavailable: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub supports_cli_login: bool,
    /// A UID-owned profile directory exists. Authentication is unverified.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cli_profile: Option<bool>,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub supports_private_login: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub can_retry_private_login: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub requires_plan_consent: bool,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    pub plan_approved: bool,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    pub roles: Vec<String>,
    /// Ephemeral. Send only on the active connection. Never persist this URL.
    #[serde(skip_serializing_if = "Option::is_none")]
    pub login_url: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub account_display: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub usage: Option<AccountUsage>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub version: Option<String>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub connect_id: Option<String>,
    pub id: String,
    pub state: String,
    #[serde(default)]
    pub models: Vec<String>,
    #[serde(default, skip_serializing_if = "BTreeMap::is_empty")]
    pub efforts: BTreeMap<String, Vec<String>>,
    #[serde(skip_serializing_if = "Option::is_none")]
    pub reason: Option<String>,
}

#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Project {
    pub id: String,
    pub name: String,
    pub path: String,
}

impl std::fmt::Debug for ProviderInfo {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("ProviderInfo")
            .field("id", &self.id)
            .field("state", &self.state)
            .field("version", &self.version)
            .finish_non_exhaustive()
    }
}

impl Request {
    /// Parse a single bounded line. The transport must cap reads before allocation.
    pub fn decode(bytes: &[u8]) -> Result<Self, String> {
        if bytes.len() > MAX_FRAME_BYTES {
            return Err("frame too large".into());
        }
        let request: Self = serde_json::from_slice(bytes).map_err(|error| {
            // Only expose this fixed message. Other decode errors can contain user input.
            let reason = error.to_string();
            if reason.starts_with(INVALID_CONCURRENCY) {
                INVALID_CONCURRENCY
            } else if reason.starts_with("number out of range") {
                "A number is too large for this device."
            } else {
                "malformed request"
            }
        })?;
        // Internally tagged unit variants in Serde ignore extra fields even
        // with deny_unknown_fields. Bare reads cannot carry routing data.
        if matches!(
            request.command,
            Command::Hello | Command::Health | Command::Snapshot
        ) {
            let fields: BTreeMap<String, serde::de::IgnoredAny> =
                serde_json::from_slice(bytes).map_err(|_| "malformed request")?;
            if fields.len() != 3 {
                return Err("unexpected request fields".into());
            }
        }
        request.validate()?;
        Ok(request)
    }

    pub fn validate(&self) -> Result<(), String> {
        if self.v != VERSION {
            return Err("unsupported version".into());
        }
        identifier(&self.id)?;
        if let Some(target) = self.command.target() {
            target.validate()?;
        }
        match &self.command {
            Command::ReadPromptSuggestion { answer_id, .. } => {
                if answer_id.trim().is_empty()
                    || answer_id.len() > 1024
                    || answer_id.chars().any(char::is_control)
                {
                    return Err("Invalid answer ID.".into());
                }
            }
            Command::PrivateHttpsExecute {
                target,
                request,
                viewer,
            } => {
                if !target.is_main() {
                    return Err("Use the main conversation.".into());
                }
                widgets::validate_viewer(viewer.as_deref())?;
                request.validate()?;
            }
            Command::ReleaseWidgetViewer { viewer }
            | Command::ReleaseWidgetMount { viewer, .. } => {
                widgets::validate_viewer(viewer.as_deref())?
            }
            Command::SearchChatReferences {
                target,
                draft,
                query,
                before,
                limit,
            } => {
                if *draft && !target.is_main() {
                    return Err("Use the current session to look up a draft reference.".into());
                }
                if !(1..=40).contains(limit)
                    || query.0.len() > 256
                    || query.0.chars().any(char::is_control)
                {
                    return Err("Use a short chat name.".into());
                }
                if let Some(token) = before {
                    identifier(token)?;
                }
            }
            Command::SearchWorkspace {
                target,
                query,
                before,
                limit,
                selected,
            } => {
                if !target.is_main()
                    || !(1..=40).contains(limit)
                    || query.0.trim().is_empty()
                    || query.0.len() > 256
                    || query.0.chars().any(char::is_control)
                    || (before.is_some() && selected.is_some())
                {
                    return Err("Choose a workspace and enter a short search phrase.".into());
                }
                if let Some(token) = before {
                    identifier(token)?;
                }
                if let Some(pin) = selected {
                    identifier(&pin.id)?;
                    identifier(&pin.conversation_id)?;
                    identifier(&pin.source_id)?;
                }
            }
            Command::ReadWorkspaceSessions { target, before } => {
                if !target.is_main() {
                    return Err("history requires the main conversation".into());
                }
                identifier(before)?;
            }
            Command::CreateWorkspaceSession {
                target,
                expected_workspace_session_id,
            }
            | Command::PreviewWorkerThread {
                target,
                expected_workspace_session_id,
                ..
            }
            | Command::CreateWorkerThread {
                target,
                expected_workspace_session_id,
                ..
            }
            | Command::SelectWorkspaceSession {
                target,
                expected_workspace_session_id,
                ..
            } => {
                identifier(expected_workspace_session_id)?;
                if !target.is_main() {
                    return Err("session navigation requires the main conversation".into());
                }
                if let Command::PreviewWorkerThread { project_id, .. }
                | Command::CreateWorkerThread { project_id, .. } = &self.command
                {
                    // This ID also names the worker's lease and Git reservation.
                    if self.id.len() > 64
                        || !self
                            .id
                            .bytes()
                            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
                    {
                        return Err("Invalid thread identifier.".into());
                    }
                    if let Some(id) = project_id {
                        identifier(id)?;
                    }
                }
                if let Command::CreateWorkerThread {
                    choice: Some(p), ..
                } = &self.command
                {
                    if p.pin_read_only && p.permission != FileAccess::ReadOnly {
                        return Err("pin_read_only requires read_only permission".into());
                    }
                    validate_selection(&p.provider, &p.account, &p.model, &p.effort, &p.options)?;
                }
                if let Command::SelectWorkspaceSession {
                    workspace_session_id,
                    ..
                } = &self.command
                {
                    identifier(workspace_session_id)?;
                }
            }
            Command::ReadSessionPullRequests {
                target, revision, ..
            } => {
                if !target.is_main() {
                    return Err("session pull requests require the main conversation".into());
                }
                identifier(revision)?;
            }
            Command::ReadDependencies {
                before,
                project_id,
                limit,
                ..
            }
            | Command::ReadDecisions {
                before,
                project_id,
                limit,
                ..
            } => {
                if !(1..=40).contains(limit) {
                    return Err("record page limit must be 1 to 40".into());
                }
                for value in [before, project_id].into_iter().flatten() {
                    identifier(value)?;
                }
            }
            Command::ReadEvents {
                before,
                limit,
                selected,
                ..
            } => {
                if !(1..=100).contains(limit) {
                    return Err("event page limit must be 1 to 100".into());
                }
                if let Some(token) = before {
                    identifier(token)?;
                }
                if let Some(pin) = selected {
                    identifier(&pin.id)?;
                    pin.origin.validate()?;
                }
            }
            Command::MarkEvent {
                origin, event_id, ..
            } => {
                origin.validate()?;
                identifier(event_id)?;
            }
            Command::InspectSend { request_id, .. } | Command::InspectEdit { request_id, .. } => {
                identifier(request_id)?;
                if request_id == &self.id {
                    return Err("Use a separate receipt lookup ID".into());
                }
            }
            Command::StartSideChat { text, .. } => nonempty(text)?,
            Command::Send {
                text,
                attachments,
                chat_reference_ids,
                ..
            }
            | Command::Edit {
                text,
                attachments,
                chat_reference_ids,
                ..
            } => {
                if let Command::Edit { item_id, .. } = &self.command {
                    identifier(item_id)?;
                }
                if chat_reference_ids.len() > MAX_CHAT_REFERENCES
                    || chat_reference_ids.iter().collect::<HashSet<_>>().len()
                        != chat_reference_ids.len()
                {
                    return Err("Choose up to four different chats.".into());
                }
                for reference in chat_reference_ids {
                    identifier(reference)?;
                }
                if attachments.is_empty() {
                    nonempty(text)?;
                }
                for attachment in attachments {
                    identifier(attachment)?;
                }
            }
            Command::Hold { item_id, .. }
            | Command::CancelEdit { item_id, .. }
            | Command::Delete { item_id, .. } => identifier(item_id)?,
            Command::ChooseModels {
                request_id,
                revision,
                cancel,
                choices,
                ..
            } => {
                identifier(request_id)?;
                identifier(revision)?;
                if choices.len() > 128 || *cancel != choices.is_empty() {
                    return Err(
                        "Supply one model choice per unresolved assignment, or cancel them.".into(),
                    );
                }
                for choice in choices {
                    identifier(&choice.task_id)?;
                    identifier(&choice.option_id)?;
                    if let Some(effort) = &choice.effort {
                        identifier(effort)?;
                    }
                }
            }
            Command::Answer {
                question_id, text, ..
            } => {
                identifier(question_id)?;
                nonempty(text)?;
                if question_id.starts_with("codex-input.") && text.len() > 2048 {
                    return Err("The provider response must be at most 2048 bytes.".into());
                }
            }
            Command::Decide { question_id, .. } => identifier(question_id)?,
            Command::AddAttachment { path, .. }
            | Command::AddProject { path, .. }
            | Command::LocateProject { path, .. } => absolute_path(path)?,
            Command::UpdateProviderCli {
                provider, expected, ..
            } => {
                identifier(provider)?;
                archive_digest(expected)?;
            }
            Command::AdoptProvider {
                path,
                provider,
                expected_version,
                install_with_homebrew,
                ..
            } => {
                if *install_with_homebrew {
                    if !path.is_empty() || expected_version.is_some() {
                        return Err("Homebrew installation cannot specify a path or version".into());
                    }
                } else {
                    absolute_path(path)?;
                }
                identifier(provider)?;
                if let Some(version) = expected_version {
                    identifier(version)?;
                }
            }
            Command::ReadChatImage { image_id, .. } | Command::SaveChatImage { image_id, .. } => {
                if !crate::media::valid_id(image_id) {
                    return Err("Invalid chat image reference.".into());
                }
            }
            Command::ReadSentAttachment {
                message_id,
                attachment_id,
                ..
            } => {
                identifier(message_id)?;
                identifier(attachment_id)?;
            }
            Command::RemoveAttachment { attachment_id, .. } => identifier(attachment_id)?,
            Command::ReadEvidence { evidence_id, .. } => identifier(evidence_id)?,
            Command::Handoff {
                target,
                provider,
                account,
                model,
                effort,
                options,
                note,
                ..
            } => {
                if target.is_main() {
                    return Err("Only a delegated assignment can be handed off.".into());
                }
                if let Some(text) = note {
                    nonempty(text)?;
                    if text.len() > 4096
                        || text.contains('\0')
                        || crate::library::skills::sensitive(text)
                    {
                        return Err("Use a brief direction without credentials.".into());
                    }
                }
                validate_selection(provider, account, model, effort, options)?;
            }
            Command::SetPreferences {
                provider,
                account,
                model,
                effort,
                permission,
                pin_read_only,
                options,
                ..
            } => {
                if *pin_read_only && *permission != FileAccess::ReadOnly {
                    return Err("pin_read_only requires read_only permission".into());
                }
                validate_selection(provider, account, model, effort, options)?;
            }
            Command::SetCommitIdentity {
                target,
                project_id,
                name,
                email,
            } => {
                if !target.is_main() {
                    return Err("commit identity requires the main conversation".into());
                }
                identifier(project_id)?;
                // An explicitly empty pair clears the project override.
                if !name.is_empty() || !email.is_empty() {
                    nonempty(name)?;
                    nonempty(email)?;
                }
            }
            Command::Transfer { parent, .. } => parent.validate()?,
            Command::QuitConfirmed { target, .. } | Command::QuitForUpdate { target, .. }
                if !target.is_main() =>
            {
                return Err("quit requires the main conversation".into());
            }
            Command::Connect {
                provider,
                auth_source,
                retry_private_login: true,
                ..
            } if provider != "claude" || *auth_source != Some(AuthSource::Private) => {
                return Err(
                    "Changing accounts requires an explicit private Claude sign-in.".into(),
                );
            }
            Command::Connect {
                provider,
                auth_source,
                approve_codex_workspace: true,
                ..
            } if provider != "codex" || *auth_source != Some(AuthSource::Cli) => {
                return Err("workspace consent requires an explicit Codex CLI profile".into());
            }
            Command::Connect {
                provider,
                auth_source,
                approve_codex_hooks: true,
                ..
            } if provider != "codex" || auth_source.is_none() => {
                return Err("hook consent requires an explicit Codex profile".into());
            }
            Command::Connect {
                provider,
                auth_source,
                inherit_personal_instructions: true,
                ..
            } if provider != "codex" || auth_source.is_none() => {
                return Err("personal instructions require an explicit Codex profile".into());
            }
            Command::Connect {
                provider,
                preview,
                expected_account,
                migrate_from,
                ..
            } => {
                identifier(provider)?;
                for key in expected_account.iter().chain(migrate_from) {
                    identifier(key)?;
                }
                if *preview && (expected_account.is_some() || migrate_from.is_some()) {
                    return Err("Verify the CLI account before migrating.".into());
                }
            }
            Command::RefreshUsage {
                installed_only: true,
                discovery: false,
                ..
            } => return Err("Installed tools require a discovery request.".into()),
            Command::SyncProvider {
                provider, account, ..
            }
            | Command::VerifyAccount {
                provider, account, ..
            }
            | Command::RefreshUsage {
                provider, account, ..
            }
            | Command::SignOut {
                provider, account, ..
            }
            | Command::ApprovePlan {
                provider, account, ..
            }
            | Command::Disconnect {
                provider, account, ..
            } => {
                identifier(provider)?;
                identifier(account)?;
            }
            Command::ResumeChat { account, .. }
            | Command::Resume {
                account: Some(account),
                ..
            } => identifier(account)?,
            Command::CancelLogin { connect_id, .. } => identifier(connect_id)?,
            Command::Batch { items, .. } | Command::InspectBatch { items, .. } => {
                if let Command::InspectBatch {
                    target,
                    request_id,
                    original_target,
                    ..
                } = &self.command
                {
                    identifier(request_id)?;
                    original_target.validate()?;
                    if target.home_id != original_target.home_id
                        || target.conversation_id != original_target.conversation_id
                        || target.task_id != original_target.task_id
                    {
                        return Err("batch lookup target changed".into());
                    }
                }
                if items.is_empty() {
                    return Err("empty batch".into());
                }
                let mut ids = HashSet::new();
                for item in items {
                    identifier(&item.id)?;
                    if !ids.insert(&item.id) {
                        return Err("duplicate batch item".into());
                    }
                    nonempty(&item.text)?;
                }
            }
            Command::Update { target, action } => {
                if target.task_id != "main" {
                    return Err("updates require the main conversation".into());
                }
                if let UpdateAction::ConfirmHomebrew {
                    expected,
                    handoff_id,
                    app_sha256,
                    runtime_sha256,
                } = action
                {
                    archive_digest(expected)?;
                    archive_digest(app_sha256)?;
                    archive_digest(runtime_sha256)?;
                    if crate::upgrade::homebrew::offered(handoff_id).is_none() {
                        return Err("invalid Homebrew update handoff".into());
                    }
                }
                if let UpdateAction::Recover {
                    component,
                    approve_codex_hooks: true,
                    ..
                } = action
                    && component != "codex"
                {
                    return Err("hook consent requires Codex recovery".into());
                }
                if let UpdateAction::Defer {
                    component,
                    expected,
                }
                | UpdateAction::Recover {
                    component,
                    expected,
                    ..
                }
                | UpdateAction::Rollback {
                    component,
                    expected,
                } = action
                {
                    identifier(expected)?;
                    if !matches!(
                        component.as_str(),
                        "app" | "runtime" | "codex" | "claude" | "cursor"
                    ) {
                        return Err("unknown update component".into());
                    }
                }
            }
            Command::Settings { target, action } => {
                if target.task_id != "main" {
                    return Err("settings require the main conversation".into());
                }
                match action {
                    SettingsAction::SecretUse { request, viewer } => {
                        widgets::validate_viewer(viewer.as_deref())?;
                        request.validate()?;
                    }
                    SettingsAction::Widgets { request, viewer } => {
                        widgets::validate_viewer(viewer.as_deref())?;
                        request.validate()?;
                    }
                    SettingsAction::SavePersonalInstructions { expected, text, .. } => {
                        archive_digest(expected)?;
                        if !crate::providers::personal::valid(&text.0) {
                            return Err("invalid personal instructions".into());
                        }
                    }
                    SettingsAction::ReviewWorkspace {
                        provider,
                        conversation_id,
                    }
                    | SettingsAction::TrustWorkspace {
                        provider,
                        conversation_id,
                        ..
                    } => {
                        identifier(provider)?;
                        identifier(conversation_id)?;
                        if let SettingsAction::TrustWorkspace { token, .. } = action {
                            archive_digest(token)?;
                        }
                    }
                    SettingsAction::ProviderDiagnostics { provider }
                    | SettingsAction::DetectProvider { provider } => identifier(provider)?,
                    SettingsAction::LibraryReadLocal { id, revision }
                    | SettingsAction::LibraryPreviewEditLocal { id, revision, .. } => {
                        archive_digest(id)?;
                        archive_digest(revision)?;
                    }
                    SettingsAction::LibraryAddLocal { choice, .. }
                    | SettingsAction::LibraryEditLocal { choice, .. } => {
                        if let SettingsAction::LibraryEditLocal { id, revision, .. } = action {
                            archive_digest(id)?;
                            archive_digest(revision)?;
                        }
                        crate::library::validate_choices(std::slice::from_ref(choice))?;
                        archive_digest(&choice.id)?;
                        archive_digest(&choice.revision)?;
                    }
                    SettingsAction::NativePage { project_id, .. }
                    | SettingsAction::NativeApply { project_id, .. }
                    | SettingsAction::LibraryList { project_id }
                    | SettingsAction::LibraryScan { project_id }
                    | SettingsAction::LibraryApply { project_id, .. }
                    | SettingsAction::LibraryRemove { project_id, .. } => {
                        if let Some(id) = project_id {
                            identifier(id)?;
                        }
                        match action {
                            SettingsAction::NativeApply { choices, .. } => {
                                NativeChoice::validate(choices)?
                            }
                            SettingsAction::NativePage { cursor, .. } => identifier(cursor)?,
                            SettingsAction::LibraryApply { choices, .. } => {
                                crate::library::validate_choices(choices)?;
                                for choice in choices {
                                    archive_digest(&choice.id)?;
                                    archive_digest(&choice.revision)?;
                                }
                            }
                            SettingsAction::LibraryRemove { id, revision, .. } => {
                                archive_digest(id)?;
                                archive_digest(revision)?;
                            }
                            _ => {}
                        }
                    }
                    SettingsAction::LibraryEnvironment { id, revision, .. }
                    | SettingsAction::LibraryForgetEnvironment { id, revision } => {
                        for key in [id, revision] {
                            if key.len() != 64 || !key.bytes().all(|b| b.is_ascii_hexdigit()) {
                                return Err("invalid library selection".into());
                            }
                        }
                    }
                    SettingsAction::ViewSkill {
                        skill_id,
                        revision,
                        library,
                        project_id,
                    } => {
                        archive_digest(skill_id)?;
                        if let Some(revision) = revision {
                            archive_digest(revision)?;
                        }
                        if let Some(project_id) = project_id {
                            identifier(project_id)?;
                        }
                        if (*library && revision.is_none()) || (!*library && project_id.is_some()) {
                            return Err("invalid skill selection".into());
                        }
                    }
                    SettingsAction::ReviewSkill { skill_id, revision }
                    | SettingsAction::EditSkill {
                        skill_id, revision, ..
                    }
                    | SettingsAction::RemoveSkill { skill_id, revision } => {
                        archive_digest(skill_id)?;
                        archive_digest(revision)?;
                    }
                    SettingsAction::McpPage { cursor } => identifier(cursor)?,
                    SettingsAction::ReadMcp { name, revision }
                    | SettingsAction::EditMcp { name, revision, .. }
                    | SettingsAction::ReviewMcp { name, revision }
                    | SettingsAction::SetMcpEnabled { name, revision, .. } => {
                        identifier(name)?;
                        identifier(revision)?;
                    }
                    SettingsAction::SaveConcurrency { expected, limit } => {
                        if *expected < MIN_ACTIVE_TURNS || *limit < MIN_ACTIVE_TURNS {
                            return Err(INVALID_CONCURRENCY.into());
                        }
                    }
                    SettingsAction::UsageSummary { days }
                    | SettingsAction::DeviceUsage { days }
                        if !(1..=30).contains(days) =>
                    {
                        return Err("invalid usage interval".into());
                    }
                    SettingsAction::Usage { days, cursor_csv } => {
                        if !(1..=365).contains(days) {
                            return Err("invalid usage interval".into());
                        }
                        if let Some(path) = cursor_csv {
                            absolute_path(path)?;
                        }
                    }
                    SettingsAction::HistoryList { query } if query.0.len() > 512 => {
                        return Err("Search with a shorter phrase.".into());
                    }
                    SettingsAction::HistoryReview { path, .. }
                    | SettingsAction::ImportSkill { path }
                    | SettingsAction::InspectLegacy { path } => absolute_path(path)?,
                    SettingsAction::HistoryImport { path, digest, .. }
                    | SettingsAction::ImportLegacy { path, digest } => {
                        absolute_path(path)?;
                        archive_digest(digest)?;
                    }
                    SettingsAction::HistoryRemove { digest }
                    | SettingsAction::HistoryRead { digest }
                    | SettingsAction::RollbackLegacy { digest }
                    | SettingsAction::LegacyStatus { digest } => archive_digest(digest)?,
                    _ => {}
                }
            }
            _ => {}
        }
        Ok(())
    }
}

fn archive_digest(value: &str) -> Result<(), String> {
    if value.len() != 64
        || !value
            .bytes()
            .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    {
        return Err("invalid archive digest".into());
    }
    Ok(())
}

fn absolute_path(value: &str) -> Result<(), String> {
    if !Path::new(value).is_absolute() || value.contains('\0') {
        return Err("expected an absolute path".into());
    }
    Ok(())
}

fn nonempty(text: &str) -> Result<(), String> {
    if text.trim().is_empty() {
        return Err("empty text".into());
    }
    Ok(())
}

fn validate_selection(
    provider: &str,
    account: &str,
    model: &str,
    effort: &Option<String>,
    options: &BTreeMap<String, String>,
) -> Result<(), String> {
    if options.len() > 128 {
        return Err("Too many model options".into());
    }
    for (key, value) in options {
        identifier(key)?;
        identifier(value)?;
    }
    for id in [provider, account, model]
        .into_iter()
        .chain(effort.as_deref())
    {
        identifier(id)?;
    }
    Ok(())
}

fn identifier(value: &str) -> Result<(), String> {
    if value.is_empty()
        || value.len() > 512
        || value.chars().any(|c| c.is_whitespace() || c.is_control())
    {
        return Err("invalid identifier".into());
    }
    Ok(())
}

impl Target {
    /// The first conversation retains its original ID on upgrade. Additional
    /// roots have host-issued session IDs. Shape alone never proves ownership.
    pub(crate) fn is_main(&self) -> bool {
        self.task_id == "main"
            && (self.conversation_id == "main"
                || self
                    .conversation_id
                    .strip_prefix("session-")
                    .is_some_and(|s| {
                        s.len() == 64
                            && s.bytes()
                                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
                    }))
    }

    pub(crate) fn is_side_chat(&self) -> bool {
        self.task_id == "side_chat" && self.conversation_id.starts_with("side-")
    }

    pub(crate) fn is_worker_thread(&self) -> bool {
        self.task_id == self.conversation_id && self.conversation_id.starts_with("thread-")
    }

    /// A separate lease and scratch space for each additional root. Wire
    /// home_id remains the workspace identity used by app settings and setup.
    pub(crate) fn lease_id(&self) -> &str {
        if self.is_side_chat()
            || self.is_worker_thread()
            || self.is_main() && self.conversation_id != "main"
        {
            &self.conversation_id
        } else {
            &self.home_id
        }
    }

    /// Shape checks only. The owner verifies equality and custody before acting.
    pub fn validate(&self) -> Result<(), String> {
        for field in [
            &self.home_id,
            &self.owner_id,
            &self.conversation_id,
            &self.task_id,
            &self.attempt_id,
            &self.execution_id,
        ]
        .into_iter()
        .chain(self.session_id.iter())
        .chain(self.turn_id.iter())
        {
            identifier(field)?;
        }
        if self.epoch == 0 || self.revision == 0 || self.generation == 0 {
            return Err("invalid target generation or revision".into());
        }
        Ok(())
    }
}
