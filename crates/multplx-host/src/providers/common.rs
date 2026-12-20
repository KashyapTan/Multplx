//! Wire-independent adapter contract. Credentials remain inside vendor tools.
mod activity;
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
    /// Package identity bound to the account and session.
    pub sha256: String,
    /// A shared runtime can load different verified script trees.
    pub executable_sha256: Option<String>,
    pub version: String,
    pub cwd: PathBuf,
    pub git_scope: Option<super::policy::GitScope>,
    pub home: PathBuf, // dedicated isolated provider home
    /// The source profile digest, never a credential or account locator.
    pub existing_codex: Option<String>,
    pub personal_instructions_approved: bool,
    /// Acknowledged that vendor-approved command hooks can see this agent's activity.
    pub codex_hooks_approved: bool,
    pub codex_workspace_approved: bool,
    /// Only CODEX_HOME may use the selected CLI profile. HOME and startup
    /// cwd remain private to this workspace.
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
    /// Driver-issued MCP launch configuration, never accepted from callers.
    pub cursor_mcp: Option<Value>,
    pub role: String,
    pub instructions: String,
    pub account: Option<String>, // expected opaque binding (provider/account hash)
    pub model: Option<String>,
    pub effort: Option<String>,
    /// A reviewed per-conversation choice for an intentional turn.
    pub apply_preferences: bool,
    pub resume: Option<String>, // verified session ID or None
    pub probe: bool,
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
    pub(super) fn launch_sha256(&self) -> &str {
        self.executable_sha256.as_deref().unwrap_or(&self.sha256)
    }
}
#[derive(Clone, PartialEq)]
pub enum Input {
    Open, // begins handshake
    Login,
    CancelLogin, // explicit only
    Start {
        id: String,
        text: String,
    }, // only after Ready
    StartAttached {
        id: String,
        text: String,
        attachments: Vec<crate::attachments::Attachment>,
    },
    Interrupt {
        session: String,
        turn: String,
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
    AccountUsage {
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
    McpStatus(Vec<McpStatus>),
    Efforts {
        model: String,
        efforts: Vec<String>,
    },
    Ready {
        session: String,
        model: String,
    }, // negotiated verified idle + account and requested model
    Started {
        turn: String,
    },
    Delta {
        item: String,
        text: String,
    },
    Final {
        item: String,
        text: String,
    },
    /// A completed Codex agentMessage explicitly marked final_answer.
    /// Final alone also covers commentary and unknown phases.
    FinalAnswer {
        item: String,
        text: String,
    },
    Progress(String),
    /// Host policy response on the matched command RPC. Provider text, tool
    /// outcomes and a human's decision cannot create this observation.
    CommandRefused(CommandRefusal),
    Usage {
        input: u64,
        output: u64,
    },
    Permission {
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
#[derive(Clone, Copy, Debug, PartialEq, Eq, thiserror::Error)]
pub enum Error {
    #[error("Check the approved installation and provider profile")]
    InvalidConfig,
    #[error("This provider or version is unavailable")]
    Unsupported,
    #[error("Verify the provider account and sign in again")]
    Auth,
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
        "Codex could not verify managed command hooks. Ask your administrator to check the required hooks and Codex policy."
    )]
    ManagedHooks,
    #[error(
        "A Codex PermissionRequest hook can approve actions automatically. This session requires manual approvals. Review the policy with your administrator."
    )]
    CodexPermissionHook,
    #[error(
        "Codex could not verify its command hooks. Review hooks in Codex. For personal hooks, you can also use a separate sign-in."
    )]
    CodexHooks,
    #[error(
        "Review Codex hooks before continuing. Sign out of private Codex or disconnect the shared CLI profile, then reconnect and review the notice."
    )]
    CodexHookConsent,
    #[error(
        "Review the active work account and its usage policy, then reconnect the Codex CLI profile."
    )]
    CodexWorkspace,
    #[error(
        "Multplx cannot use the notify command in this Codex CLI profile. Choose a separate sign-in."
    )]
    CodexNotify,
    #[error(
        "Multplx cannot verify the [apps] settings in this Codex CLI profile. Choose a separate sign-in."
    )]
    CodexApps,
    #[error(
        "Multplx cannot safely share this Codex profile. Check {0} or choose a separate sign-in if your organization allows it."
    )]
    CodexPreference(&'static str),
    #[error(
        "Multplx could not confirm that all CLI MCP servers are off for this session. Review the Codex MCP settings or choose a separate sign-in."
    )]
    CodexMcpIsolation,
    #[error(
        "Multplx could not isolate Codex skills. Review the project and CLI skills, check managed policy, or choose a separate sign-in for personal settings."
    )]
    CodexSkillIsolation,
    #[error(
        "The Codex CLI hooks directory is not a safe, user-owned directory. Choose a separate sign-in."
    )]
    CodexHooksDirectory,
    #[error(
        "The managed Codex policy is incompatible with CLI profile sharing. Choose a separate sign-in if your organization allows it."
    )]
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
        "Multplx cannot verify included usage and policy for this Claude plan. If permitted, choose a Claude CLI profile signed in with Pro, Max or Ultra."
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
    #[error("The saved conversation needs recovery")]
    Resume,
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

pub trait AdapterProtocol: Send {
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
    } // Only allowlisted provider-specific settings. Never inherit the caller environment.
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
private_debug!(Config, Input, Output, Event, ApprovedServer, McpStatus);
