//! Wire-independent adapter contract. Credentials remain inside vendor tools.
pub(crate) mod activity;
mod labels;
pub(crate) mod large;
mod meter;
pub(crate) use labels::{ModelLabels, spelling as model_spelling};
pub use meter::UsageDetail;
pub(crate) mod projection;
pub(in crate::providers) use activity::AcpImages;
pub(crate) use activity::Integration;
pub use activity::ToolActivity;
use serde_json::Value;
use std::path::PathBuf;
/// Issued only by the host for a reviewed, enabled Codex session.
#[derive(Clone, PartialEq)]
pub struct ApprovedServer {
    pub name: String,
    pub revision: String,
    pub entry: Value,
    pub executable_sha256: Option<String>,
}
#[derive(Clone, PartialEq)]
pub struct McpStatus {
    pub name: String,
    pub revision: String,
    pub status: String,
    pub tools: Vec<String>,
}
#[derive(Clone, PartialEq, Default)]
pub struct Config {
    pub provider: String,
    pub executable: PathBuf,
    /// Installation identity to recheck before starting an external CLI.
    pub installation_pin: Option<super::registry::LaunchPin>,
    /// Package identity bound to the account and session.
    pub sha256: String,
    /// A shared runtime can load different verified script trees.
    pub executable_sha256: Option<String>,
    pub version: String,
    pub cwd: PathBuf,
    pub git_scope: Option<super::policy::GitScope>,
    pub home: PathBuf, // private process directory
    /// UID home established by the registry for a native CLI launch.
    pub native_home: Option<PathBuf>,
    /// A user explicitly requested login through the installed CLI.
    pub native_login: bool,
    /// Ask the CLI for account-scoped integrations during this probe.
    pub discovery: bool,
    /// Prefer an installed-only catalog for a first-open discovery probe.
    pub installed_only: bool,
    /// Reviewed provider-local IDs, never credentials or server definitions.
    pub native_capabilities: Vec<String>,
    /// Provider-local IDs explicitly disabled for this assignment.
    pub native_disabled: Vec<String>,
    /// Only a directly authored message may invoke the CLI's slash commands.
    pub native_command_message: Option<String>,
    /// Explicit workspace opt-in on an interactive user turn only.
    pub prompt_suggestions: bool,
    /// Isolated, read-only generation for an opened conversation.
    pub prediction_only: bool,
    /// One optional Codex sample, shared with a suggestion when enabled.
    pub thread_title: bool,
    pub options: std::collections::BTreeMap<String, String>,
    /// The source profile digest, never a credential or account locator.
    pub existing_codex: Option<String>,
    pub personal_instructions_approved: bool,
    /// Acknowledged that vendor-approved command hooks can see this agent's activity.
    pub codex_hooks_approved: bool,
    pub codex_workspace_approved: bool,
    /// Registry-selected Codex profile, distinct from the process scratch directory.
    pub codex_home: Option<PathBuf>,
    pub codex_store: Option<String>,
    /// Registration names only. Never pass shared server definitions to tools.
    pub codex_inactive_servers: std::collections::BTreeSet<String>,
    /// Restrictive CLI environment policy pinned for this launch only.
    pub codex_shell: Option<super::codex::ShellPolicy>,
    /// This turn has access to external MCP through the host library.
    pub library_mcp: bool,
    /// Registry-verified existing native profile. The hash binds the
    /// selection, not the user's login or permission to start a turn.
    pub existing_native: Option<String>,
    /// Explicit request to sign in with an app-owned profile.
    pub private_login: bool,
    /// Single-use authorization to replace an unsupported private Claude sign-in.
    pub retry_private_login: bool,
    pub claude_home: Option<PathBuf>,
    pub cursor_home: Option<PathBuf>,
    /// Bind Cursor trust to the reviewed profile and exact workspace directory.
    pub cursor_workspace_approval: Option<String>,
    /// Driver-issued MCP launch configuration, never accepted from callers.
    pub cursor_mcp: Option<Value>,
    pub role: String,
    pub instructions: String,
    pub account: Option<String>, // expected opaque binding (provider/account hash)
    pub model: Option<String>,
    /// No user or assignment selected this model. Require a unique CLI default.
    pub implicit_model: bool,
    pub effort: Option<String>,
    /// A reviewed per-conversation choice for an intentional turn.
    pub apply_preferences: bool,
    pub resume: Option<String>, // verified session ID or None
    pub probe: bool,
    /// Pinned, non-interactive model catalog only. Never opens a session.
    pub model_labels_only: bool,
    pub usage_only: bool,  // read the pinned account without sign-in or a turn
    pub logout: bool,      // explicit Codex-only probe of the pinned account
    pub tools: Vec<Value>, // {name,description,inputSchema} for direct integration only
    pub mcp_servers: Vec<ApprovedServer>,
    /// Verified implementation checkout and Git identity. Provider access
    /// alone never confers a project lease or delivery authority.
    pub writable: bool,
    /// Explicit session policy from the host, never inherited by probes.
    pub full_access: bool,
    /// Check a saved session for an upgrade without applying next-turn choices.
    pub verify_checkpoint: bool,
    pub bridge: Option<PathBuf>, // scoped bundled MCP executable
}
impl Config {
    /// The host may pass the existing leased checkout through to a side
    /// turn. The role alone never enables a writable project.
    pub(super) fn writable_checkout(&self) -> bool {
        self.writable && matches!(self.role.as_str(), "implementer" | "worker" | "side_chat")
    }

    // Check only after the selected profile and its pin have been verified.
    // A project conflict cannot change the account used by other sessions.
    pub(super) fn check_profile_cwd(&self, profile: &std::path::Path) -> Result<(), Error> {
        if self.cwd.starts_with(profile) || profile.starts_with(&self.cwd) {
            return Err(if self.probe || self.verify_checkpoint {
                Error::Policy
            } else {
                Error::ProjectProfileOverlap
            });
        }
        Ok(())
    }

    pub(super) fn launch_sha256(&self) -> &str {
        self.executable_sha256.as_deref().unwrap_or(&self.sha256)
    }
}
#[derive(Clone, PartialEq)]
pub enum Input {
    Open, // begins handshake
    Login,
    CancelLogin, // explicit only
    Compact {
        session: String,
    },
    Start {
        id: String,
        text: String,
    }, // only after Ready
    StartAttached {
        id: String,
        text: String,
        attachments: Vec<crate::attachments::Attachment>,
    },
    Steer {
        id: String,
        text: String,
        attachments: Vec<crate::attachments::Attachment>,
        session: String,
        turn: String,
    },
    Interrupt {
        session: String,
        turn: String,
    },
    AnswerPrompt {
        id: String,
        text: String,
    },
    Decide {
        id: String,
        allow: bool,
    }, // exact pending permission id
    ToolResult {
        id: String,
        result: Value,
        error: bool,
    },
    Frame(Value),
}
#[derive(Clone, PartialEq)]
pub enum Output {
    Send(Value),
    CloseStdin,
    Event(Event),
}
#[derive(Clone, PartialEq)]
pub enum Event {
    Probed, // terminal for probe-only config (no session)
    Call {
        id: String,
        name: String,
        args: Value,
    }, // direct tool invocation
    SignedOut,
    LoginUrl(String), // ephemeral, no logging!
    Account(String),
    /// Previous account binding, calculated from the same authenticated identity.
    LegacyAccount(String),
    AccountUsage {
        details: Box<crate::protocol::UsageDetails>,
        account: String,
        observed_at_ms: u64,
        allowed: Option<bool>,
        primary: Option<u64>,
        secondary: Option<u64>,
        primary_reset_at: Option<u64>,
        secondary_reset_at: Option<u64>,
        primary_minutes: Option<u64>,
        secondary_minutes: Option<u64>,
    },
    AutomaticApproval, // Display only. The adapter checks every session independently.
    AccountDisplay(String), // masked display only, never an identity key
    LoggedOut,         // terminal explicit logout confirmed by the provider
    Models(Vec<String>),
    /// Optional verified display labels, keyed by Models IDs. Never used as launch IDs.
    ModelLabels(std::collections::BTreeMap<String, String>),
    /// Display-only changes from an account-bound discovery in progress.
    NativePreview(Vec<crate::protocol::NativeCapability>),
    NativeInventory(Vec<crate::protocol::NativeCapability>),
    Controls {
        model: String,
        controls: Vec<crate::protocol::ModelControl>,
    },
    McpStatus(Vec<McpStatus>),
    Efforts {
        model: String,
        efforts: Vec<String>,
    },
    Ready {
        session: String,
        model: String,
    }, // negotiated verified idle + account and requested model
    Compacted {
        session: String,
    },
    Started {
        turn: String,
    },
    /// Optional draft for a single provider turn. Never a new user message.
    PromptSuggestion {
        turn: String,
        text: String,
    },
    /// A provider received a sample or explicitly declined to suggest.
    /// This is an in-memory dispatch receipt, never a chat event.
    SuggestionHandled {
        turn: String,
    },
    /// A compact user-facing label, never a transcript item or tool command.
    ThreadTitle {
        turn: String,
        text: String,
    },
    Steer {
        id: String,
        turn: String,
        status: SteerStatus,
    },
    Delta {
        item: String,
        text: String,
    },
    /// Only the provider's public summary, never private reasoning content.
    WorkSummary {
        item: String,
        text: String,
    },
    /// A live completed text block, including Codex with no supplied phase.
    Final {
        item: String,
        text: String,
    },
    /// Preserve commentary, unrecognized phases and non-live text in the
    /// transcript without treating any of it as a file delivery or answer.
    DisplayOnly {
        item: String,
        text: String,
    },
    /// A completed Codex agentMessage explicitly marked final_answer.
    FinalAnswer {
        item: String,
        text: String,
    },
    /// Explicit assistant output, distinct from internal tool observations.
    Images {
        item: String,
        images: Vec<crate::media::ImagePayload>,
    },
    Progress(String),
    /// Host policy response on the matched command RPC. Provider text, tool
    /// outcomes and a human's decision cannot create this observation.
    CommandRefused(CommandRefusal),
    /// A missing or invalid capacity supersedes an earlier measurement.
    ContextWindow(Option<crate::protocol::ContextWindow>),
    /// Isolated Codex thread/sample usage, never a thread high-water mark.
    /// Emitted for the verified source turn even when no suggestion is shown.
    SampleUsage {
        turn: String,
        response: String,
        model: Option<String>,
        input: u64,
        output: u64,
        cached_input: Option<u64>,
    },
    Usage {
        input: u64,
        output: u64,
        detail: UsageDetail,
    },
    Permission {
        reason: crate::protocol::ReviewReason,
        id: String,
        summary: String,
    },
    Resolved(String), // pending and expired
    Tool {
        id: String,
        name: String,
        active: bool,
        activity: ToolActivity,
    }, // false settles
    Ended {
        turn: String,
        status: End,
    }, // verified terminal, must settle tools/permissions before new send
    Blocked(Error),
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum SteerStatus {
    Submitted,
    Accepted,
    Rejected,
    Unconfirmed,
}
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum CommandRefusal {
    ReadOnly,
    UnsupportedScope,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum End {
    Completed,
    /// Turn interrupted after an acknowledged human denial of this command.
    PermissionDenied,
    Interrupted,
    Failed,
}
/// Only static stages and the actual configured budget enter diagnostics.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Deadline {
    Launch,
    Handshake,
    Discovery,
    Login,
    CancelLogin,
}

impl Deadline {
    pub fn stage(self) -> &'static str {
        match self {
            Self::Launch => "launch",
            Self::Handshake => "handshake",
            Self::Discovery => "discovery",
            Self::Login => "login",
            Self::CancelLogin => "cancel_login",
        }
    }

    pub fn seconds(self) -> u64 {
        match self {
            Self::Launch | Self::Handshake | Self::Discovery => super::HANDSHAKE,
            Self::Login => super::LOGIN,
            Self::CancelLogin => super::CANCEL_LOGIN,
        }
        .as_secs()
    }
}

impl std::fmt::Display for Deadline {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str(match self {
            Self::Launch => "Provider launch timed out. Recheck the installation.",
            Self::Handshake => "The CLI did not finish connecting. Check its status and retry.",
            Self::Discovery => "Tool discovery timed out. Refresh the Tool Library to check again.",
            Self::Login => "Sign-in timed out. Check the active account in the CLI.",
            Self::CancelLogin => {
                "The CLI did not confirm cancellation. Check sign-in status before retrying."
            }
        })
    }
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("Check the approved installation and provider profile")]
    InvalidConfig,
    #[error("The provider could not complete context compaction.")]
    Compaction,
    #[error("This provider or version is unavailable")]
    Unsupported,
    #[error("Verify the provider account and sign in again")]
    Auth,
    #[error(
        "The CLI account or workspace no longer matches the saved connection. Restore the original CLI account and workspace, then verify it in Multplx."
    )]
    AccountChanged,
    #[error(
        "The CLI could not resolve its environment. Check your macOS user account, profile directory and executable search path."
    )]
    Environment,
    #[error(
        "Codex was denied access during session setup. Check project instruction permissions and whether macOS allows the Codex sandbox helper to run."
    )]
    CodexSandboxLaunch,
    #[error("Certificate verification failed. Check the trusted certificates used by the CLI.")]
    Certificate,
    #[error("The CLI could not connect through its proxy. Check the network and proxy settings.")]
    Proxy,
    #[error("The provider timed out. Check connectivity and retry.")]
    Timeout,
    #[error("{0}")]
    Deadline(Deadline),
    #[error("The provider is temporarily unavailable. Check its service status and retry later.")]
    Outage,
    #[error(
        "Your organization restricts this operation. Check the active workspace and contact your administrator."
    )]
    OrganizationPolicy,
    #[error(
        "The provider rejected the current sign-in. Sign in again using the CLI and reconnect."
    )]
    InvalidAuth,
    #[error("The provider could not retrieve account details. Check the CLI connection and retry.")]
    AccountMetadata,
    #[error(
        "The Cursor Agent command points to a different installation. Recheck the installed CLI."
    )]
    CursorAlias,
    #[error(
        "Cursor Agent runtime markers failed verification. Close Cursor Agent and recheck the installation."
    )]
    CursorRuntime,
    #[error(
        "Cursor Agent executable or package files changed. Repair and recheck the installation."
    )]
    CursorPackage,
    #[error(
        "This account lacks access to the requested model or service. Choose an available Cursor Agent model or ask your administrator for access."
    )]
    CursorEntitlement,
    #[error(
        "Check Cursor Agent sign-in. This credential mode cannot be shared safely. Verify the active account in the CLI before reconnecting."
    )]
    CursorCredential,
    #[error(
        "Cursor Agent needs workspace trust. Review this directory in Cursor Agent, or approve this workspace in Multplx."
    )]
    CursorWorkspace,
    #[error("The selected billing source could not be verified")]
    Billing,
    #[error("The requested model is unavailable")]
    Model,
    #[error("The provider has reached a usage limit")]
    Quota,
    #[error(
        "The provider could not confirm the requested permissions. Check its policy or choose a more restricted mode."
    )]
    Policy,
    #[error(
        "This project overlaps the provider’s CLI profile. Start a new session with a separate project folder."
    )]
    ProjectProfileOverlap,
    #[error(
        "Codex could not verify managed command hooks. Ask your administrator to check the required hooks and Codex policy."
    )]
    ManagedHooks,
    #[error(
        "A Codex PermissionRequest hook can approve actions automatically. This session requires manual approvals. Review the policy with your administrator."
    )]
    CodexPermissionHook,
    #[error("Codex could not verify its command hooks. Review hooks in Codex and retry.")]
    CodexHooks,
    #[error(
        "Review Codex hooks before continuing. Reconnect the CLI profile and review the notice."
    )]
    CodexHookConsent,
    #[error(
        "Review the active work account and its usage policy, then reconnect the Codex CLI profile."
    )]
    CodexWorkspace,
    #[error(
        "Codex could not confirm the notification policy for this session. Review the CLI notify setting."
    )]
    CodexNotify,
    #[error("Codex could not verify the [apps] settings. Check the CLI configuration and retry.")]
    CodexApps,
    #[error("Multplx could not verify this Codex profile. Review {0} and reconnect.")]
    CodexPreference(&'static str),
    #[error(
        "Multplx could not confirm the MCP permissions for this session. Review the Codex MCP settings and retry."
    )]
    CodexMcpIsolation,
    #[error(
        "Multplx could not verify Codex skills. Review project skills, CLI settings and managed policy."
    )]
    CodexSkillIsolation,
    #[error("Check ownership and permissions on the Codex CLI hooks directory, then reconnect.")]
    CodexHooksDirectory,
    #[error("Multplx could not verify the managed Codex policy. Check with your administrator.")]
    CodexManagedProfile,
    #[error(
        "Codex requires a specific login or workspace. Check with your administrator before connecting."
    )]
    CodexLoginPolicy,
    #[error("Codex policy does not permit local use. Check with your administrator.")]
    CodexLocalPolicy,
    #[error(
        "Claude Code has managed settings that Multplx cannot safely verify. Check with your administrator about required hooks, plugins and server policies."
    )]
    ClaudePolicy,
    #[error(
        "Claude Code could not verify access for this account. Check the active organization and its usage policy."
    )]
    ClaudePlan,
    #[error(
        "Claude Code could not confirm the Multplx tools for this session. Retry or choose a compatible Claude Code installation."
    )]
    ClaudeInventory,
    #[error(
        "Cursor Agent can load extra commands from {0}. Multplx could not confirm this file or directory is inactive. Check the profile or project, or use another provider."
    )]
    CursorAmbient(&'static str),
    #[error(
        "The provider could not reopen this session. Check the original account and retry, or choose New provider session if available."
    )]
    Resume,
    #[error(
        "A saved turn exceeds the size limit for verification. Choose New provider session to continue."
    )]
    ResumeOversize,
    #[error("Unexpected response from the provider")]
    Protocol,
    #[error("The provider message exceeded the size limit")]
    Oversize,
    #[error("The execution has changed")]
    Stale,
    #[error("The provider is busy")]
    Busy,
    #[error("The provider connection failed")]
    Transport,
    #[error("Reconcile outstanding work before retrying")]
    Uncertain,
}

fn empty_prediction(text: &str) -> bool {
    let normalized = text.trim_end_matches(['.', '!', '…']).to_ascii_lowercase();
    let plain = normalized
        .strip_prefix("ultrathink:")
        .unwrap_or(&normalized)
        .trim_start();
    if plain.starts_with("[user attached one or more files without additional text") {
        return true;
    }
    // Keep real prompts like "List errors only; no suggestions."
    matches!(
        normalized.as_str(),
        "no suggestion" | "no suggestions" | "nothing to suggest" | "null"
    ) || (!normalized.contains([':', '"', '“', '‘', '`'])
        && [
            ", so no suggestion",
            ", so no suggestions",
            "; nothing to suggest",
        ]
        .iter()
        .any(|suffix| normalized.ends_with(suffix)))
}

/// Treat provider drafts as untrusted display text. Drop unusable drafts in
/// full instead of truncating them or turning them into commands.
pub(crate) fn suggestion_text(text: &str) -> Option<&str> {
    if text.len() > 1024 || text.chars().any(|c| {
        c.is_control() || matches!(c, '\u{061c}' | '\u{200b}'..='\u{200f}' | '\u{2028}'..='\u{202e}' | '\u{2060}'..='\u{206f}' | '\u{feff}')
    }) {
        return None;
    }
    let text = text.trim();
    if text.is_empty()
        || !text.chars().any(char::is_alphanumeric)
        || text.starts_with("Delegated task")
        || text.starts_with("Update on pull request #")
        || empty_prediction(text)
        || text.starts_with(['/', '!'])
        || crate::settings::sensitive(text)
        || crate::library::skills::sensitive(text)
    {
        return None;
    }
    Some(text)
}

pub(crate) fn title_text(text: &str) -> Option<&str> {
    let text = suggestion_text(text)?;
    (text.chars().count() <= 96 && text.split_whitespace().count() <= 12).then_some(text)
}

// Shared verbatim by live samples, on-demand reads and the title envelope.
// Model guidance only. Keep defensive validation independent of the prompt.
pub(crate) const PREDICT: &str = "Predict the human user's next message in their own words, under 20 words. Never mimic automatic notifications. If there's no clear follow-up, reply with nothing. Output only the message. Do not use tools.";

pub(crate) fn prompt_suggestion(turn: &str, text: &str) -> Option<Output> {
    if turn.is_empty() {
        return None;
    }
    let text = suggestion_text(text)?;
    Some(Output::Event(Event::PromptSuggestion {
        turn: turn.into(),
        text: text.into(),
    }))
}

pub trait AdapterProtocol: Send {
    /// No sample reached the wire. Forget the unsent request without
    /// issuing a cancellation or retaining an ID for future usage.
    fn discard_unsent_sample(&mut self) {}

    /// Revoke this optional read without interrupting the user's actual turn.
    fn cancel_prompt_suggestion(&mut self) -> Vec<Output> {
        Vec::new()
    }

    /// One optional read-only trailer from a provider that has already
    /// completed the turn. No new commands or authority are granted here.
    fn awaiting_suggestion(&self) -> bool {
        false
    }

    fn trailing_suggestion(&mut self, _frame: &Value) -> Vec<Event> {
        Vec::new()
    }

    /// Negotiated for this execution when its active turn is confirmed.
    fn can_steer(&self) -> bool {
        false
    }

    /// Provider cancellation and later resumption are supported on this session.
    fn can_interrupt_and_follow_up(&self) -> bool {
        false
    }

    fn can_follow_up_with_images(&self) -> bool {
        false
    }

    /// Adapter deadlines while the provider has an active turn.
    fn active_tick(&mut self, _now: std::time::Instant) -> Result<Vec<Output>, Error> {
        Ok(vec![])
    }

    /// Called during account-bound discovery and managed MCP startup, including idle reads.
    /// Partial completion still requires the normal terminal and exit checks.
    fn discovery_tick(&mut self, _now: std::time::Instant) -> Vec<Output> {
        Vec::new()
    }

    /// Inbound provider stdout only. A higher transport bound requires
    /// validating the response kind and request ID before accepting it.
    fn frame_limit(&self) -> usize {
        crate::protocol::MAX_FRAME_BYTES
    }
    /// A physical line ceiling was reached before a complete frame arrived.
    fn frame_overflow(&self) -> Error {
        Error::Oversize
    }
    fn large_frame(&mut self, _bytes: &[u8]) -> Result<Value, Error> {
        Err(Error::Oversize)
    }
    fn args(&self) -> Vec<String>;
    /// Only the vendor-owned browser command on explicit private sign-in.
    fn login_args(&self) -> Option<Vec<String>> {
        None
    }
    fn recheck_status(&self) -> bool {
        false
    }
    /// Read account metadata from a promptless, guarded local status command.
    fn status_args(&self) -> Option<Vec<String>> {
        None
    }
    fn status(&mut self, _code: i32, _value: Value) -> Result<(), Error> {
        Err(Error::Unsupported)
    }
    fn env(&self) -> Vec<(String, String)> {
        vec![]
    } // The driver validates these adapter settings before launch.
    fn handle(&mut self, input: Input) -> Result<Vec<Output>, Error>;
}

// Never emit raw login URLs, RPC payloads or user prompts to a diagnostic log.
macro_rules! private_debug {
    ($($ty:ty),+) => {$(
        impl std::fmt::Debug for $ty {
            fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
                f.write_str(concat!(stringify!($ty), "(redacted)"))
            }
        }
    )+};
}
private_debug!(
    Config,
    Input,
    Output,
    Event,
    UsageDetail,
    ApprovedServer,
    McpStatus
);
