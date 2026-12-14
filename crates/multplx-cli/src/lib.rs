//! Command-line dispatch for the Multplx Rust runtime.

mod agent_transport;
mod authority;
mod bootstrap;
mod chat_activity;
mod deep_review;
mod doctor;
mod domain;
mod launcher;
mod mcp;
mod migration;
mod models;
mod project;
mod retired_intent;
mod review;
mod session_start;
mod skills;
mod status_snapshot;
mod supervision;
mod system_snapshot;
mod task;
mod task_session;
mod task_transfer;
mod tooling;
mod upgrade_cleanup;
mod usage;
mod workflow_runtime;
mod workspace_message;
mod workspace_tui;

use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, Read, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use clap::{Parser, Subcommand};
use multplx_core::process::{ProcessProbe, SystemProcessProbe};

const WRAPPER_RUNTIME_ABI: &str = "multplx-rust-runtime-1";

/// The Multplx binary with retained shadow compatibility diagnostics.
#[derive(Debug, Parser)]
#[command(
    name = "mx",
    version,
    about = "Multplx orchestration runtime",
    subcommand_required = true,
    arg_required_else_help = true
)]
pub struct Cli {
    #[command(subcommand)]
    command: Command,
}

#[derive(Debug, Subcommand)]
enum Command {
    /// Inspect or revise a scoped coordinator domain.
    #[command(disable_help_flag = true)]
    Domain {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect and revise canonical task/attempt/brief bindings.
    #[command(disable_help_flag = true)]
    TaskModel {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect the exact native SessionStart receipt for a managed task.
    #[command(disable_help_flag = true)]
    TaskSession {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Register and inspect stable local project and checkout identities.
    #[command(disable_help_flag = true)]
    Project {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect or configure model preferences.
    #[command(disable_help_flag = true)]
    Models {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Summarize locally recorded provider usage.
    #[command(disable_help_flag = true)]
    Usage {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect and configure Model Context Protocol servers.
    #[command(disable_help_flag = true)]
    Mcp {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect and manage installed skills.
    #[command(disable_help_flag = true)]
    Skills {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Submit a project-bound request to the existing orchestrator conversation.
    #[command(disable_help_flag = true)]
    Task {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect, apply, roll back, or summarize an operational-home migration.
    #[command(disable_help_flag = true)]
    Migrate {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Print the wrapper/runtime compatibility generation.
    #[command(hide = true)]
    RuntimeAbi,
    /// Activate or operate one globally configured Multplx control plane.
    #[command(disable_help_flag = true)]
    Launcher {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Serve the dashboard for the configured orchestrator home from any directory.
    #[command(disable_help_flag = true)]
    Viz {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Install, upgrade, or uninstall the global Multplx binary.
    #[command(disable_help_flag = true)]
    LauncherInstall {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Quarantine verified retired-task spawn reservations without launching sessions.
    #[command(disable_help_flag = true)]
    UpgradeCleanup {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run the resource-aware behavior-test scheduler.
    #[command(disable_help_flag = true)]
    TestRun {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run the repeated behavior-test isolation proof.
    #[command(disable_help_flag = true)]
    TestIsolationProof {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Validate maintained documentation classification and local links.
    #[command(disable_help_flag = true)]
    DocAudienceCheck {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run one review, delivery, or pull-request security entry point.
    #[command(hide = true, disable_help_flag = true)]
    Review {
        entry: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run one decision, human policy exception, or workflow entry point.
    #[command(hide = true, disable_help_flag = true)]
    Authority {
        entry: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Exercise the shadow runtime-backend facade.
    #[command(hide = true)]
    Backend {
        #[command(subcommand)]
        command: BackendCommand,
    },
    /// Exercise the shadow Herdr runtime and transport implementation.
    #[command(hide = true, disable_help_flag = true)]
    Herdr {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Guarded isolated Herdr lab lifecycle.
    #[command(hide = true, disable_help_flag = true)]
    HerdrLab {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// CI-owned Herdr lab-session cleanup.
    #[command(hide = true, disable_help_flag = true)]
    HerdrCiCleanup {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Conservatively retire stale Herdr presentation children.
    #[command(hide = true)]
    HerdrSessionCleanup,
    /// Install the exact pinned Herdr CI artifact.
    #[command(hide = true, disable_help_flag = true)]
    InstallHerdr {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Exercise the Rust cmux transport implementation.
    #[command(hide = true, disable_help_flag = true)]
    Cmux {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Detect and resolve verified harness configuration.
    #[command(hide = true, disable_help_flag = true)]
    Harness {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Validate and exec one verified primary harness.
    #[command(hide = true, disable_help_flag = true)]
    LaunchHarness {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Read one registered primary observation (internal bounded collector adapter).
    #[command(hide = true)]
    PrimaryObservation { home: PathBuf, state: PathBuf },
    /// Compute dispatch capacity or operate on its durable queue.
    #[command(hide = true, disable_help_flag = true)]
    Headroom {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Acquire, inspect, retain, release or explicitly prune managed Git worktrees.
    #[command(disable_help_flag = true)]
    Worktree {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Claim and disposition the durable orchestrator wake inbox.
    #[command(disable_help_flag = true)]
    Wake {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Capture a bounded endpoint tail through the shadow tmux backend.
    #[command(hide = true)]
    Peek {
        target: String,
        #[arg(default_value_t = 40)]
        lines: u32,
    },
    /// Reconcile one actor's current state through the shadow tmux backend.
    #[command(hide = true)]
    ActorState { id: String },
    /// Operate on the durable local backlog.
    #[command(disable_help_flag = true)]
    Backlog {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Move queued backlog work into a seeded persistent sub-agent home.
    BacklogHandoff {
        daemon_id: String,
        #[arg(required = true)]
        item_keys: Vec<String>,
    },
    /// Resolve a project's legacy publication-mode and yolo compatibility settings.
    ProjectMode { project_name: String },
    /// Construct and classify operational-input protocol messages.
    #[command(disable_help_flag = true)]
    OperationalInput {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Submit and inspect repeat-safe requests for the owning orchestrator.
    #[command(disable_help_flag = true)]
    Request {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Read the backlog backend selector.
    #[command(hide = true)]
    BacklogBackend { config: PathBuf },
    /// Transport adapter for sourced inheritance-library functions.
    #[command(hide = true, disable_help_flag = true)]
    ConfigInherit {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Push inherited local material to live persistent sub-agent homes.
    #[command(disable_help_flag = true)]
    ConfigPush {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Ensure a project's AGENTS.md memory convention.
    #[command(hide = true)]
    EnsureAgentsMd {
        #[arg(default_value = ".")]
        directory: PathBuf,
    },
    /// Safely refresh one or all registered project checkouts.
    #[command(hide = true)]
    SystemSync { project: Option<PathBuf> },
    /// Fast-forward the primary orchestrator and persistent sub-agent homes from origin.
    #[command(hide = true)]
    Update,
    /// Scaffold a sub-agent assignment or persistent coordinator charter.
    #[command(hide = true, disable_help_flag = true)]
    Brief {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Send literal text or one named key to a verified task endpoint.
    #[command(hide = true, disable_help_flag = true)]
    Send {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Report a correlated standing-agent result through its validated parent route.
    #[command(
        name = "agent-report",
        alias = "daemon-report",
        hide = true,
        disable_help_flag = true
    )]
    DaemonReport {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Provision and validate persistent sub-agent homes.
    #[command(hide = true, disable_help_flag = true)]
    HomeSeed {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Launch a sub-agent with an assignment role and optional persistent home.
    #[command(disable_help_flag = true)]
    Spawn {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Transfer one task between coordinator routes with generation fencing.
    #[command(disable_help_flag = true)]
    TaskTransfer {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run one daemon supervisor loop.
    #[command(hide = true, disable_help_flag = true)]
    SuperviseDaemon {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Safely retire one task or persistent sub-agent home.
    #[command(hide = true, disable_help_flag = true)]
    Teardown {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Compare the local primary orchestrator with its configured upstream.
    #[command(hide = true, disable_help_flag = true)]
    UpstreamDiff {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Guarded fast-forward primitives used by compatibility callers.
    #[command(hide = true, disable_help_flag = true)]
    FastForward {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Parent-owned pending-reply record primitives.
    #[command(hide = true, disable_help_flag = true)]
    PendingReply {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Inspect or relay this home's durable parent outcomes and record exact human answers.
    #[command(disable_help_flag = true)]
    ParentChannel {
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run one supervision, watcher, hook, reporting, or away-mode entry point.
    #[command(hide = true, disable_help_flag = true)]
    Supervision {
        entry: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Run one session-start, health, snapshot, or view entry point.
    #[command(hide = true, disable_help_flag = true)]
    Session {
        entry: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Serve the task-bound status-reporting MCP protocol over stdio.
    #[command(hide = true)]
    ReportMcp,
    /// Run one Rust-owned local viz or vplan lifecycle or service entry point.
    #[command(hide = true, disable_help_flag = true)]
    Services {
        entry: String,
        #[arg(trailing_var_arg = true, allow_hyphen_values = true)]
        args: Vec<OsString>,
    },
    /// Verify that the release-mode shadow binary and crate graph are available.
    #[command(hide = true)]
    ShadowDiagnostic,
    /// Exercise Portion 02 core contracts without selecting Rust in production.
    #[command(hide = true)]
    Primitive {
        #[command(subcommand)]
        command: PrimitiveCommand,
    },
}

#[derive(Debug, Subcommand)]
enum BackendCommand {
    ToolCheck,
    VersionCheck,
    ContainerEnsure,
    TaskCreate {
        container: String,
        label: String,
        working_directory: PathBuf,
    },
    TargetReady {
        target: String,
    },
    CurrentPath {
        target: String,
    },
    CurrentCommand {
        target: String,
    },
    Capture {
        target: String,
        lines: u32,
    },
    ComposerState {
        target: String,
    },
    SendLiteral {
        target: String,
        text: String,
    },
    SendKey {
        target: String,
        key: String,
    },
    SendSubmit {
        target: String,
        text: String,
        retries: usize,
        enter_delay: String,
        settle: String,
    },
    SendTextLine {
        target: String,
        text: String,
    },
    Kill {
        target: String,
    },
    AgentState {
        target: String,
    },
    AgentAlive {
        target: String,
    },
    ListLive {
        #[arg(long)]
        container: Option<String>,
    },
    ResolveBare {
        name: String,
    },
}

#[derive(Debug, Subcommand)]
enum PrimitiveCommand {
    BackendLegacyHomeTag {
        root: PathBuf,
        home: PathBuf,
    },
    AgentHomeId {
        home: PathBuf,
    },
    AgentRegistryPath {
        data: PathBuf,
    },
    BackendHomeTag {
        root: PathBuf,
        home: PathBuf,
    },
    TaskId {
        value: String,
    },
    AtomicReplace {
        path: PathBuf,
        mode: String,
    },
    ProcessIdentity {
        pid: u32,
    },
    CheckRegistered {
        state: PathBuf,
        task: String,
    },
    ComposerClassify {
        bordered: String,
        content: String,
        #[arg(long)]
        idle_regex: Option<String>,
        #[arg(long)]
        insensitive: bool,
        #[arg(long)]
        plain_content: Option<String>,
    },
    ComposerStripAnsi,
    ComposerStripGhost {
        #[arg(long, default_value_t = 128)]
        luma_max: u16,
    },
    SignalResolve {
        native: String,
        run_step: String,
        self_report: String,
        heuristic: String,
    },
    StatusOpenDecisions {
        path: PathBuf,
    },
    GateRefuse,
    JournalEmit {
        state: PathBuf,
        task: String,
        event: String,
        detail: String,
        source: String,
        timestamp: String,
    },
    GitLockStale {
        lock: PathBuf,
        #[arg(long)]
        companion: Option<PathBuf>,
        minimum_age: u64,
        now_epoch: u64,
    },
    MarkerMark,
    MarkerIs,
    PrimaryScope {
        root: PathBuf,
        state: PathBuf,
    },
    ProbeInstall {
        tool: String,
    },
    SessionLockStatus {
        path: PathBuf,
    },
    SupervisionStatus {
        state: PathBuf,
        grace: u64,
        now_epoch: u64,
    },
    SupervisorTarget,
    SupervisorBackend,
    Tangle {
        root: PathBuf,
    },
    TransitionRecord {
        pane_id: String,
        workspace_id: String,
        from_status: String,
        to_status: String,
        agent: String,
    },
    TransitionPolicy {
        to_status: String,
    },
    WakeAppend {
        state: PathBuf,
        kind: String,
        key: String,
        payload: String,
        epoch: u64,
    },
    WakeDedupe {
        path: PathBuf,
    },
}

impl Cli {
    /// Parses an explicit `mx <subcommand>` invocation or an `mx-<subcommand>`
    /// compatibility entry point.
    pub fn parse_multicall<I, T>(args: I) -> Self
    where
        I: IntoIterator<Item = T>,
        T: Into<OsString> + Clone,
    {
        let mut args: Vec<OsString> = args.into_iter().map(Into::into).collect();
        if std::env::var("MX_MULTICALL_EXPLICIT").as_deref() != Ok("1")
            && let Some(program) = args.first().cloned()
            && let Some(alias) = multicall_alias(&program)
        {
            args.insert(1, alias);
        }
        Self::parse_from(args)
    }

    /// Runs the selected command.
    pub fn run(self) -> i32 {
        match self.command {
            Command::RuntimeAbi => {
                println!("{WRAPPER_RUNTIME_ABI}");
                0
            }
            Command::Launcher { args } => launcher::run(&args),
            Command::Viz { args } => launcher::run_viz(&args),
            Command::LauncherInstall { args } => launcher::run_installer(&args),
            Command::UpgradeCleanup { args } => retired_intent::run(&args),
            Command::TestRun { args } => tooling::run_tests(&args),
            Command::TestIsolationProof { args } => tooling::run_isolation_proof(&args),
            Command::DocAudienceCheck { args } => tooling::run_documentation_check(&args),
            Command::Review { entry, args } => review::run(&entry, &args),
            Command::Authority { entry, args } => authority::run(&entry, &args),
            Command::Backend { command } => run_backend(command),
            Command::Herdr { args } => run_herdr(&args),
            Command::HerdrLab { args } => multplx_backend::herdr_tools::run_lab(&args),
            Command::HerdrCiCleanup { args } => multplx_backend::herdr_tools::run_ci_cleanup(&args),
            Command::HerdrSessionCleanup => multplx_backend::herdr_cleanup::run_session_cleanup(),
            Command::InstallHerdr { args } => multplx_backend::herdr_tools::run_installer(&args),
            Command::Cmux { args } => run_cmux(&args),
            Command::Harness { args } => run_harness(&args),
            Command::LaunchHarness { args } => run_launch_harness(&args),
            Command::PrimaryObservation { home, state } => {
                println!(
                    "{}",
                    multplx_backend::harness_launch::primary_observation(&home, &state)
                );
                0
            }
            Command::Headroom { args } => run_headroom(&args),
            Command::Worktree { args } => run_worktree(&args),
            Command::Wake { args } => run_wake(&args),
            Command::Peek { target, lines } => run_peek(&target, lines),
            Command::ActorState { id } => run_actor_state(&id),
            Command::Backlog { args } => run_backlog(&args),
            Command::BacklogHandoff {
                daemon_id,
                item_keys,
            } => run_backlog_handoff(&daemon_id, &item_keys),
            Command::ProjectMode { project_name } => run_project_mode(&project_name),
            Command::OperationalInput { args } => run_operational_input(&args),
            Command::Request { args } => run_request(&args),
            Command::BacklogBackend { config } => {
                println!("{}", multplx_domain::backlog::backend_value(&config));
                0
            }
            Command::ConfigInherit { args } => run_config_inherit(&args),
            Command::ConfigPush { args } => run_config_push(&args),
            Command::EnsureAgentsMd { directory } => {
                match multplx_domain::lifecycle::ensure_agents::ensure(&directory) {
                    Ok(message) => {
                        println!("{message}");
                        0
                    }
                    Err(error) => {
                        eprintln!("{error}");
                        1
                    }
                }
            }
            Command::SystemSync { project } => {
                let (_, home, _) = active_paths();
                let projects = std::env::var_os("MX_PROJECTS_OVERRIDE")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| home.join("projects"));
                let result = multplx_domain::lifecycle::system_sync::run(
                    &multplx_domain::lifecycle::system_sync::SyncContext { home, projects },
                    project.as_deref(),
                );
                for line in result.stdout {
                    println!("{line}");
                }
                for line in result.stderr {
                    eprintln!("{line}");
                }
                0
            }
            Command::Update => {
                let (root, home, data) = active_paths();
                let state = std::env::var_os("MX_STATE_OVERRIDE")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| home.join("state"));
                let context = multplx_domain::lifecycle::fast_forward::Context {
                    root,
                    home,
                    marker: multplx_core::agent_home::MARKER.to_owned(),
                };
                let registry = match multplx_core::agent_home::registry_path(&data) {
                    Ok(path) => path,
                    Err(error) => {
                        eprintln!("{error}");
                        return 1;
                    }
                };
                let report =
                    multplx_domain::lifecycle::fast_forward::update(&context, &state, &registry);
                let broker_status = report.broker_status;
                for line in report.lines {
                    println!("{line}");
                }
                let pending_launcher_update = match launcher::registered_update_pending() {
                    Ok(pending) => pending,
                    Err(error) => {
                        eprintln!("mx-update: {error}");
                        return 1;
                    }
                };
                if broker_status == multplx_domain::lifecycle::fast_forward::Status::Updated
                    || pending_launcher_update
                {
                    match launcher::upgrade_registered_after_update(&context.root, &context.home) {
                        Ok(Some(line)) => println!("{line}"),
                        Ok(None) => {}
                        Err(error) => {
                            eprintln!("mx-update: {error}");
                            return 1;
                        }
                    }
                }
                0
            }
            Command::Brief { args } => {
                if args.len() == 1 && matches!(args[0].to_str(), Some("-h" | "--help")) {
                    print!("{}", multplx_domain::lifecycle::brief::HELP);
                    0
                } else {
                    let (root, home, data) = active_paths();
                    let state = std::env::var_os("MX_STATE_OVERRIDE")
                        .map(PathBuf::from)
                        .unwrap_or_else(|| home.join("state"));
                    match multplx_domain::lifecycle::brief::run(&args, &root, &home, &data, &state)
                    {
                        Ok(message) => {
                            println!("{message}");
                            0
                        }
                        Err(error) => {
                            eprintln!("error: {}", error.message);
                            error.code
                        }
                    }
                }
            }
            Command::Send { args }
                if args.first().is_some_and(|argument| {
                    argument == "--workspace-task"
                        || argument == "--workspace-console"
                        || argument == "--workspace-primary"
                }) =>
            {
                workspace_message::run(&args[1..], &args[0])
            }
            Command::Send { args } => match routed_task_arguments(&args, 0) {
                Ok((args, Some((home, state)))) => run_send_in_home(&args, home, state),
                Ok((args, None)) => run_send(&args),
                Err(error) => {
                    eprintln!("error: {error}");
                    1
                }
            },
            Command::DaemonReport { args } => run_daemon_report(&args),
            Command::TaskSession { args } => {
                let (_, home, _) = active_paths();
                let state = std::env::var_os("MX_STATE_OVERRIDE")
                    .map(PathBuf::from)
                    .unwrap_or_else(|| home.join("state"));
                task_session::run(&args, &state)
            }
            Command::TaskModel { args } => {
                let (args, route) = match routed_task_arguments(&args, 1) {
                    Ok(value) => value,
                    Err(error) => {
                        eprintln!("error: {error}");
                        return 1;
                    }
                };
                let state = route.map_or_else(
                    || {
                        let (_, home, _) = active_paths();
                        std::env::var_os("MX_STATE_OVERRIDE")
                            .map(PathBuf::from)
                            .unwrap_or_else(|| home.join("state"))
                    },
                    |(_, state)| state,
                );
                let args = args
                    .iter()
                    .map(|value| value.to_string_lossy().into_owned())
                    .collect::<Vec<_>>();
                match multplx_domain::lifecycle::subagent_model::command(&args, &state) {
                    Ok(output) => {
                        print!("{output}");
                        0
                    }
                    Err(error) => {
                        eprintln!("error: {error}");
                        1
                    }
                }
            }
            Command::Project { args } => project::run(&args),
            Command::Models { args } => models::run(&args),
            Command::Usage { args } => usage::run(&args),
            Command::Mcp { args } => mcp::run(&args),
            Command::Skills { args } => skills::run(&args),
            Command::Task { args } => task::run(&args),
            Command::Migrate { args } => migration::run(&args),
            Command::HomeSeed { args } => run_home_seed(&args),
            Command::Domain { args } => domain::run(&args),
            Command::Spawn { args } => run_spawn(&args),
            Command::TaskTransfer { args } => match routed_task_arguments(&args, 0) {
                Ok((args, route)) => task_transfer::run(&args, route),
                Err(error) => {
                    eprintln!("error: {error}");
                    1
                }
            },
            Command::SuperviseDaemon { args } => {
                let (root, home, _) = active_paths();
                supervision::supervise_daemon(&args, &home, &runtime_root(&root))
            }
            Command::Teardown { args } => match routed_task_arguments(&args, 0) {
                Ok((args, route)) => run_teardown_with_route(&args, route),
                Err(error) => {
                    eprintln!("error: {error}");
                    1
                }
            },
            Command::UpstreamDiff { args } => run_upstream_diff(&args),
            Command::FastForward { args } => run_fast_forward(&args),
            Command::PendingReply { args } => run_pending_reply(&args),
            Command::ParentChannel { args } => run_parent_channel(&args),
            Command::Supervision { entry, args } => run_supervision(&entry, &args),
            Command::Session { entry, args } => run_session(&entry, &args),
            Command::ReportMcp => {
                let root = runtime_root(&active_paths().0);
                multplx_services::report_mcp::serve(&root)
            }
            Command::Services { entry, args } => {
                let root = runtime_root(&active_paths().0);
                multplx_services::local_services::run(&entry, &args, &root)
            }
            Command::ShadowDiagnostic => {
                let boundaries = [
                    multplx_core::SHADOW_BOUNDARY,
                    multplx_domain::SHADOW_BOUNDARY,
                    multplx_backend::SHADOW_BOUNDARY,
                    multplx_services::SHADOW_BOUNDARY,
                ];
                debug_assert_eq!(boundaries.len(), 4);
                println!("multplx rust shadow: ready");
                0
            }
            Command::Primitive { command } => match run_primitive(command) {
                Ok(status) => status,
                Err(error) => {
                    eprintln!("mx primitive: {error}");
                    1
                }
            },
        }
    }
}

fn run_session(entry: &str, args: &[OsString]) -> i32 {
    const ENTRIES: &[&str] = &[
        "mx-bootstrap.sh",
        "mx-doctor.sh",
        "mx-session-start.sh",
        "mx-sessionstart-nudge.sh",
        "mx-supervision-instructions.sh",
        "mx-status-snapshot.sh",
        "mx-system-snapshot.sh",
        "mx-system-view.sh",
        "mx-timeline.sh",
    ];
    if !ENTRIES.contains(&entry) {
        eprintln!("error: unknown session entry point: {entry}");
        return 2;
    }
    if entry == "mx-sessionstart-nudge.sh" {
        let (root, home, _) = active_paths();
        let state = std::env::var_os("MX_STATE_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("state"));
        let result = multplx_domain::session::sessionstart_nudge(&root, &state);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-session-start.sh" {
        if !args.is_empty() {
            eprintln!("error: mx-session-start.sh does not accept arguments");
            return 2;
        }
        let (root, home, data) = active_paths();
        let source_root = runtime_root(&root);
        let state = std::env::var_os("MX_STATE_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("state"));
        let config = std::env::var_os("MX_CONFIG_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("config"));
        let harness = detect_primary_harness(&source_root);
        print!(
            "{}",
            session_start::run(
                &session_start::Paths {
                    root,
                    home,
                    data,
                    state,
                    config,
                    source_root,
                },
                &harness
            )
        );
        return 0;
    }
    if entry == "mx-bootstrap.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, home, data) = active_paths();
        let source_root = runtime_root(&root);
        let paths = bootstrap::Paths {
            projects: std::env::var_os("MX_PROJECTS_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("projects")),
            config: std::env::var_os("MX_CONFIG_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("config")),
            state: std::env::var_os("MX_STATE_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("state")),
            root,
            home,
            data,
            source_root,
        };
        let (status, stdout, stderr) = bootstrap::run(&values, &paths);
        print!("{stdout}");
        eprint!("{stderr}");
        return status;
    }
    if entry == "mx-doctor.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, home, data) = active_paths();
        let paths = doctor::Paths {
            home: home.clone(),
            root,
            state: std::env::var_os("MX_STATE_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("state")),
            data,
        };
        let (status, stdout, stderr) = doctor::run(&values, &paths);
        print!("{stdout}");
        eprint!("{stderr}");
        return status;
    }
    if entry == "mx-status-snapshot.sh" {
        let values = args
            .iter()
            .map(|v| v.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, home, _) = active_paths();
        let (status, stdout, stderr) = status_snapshot::run(&values, &runtime_root(&root), &home);
        print!("{stdout}");
        eprint!("{stderr}");
        return status;
    }
    if entry == "mx-system-snapshot.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, home, data) = active_paths();
        let source_root = runtime_root(&root);
        let paths = system_snapshot::Paths {
            projects: std::env::var_os("MX_PROJECTS_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("projects")),
            config: std::env::var_os("MX_CONFIG_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("config")),
            state: std::env::var_os("MX_STATE_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| home.join("state")),
            root,
            home,
            data,
            source_root,
        };
        let (status, stdout, stderr) = system_snapshot::run(&values, &paths);
        print!("{stdout}");
        eprint!("{stderr}");
        return status;
    }
    if entry == "mx-supervision-instructions.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, _, _) = active_paths();
        let source_root = runtime_root(&root);
        let detected = detect_primary_harness(&source_root);
        let result = multplx_domain::session::supervision_instructions(
            &values,
            &detected,
            &source_root,
            &root,
        );
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-timeline.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let (root, home, data) = active_paths();
        let state = std::env::var_os("MX_STATE_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("state"));
        let result = multplx_domain::timeline::run(&values, &state, &data, &runtime_root(&root));
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-system-view.sh" {
        return run_system_view(args);
    }
    eprintln!("error: unhandled session entry point: {entry}");
    2
}

fn run_system_view(args: &[OsString]) -> i32 {
    if args.len() == 1 && matches!(args[0].to_str(), Some("-h" | "--help")) {
        print!("{}", multplx_domain::snapshot::SYSTEM_VIEW_USAGE);
        return 0;
    }
    if args.len() == 1 && args[0] == OsStr::new("--json") {
        return run_session("mx-system-snapshot.sh", &[OsString::from("--json")]);
    }
    if !args.is_empty() {
        eprint!("{}", multplx_domain::snapshot::SYSTEM_VIEW_USAGE);
        return 2;
    }
    if !multplx_domain::snapshot::command_exists("jq") {
        eprintln!("mx-system-view: jq not found");
        return 1;
    }
    let (root, _, _) = active_paths();
    let source_root = runtime_root(&root);
    let (_, home, data) = active_paths();
    let paths = system_snapshot::Paths {
        projects: std::env::var_os("MX_PROJECTS_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("projects")),
        config: std::env::var_os("MX_CONFIG_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("config")),
        state: std::env::var_os("MX_STATE_OVERRIDE")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("state")),
        root,
        home,
        data,
        source_root,
    };
    let (status, stdout, stderr) = system_snapshot::run(&["--json".into()], &paths);
    if status != 0 {
        print!("{stdout}");
        eprint!("{stderr}");
        return status;
    }
    match multplx_domain::snapshot::parse_system_snapshot(stdout.as_bytes()) {
        Ok(snapshot) => {
            print!(
                "{}",
                multplx_domain::snapshot::render_system_view(&snapshot)
            );
            0
        }
        Err(result) => {
            print!("{}", result.stdout);
            eprint!("{}", result.stderr);
            result.status
        }
    }
}

fn detect_primary_harness(root: &Path) -> String {
    let output = std::process::Command::new(root.join("bin/mx-harness.sh")).output();
    let Ok(output) = output else {
        return "unknown".to_owned();
    };
    if !output.status.success() || output.stdout.len() > 4096 {
        return "unknown".to_owned();
    }
    let harness = String::from_utf8_lossy(&output.stdout).trim().to_owned();
    if matches!(harness.as_str(), "claude" | "codex" | "cursor" | "pi") {
        harness
    } else {
        "unknown".to_owned()
    }
}

fn run_supervision(entry: &str, args: &[OsString]) -> i32 {
    const ENTRIES: &[&str] = &[
        "mx-afk-launch.sh",
        "mx-afk-return.sh",
        "mx-afk-start.sh",
        "mx-arm-pretool-check.sh",
        "mx-cd-pretool-check.sh",
        "mx-claude-stop-autoarm.sh",
        "mx-codex-idle.sh",
        "mx-cursor-hook.sh",
        "mx-guard.sh",
        "mx-native-observe.sh",
        "mx-report",
        "mx-subagent-pretool-check.sh",
        "mx-turnend-guard.sh",
        "mx-wake-drain.sh",
        "mx-watch-arm.sh",
        "mx-watch-checkpoint.sh",
        "mx-watch.sh",
    ];
    if !ENTRIES.contains(&entry) {
        eprintln!("error: unknown supervision entry point: {entry}");
        return 2;
    }
    if entry == "mx-cursor-hook.sh" {
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        if let [event] = args
            && let Some(event) = event.to_str()
        {
            chat_activity::observe(&home, "cursor", event, &payload);
            if matches!(event, "prompt" | "response" | "result" | "failure") {
                println!("{{}}");
                return 0;
            }
        }
        return supervision::cursor_hook(args, &payload, &source_root);
    }
    if entry == "mx-codex-idle.sh" {
        let mut payload = String::new();
        use std::io::IsTerminal;
        if (args.is_empty()
            || args
                .first()
                .is_some_and(|arg| arg == "--end" || arg == "--register"))
            && !io::stdin().is_terminal()
        {
            let _ = io::stdin().read_to_string(&mut payload);
        }
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        return supervision::codex_idle::entry(args, &payload, &root, &home, &source_root);
    }
    if entry == "mx-claude-stop-autoarm.sh" {
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        let logical_root = std::env::var_os("MX_ROOT_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.clone());
        return supervision::claude_stop_autoarm(&logical_root, &home, &source_root);
    }
    if entry == "mx-afk-start.sh" {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        return supervision::afk_start(args, &home, &source_root);
    }
    if entry == "mx-afk-launch.sh" {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        return supervision::afk_launch(args, &home, &source_root);
    }
    if entry == "mx-afk-return.sh" {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        return supervision::afk_return(args, &home, &source_root);
    }
    if entry == "mx-report" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let root = active_paths().0;
        let result = multplx_domain::supervision::report(&values, &root);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-native-observe.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let (root, home, _) = active_paths();
        if values == ["--provider", "claude", "--event", "reconcile"] {
            chat_activity::observe(&home, "claude", "session-start", &payload);
        }
        if let Err(error) = task_session::observe(&values, &payload) {
            // Optional provider identity discovery cannot suppress the existing
            // native child lifecycle observer or change its acceptance status.
            eprintln!("warning: task SessionStart identity unavailable: {error}");
        }
        if let [flag, provider, mode, event] = values.as_slice()
            && flag == "--provider"
            && mode == "--event"
            && event == "activity"
            && matches!(provider.as_str(), "pi" | "cursor")
        {
            // Optional projection only. Never reconcile or alter child lifecycle.
            return 0;
        }
        let result = multplx_domain::supervision::native_observe(&values, &payload, &root);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-wake-drain.sh" {
        return run_wake_drain(args);
    }
    if entry == "mx-subagent-pretool-check.sh" {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let root = active_paths().0;
        let result = multplx_domain::supervision::subagent_guard(&values, &payload, &root);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if matches!(entry, "mx-arm-pretool-check.sh" | "mx-cd-pretool-check.sh") {
        let values = args
            .iter()
            .map(|value| value.to_string_lossy().into_owned())
            .collect::<Vec<_>>();
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let root = active_paths().0;
        let policy = if entry == "mx-arm-pretool-check.sh" {
            multplx_domain::supervision::PretoolPolicy::WatcherArm
        } else {
            multplx_domain::supervision::PretoolPolicy::PersistentCd
        };
        let result = multplx_domain::supervision::pretool_guard(policy, &values, &payload, &root);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    if entry == "mx-guard.sh" {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        let detected = detect_primary_harness(&source_root);
        return supervision::guard(&root, &home, &source_root, &detected);
    }
    if entry == "mx-turnend-guard.sh" {
        let mut payload = String::new();
        let _ = io::stdin().read_to_string(&mut payload);
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        let detected = detect_primary_harness(&source_root);
        return supervision::turnend_guard(args, &payload, &root, &home, &source_root, &detected);
    }
    if entry == "mx-watch-checkpoint.sh" {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        return supervision::watch_checkpoint(args, &root, &home, &source_root);
    }
    if matches!(entry, "mx-watch.sh" | "mx-watch-arm.sh") {
        let (root, home, _) = active_paths();
        let source_root = runtime_root(&root);
        if entry == "mx-watch.sh" {
            return supervision::watch(&root, &home, &source_root);
        }
        if entry == "mx-watch-arm.sh" {
            return supervision::watch_arm(args, &root, &home, &source_root);
        }
    }
    eprintln!("error: unhandled supervision entry point: {entry}");
    2
}

const WAKE_USAGE: &str = "Usage:\n  mx wake claim [--limit <n>]\n  mx wake list [--unfinished]\n  mx wake disposition <event-id> <handled|superseded|waiting|follow-up> --detail <text> [--condition <text>] [--trigger <id>] [--recheck-at <epoch>] [--follow-up <operation-id>]\n  mx wake ack <event-id>\n  mx wake resume <event-id> --trigger <id|recheck>\n  mx wake recover\n  mx wake pending\n\nClaim publishes JSON lines but does not acknowledge them. Record a durable disposition, then acknowledge it. A waiting disposition requires a named condition plus --trigger or --recheck-at and remains visible until resumed and terminally dispositioned.\n";

fn wake_state() -> Result<(PathBuf, PathBuf), String> {
    let (_, home, _) = active_paths();
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    fs::create_dir_all(&state)
        .map_err(|error| format!("cannot create {}: {error}", state.display()))?;
    Ok((home, state))
}

fn wake_handler_owner<P: multplx_core::process::ProcessProbe>(
    state: &Path,
    processes: &P,
) -> Result<(multplx_core::process::ProcessIdentity, bool), String> {
    use multplx_core::session_lock::{harness_ancestry_pid, harness_pid_alive, harness_regex};

    let lock = state.join(".lock");
    if fs::symlink_metadata(&lock).is_ok_and(|metadata| metadata.is_file()) {
        let pid = fs::read_to_string(&lock)
            .map_err(|error| format!("cannot read session owner {}: {error}", lock.display()))?
            .trim()
            .parse::<u32>()
            .map_err(|_| format!("invalid session owner in {}", lock.display()))?;
        let matcher = harness_regex();
        if !harness_pid_alive(pid, processes, &matcher) {
            return Err(format!(
                "session owner PID {pid} does not identify an active verified orchestrator session"
            ));
        }
        let caller =
            harness_ancestry_pid(std::process::id(), processes, &matcher).map_err(|error| {
                format!("caller does not belong to a verified orchestrator session: {error}")
            })?;
        if caller != pid {
            return Err(format!(
                "caller belongs to harness PID {caller}, but this home is owned by PID {pid}"
            ));
        }
        return processes
            .identity(pid)
            .map(|owner| (owner, true))
            .map_err(|error| format!("cannot verify session owner PID {pid}: {error}"));
    }
    Err("no verified orchestrator session owns this home; wake inbox is read-only".into())
}

fn wake_claim(limit: usize, raw: bool) -> Result<Vec<multplx_core::wake::WakeInboxItem>, String> {
    use multplx_core::wake::WakeQueue;

    let (home, state) = wake_state()?;
    let queue = WakeQueue::new(&state);
    let processes = SystemProcessProbe::default();
    queue
        .recover_abandoned_drains(&processes)
        .map_err(|error| error.to_string())?;
    let (owner, stable_session_owner) = wake_handler_owner(&state, &processes)?;
    multplx_domain::operational_input::RequestStore::new(&state, &home)
        .reconcile_notifications(SystemTime::now(), &processes)?;
    if stable_session_owner {
        queue
            .recover_abandoned_claims(&processes)
            .map_err(|error| error.to_string())?;
    }
    queue
        .resume_due_waiting(&owner, SystemTime::now(), &processes)
        .map_err(|error| error.to_string())?;
    let items = queue
        .claim_available(&owner, SystemTime::now(), limit, &processes)
        .map_err(|error| error.to_string())?;
    let mut stdout = io::stdout().lock();
    for item in &items {
        let bytes = if raw {
            item.record.render().into_bytes()
        } else {
            let mut encoded = serde_json::to_vec(item).map_err(|error| error.to_string())?;
            encoded.push(b'\n');
            encoded
        };
        stdout
            .write_all(&bytes)
            .map_err(|error| error.to_string())?;
        if raw {
            eprintln!(
                "wake claim {}: record a disposition and acknowledgement with `mx wake disposition` and `mx wake ack`",
                item.event_id
            );
        }
    }
    stdout.flush().map_err(|error| error.to_string())?;
    Ok(items)
}

fn wake_disposition(args: &[String]) -> Result<String, String> {
    use multplx_core::wake::{WakeDisposition, WakeDispositionKind, WakeQueue};

    if args.len() < 4 {
        return Err("invalid disposition arguments".into());
    }
    let event_id = &args[1];
    let kind = WakeDispositionKind::parse(&args[2]).map_err(|error| error.to_string())?;
    let mut detail = None;
    let mut condition = None;
    let mut trigger = None;
    let mut recheck = None;
    let mut follow_up = None;
    let mut index = 3;
    while index < args.len() {
        let value = args
            .get(index + 1)
            .ok_or_else(|| format!("{} requires a value", args[index]))?
            .clone();
        match args[index].as_str() {
            "--detail" => detail = Some(value),
            "--condition" => condition = Some(value),
            "--trigger" => trigger = Some(value),
            "--recheck-at" => {
                recheck = Some(
                    value
                        .parse::<u64>()
                        .map_err(|_| "--recheck-at must be an epoch".to_owned())?,
                )
            }
            "--follow-up" => follow_up = Some(value),
            unknown => return Err(format!("unknown disposition option: {unknown}")),
        }
        index += 2;
    }
    let (home, state) = wake_state()?;
    if kind == WakeDispositionKind::FollowUp {
        let operation = follow_up.as_deref().ok_or("--follow-up is required")?;
        if !durable_follow_up_exists(&home, &state, operation) {
            return Err(format!(
                "follow-up {operation} has no validated durable receipt in the owning state"
            ));
        }
    }
    let processes = SystemProcessProbe::default();
    let (owner, _) = wake_handler_owner(&state, &processes)?;
    let queue = WakeQueue::new(&state);
    let item = queue
        .record_disposition(
            event_id,
            &owner,
            WakeDisposition {
                kind,
                recorded_at: SystemTime::now()
                    .duration_since(UNIX_EPOCH)
                    .unwrap_or_default()
                    .as_secs(),
                detail: detail.ok_or("--detail is required")?,
                condition,
                resume_trigger: trigger,
                recheck_after_epoch: recheck,
                follow_up_id: follow_up,
            },
            &processes,
        )
        .map_err(|error| {
            let original = error.to_string();
            // Enrich only the existing transition guard; never replace owner or
            // validation errors with a suggested state transition.
            if !matches!(
                error,
                multplx_core::error::CoreError::MalformedRecord {
                    kind: "wake disposition",
                    reason: "event already has a different disposition"
                }
            ) {
                return original;
            }
            let Ok(items) = queue.inbox_items(&processes) else {
                return original;
            };
            let Some(item) = items.iter().find(|item| item.event_id == *event_id) else {
                return original;
            };
            let Some(wait) = item.disposition.as_ref()
                .filter(|wait| wait.kind == WakeDispositionKind::Waiting) else {
                return original;
            };
            let trigger = wait.resume_trigger.as_deref().unwrap_or("recheck");
            let quoted_trigger = format!("'{}'", trigger.replace('\'', "'\\''"));
            let ack = if item.acknowledged_at.is_none() {
                format!("mx wake ack {event_id}; then ")
            } else {
                String::new()
            };
            format!("{original}; waiting condition={}, trigger={}, recheck_at={}. In the same owning state, once the condition is met: {ack}mx wake resume {event_id} --trigger {quoted_trigger}; then disposition and ack. A fallback recheck requires its deadline to be due; inspect mx wake list --unfinished",
                serde_json::json!(wait.condition), serde_json::json!(wait.resume_trigger), serde_json::json!(wait.recheck_after_epoch))
        })?;
    serde_json::to_string(&item).map_err(|error| error.to_string())
}

fn durable_follow_up_exists(home: &Path, state: &Path, id: &str) -> bool {
    if multplx_core::identifiers::TaskId::parse(id.to_owned()).is_err() {
        return false;
    }
    if multplx_core::filesystem::read_transition_writes(state, id).is_ok() {
        return true;
    }
    if multplx_domain::operational_input::RequestStore::new(state, home)
        .get(id)
        .is_ok()
    {
        return true;
    }
    if let Ok(envelope) = multplx_domain::operational_input::read_message_envelope(state, id) {
        let expected_home = fs::canonicalize(home).ok();
        let routed_here = [
            envelope.task_home.as_deref(),
            envelope.parent_home.as_deref(),
        ]
        .into_iter()
        .flatten()
        .filter_map(|path| fs::canonicalize(path).ok())
        .any(|path| Some(path) == expected_home);
        if routed_here {
            return true;
        }
    }
    let path = state.join(".spawn-actions").join(format!("{id}.json"));
    let Ok(bytes) = multplx_core::filesystem::read_bounded_regular(&path, 1024 * 1024) else {
        return false;
    };
    serde_json::from_slice::<multplx_domain::lifecycle::spawn::LaunchAction>(&bytes).is_ok_and(
        |action| {
            action.request_id == id
                && action
                    .binding
                    .owner_state
                    .as_deref()
                    .and_then(|path| fs::canonicalize(path).ok())
                    == fs::canonicalize(state).ok()
        },
    )
}

fn run_wake(args: &[OsString]) -> i32 {
    use multplx_core::wake::WakeQueue;

    let values = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    if values.is_empty() || matches!(values.first().map(String::as_str), Some("-h" | "--help")) {
        print!("{WAKE_USAGE}");
        return 0;
    }
    let result: Result<Option<String>, String> = (|| match values[0].as_str() {
        "claim" => {
            let limit = match values.as_slice() {
                [_] => 256,
                [_, flag, value] if flag == "--limit" => value
                    .parse::<usize>()
                    .ok()
                    .filter(|value| *value > 0)
                    .ok_or("--limit must be a positive integer")?,
                _ => return Err("invalid claim arguments".into()),
            };
            wake_claim(limit, false).map(|_| None)
        }
        "list" => {
            let unfinished = match values.as_slice() {
                [_] => false,
                [_, flag] if flag == "--unfinished" => true,
                _ => return Err("invalid list arguments".into()),
            };
            let (_, state) = wake_state()?;
            let processes = SystemProcessProbe::default();
            let items = WakeQueue::new(state)
                .inbox_items(&processes)
                .map_err(|error| error.to_string())?;
            let items = items.into_iter().filter(|item| {
                !unfinished
                    || item.acknowledged_at.is_none()
                    || item.disposition.as_ref().is_some_and(|disposition| {
                        disposition.kind == multplx_core::wake::WakeDispositionKind::Waiting
                    })
            });
            let mut output = String::new();
            for item in items {
                output.push_str(&serde_json::to_string(&item).map_err(|error| error.to_string())?);
                output.push('\n');
            }
            Ok(Some(output))
        }
        "disposition" => wake_disposition(&values).map(Some),
        "ack" if values.len() == 2 => {
            let (_, state) = wake_state()?;
            let processes = SystemProcessProbe::default();
            let (owner, _) = wake_handler_owner(&state, &processes)?;
            let item = WakeQueue::new(state)
                .acknowledge(&values[1], &owner, SystemTime::now(), &processes)
                .map_err(|error| error.to_string())?;
            Ok(Some(
                serde_json::to_string(&item).map_err(|error| error.to_string())?,
            ))
        }
        "resume" if values.len() == 4 && values[2] == "--trigger" => {
            let (_, state) = wake_state()?;
            let processes = SystemProcessProbe::default();
            let (owner, _) = wake_handler_owner(&state, &processes)?;
            let item = WakeQueue::new(state)
                .resume_waiting(
                    &values[1],
                    &values[3],
                    &owner,
                    SystemTime::now(),
                    &processes,
                )
                .map_err(|error| error.to_string())?;
            Ok(Some(
                serde_json::to_string(&item).map_err(|error| error.to_string())?,
            ))
        }
        "recover" if values.len() == 1 => {
            let (_, state) = wake_state()?;
            let processes = SystemProcessProbe::default();
            let _ = wake_handler_owner(&state, &processes)?;
            let count = WakeQueue::new(state)
                .recover_abandoned_claims(&processes)
                .map_err(|error| error.to_string())?;
            Ok(Some(format!("recovered {count} abandoned wake claim(s)")))
        }
        "pending" if values.len() == 1 => {
            let (_, state) = wake_state()?;
            let processes = SystemProcessProbe::default();
            let count = WakeQueue::new(state)
                .unfinished_count(&processes)
                .map_err(|error| error.to_string())?;
            Ok(Some(count.to_string()))
        }
        _ => Err("invalid wake operation or arguments".into()),
    })();
    match result {
        Ok(Some(output)) => {
            print!("{output}");
            if !output.ends_with('\n') {
                println!();
            }
            0
        }
        Ok(None) => 0,
        Err(error) => {
            eprintln!("error: {error}");
            eprint!("{WAKE_USAGE}");
            1
        }
    }
}

fn run_wake_drain(args: &[OsString]) -> i32 {
    use multplx_core::wake::{AnnotationLimits, render_annotations};

    if args.len() == 1 && matches!(args[0].to_str(), Some("-h" | "--help")) {
        print!(
            "Usage: mx-wake-drain.sh [--help]\n\nClaim and display queued wakes as legacy five-field rows. Display does not acknowledge handling. Use `mx wake list --unfinished` to obtain event IDs, then `mx wake disposition` and `mx wake ack`.\n"
        );
        return 0;
    }
    if !args.is_empty() {
        eprintln!("error: mx-wake-drain.sh accepts no arguments");
        return 2;
    }

    let (_, home, _) = active_paths();
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    if let Err(error) = fs::create_dir_all(&state) {
        eprintln!("mx wake drain: cannot create {}: {error}", state.display());
        return 1;
    }
    let delay = std::env::var("MX_WAKE_DRAIN_TEST_DELAY_BEFORE_COMMIT")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);
    if delay > 0 {
        std::thread::sleep(Duration::from_secs(delay));
    }
    let claimed = match wake_claim(256, true) {
        Ok(items) => items,
        Err(error) => {
            eprintln!("mx wake drain: {error}");
            return 1;
        }
    };
    let records = claimed
        .iter()
        .map(|item| item.record.clone())
        .collect::<Vec<_>>();
    let enrich_delay = std::env::var("MX_WAKE_ENRICH_TEST_DELAY")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .unwrap_or(0);
    if enrich_delay > 0 {
        std::thread::sleep(Duration::from_secs(enrich_delay));
    }
    if let (Some(path), Some(target)) = (
        std::env::var_os("MX_WAKE_ENRICH_SWAP_PATH"),
        std::env::var_os("MX_WAKE_ENRICH_SWAP_TARGET"),
    ) {
        use std::os::unix::fs::symlink;
        let path = PathBuf::from(path);
        let _ = fs::remove_file(&path);
        let _ = symlink(PathBuf::from(target), path);
    }
    if let Some(log) = std::env::var_os("MX_WAKE_ENRICH_PERL_LOG")
        && let Ok(mut file) = fs::OpenOptions::new().create(true).append(true).open(log)
    {
        for _ in records
            .iter()
            .filter(|record| record.kind == multplx_core::wake::WakeKind::Signal)
            .take(8)
        {
            let _ = file.write_all(b"read\n");
        }
    }
    print!(
        "{}",
        render_annotations(&state, &records, AnnotationLimits::default())
    );
    let (root, home, _) = active_paths();
    let source_root = runtime_root(&root);
    let detected = detect_primary_harness(&source_root);
    let _ = supervision::guard(&root, &home, &source_root, &detected);
    0
}

fn tmux_target(value: &str) -> Result<multplx_backend::facade::BackendTarget, String> {
    multplx_backend::facade::BackendTarget::new(
        multplx_backend::facade::BackendName::Tmux,
        value,
        None,
    )
    .map_err(|error| error.to_string())
}

fn parse_seconds(value: &str) -> Result<Duration, String> {
    let seconds = value
        .parse::<f64>()
        .map_err(|_| format!("invalid duration: {value}"))?;
    if !seconds.is_finite() || seconds.is_sign_negative() {
        return Err(format!("invalid duration: {value}"));
    }
    Ok(Duration::from_secs_f64(seconds))
}

fn backend_error(error: impl std::fmt::Display) -> i32 {
    eprintln!("mx backend: {error}");
    1
}

fn send_target_ready(target: &multplx_backend::facade::BackendTarget) -> bool {
    use multplx_backend::facade::{BackendName, RuntimeBackend};
    match target.backend() {
        BackendName::Tmux => multplx_backend::tmux::TmuxBackend::system()
            .target_ready(target)
            .is_ok(),
        BackendName::Herdr => multplx_backend::herdr::HerdrBackend::system()
            .target_ready(target)
            .is_ok(),
        BackendName::Cmux => multplx_backend::cmux::CmuxBackend::system()
            .target_ready(target)
            .is_ok(),
    }
}

fn send_key_to(target: &multplx_backend::facade::BackendTarget, key: &str) -> Result<(), String> {
    use multplx_backend::facade::{BackendName, RuntimeBackend};
    match target.backend() {
        BackendName::Tmux => multplx_backend::tmux::TmuxBackend::system().send_key(target, key),
        BackendName::Herdr => multplx_backend::herdr::HerdrBackend::system().send_key(target, key),
        BackendName::Cmux => multplx_backend::cmux::CmuxBackend::system().send_key(target, key),
    }
    .map_err(|error| error.to_string())
}

fn send_text_to(
    target: &multplx_backend::facade::BackendTarget,
    text: &str,
    retries: usize,
    enter_delay: Duration,
    settle: Duration,
) -> Result<multplx_core::composer::ComposerState, String> {
    use multplx_backend::facade::{BackendName, RuntimeBackend, SubmitRequest};
    let request = SubmitRequest {
        text,
        retries,
        enter_delay,
        settle,
    };
    match target.backend() {
        BackendName::Tmux => {
            multplx_backend::tmux::TmuxBackend::system().send_submit(target, request)
        }
        BackendName::Herdr => {
            multplx_backend::herdr::HerdrBackend::system().send_submit(target, request)
        }
        BackendName::Cmux => {
            multplx_backend::cmux::CmuxBackend::system().send_submit(target, request)
        }
    }
    .map_err(|error| error.to_string())
}

fn reconcile_answer_deliveries(state: &Path, limit: usize) -> Result<(), String> {
    multplx_domain::lifecycle::answer_delivery::reconcile(
        state,
        limit,
        |task, message| Ok(workspace_message::answer_target(state, task, message)),
        workspace_message::submit_answer,
    )
}

struct SendResolution {
    target: multplx_backend::facade::BackendTarget,
    meta: Option<PathBuf>,
    selector: bool,
    tried: String,
}

fn send_resolve(raw: &str, state: &Path) -> Result<SendResolution, String> {
    use multplx_backend::facade::{
        BackendName, BackendTarget, backend_of_meta, meta_for_selector, meta_for_target, meta_get,
        target_of_meta,
    };
    if let Some((id, meta)) = meta_for_selector(state, raw).map_err(|error| error.to_string())? {
        let endpoint = target_of_meta(&meta)
            .map_err(|error| error.to_string())?
            .ok_or_else(|| {
                format!(
                    "no backend target recorded in {} (tried meta={}; backend=from-meta)",
                    meta.display(),
                    meta.display()
                )
            })?;
        let backend = backend_of_meta(&meta).map_err(|error| error.to_string())?;
        return Ok(SendResolution {
            target: BackendTarget::new(backend, endpoint, Some(format!("mx-{id}")))
                .map_err(|error| error.to_string())?,
            meta: Some(meta.clone()),
            selector: true,
            tried: format!("meta={}; backend=from-meta", meta.display()),
        });
    }
    if raw.starts_with("mx-") {
        return Err(format!(
            "no metadata for {raw} in {} (tried meta={}/{raw}.meta; legacy-meta={}/{}.meta; backend=none); pass a well-formed explicit backend target only when targeting outside this Multplx home",
            state.display(),
            state.display(),
            state.display(),
            raw.strip_prefix("mx-").unwrap_or(raw)
        ));
    }
    if state.is_dir() {
        let mut paths: Vec<PathBuf> = fs::read_dir(state)
            .map_err(|error| error.to_string())?
            .filter_map(Result::ok)
            .map(|entry| entry.path())
            .filter(|path| path.extension().and_then(OsStr::to_str) == Some("meta"))
            .collect();
        paths.sort();
        for meta in &paths {
            if meta_get(meta, "herdr_pane_id")
                .map_err(|error| error.to_string())?
                .as_deref()
                == Some(raw)
            {
                let session = meta_get(meta, "herdr_session")
                    .map_err(|error| error.to_string())?
                    .unwrap_or_else(|| "<herdr-session>".to_owned());
                let id = meta.file_stem().unwrap_or_default().to_string_lossy();
                return Err(format!(
                    "target '{raw}' matches herdr_pane_id in {} but is missing its herdr session prefix; expected <herdr-session>:<pane-id> such as '{session}:{raw}' or use 'mx-{id}' (tried meta={}/{raw}.meta; backend=herdr)",
                    meta.display(),
                    state.display()
                ));
            }
        }
    }
    if let Some(meta) = meta_for_target(state, raw).map_err(|error| error.to_string())? {
        let endpoint = target_of_meta(&meta)
            .map_err(|error| error.to_string())?
            .ok_or_else(|| format!("no backend target recorded in {}", meta.display()))?;
        let backend = backend_of_meta(&meta).map_err(|error| error.to_string())?;
        return Ok(SendResolution {
            target: BackendTarget::new(backend, endpoint, None)
                .map_err(|error| error.to_string())?,
            meta: Some(meta.clone()),
            selector: false,
            tried: format!(
                "explicit target '{raw}' matched {}; backend={backend}",
                meta.display()
            ),
        });
    }
    if raw.contains(':') {
        let backend = if raw.matches(':').count() >= 2 {
            BackendName::Herdr
        } else {
            BackendName::Tmux
        };
        let target = BackendTarget::new(backend, raw, None).map_err(|error| error.to_string())?;
        if !send_target_ready(&target) {
            return Err(format!(
                "explicit target '{raw}' is not a live {backend} endpoint (tried meta={}/{raw}.meta; metadata window/terminal lookup; backend={backend}). Use mx-<id> for a recorded task/lane, or pass a target whose backend endpoint can be verified.",
                state.display()
            ));
        }
        return Ok(SendResolution {
            target,
            meta: None,
            selector: false,
            tried: format!(
                "meta={}/{raw}.meta; metadata window/terminal lookup; backend={backend}; endpoint=verified",
                state.display()
            ),
        });
    }
    Err(format!(
        "target '{raw}' is not resolvable (tried meta={}/{raw}.meta; metadata window/terminal lookup; backend=none). Use mx-{raw} for a recorded task/lane, or pass a well-formed explicit backend target such as session:window.",
        state.display()
    ))
}

fn run_send(args: &[OsString]) -> i32 {
    const USAGE: &str = "Usage: mx send <task-id> <text...> [--authority-state <absolute-path>]\n       mx send <task-id> --key <key> [--authority-state <absolute-path>]\n       mx send --workspace-task <absolute-root-home> < request.json\n       mx send --workspace-console <absolute-root-home> < request.json\n       mx send --workspace-primary <absolute-root-home> < request.json\n\n--workspace-primary takes provider, session_id, generation and text for one short Claude or Cursor message. A submitted status confirms a terminal echo only. Check the conversation before retrying an uncertain send.\n--authority-state routes a transferred task through its retained canonical record after validating the current owning coordinator. Workspace requests require the exact current task, owner, attempt, brief and runtime endpoint. --workspace-console verifies the selected harness and returns a live terminal binding. For cmux, a matching focus_owner from that binding also focuses the surface.\n";
    if args
        .iter()
        .any(|value| matches!(value.to_str(), Some("-h" | "--help")))
    {
        print!("{USAGE}");
        return 0;
    }
    if multplx_core::gate_refuse::is_gate_agent(
        std::env::var_os("DEEP_REVIEW_GATE").is_some(),
        std::env::var("MX_GATE_REFUSE_BYPASS").as_deref() == Ok("1"),
    ) {
        eprintln!("{}", multplx_core::gate_refuse::REFUSAL_MESSAGE);
        return i32::from(multplx_core::gate_refuse::REFUSAL_EXIT);
    }
    let Some(home) = std::env::var_os("MX_HOME").filter(|value| !value.is_empty()) else {
        eprintln!(
            "error: MX_HOME is not set; mx-send refuses to resolve targets without an explicit Multplx home"
        );
        return 1;
    };
    let home = PathBuf::from(home);
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    if !home.is_dir() {
        eprintln!(
            "error: MX_HOME '{}' is not a directory; mx-send cannot resolve this home's state",
            home.display()
        );
        return 1;
    }
    if !state.is_dir() {
        eprintln!(
            "error: state dir '{}' is missing; mx-send cannot resolve targets for MX_HOME '{}'",
            state.display(),
            home.display()
        );
        return 1;
    }
    run_send_in_home(args, home, state)
}

fn run_send_in_home(args: &[OsString], home: PathBuf, state: PathBuf) -> i32 {
    if args.len() < 2 {
        eprintln!("usage: mx send <task-id> <text...> [--authority-state <absolute-path>]");
        return 2;
    }
    let Some(raw) = args[0].to_str() else {
        eprintln!("error: target is not UTF-8");
        return 1;
    };
    let resolved = match send_resolve(raw, &state) {
        Ok(value) => value,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    let (root, _, _) = active_paths();
    let guard = runtime_root(&root).join("bin/mx-guard.sh");
    if guard.is_file() {
        let _ = std::process::Command::new(guard)
            .env(
                "MX_GUARD_CONTINUE_LINE",
                "This is a supervision warning only; the requested message WILL still be sent.",
            )
            .status();
    }
    if args.get(1).and_then(|value| value.to_str()) == Some("--key") {
        let Some(key) = args.get(2).and_then(|value| value.to_str()) else {
            eprintln!("usage: mx send <task-id> --key <key> [--authority-state <absolute-path>]");
            return 2;
        };
        if send_key_to(&resolved.target, key).is_err() {
            eprintln!(
                "error: key '{key}' not sent to {} ({} send failed; tried {})",
                resolved.target.endpoint(),
                resolved.target.backend(),
                resolved.tried
            );
            return 1;
        }
        return 0;
    }
    let mut message = args[1..]
        .iter()
        .map(|value| value.to_string_lossy())
        .collect::<Vec<_>>()
        .join(" ");
    let mut correlation = None;
    let mut created = false;
    let mut durable_message_id = None;
    let destination_record = resolved.meta.as_ref().and_then(|meta| {
        let task = meta.file_stem()?.to_str()?;
        let raw = fs::read_to_string(meta).ok()?;
        multplx_domain::lifecycle::subagent_model::read_meta(task, &raw)
            .ok()
            .filter(|record| !record.legacy_unknown)
    });
    let sender = std::env::var("MX_TASK_ID")
        .ok()
        .filter(|value| !value.is_empty());
    let task_scoped =
        sender.is_some() || multplx_domain::operational_input::classify(&message).is_some();
    let daemon = resolved.selector
        && resolved.meta.as_ref().is_some_and(|meta| {
            multplx_backend::facade::meta_get(meta, "kind")
                .ok()
                .flatten()
                .as_deref()
                == Some("daemon")
        });
    let durable_internal = resolved.selector && task_scoped && destination_record.is_some();
    if daemon || durable_internal {
        let meta = resolved.meta.as_ref().expect("selector meta");
        let task = meta.file_stem().unwrap_or_default().to_string_lossy();
        let existing = std::env::var("MX_PENDING_REPLY_EXISTING_CORR")
            .ok()
            .or_else(|| multplx_domain::lifecycle::pending_reply::routing_correlation(&message));
        if existing.as_ref().is_some_and(|token| {
            multplx_domain::lifecycle::pending_reply::is_answer_correlation(&state, token)
        }) {
            eprintln!(
                "error: answer delivery is owner-managed; inspect its exact submission before recovery"
            );
            return 1;
        }
        let corr = if existing.as_ref().is_some_and(|value| {
            multplx_domain::lifecycle::pending_reply::reusable(&state, value, &task)
        }) {
            existing.expect("reusable")
        } else {
            created = true;
            let binding = destination_record.as_ref().map(|record| {
                multplx_domain::lifecycle::pending_reply::ReplyBinding {
                    message_id: None,
                    parent_task_id: record.parent_id.as_deref(),
                    recipient_task_id: Some(&record.task_id),
                    recipient_home: record.owner_home.as_deref().map(Path::new),
                    attempt_id: record.attempt.as_ref().map(|attempt| attempt.id.as_str()),
                    attempt_generation: record.attempt.as_ref().map(|attempt| attempt.generation),
                    brief_revision: record.accepted_brief_revision,
                }
            });
            let created_reply = if let Some(binding) = binding.as_ref() {
                multplx_domain::lifecycle::pending_reply::create_bound(
                    &home, &state, &task, &message, binding,
                )
            } else {
                multplx_domain::lifecycle::pending_reply::create(&home, &state, &task, &message)
            };
            match created_reply {
                Ok(value) => value,
                Err(_) => {
                    eprintln!(
                        "error: failed to create parent pending-reply expectation for {task}"
                    );
                    return 1;
                }
            }
        };
        if durable_internal {
            let record = destination_record
                .as_ref()
                .expect("validated destination record");
            let message_id = format!("reply-{corr}");
            if let Ok(existing) =
                multplx_domain::operational_input::read_message_envelope(&state, &message_id)
            {
                if existing
                    .validate_current(record, &existing.sender, &record.task_id)
                    .is_err()
                {
                    eprintln!("error: durable internal message route no longer validates");
                    return 1;
                }
                durable_message_id = Some(message_id);
            } else {
                let created_at = time::OffsetDateTime::now_utc()
                    .format(&time::format_description::well_known::Rfc3339)
                    .unwrap_or_else(|_| "1970-01-01T00:00:00Z".into());
                let envelope = multplx_domain::lifecycle::subagent_model::MessageEnvelope {
                    schema_version: multplx_domain::lifecycle::subagent_model::SCHEMA_VERSION,
                    message_id: message_id.clone(),
                    task_id: record.task_id.clone(),
                    task_home: record.owner_home.clone(),
                    parent_home: record.parent_home.clone(),
                    attempt: record.attempt.clone(),
                    parent_id: record.parent_id.clone(),
                    sender: sender.clone().unwrap_or_else(|| "terminal-client".into()),
                    recipient: record.task_id.clone(),
                    brief_revision: record.accepted_brief_revision,
                    kind: "task-note".into(),
                    correlation_id: corr.clone(),
                    created_at,
                    summary: message.clone(),
                    artifact: None,
                    acknowledgement:
                        multplx_domain::lifecycle::subagent_model::Acknowledgement::Pending,
                    automatic_wake: None,
                };
                if envelope
                    .validate_current(record, &envelope.sender, &record.task_id)
                    .is_err()
                    || multplx_domain::operational_input::persist_message_envelope(
                        &state, &envelope,
                    )
                    .is_err()
                {
                    if created {
                        let _ = multplx_domain::lifecycle::pending_reply::discard_undelivered(
                            &state, &corr,
                        );
                    }
                    eprintln!("error: failed to persist a validated internal message envelope");
                    return 1;
                }
                durable_message_id = Some(message_id);
            }
        }
        message = multplx_domain::lifecycle::pending_reply::embed(&message, &corr);
        if created
            && multplx_domain::lifecycle::pending_reply::prepare_delivery(&state, &corr).is_err()
        {
            let _ = multplx_domain::lifecycle::pending_reply::discard_undelivered(&state, &corr);
            eprintln!("error: failed to durably prepare pending-reply delivery for {task}");
            return 1;
        }
        correlation = Some(corr);
    }
    let harness = resolved.meta.as_ref().and_then(|meta| {
        multplx_backend::facade::meta_get(meta, "harness")
            .ok()
            .flatten()
    });
    let settle = if message.starts_with('/')
        || (message.starts_with('$') && harness.as_deref() == Some("codex"))
    {
        Duration::from_secs_f64(1.2)
    } else {
        Duration::from_secs_f64(0.3)
    };
    let retries = std::env::var("MX_SEND_RETRIES")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(3);
    let delay = std::env::var("MX_SEND_SLEEP")
        .ok()
        .and_then(|value| value.parse::<f64>().ok())
        .filter(|value| value.is_finite() && *value >= 0.0)
        .map(Duration::from_secs_f64)
        .unwrap_or_else(|| Duration::from_secs_f64(0.4));
    let verdict = send_text_to(&resolved.target, &message, retries, delay, settle);
    if verdict.as_ref().is_err()
        || verdict
            .as_ref()
            .is_ok_and(|state| *state == multplx_core::composer::ComposerState::Pending)
    {
        if created
            && !durable_internal
            && let Some(corr) = &correlation
        {
            let _ = multplx_domain::lifecycle::pending_reply::discard_undelivered(&state, corr);
        }
        if verdict.is_ok() {
            eprintln!(
                "error: text not submitted to {} (Enter swallowed; text left in composer; tried {})",
                resolved.target.endpoint(),
                resolved.tried
            );
        } else {
            eprintln!(
                "error: text not sent to {} ({} send failed; tried {})",
                resolved.target.endpoint(),
                resolved.target.backend(),
                resolved.tried
            );
        }
        return 1;
    }
    if let Some(corr) = correlation
        && multplx_domain::lifecycle::pending_reply::confirm_delivery(&state, &corr).is_err()
    {
        eprintln!(
            "error: text was delivered to {}, but its pending-reply delivery commit failed; a durable recovery marker was stored and the watcher will reconcile it. Do not resend.",
            resolved.target.endpoint()
        );
        return 1;
    }
    if let Some(message_id) = durable_message_id
        && multplx_domain::operational_input::advance_message_envelope(
            &state,
            &message_id,
            multplx_domain::lifecycle::subagent_model::Acknowledgement::Delivered,
        )
        .is_err()
    {
        eprintln!(
            "error: text was delivered, but its durable message acknowledgement could not be recorded; do not resend"
        );
        return 1;
    }
    let post_settle = std::env::var("MX_SEND_SETTLE").unwrap_or_else(|_| "1".to_owned());
    if post_settle != "0" {
        let _ = std::process::Command::new("sleep")
            .arg(&post_settle)
            .status();
    }
    0
}

fn run_daemon_report(args: &[OsString]) -> i32 {
    use std::fs::OpenOptions;

    const USAGE: &str = "Report a correlated result through the caller's validated parent route.\n\nUsage:\n  mx-agent-report.sh <verb> <corr_id> <note...>\n  mx-agent-report.sh --doc <verb> <corr_id> <doc-path> <note...>\n\nCanonical tasks resolve their status owner and parent from the task record. The historical <status-file> argument is accepted only when it exactly matches that owner; it grants no destination authority.\n";
    if args
        .iter()
        .any(|value| matches!(value.to_str(), Some("-h" | "--help")))
    {
        print!("{USAGE}");
        return 0;
    }
    let doc_mode = args.first().and_then(|value| value.to_str()) == Some("--doc");
    let base = usize::from(doc_mode);
    let bound_id = std::env::var("MX_TASK_ID")
        .ok()
        .filter(|value| !value.is_empty());
    let canonical_source = if let Some(id) = bound_id.as_ref() {
        let result = (|| -> Result<Option<(String, PathBuf)>, String> {
            let state = std::env::var_os("MX_REPORT_STATE_OVERRIDE")
                .or_else(|| std::env::var_os("MX_STATE_OVERRIDE"))
                .map(PathBuf::from)
                .or_else(|| {
                    std::env::var_os("MX_HOME").map(|home| PathBuf::from(home).join("state"))
                })
                .ok_or("bound report has no state directory")?;
            let text = fs::read_to_string(state.join(format!("{id}.meta")))
                .map_err(|error| format!("cannot resolve bound report identity: {error}"))?;
            let record = multplx_domain::lifecycle::subagent_model::read_meta(id, &text)
                .map_err(|error| format!("invalid bound report identity: {error}"))?;
            Ok((!record.legacy_unknown).then(|| (id.clone(), state)))
        })();
        match result {
            Ok(source) => source,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    } else {
        None
    };
    let (status, offset) = if let Some((id, state)) = &canonical_source {
        let expected = state.join(format!("{id}.status"));
        let supplied_status = args
            .get(base)
            .map(PathBuf::from)
            .filter(|path| path.extension().and_then(OsStr::to_str) == Some("status"));
        if let Some(supplied) = supplied_status {
            let supplied_parent = supplied
                .parent()
                .and_then(|path| fs::canonicalize(path).ok());
            let expected_parent = fs::canonicalize(state).ok();
            if supplied.file_name() != expected.file_name()
                || supplied_parent.is_none()
                || supplied_parent != expected_parent
            {
                eprintln!(
                    "error: supplied status path does not match the caller's validated task owner"
                );
                return 1;
            }
            (expected, base + 1)
        } else {
            (expected, base)
        }
    } else {
        let Some(status) = args.get(base) else {
            eprint!("{USAGE}");
            return 2;
        };
        (PathBuf::from(status), base + 1)
    };
    if args.len() < offset + 3 {
        eprint!("{USAGE}");
        return 2;
    }
    let verb = args[offset].to_string_lossy();
    let raw_correlation = args[offset + 1].to_string_lossy();
    let correlation = raw_correlation
        .strip_prefix("corr=")
        .unwrap_or(&raw_correlation);
    if correlation.len() != 16 || !correlation.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        eprintln!("error: corr_id must be 16 hex characters (got '{correlation}')");
        return 1;
    }
    let Some(parent) = status.parent() else {
        eprintln!(
            "error: cannot create parent directory for status file '{}'",
            status.display()
        );
        return 1;
    };
    let _ = fs::create_dir_all(parent);
    if !parent.is_dir() {
        eprintln!(
            "error: cannot create parent directory for status file '{}'",
            status.display()
        );
        return 1;
    }
    let values: Vec<String> = args[offset + 2..]
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect();
    let line = if doc_mode {
        let Some(document) = values.first() else {
            eprint!("{USAGE}");
            return 2;
        };
        let note = values[1..].join(" ");
        if note.is_empty() {
            format!("{verb} [corr={correlation}]: {document} (via-helper)\n")
        } else {
            format!("{verb} [corr={correlation}]: {note} ({document} via-helper)\n")
        }
    } else {
        let note = values.join(" ");
        if note.is_empty() {
            format!("{verb} [corr={correlation}]: (via-helper)\n")
        } else {
            format!("{verb} [corr={correlation}]: {note} (via-helper)\n")
        }
    };
    let id = status
        .file_stem()
        .and_then(|value| value.to_str())
        .unwrap_or_default();
    let meta = parent.join(format!("{id}.meta"));
    let canonical = match fs::read_to_string(meta) {
        Ok(text) => match multplx_domain::lifecycle::subagent_model::read_meta(id, &text) {
            Ok(record) => !record.legacy_unknown,
            Err(error) => {
                eprintln!("error: refusing parent report with invalid task metadata: {error}");
                return 1;
            }
        },
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
        Err(error) => {
            eprintln!("error: cannot inspect parent report identity: {error}");
            return 1;
        }
    };
    if canonical {
        let report_state = std::env::var_os("MX_REPORT_STATE_OVERRIDE").map(PathBuf::from);
        if report_state
            .as_deref()
            .and_then(|path| fs::canonicalize(path).ok())
            != fs::canonicalize(parent).ok()
        {
            eprintln!("error: canonical parent report requires its bound report-state directory");
            return 1;
        }
        let message = line
            .trim_end()
            .split_once(": ")
            .map(|(_, message)| message)
            .unwrap_or("");
        let mut report_args = vec![
            "--id".into(),
            id.into(),
            "--state".into(),
            verb.to_string(),
            "--message".into(),
            format!("[corr={correlation}] {message}"),
            "--correlation-id".into(),
            correlation.into(),
        ];
        if doc_mode {
            report_args.extend(["--artifact".into(), values[0].clone()]);
        }
        if verb == "needs-decision" {
            report_args.extend(["--key".into(), correlation.into()]);
        }
        let result = multplx_domain::supervision::report(&report_args, &active_paths().0);
        print!("{}", result.stdout);
        eprint!("{}", result.stderr);
        return result.status;
    }
    match OpenOptions::new()
        .create(true)
        .append(true)
        .open(&status)
        .and_then(|mut file| file.write_all(line.as_bytes()))
    {
        Ok(()) => 0,
        Err(error) => {
            eprintln!(
                "error: cannot append status file '{}': {error}",
                status.display()
            );
            1
        }
    }
}

fn run_upstream_diff(args: &[OsString]) -> i32 {
    let values = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    let root = runtime_root(&active_paths().0);
    let record = std::env::var_os("MX_UPSTREAM_RECORD_FILE")
        .map(PathBuf::from)
        .unwrap_or_else(|| root.join("docs/upstream.md"));
    let output = multplx_domain::lifecycle::upstream_diff::run(&values, &record);
    print!("{}", output.stdout);
    eprint!("{}", output.stderr);
    output.status
}

fn run_worktree(args: &[OsString]) -> i32 {
    let (_, home, _) = active_paths();
    match multplx_domain::lifecycle::worktree::run(args, &home) {
        Ok(output) => {
            println!("{output}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

fn run_home_seed(args: &[OsString]) -> i32 {
    let (root, home, data) = active_paths();
    let context = multplx_domain::lifecycle::home_seed::Context {
        root,
        projects: std::env::var_os("MX_PROJECTS_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("projects")),
        state: std::env::var_os("MX_STATE_OVERRIDE")
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join("state")),
        home,
        data,
    };
    let output = multplx_domain::lifecycle::home_seed::run(args, &context);
    print!("{}", output.stdout);
    eprint!("{}", output.stderr);
    output.status
}

#[cfg(test)]
fn park_spawn_if_at_limit(
    args: &[OsString],
    single_checkout_request: Option<&str>,
    admission_request_id: Option<&str>,
) -> Result<Option<String>, String> {
    queue_spawn(args, single_checkout_request, admission_request_id, false)
}

fn shared_headroom_paths() -> Result<multplx_backend::headroom::HeadroomPaths, String> {
    let (_, home, _) = active_paths();
    let home = fs::canonicalize(&home).unwrap_or(home);
    let Some(task_id) = std::env::var("MX_TASK_ID")
        .ok()
        .filter(|value| !value.is_empty())
    else {
        return Ok(multplx_backend::headroom::HeadroomPaths::for_root(&home));
    };
    multplx_core::identifiers::TaskId::parse(&task_id).map_err(|error| error.to_string())?;
    let reported_state = std::env::var_os("MX_REPORT_STATE_OVERRIDE")
        .map(PathBuf::from)
        .or_else(|| std::env::var_os("MX_STATE_OVERRIDE").map(PathBuf::from))
        .unwrap_or_else(|| home.join("state"));
    let meta_path = reported_state.join(format!("{task_id}.meta"));
    let raw = fs::read_to_string(&meta_path).map_err(|error| {
        format!(
            "cannot resolve initiating task ancestry {}: {error}",
            meta_path.display()
        )
    })?;
    let record = multplx_domain::lifecycle::subagent_model::read_meta(&task_id, &raw)?;
    let recorded_state = record
        .owner_state
        .as_deref()
        .map(PathBuf::from)
        .ok_or("initiating task owner state missing")?;
    if fs::canonicalize(&reported_state).ok() != fs::canonicalize(&recorded_state).ok() {
        return Err("initiating task ancestry was read from the wrong owner state".into());
    }
    let launch_attempt =
        std::env::var("MX_ATTEMPT_ID").map_err(|_| "initiating task attempt identity missing")?;
    let launch_generation = std::env::var("MX_ATTEMPT_GENERATION")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .ok_or("initiating task generation missing or invalid")?;
    let launch_revision = std::env::var("MX_BRIEF_REVISION")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .ok_or("initiating task brief revision missing or invalid")?;
    multplx_domain::lifecycle::spawn::validate_initiating_parent(
        &record,
        &home,
        &reported_state,
        &launch_attempt,
        launch_generation,
        launch_revision,
    )?;
    let admission = multplx_domain::lifecycle::spawn::admission_context(&record)?;
    Ok(multplx_backend::headroom::HeadroomPaths::for_root(
        &admission.root_home,
    ))
}

fn admission_record(
    request: &multplx_domain::lifecycle::spawn::Request,
    selected_request_id: Option<&str>,
    additional_resources: &std::collections::BTreeMap<String, u64>,
) -> Result<
    (
        multplx_backend::headroom::HeadroomPaths,
        multplx_backend::headroom::QueueRecord,
    ),
    String,
> {
    use multplx_backend::headroom::{DispatchState, HeadroomPaths, QueueRecord};
    let binding = request
        .binding
        .as_ref()
        .ok_or("prepared task binding missing")?;
    let admission = multplx_domain::lifecycle::spawn::admission_context(binding)?;
    let request_id = selected_request_id.map_or_else(
        || {
            let attempt = binding.attempt.as_ref().expect("validated attempt");
            if attempt.generation > 1 {
                use sha2::{Digest, Sha256};
                let digest = format!("{:x}", Sha256::digest(attempt.id.as_bytes()));
                format!("{}-g{}-{}", request.id, attempt.generation, &digest[..12])
            } else if admission.owner_home == admission.root_home {
                request.id.clone()
            } else {
                use sha2::{Digest, Sha256};
                let digest = format!(
                    "{:x}",
                    Sha256::digest(
                        format!("{}#task:{}", admission.owner_home.display(), request.id)
                            .as_bytes(),
                    )
                );
                format!("{}-{}", request.id, &digest[..12])
            }
        },
        str::to_owned,
    );
    let mut resources = std::collections::BTreeMap::from([
        ("session".into(), 1),
        (format!("harness:{}", request.harness), 1),
        (
            format!(
                "project:{}",
                binding
                    .project
                    .as_ref()
                    .map(|project| project.project_id.as_str())
                    .unwrap_or("none")
            ),
            1,
        ),
    ]);
    resources.extend(additional_resources.clone());
    let (codex_home, directories) = provider_directories(&request.harness)?;
    let record = QueueRecord {
        request_id,
        task_id: request.id.clone(),
        root_home: admission.root_home.clone(),
        owner_home: admission.owner_home,
        owner_state: admission.owner_state,
        parent_task_id: admission.parent_task_id,
        parent_home: admission.parent_home,
        parent_state: admission.parent_state,
        project: request.project.to_string_lossy().into_owned(),
        harness: request.harness.clone(),
        codex_home,
        directories,
        model: request.model.clone(),
        effort: request.effort.clone(),
        backend: request.backend.clone(),
        kind: request.kind.clone(),
        mode: request.mode.clone(),
        yolo: "off".into(),
        enqueued_at: multplx_backend::headroom::now_epoch(),
        priority: binding.schedule.priority,
        dependencies: binding
            .schedule
            .dependencies
            .iter()
            .map(|task_id| {
                if let Some((owner_home, task)) = task_id.split_once("#task:") {
                    multplx_backend::headroom::Dependency {
                        task_id: task.to_owned(),
                        owner_state: PathBuf::from(owner_home).join("state"),
                    }
                } else {
                    multplx_backend::headroom::Dependency {
                        task_id: task_id.clone(),
                        owner_state: PathBuf::from(
                            binding.owner_state.as_deref().unwrap_or_default(),
                        ),
                    }
                }
            })
            .collect(),
        resources,
        state: DispatchState::Queued,
        dispatch_started_at: None,
        canonical_model: Some(serde_json::to_string(binding).map_err(|error| error.to_string())?),
    };
    Ok((HeadroomPaths::for_root(&admission.root_home), record))
}

fn start_spawn_admission(
    paths: &multplx_backend::headroom::HeadroomPaths,
    record: &multplx_backend::headroom::QueueRecord,
    request: &mut multplx_domain::lifecycle::spawn::Request,
    single_checkout: bool,
    resume_reserved: bool,
) -> Result<Option<String>, String> {
    let decision = if resume_reserved {
        multplx_backend::headroom::admission_resume_reserved(paths, record)
    } else {
        multplx_backend::headroom::admission_try_reserve(paths, record)
    }
    .map_err(|error| format!("dispatch admission failed: {error}"))?;
    match decision {
        multplx_backend::headroom::AdmissionDecision::Granted => Ok(None),
        multplx_backend::headroom::AdmissionDecision::AlreadyActive => Ok(Some(format!(
            "spawned {} request={} already recorded under the shared root admission\n",
            request.id, record.request_id
        ))),
        multplx_backend::headroom::AdmissionDecision::Deferred => {
            if single_checkout {
                return Err(
                    "exact single-checkout grant cannot be queued; retry after capacity is available"
                        .into(),
                );
            }
            let mut parked = record.clone();
            if let Some(binding) = request.binding.as_mut() {
                binding.schedule.state =
                    multplx_domain::lifecycle::subagent_model::WorkState::WaitingExternal;
                binding.schedule.waiting_condition = Some("dispatch capacity or dependency".into());
                parked.canonical_model = serde_json::to_string(binding).ok();
            }
            multplx_backend::headroom::queue_add(paths, &parked)
                .map(Some)
                .map_err(|error| error.to_string())
        }
    }
}

fn queue_spawn(
    args: &[OsString],
    single_checkout_request: Option<&str>,
    admission_request_id: Option<&str>,
    force: bool,
) -> Result<Option<String>, String> {
    if !force && std::env::var("MX_HEADROOM_SKIP_QUEUE").as_deref() == Ok("1") {
        return Ok(None);
    }
    let mut positional = Vec::new();
    let mut backend = "tmux".to_owned();
    let mut index = 0;
    while index < args.len() {
        let value = args[index]
            .to_str()
            .ok_or("spawn argument is not valid UTF-8")?;
        match value {
            "--scout" | "--review" | "--daemon" | "--persistent" => {}
            "--harness" | "--model" | "--effort" | "--backend" | "--mode" | "--yolo" | "--role"
            | "--output" | "--project" | "--base" => {
                let next = args
                    .get(index + 1)
                    .and_then(|value| value.to_str())
                    .ok_or_else(|| format!("{value} requires a value"))?;
                if value == "--backend" {
                    backend = next.to_owned();
                }
                index += 1;
            }
            value if value.starts_with("--") => {
                return Err(format!(
                    "unsupported native standing-agent spawn option: {value}"
                ));
            }
            _ => positional.push(value.to_owned()),
        }
        index += 1;
    }
    let id = positional.first().ok_or("invalid spawn request")?;
    multplx_core::identifiers::TaskId::parse(id).map_err(|_| "invalid spawn request")?;
    if positional.len() < 2 || positional.len() > 3 {
        return Err("invalid spawn request".into());
    }
    multplx_backend::facade::BackendName::parse(&backend)
        .map_err(|_| format!("unsupported backend: {backend}"))?;
    let (root, home, data) = active_paths();
    let projects = std::env::var_os("MX_PROJECTS_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("projects"));
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    let context = multplx_domain::lifecycle::spawn::Context {
        root,
        home: home.clone(),
        data,
        state,
        projects,
    };
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("config"));
    let settings = multplx_backend::harness::HarnessConfig::new(config.clone());
    settings.validate_aliases()?;
    let default_harness = if args
        .iter()
        .any(|arg| arg == "--persistent" || arg == "--daemon")
    {
        settings.daemon(multplx_backend::harness::detect())
    } else {
        settings.actor(multplx_backend::harness::detect())
    };
    let mut request = multplx_domain::lifecycle::spawn::parse(args, &context, &default_harness)?;
    let explicit_request_id = admission_request_id
        .map(str::to_owned)
        .or_else(|| std::env::var("MX_ADMISSION_REQUEST_ID").ok());
    let provisional_paths = shared_headroom_paths()?;
    let queued_request_id = explicit_request_id.as_deref().unwrap_or(id);
    let queued = multplx_backend::headroom::queued_request(&provisional_paths, queued_request_id)
        .map_err(|error| error.to_string())?;
    models::apply_worker(
        &mut request,
        &config,
        &settings,
        &context.state,
        queued.as_ref(),
        &provisional_paths,
        queued_request_id,
    )?;
    provider_directories(&request.harness)?;
    if let Some(prior) = queued.and_then(|record| record.canonical_model) {
        request.binding = Some(multplx_domain::lifecycle::subagent_model::read_meta(
            id,
            &format!("schema_version=2\ncanonical_model={prior}\n"),
        )?);
    }
    multplx_domain::lifecycle::spawn::prepare_binding(&context, &mut request)?;
    let (paths, _) = admission_record(
        &request,
        explicit_request_id.as_deref(),
        &std::collections::BTreeMap::new(),
    )?;
    let headroom = multplx_backend::headroom::evaluate(&paths).map_err(|error| {
        format!("dispatch capacity could not be established; refusing to spawn {id}: {error}")
    })?;
    if !force && !headroom.at_limit() {
        return Ok(None);
    }
    if single_checkout_request.is_some() {
        return Err(
            "an exact single-checkout grant cannot be queued; retry it after capacity is available"
                .to_owned(),
        );
    }
    if let Some(binding) = &mut request.binding {
        binding.schedule.state =
            multplx_domain::lifecycle::subagent_model::WorkState::WaitingExternal;
        binding.schedule.waiting_condition = Some("dispatch capacity".into());
    }
    let (_, record) = admission_record(
        &request,
        explicit_request_id.as_deref(),
        &std::collections::BTreeMap::new(),
    )?;
    multplx_backend::headroom::queue_add(&paths, &record)
        .map(Some)
        .map_err(|error| error.to_string())
}

fn configured_spawn_backend(config: &Path) -> Option<String> {
    fs::read_to_string(config.join("backend"))
        .ok()?
        .lines()
        .map(|line| {
            line.chars()
                .filter(|character| !character.is_whitespace())
                .collect::<String>()
        })
        .find(|line| !line.is_empty())
}

fn resolve_spawn_backend(config: &Path) -> (String, Option<String>) {
    if let Some(backend) =
        std::env::var_os("MX_BACKEND").filter(|value| !value.is_empty() && value != "auto")
    {
        return (backend.to_string_lossy().into_owned(), None);
    }
    if let Some(backend) = configured_spawn_backend(config).filter(|value| value != "auto") {
        return (backend, None);
    }
    if std::env::var_os("TMUX").is_some_and(|value| !value.is_empty()) {
        return ("tmux".to_owned(), None);
    }
    if std::env::var("HERDR_ENV").as_deref() == Ok("1") {
        return (
            "herdr".to_owned(),
            Some("NOTICE: auto-detected herdr runtime (HERDR_ENV=1) - spawning into the EXPERIMENTAL herdr backend. Set config/backend or pass --backend tmux to opt out.".to_owned()),
        );
    }
    if std::env::var_os("CMUX_WORKSPACE_ID").is_some_and(|value| !value.is_empty()) {
        return (
            "cmux".to_owned(),
            Some("NOTICE: auto-detected cmux runtime (CMUX_WORKSPACE_ID) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out.".to_owned()),
        );
    }
    if cfg!(target_os = "macos")
        && std::env::var("__CFBundleIdentifier").as_deref() == Ok("com.cmuxterm.app")
    {
        return (
            "cmux".to_owned(),
            Some("NOTICE: auto-detected cmux runtime (FALLBACK signal __CFBundleIdentifier=com.cmuxterm.app; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out.".to_owned()),
        );
    }
    if cfg!(target_os = "macos") && cmux_app_is_ancestor() {
        return (
            "cmux".to_owned(),
            Some("NOTICE: auto-detected cmux runtime (FALLBACK signal process-ancestry reaching the running cmux app; CMUX_WORKSPACE_ID absent, stripped by cmux's bundled claude wrapper) - spawning into the EXPERIMENTAL cmux backend. Set config/backend or pass --backend tmux to opt out.".to_owned()),
        );
    }
    ("tmux".to_owned(), None)
}

fn cmux_app_is_ancestor() -> bool {
    let app_pid = std::process::Command::new("lsappinfo")
        .args(["info", "-only", "pid", "-app", "com.cmuxterm.app"])
        .output()
        .ok()
        .filter(|output| output.status.success())
        .and_then(|output| String::from_utf8(output.stdout).ok())
        .and_then(|output| output.rsplit_once('=').map(|(_, value)| value.to_owned()))
        .and_then(|value| {
            value
                .trim_matches(|character: char| character.is_whitespace() || character == '"')
                .parse::<u32>()
                .ok()
        });
    let mut pid = std::process::id();
    for _ in 0..32 {
        if app_pid == Some(pid) {
            return true;
        }
        let command = std::process::Command::new("ps")
            .args(["-o", "comm=", "-p", &pid.to_string()])
            .output()
            .ok()
            .filter(|output| output.status.success())
            .and_then(|output| String::from_utf8(output.stdout).ok())
            .unwrap_or_default();
        if command
            .trim_end()
            .ends_with("/cmux.app/Contents/MacOS/cmux")
        {
            return true;
        }
        let Some(parent) = std::process::Command::new("ps")
            .args(["-o", "ppid=", "-p", &pid.to_string()])
            .output()
            .ok()
            .filter(|output| output.status.success())
            .and_then(|output| String::from_utf8(output.stdout).ok())
            .and_then(|output| output.trim().parse::<u32>().ok())
            .filter(|parent| *parent > 1)
        else {
            return false;
        };
        pid = parent;
    }
    false
}

fn launch_shell_word(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn launch_path_word(path: &Path) -> Result<String, String> {
    path.to_str()
        .map(launch_shell_word)
        .ok_or_else(|| format!("launch path is not valid UTF-8: {}", path.display()))
}

fn worker_runtime_binary() -> Result<PathBuf, String> {
    multplx_core::codex_hooks::runtime_binary()
}

fn worker_harness_word(harness: &str) -> Result<String, String> {
    let (variable, names) = match harness {
        "claude" => ("MX_REAL_CLAUDE", &["claude"][..]),
        "codex" => ("MX_REAL_CODEX", &["codex"][..]),
        "cursor" => ("MX_REAL_CURSOR_AGENT", &["agent", "cursor-agent"][..]),
        "pi" => ("MX_REAL_PI", &["pi"][..]),
        _ => return Err(format!("unknown harness '{harness}'")),
    };
    if let Some(value) = std::env::var_os(variable).filter(|value| !value.is_empty()) {
        let path = PathBuf::from(value);
        if !path.is_absolute() {
            return Err(format!("{variable} is not an absolute executable path"));
        }
        let shim = std::env::var_os("MX_SHIM_DIR")
            .map(PathBuf::from)
            .unwrap_or_default();
        let resolved = launcher::refreshed_harness_path(
            Some(path.as_os_str()), names, &shim, std::env::var_os("PATH").as_deref(),
        ).ok_or_else(|| format!("{variable} points to unavailable executable {}; no replacement {} exists on PATH outside the Multplx shim", path.display(), names.join(" or ")))?;
        return launch_path_word(&resolved);
    }
    if std::env::var_os("MX_SHIM_DIR").is_some() {
        return Err(format!(
            "{variable} is missing while the primary harness shim path is active"
        ));
    }
    Ok(names[0].to_owned())
}

fn write_terminal_launch_script(task_tmp: &Path, launch: &str) -> Result<String, String> {
    let path = task_tmp.join("launch.sh");
    let script = format!("#!/bin/sh\n{launch}\n");
    multplx_core::filesystem::atomic_replace(&path, script.as_bytes(), 0o700)
        .map_err(|error| format!("cannot persist terminal launch command: {error}"))?;
    launch_path_word(&path)
}

// A shell receipt proves input execution only. The same PID must have exec'd
// the requested harness before we report Running; this is not model acceptance.
fn write_verified_launch_script(
    task_tmp: &Path,
    launch: &str,
    identity: &str,
    environment: &str,
    unset_environment: &[&str],
) -> Result<String, String> {
    let receipt = task_tmp.join("launch-started");
    let pending = task_tmp.join("launch-started.pending");
    let mut script = format!(
        "umask 077\nprintf '%s\\n%s\\n' {} \"$$\" > {} && mv {} {} || exit 1\n",
        launch_shell_word(identity),
        launch_path_word(&pending)?,
        launch_path_word(&pending)?,
        launch_path_word(&receipt)?
    );
    if !unset_environment.is_empty() {
        script.push_str(&format!(
            "unset {} || exit 1\n",
            unset_environment
                .iter()
                .map(|name| launch_shell_word(name))
                .collect::<Vec<_>>()
                .join(" ")
        ));
    }
    if !environment.trim().is_empty() {
        script.push_str(&format!("export {environment} || exit 1\n"));
    }
    // The shell already owns this environment. Exec the provider directly so
    // its arguments are not duplicated as arguments to an intermediary env.
    script.push_str(&format!("exec {launch}"));
    write_terminal_launch_script(task_tmp, &script)
}

fn launch_process_started(task_tmp: &Path, identity: &str, harness: &str) -> bool {
    let Ok(bytes) =
        multplx_core::filesystem::read_bounded_regular(task_tmp.join("launch-started"), 16 * 1024)
    else {
        return false;
    };
    let Ok(text) = std::str::from_utf8(&bytes) else {
        return false;
    };
    let mut lines = text.lines();
    if lines.next() != Some(identity) {
        return false;
    }
    let Some(pid) = lines
        .next()
        .and_then(|value| value.parse::<u32>().ok())
        .filter(|pid| *pid > 1)
    else {
        return false;
    };
    if lines.next().is_some() {
        return false;
    }
    let Ok(row) = SystemProcessProbe::default().ancestry_row(pid) else {
        return false;
    };
    let expected = worker_harness_executable(harness);
    harness_process_row_matches(&row, harness, expected.as_deref())
}

fn launch_process_diagnostic(task_tmp: &Path) -> String {
    let pid = fs::read_to_string(task_tmp.join("launch-started"))
        .ok()
        .and_then(|text| text.lines().nth(1)?.parse::<u32>().ok());
    let Some(pid) = pid.filter(|pid| *pid > 1) else {
        return "no launcher PID receipt; the terminal may not have executed the command".into();
    };
    match SystemProcessProbe::default().ancestry_row(pid) {
        Ok(row) => format!(
            "launcher PID {pid} still reports executable {} (the requested harness has not been verified)",
            Path::new(&row.command)
                .file_name()
                .unwrap_or_default()
                .to_string_lossy()
        ),
        Err(_) => format!(
            "launcher PID {pid} could not be observed; inspect the exact pane for an exit or signal"
        ),
    }
}

fn worker_harness_executable(harness: &str) -> Option<PathBuf> {
    let (variable, names) = match harness {
        "codex" => ("MX_REAL_CODEX", &["codex"][..]),
        "claude" => ("MX_REAL_CLAUDE", &["claude"][..]),
        "cursor" => ("MX_REAL_CURSOR_AGENT", &["agent", "cursor-agent"][..]),
        "pi" => ("MX_REAL_PI", &["pi"][..]),
        _ => return None,
    };
    let shim = std::env::var_os("MX_SHIM_DIR")
        .map(PathBuf::from)
        .unwrap_or_default();
    launcher::refreshed_harness_path(
        std::env::var_os(variable).as_deref(),
        names,
        &shim,
        std::env::var_os("PATH").as_deref(),
    )
}

fn harness_executable(harness: &str) -> Option<PathBuf> {
    let (variable, program) = match harness {
        "codex" => ("MX_REAL_CODEX", "codex"),
        "claude" => ("MX_REAL_CLAUDE", "claude"),
        "cursor" => ("MX_REAL_CURSOR_AGENT", "agent"),
        "pi" => ("MX_REAL_PI", "pi"),
        _ => return None,
    };
    std::env::var_os(variable).map(PathBuf::from).or_else(|| {
        std::env::var_os("PATH").and_then(|paths| {
            std::env::split_paths(&paths)
                .map(|directory| directory.join(program))
                .find(|path| path.is_file())
        })
    })
}

fn harness_process_row_matches(
    row: &multplx_core::process::AncestryRow,
    harness: &str,
    expected: Option<&Path>,
) -> bool {
    let matches = |word: &str| {
        let name = Path::new(word)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        match harness {
            "codex" => matches!(name, "codex" | "codex-cli"),
            "claude" => name == "claude",
            "cursor" => matches!(name, "agent" | "cursor-agent"),
            "pi" => name == "pi",
            _ => false,
        }
    };
    matches(&row.command) || {
        let name = Path::new(&row.command)
            .file_name()
            .and_then(|name| name.to_str())
            .unwrap_or("");
        let interpreter =
            matches!(name, "node" | "nodejs") || name.to_ascii_lowercase().starts_with("python");
        let expected = expected.and_then(|path| {
            fs::canonicalize(path)
                .ok()
                .map(|canonical| (path, canonical))
        });
        let mut arguments = row.arguments.split_whitespace();
        let argv0 = arguments.next();
        let script = arguments.find(|word| !word.starts_with('-'));
        let exact_prefix = |path: &Path| {
            let Some(path) = path.to_str() else {
                return false;
            };
            let starts = |text: &str| {
                text.strip_prefix(path)
                    .is_some_and(|tail| tail.is_empty() || tail.starts_with(char::is_whitespace))
            };
            starts(&row.arguments)
                || row
                    .arguments
                    .split_once(' ')
                    .is_some_and(|(_, tail)| starts(tail.trim_start()))
        };
        interpreter
            && (expected.as_ref().is_some_and(|(original, canonical)| {
                exact_prefix(original)
                    || exact_prefix(canonical)
                    || fs::read_link(original).is_ok_and(|target| {
                        let resolved = if target.is_absolute() {
                            target
                        } else {
                            original
                                .parent()
                                .unwrap_or_else(|| Path::new("."))
                                .join(target)
                        };
                        exact_prefix(&resolved)
                    })
            }) || [argv0, script].into_iter().flatten().any(|word| {
                matches(word)
                    || expected.as_ref().is_some_and(|(_, path)| {
                        fs::canonicalize(word).is_ok_and(|actual| actual == *path)
                    })
            }))
    }
}

fn launch_environment(name: &str, value: &str) -> String {
    format!("{name}={}", launch_shell_word(value))
}

type RoutedTaskRoute = Option<(PathBuf, PathBuf)>;

fn routed_task_arguments(
    args: &[OsString],
    task_index: usize,
) -> Result<(Vec<OsString>, RoutedTaskRoute), String> {
    let mut stripped = Vec::with_capacity(args.len());
    let mut authority_state = None;
    let mut index = 0usize;
    while index < args.len() {
        if args[index] == "--authority-state" {
            let state = args
                .get(index + 1)
                .map(PathBuf::from)
                .ok_or("--authority-state requires one absolute path")?;
            if !state.is_absolute() || authority_state.replace(state).is_some() {
                return Err("--authority-state requires one unique absolute path".into());
            }
            index += 2;
        } else {
            stripped.push(args[index].clone());
            index += 1;
        }
    }
    let Some(state) = authority_state else {
        return Ok((stripped, None));
    };
    let task_id = stripped
        .get(task_index)
        .and_then(|value| value.to_str())
        .ok_or("routed command requires a task id")?;
    let (_, initiating_home, _) = active_paths();
    let owner_home = validate_routed_spawn_authority(&state, &initiating_home, task_id)?;
    let state = fs::canonicalize(state)
        .map_err(|error| format!("cannot resolve routed authority state: {error}"))?;
    Ok((stripped, Some((owner_home, state))))
}

fn validate_routed_spawn_authority(
    authority_state: &Path,
    initiating_home: &Path,
    task_id: &str,
) -> Result<PathBuf, String> {
    use multplx_domain::lifecycle::subagent_model::{AssignmentRole, qualified_task_id, read_meta};

    let authority_state = fs::canonicalize(authority_state)
        .map_err(|error| format!("cannot resolve routed authority state: {error}"))?;
    let initiating_home = fs::canonicalize(initiating_home)
        .map_err(|error| format!("cannot resolve initiating coordinator home: {error}"))?;
    let raw = fs::read_to_string(authority_state.join(format!("{task_id}.meta")))
        .map_err(|error| format!("cannot read routed task authority: {error}"))?;
    let task = read_meta(task_id, &raw)?;
    let owner_home = PathBuf::from(
        task.owner_home
            .as_deref()
            .ok_or("task owner home missing")?,
    );
    let owner_state = PathBuf::from(
        task.owner_state
            .as_deref()
            .ok_or("task owner state missing")?,
    );
    if fs::canonicalize(&owner_state).ok().as_deref() != Some(authority_state.as_path()) {
        return Err("routed authority state does not match the canonical task owner".into());
    }
    let route = task
        .owning_coordinator
        .as_deref()
        .ok_or("task has no current owning coordinator route")?;
    if let Some(root_home) = route.strip_prefix("root-home:") {
        if fs::canonicalize(root_home).ok().as_deref() != Some(initiating_home.as_path()) {
            return Err("routed spawn was not issued from the owning root home".into());
        }
    } else {
        let parent_id = task.parent_id.as_deref().ok_or("task parent id missing")?;
        if std::env::var("MX_TASK_ID")
            .ok()
            .is_some_and(|current| current != parent_id)
        {
            return Err("routed spawn caller task does not match the owning coordinator".into());
        }
        let parent_state = PathBuf::from(
            task.parent_state
                .as_deref()
                .ok_or("task parent state missing")?,
        );
        let parent_raw = fs::read_to_string(parent_state.join(format!("{parent_id}.meta")))
            .map_err(|error| format!("cannot read owning coordinator route: {error}"))?;
        let parent = read_meta(parent_id, &parent_raw)?;
        let parent_owner = PathBuf::from(
            parent
                .owner_home
                .as_deref()
                .ok_or("coordinator owner home missing")?,
        );
        let runtime_home = PathBuf::from(
            parent
                .persistent_home
                .as_deref()
                .ok_or("owning coordinator has no private runtime home")?,
        );
        let canonical = qualified_task_id(
            parent_owner
                .to_str()
                .ok_or("coordinator owner home is not UTF-8")?,
            parent_id,
        );
        if parent.role != AssignmentRole::SubOrchestrator
            || canonical != route
            || fs::canonicalize(runtime_home).ok().as_deref() != Some(initiating_home.as_path())
        {
            return Err("routed spawn was not issued from the owning coordinator home".into());
        }
    }
    fs::canonicalize(owner_home).map_err(|error| format!("cannot resolve task owner home: {error}"))
}

fn launch_environment_block(
    home: &str,
    task_id: &str,
    state: &str,
    path: Option<&OsStr>,
) -> Result<String, String> {
    let mut environment = vec![
        launch_environment("MX_HOME", home),
        launch_environment("MX_TASK_ID", task_id),
        launch_environment("MX_REPORT_STATE_OVERRIDE", state),
    ];
    if let Some(path) = path {
        let path = path
            .to_str()
            .ok_or_else(|| "launch PATH is not valid UTF-8".to_owned())?;
        environment.push(launch_environment("PATH", path));
    }
    Ok(environment.join(" "))
}

// Only absolute provider paths are portable across worker and nested homes.
fn provider_directory(key: &str, home: Option<&OsStr>) -> Result<Option<String>, String> {
    let Some(home) = home.filter(|value| !value.is_empty()) else {
        return Ok(None);
    };
    if !Path::new(home).is_absolute() {
        return Err(format!(
            "explicit {key} must be absolute for a managed launch"
        ));
    }
    let home = home
        .to_str()
        .ok_or_else(|| format!("launch {key} is not valid UTF-8"))?;
    Ok(Some(home.into()))
}

fn provider_directories(
    harness: &str,
) -> Result<
    (
        Option<String>,
        multplx_backend::headroom::ProviderDirectories,
    ),
    String,
> {
    let directory = |name: &str| provider_directory(name, std::env::var_os(name).as_deref());
    let codex = directory("CODEX_HOME")?;
    let (codex_home, nested_codex) = if harness == "codex" {
        (codex, None)
    } else {
        (None, codex)
    };
    Ok((
        codex_home,
        multplx_backend::headroom::ProviderDirectories {
            claude: directory("CLAUDE_CONFIG_DIR")?,
            pi: directory("PI_CODING_AGENT_DIR")?,
            nested_codex,
        },
    ))
}

fn private_home_environment(home: &Path, runtime_root: &Path) -> Result<String, String> {
    let mut environment = Vec::with_capacity(5);
    for (name, path) in [
        ("MX_ROOT_OVERRIDE", runtime_root.to_owned()),
        ("MX_STATE_OVERRIDE", home.join("state")),
        ("MX_DATA_OVERRIDE", home.join("data")),
        ("MX_PROJECTS_OVERRIDE", home.join("projects")),
        ("MX_CONFIG_OVERRIDE", home.join("config")),
    ] {
        let value = path
            .to_str()
            .ok_or_else(|| format!("launch path is not valid UTF-8: {}", path.display()))?;
        environment.push(launch_environment(name, value));
    }
    Ok(environment.join(" "))
}

fn print_coordinator_json(
    spec: &multplx_domain::lifecycle::spawn::CoordinatorSpawn,
    prepared: &multplx_domain::lifecycle::spawn::PreparedCoordinator,
    request_id: &str,
    disposition: &str,
    endpoint: Option<&str>,
    binding: Option<&multplx_domain::lifecycle::subagent_model::TaskRecord>,
    error: Option<&str>,
) {
    let value = serde_json::json!({
        "version": 1,
        "status": if error.is_some() { "error" } else { "ok" },
        "disposition": disposition,
        "request_id": request_id,
        "task_id": spec.id,
        "coordinator_id": prepared.domain.coordinator_id,
        "domain_id": prepared.domain.domain_id,
        "home": prepared.home,
        "endpoint": endpoint,
        "parent_id": binding.and_then(|record| record.parent_id.as_deref()),
        "root_id": binding.and_then(|record| record.root_id.as_deref()),
        "attempt_id": binding.and_then(|record| record.attempt.as_ref()).map(|attempt| attempt.id.as_str()),
        "assignment_generation": prepared.domain.assignment_generation,
        "scope_revision": prepared.domain.scope_revision,
        "persistent": spec.persistent,
        "error": error,
    });
    println!(
        "{}",
        serde_json::to_string(&value).expect("coordinator result serializes")
    );
}

fn run_spawn(args: &[OsString]) -> i32 {
    use multplx_backend::facade::{BackendName, KillOutcome, RuntimeBackend, TaskSpec};
    if args.len() == 1 && matches!(args[0].to_str(), Some("--help" | "-h")) {
        println!(
            "Usage: mx spawn <id> <project-path> [--role researcher|implementer|reviewer] [--output report|implementation] [--backend tmux|herdr|cmux] [--harness H] [--model M] [--effort E] [--request-id STABLE_ID] [--resource NAME=UNITS]... [--replace-attempt CURRENT_ID] [--authority-state ABSOLUTE_PATH]\n       mx spawn <id> --persistent --role implementer --output implementation --project PROJECT --base COMMIT [common options]\n       mx spawn <id> --persistent --role researcher|reviewer --output report [common options]\n       mx spawn <id> --sub-orchestrator (--project PROJECT)... --scope TEXT [--persistent] [--json] [common options]\n       mx spawn <id> --sub-orchestrator --idea IDEA --scope TEXT [--persistent] [--json] [common options]\nPersistent workers require a filled brief and a seeded home. Persistent implementation requires one project already referenced in that home and an explicit accepted base; spawn acquires its separate project worktree and binds exact delivery identity. Omission of --persistent remains task-scoped for low-level compatibility. The named coordinator form transactionally provisions a private home and canonical parent/domain binding before endpoint launch. --project is repeatable; --idea starts repository-free research and requires an explicit later project binding before implementation. --persistent makes the domain a standing assignment; private-home ownership is independent. --request-id makes creation repeat-safe for the same frozen identity. --json emits one unambiguous result envelope on stdout. --authority-state resumes a transferred task from its retained canonical owner only after validating the caller's current coordinator route. --resource requests positive root-scoped capacity units. Roles describe assignments and do not restrict delegation. New launches use mx models defaults for worker or researcher. Use --harness to select a provider with clean model and effort, or override either field separately with --model or --effort. Herdr fresh Git tasks share a repository workspace across worktrees and private homes; config/herdr-workspace-layout=home explicitly selects legacy home placement. Repository layout takes precedence over the old presentation-spaces flag for fresh Git tasks. Legacy --scout, --daemon, --mode and --yolo aliases remain bounded readers; yolo never grants merge authority. Existing task identity and accepted brief are preserved; --replace-attempt checks the current identity, isolates its endpoint and creates a new generation."
        );
        return 0;
    }

    if args
        .first()
        .and_then(|value| value.to_str())
        .is_some_and(|value| {
            value
                .split_once('=')
                .is_some_and(|(id, _)| !id.contains('/'))
        })
    {
        let mut pairs = Vec::new();
        let mut shared = Vec::new();
        let mut index = 0_usize;
        while index < args.len() {
            let Some(value) = args[index].to_str() else {
                eprintln!("error: spawn argument is not valid UTF-8");
                return 1;
            };
            if value.starts_with("--") {
                shared.push(args[index].clone());
                if matches!(
                    value,
                    "--harness"
                        | "--model"
                        | "--effort"
                        | "--backend"
                        | "--mode"
                        | "--yolo"
                        | "--role"
                        | "--output"
                        | "--authority-state"
                ) {
                    let Some(next) = args.get(index + 1) else {
                        eprintln!("error: {value} requires a value");
                        return 1;
                    };
                    shared.push(next.clone());
                    index += 1;
                }
            } else if let Some((id, project)) = value.split_once('=') {
                if id.is_empty() || project.is_empty() {
                    eprintln!("error: invalid batch pair '{value}'");
                    return 1;
                }
                pairs.push((OsString::from(id), OsString::from(project)));
            } else {
                eprintln!("batch: batch dispatch expects every argument as id=repo; got '{value}'");
                return 1;
            }
            index += 1;
        }
        if pairs.is_empty() {
            eprintln!("error: invalid spawn request");
            return 1;
        }
        let mut failed = false;
        for (id, project) in pairs {
            let id_text = id.to_string_lossy().into_owned();
            let project_text = project.to_string_lossy().into_owned();
            let mut request = vec![id, project];
            request.extend(shared.iter().cloned());
            let status = run_spawn(&request);
            if status != 0 {
                eprintln!("batch: FAILED to spawn {id_text} ({project_text})");
                failed = true;
            }
        }
        return i32::from(failed);
    }
    let mut parse_args = Vec::new();
    let mut single_checkout_request = None;
    let mut replacement_attempt = None;
    let mut authority_state = None;
    let mut admission_request_id = None;
    let mut additional_resources = std::collections::BTreeMap::new();
    let mut index = 0_usize;
    while index < args.len() {
        let Some(value) = args[index].to_str() else {
            eprintln!("error: spawn argument is not valid UTF-8");
            return 1;
        };
        if value == "--replace-attempt" {
            let Some(attempt) = args.get(index + 1).and_then(|value| value.to_str()) else {
                eprintln!("error: --replace-attempt requires current attempt id");
                return 1;
            };
            replacement_attempt = Some(attempt.to_owned());
            index += 2;
            continue;
        }
        if value == "--authority-state" {
            let Some(state) = args.get(index + 1).map(PathBuf::from) else {
                eprintln!("error: --authority-state requires an absolute canonical state path");
                return 1;
            };
            if !state.is_absolute() || authority_state.replace(state).is_some() {
                eprintln!("error: --authority-state must be one unique absolute path");
                return 1;
            }
            index += 2;
            continue;
        }
        if value == "--request-id" {
            let Some(request_id) = args.get(index + 1).and_then(|value| value.to_str()) else {
                eprintln!("error: --request-id requires a stable request id");
                return 1;
            };
            if multplx_core::identifiers::TaskId::parse(request_id).is_err() {
                eprintln!("error: invalid --request-id");
                return 1;
            }
            if admission_request_id
                .replace(request_id.to_owned())
                .is_some()
            {
                eprintln!("error: duplicate --request-id");
                return 1;
            }
            index += 2;
            continue;
        }
        if value == "--resource" {
            let Some(specification) = args.get(index + 1).and_then(|value| value.to_str()) else {
                eprintln!("error: --resource requires NAME=UNITS");
                return 1;
            };
            let Some((name, units)) = specification.split_once('=') else {
                eprintln!("error: --resource requires NAME=UNITS");
                return 1;
            };
            let valid_name = !name.is_empty()
                && name.len() <= 128
                && name.bytes().all(|byte| {
                    byte.is_ascii_alphanumeric() || matches!(byte, b'.' | b'_' | b'-' | b':')
                })
                && name != "session"
                && !name.starts_with("harness:")
                && !name.starts_with("project:");
            let units = units.parse::<u64>().ok().filter(|units| *units > 0);
            if !valid_name || units.is_none() {
                eprintln!("error: --resource name and positive units are invalid or reserved");
                return 1;
            }
            if additional_resources
                .insert(name.to_owned(), units.expect("checked units"))
                .is_some()
            {
                eprintln!("error: duplicate --resource {name}");
                return 1;
            }
            index += 2;
            continue;
        }
        if value == "--single-checkout" {
            let Some(request) = args.get(index + 1).and_then(|value| value.to_str()) else {
                eprintln!("error: --single-checkout requires a valid request id");
                return 1;
            };
            single_checkout_request = Some(request.to_owned());
            index += 2;
            continue;
        }
        if let Some(request) = value.strip_prefix("--single-checkout=") {
            single_checkout_request = Some(request.to_owned());
        } else {
            parse_args.push(args[index].clone());
        }
        index += 1;
    }
    let (root, home, data) = active_paths();
    let spawn_generation = match launcher::spawn_generation(&runtime_root(&root)) {
        Ok(generation) => generation,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    let logical_home = home.clone();
    let routed_owner_home = match authority_state.as_ref() {
        Some(authority) => {
            let Some(task_id) = parse_args.first().and_then(|value| value.to_str()) else {
                eprintln!("error: routed spawn requires one task id");
                return 1;
            };
            match validate_routed_spawn_authority(authority, &home, task_id) {
                Ok(owner) => Some(owner),
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            }
        }
        None => None,
    };
    let owner_home = routed_owner_home.clone().unwrap_or_else(|| home.clone());
    let source_root = runtime_root(&root);
    let context = multplx_domain::lifecycle::spawn::Context {
        root: fs::canonicalize(&root).unwrap_or(root),
        state: authority_state
            .clone()
            .or_else(|| std::env::var_os("MX_STATE_OVERRIDE").map(PathBuf::from))
            .and_then(|path| fs::canonicalize(&path).ok().or(Some(path)))
            .unwrap_or_else(|| owner_home.join("state")),
        home: fs::canonicalize(&owner_home).unwrap_or(owner_home.clone()),
        data: if routed_owner_home.is_some() || data.as_os_str().is_empty() {
            owner_home.join("data")
        } else {
            fs::canonicalize(&data).unwrap_or(data)
        },
        projects: std::env::var_os("MX_PROJECTS_OVERRIDE")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| owner_home.join("projects")),
    };
    if let Err(error_value) = fs::create_dir_all(&context.state) {
        eprintln!("error: cannot create state directory: {error_value}");
        return 1;
    }
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| logical_home.join("config"));
    let settings = multplx_backend::harness::HarnessConfig::new(config.clone());
    if let Err(error) = settings.validate_aliases() {
        eprintln!("error: {error}");
        return 1;
    }
    if !parse_args.iter().any(|value| value == "--backend") {
        let recorded_backend = if replacement_attempt.is_some() {
            parse_args
                .first()
                .and_then(|id| id.to_str())
                .and_then(|id| {
                    fs::read_to_string(context.state.join(format!("{id}.meta")))
                        .ok()
                        .and_then(|raw| {
                            multplx_domain::lifecycle::subagent_model::read_meta(id, &raw).ok()
                        })
                        .map(|record| record.runtime.provider)
                })
        } else {
            None
        };
        let (backend, notice) = recorded_backend
            .map_or_else(|| resolve_spawn_backend(&config), |backend| (backend, None));
        parse_args.push(OsString::from("--backend"));
        parse_args.push(OsString::from(backend));
        if let Some(notice) = notice {
            eprintln!("{notice}");
        }
    }
    let coordinator_spec = match multplx_domain::lifecycle::spawn::coordinator_spawn(args) {
        Ok(spec) => spec,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    let mut prepared_coordinator = None;
    if let Some(spec) = coordinator_spec.as_ref() {
        let option_value = |name: &str| {
            parse_args.windows(2).find_map(|pair| {
                (pair[0] == name)
                    .then(|| pair[1].to_str().map(str::to_owned))
                    .flatten()
            })
        };
        let backend = option_value("--backend").unwrap_or_else(|| "tmux".into());
        let explicit = option_value("--harness");
        let defaults = if explicit.is_none() {
            match models::worker_defaults(
                &config,
                None,
                &settings,
                "sub-orchestrator",
                true,
                &settings.daemon(multplx_backend::harness::detect()),
            ) {
                Ok(selected) => Some(selected),
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            }
        } else {
            None
        };
        let harness =
            explicit.unwrap_or_else(|| defaults.as_ref().expect("resolved").harness.clone());
        if !matches!(backend.as_str(), "tmux" | "herdr") {
            eprintln!("error: backend={backend} does not support private coordinator homes");
            return 1;
        }
        if !matches!(harness.as_str(), "codex" | "claude" | "pi" | "cursor") {
            eprintln!("error: no launch template for harness '{harness}'");
            return 1;
        }
        let selected_model = option_value("--model")
            .or_else(|| defaults.as_ref().map(|value| value.model.clone()))
            .unwrap_or_else(|| "default".into());
        if let Err(error) = multplx_core::model_selection::validate(&harness, &selected_model) {
            eprintln!("error: {error}");
            return 1;
        }
        let backend_preflight = match backend.as_str() {
            "tmux" => multplx_backend::tmux::TmuxBackend::system()
                .tool_check()
                .and_then(|()| multplx_backend::tmux::TmuxBackend::system().version_check()),
            "herdr" => {
                let mut backend = multplx_backend::herdr::HerdrBackend::new(
                    multplx_backend::command::SystemCommandRunner,
                    std::env::var_os("MX_HERDR_BIN").unwrap_or_else(|| OsString::from("herdr")),
                    std::env::var("HERDR_SESSION").unwrap_or_else(|_| "default".to_owned()),
                    context.home.clone(),
                );
                backend.tool_check().and_then(|()| backend.version_check())
            }
            _ => unreachable!(),
        };
        if let Err(error) = backend_preflight {
            eprintln!("error: coordinator backend preflight failed before home creation: {error}");
            return 1;
        }
        let prepared = match multplx_domain::lifecycle::spawn::provision_coordinator(&context, spec)
        {
            Ok(prepared) => prepared,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
        let mut coordinator_args = vec![
            OsString::from(&spec.id),
            prepared.home.as_os_str().to_owned(),
            OsString::from("--persistent"),
            OsString::from("--role"),
            OsString::from("sub-orchestrator"),
        ];
        // Only forward caller-supplied selections. A synthesized --harness
        // would bypass the frozen provider on coordinator recovery.
        for name in ["--harness", "--backend", "--model", "--effort"] {
            if let Some(value) = option_value(name) {
                coordinator_args.push(OsString::from(name));
                coordinator_args.push(OsString::from(value));
            }
        }
        parse_args = coordinator_args;
        prepared_coordinator = Some(prepared);
    }
    let default_harness = if parse_args
        .iter()
        .any(|value| matches!(value.to_str(), Some("--daemon" | "--persistent")))
    {
        settings.daemon(multplx_backend::harness::detect())
    } else {
        settings.actor(multplx_backend::harness::detect())
    };
    let request = match multplx_domain::lifecycle::spawn::parse(
        &parse_args,
        &context,
        default_harness.as_str(),
    ) {
        Ok(request) => request,
        Err(error_value) => {
            eprintln!("error: {error_value}");
            return 1;
        }
    };
    let mut request = request;
    if let (Some(spec), Some(prepared)) = (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
    {
        request.persistent = spec.persistent;
        request.private_home = true;
        request.domain = Some(prepared.domain.clone());
    }
    // Serialize one task's complete spawn/replacement with ordinary and parent
    // teardown. This task-scoped guard may span Git/backend work; it never
    // blocks independent task IDs as a home-wide lock would. Acquire it before
    // either queued or immediate binding preparation and keep it until return.
    let _task_lifecycle_lock = match multplx_core::locks::DirectoryLock::acquire_wait(
        context.state.join(format!(".teardown.{}.lock", request.id)),
        &SystemProcessProbe::default(),
        Duration::from_secs(5),
    ) {
        Ok(lock) => lock,
        Err(error) => {
            eprintln!("error: cannot acquire task lifecycle lock: {error}");
            return 1;
        }
    };
    match launcher::spawn_generation(&source_root) {
        Ok(current) if current == spawn_generation => {}
        Ok(_) => {
            eprintln!(
                "error: installed runtime generation changed before spawn; rerun spawn with the current runtime"
            );
            return 1;
        }
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    }
    let inherited_queue_request = std::env::var("MX_ADMISSION_REQUEST_ID").ok();
    let queued_request_id = admission_request_id
        .as_deref()
        .or(inherited_queue_request.as_deref())
        .unwrap_or(&request.id)
        .to_owned();
    let queued_paths = match shared_headroom_paths() {
        Ok(paths) => paths,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    let mut loaded_queued_binding = false;
    let queued = match multplx_backend::headroom::queued_request(&queued_paths, &queued_request_id)
    {
        Ok(record) => record,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    if let Some(model) = queued
        .as_ref()
        .and_then(|record| record.canonical_model.as_ref())
    {
        match multplx_domain::lifecycle::subagent_model::read_meta(
            &request.id,
            &format!("schema_version=2\ncanonical_model={model}\n"),
        ) {
            Ok(binding) => {
                loaded_queued_binding = true;
                request.binding = Some(binding);
            }
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    }
    if let Some(expected_domain) = request.domain.as_ref() {
        match multplx_domain::lifecycle::spawn::read_action(&context, &queued_request_id) {
            Ok(Some(action))
                if action.stage == multplx_domain::lifecycle::spawn::LaunchStage::Running =>
            {
                let current =
                    fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
                        .ok()
                        .and_then(|text| {
                            multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &text)
                                .ok()
                        });
                if action.task_id != request.id
                    || action.binding.domain.as_ref() != Some(expected_domain)
                    || current.as_ref().and_then(|record| record.domain.as_ref())
                        != Some(expected_domain)
                    || action.endpoint.is_none()
                {
                    eprintln!(
                        "error: completed coordinator spawn receipt conflicts with current identity"
                    );
                    return 1;
                }
                if let (Some(spec), Some(prepared)) =
                    (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
                    && spec.json
                {
                    print_coordinator_json(
                        spec,
                        prepared,
                        &queued_request_id,
                        "recovered",
                        action.endpoint.as_deref(),
                        Some(&action.binding),
                        None,
                    );
                } else {
                    println!(
                        "spawned {} coordinator={} domain={} home={} parent={} root={} assignment_generation={} scope_revision={} persistent={} window={} recovered=true",
                        request.id,
                        expected_domain.coordinator_id,
                        expected_domain.domain_id,
                        request.home.display(),
                        action.binding.parent_id.as_deref().unwrap_or("unknown"),
                        action.binding.root_id.as_deref().unwrap_or("unknown"),
                        expected_domain.assignment_generation,
                        expected_domain.scope_revision,
                        request.persistent,
                        action.endpoint.as_deref().expect("checked endpoint")
                    );
                }
                return 0;
            }
            Ok(_) => {}
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    }
    if single_checkout_request.is_some() && request.kind != "delivery" {
        eprintln!("error: --single-checkout is supported only for one delivery task");
        return 1;
    }
    let explicit_harness = match models::apply_worker(
        &mut request,
        &config,
        &settings,
        &context.state,
        queued.as_ref(),
        &queued_paths,
        &queued_request_id,
    ) {
        Ok(explicit) => explicit,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    if let Err(error) = provider_directories(&request.harness) {
        eprintln!("error: {error}");
        return 1;
    }
    if !matches!(
        request.harness.as_str(),
        "codex" | "claude" | "pi" | "cursor"
    ) {
        eprintln!(
            "error: no launch template for harness '{}'{}",
            request.harness,
            if request.private_home {
                " (check config/standing-agent-harness or the explicit selection)"
            } else {
                ""
            }
        );
        return 1;
    }
    if let Err(error_value) = multplx_domain::lifecycle::spawn::validate_for_launch(&request) {
        eprintln!("error: {error_value}");
        return 1;
    }
    if !request.private_home
        && (config.join("subagent-dispatch.json").is_file()
            || config.join("actor-dispatch.json").is_file())
        && !explicit_harness
    {
        eprintln!(
            "error: config/subagent-dispatch.json (legacy actor-dispatch.json) is active - pass an explicit harness resolved from the dispatch rules"
        );
        return 1;
    }
    let mut single_checkout_store = None;
    if let Some(request_id) = single_checkout_request.as_deref() {
        let git_value = |arguments: &[&str]| -> Result<String, String> {
            let output = std::process::Command::new("git")
                .arg("-C")
                .arg(&request.project)
                .args(arguments)
                .output()
                .map_err(|error_value| error_value.to_string())?;
            if !output.status.success() {
                return Err(String::from_utf8_lossy(&output.stderr).trim().to_owned());
            }
            String::from_utf8(output.stdout)
                .map(|value| value.trim().to_owned())
                .map_err(|_| "git output is not valid UTF-8".to_owned())
        };
        if !git_value(&["status", "--porcelain=v1", "--untracked-files=all"])
            .is_ok_and(|value| value.is_empty())
        {
            eprintln!(
                "error: single-checkout mode requires a clean checkout so task material remains attributable"
            );
            return 1;
        }
        let base_head = match git_value(&["rev-parse", "HEAD"]) {
            Ok(value) => value,
            Err(error_value) => {
                eprintln!("error: {error_value}");
                return 1;
            }
        };
        let base_branch = match git_value(&["symbolic-ref", "--quiet", "--short", "HEAD"]) {
            Ok(value) => value,
            Err(_) => {
                eprintln!("error: single-checkout mode requires an attached base branch");
                return 1;
            }
        };
        let claim = match multplx_core::locks::DirectoryLock::acquire_wait(
            context.state.join(".single-checkout.acquire"),
            &SystemProcessProbe::default(),
            Duration::from_secs(5),
        ) {
            Ok(claim) => claim,
            Err(error_value) => {
                eprintln!("error: could not serialize single-checkout reservation: {error_value}");
                return 1;
            }
        };
        let Some(project_text) = request.project.to_str() else {
            eprintln!("error: project path is not valid UTF-8");
            return 1;
        };
        let record = context.state.join(format!(
            ".single-checkout-{}.json",
            multplx_domain::maintainer_override::sha256_text(project_text)
        ));
        if record.exists() || fs::symlink_metadata(&record).is_ok() {
            eprintln!("error: checkout already has a single-checkout reservation");
            return 1;
        }
        let binding_value = match authority::single_checkout_binding(&request.id, &request.project)
        {
            Ok(value) => value,
            Err(error_value) => {
                eprintln!("error: {error_value}");
                return 1;
            }
        };
        let field = |name: &str| {
            binding_value
                .get(name)
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
        };
        let binding = multplx_domain::maintainer_override::Binding {
            boundary: field("boundary"),
            task: field("task"),
            project: field("project"),
            operation: field("operation"),
            target: field("target"),
            expected_state_digest: field("expected_state_digest"),
        };
        let store = multplx_domain::maintainer_override::OverrideStore::new(&context.state);
        if let Err(error_value) = store.consume(request_id, &binding) {
            eprintln!("error: {error_value}");
            return 1;
        }
        let record_value = serde_json::json!({
            "version": 1,
            "task_id": request.id,
            "target_identity": request.project,
            "request_id": request_id,
            "base_head": base_head,
            "base_branch": base_branch,
        });
        if let Err(error_value) = multplx_core::filesystem::atomic_replace(
            &record,
            serde_json::to_string(&record_value)
                .unwrap_or_default()
                .as_bytes(),
            0o600,
        ) {
            let _ = store.result(
                request_id,
                false,
                &format!("single-checkout reservation failed: {error_value}"),
            );
            eprintln!("error: {error_value}");
            return 1;
        }
        drop(claim);
        request.single_checkout_override = Some(request_id.to_owned());
        request.single_checkout_record = Some(record);
        request.single_checkout_base_head = Some(base_head);
        request.single_checkout_base_branch = Some(base_branch);
        single_checkout_store = Some(store);
    }
    if let Err(error) = multplx_domain::lifecycle::spawn::prepare_binding(&context, &mut request) {
        if let (Some(spec), Some(prepared)) =
            (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
            && spec.json
        {
            print_coordinator_json(
                spec,
                prepared,
                admission_request_id.as_deref().unwrap_or(&request.id),
                "retained",
                None,
                request.binding.as_ref(),
                Some(&error),
            );
        }
        eprintln!("error: {error}");
        return 1;
    }
    // A completed launch may have lost the process between deleting its intent
    // and deleting its advisory operation receipt. Retire that orphan only from
    // the exact committed action and canonical successor, under the launch lock.
    let retire_completed_operation = (|| -> Result<(), String> {
        let _lock = multplx_core::locks::DirectoryLock::acquire_wait(
            context.state.join(format!(".spawn-{}.lock", request.id)),
            &SystemProcessProbe::default(),
            Duration::from_secs(5),
        )
        .map_err(|error| error.to_string())?;
        let operation_path = context
            .state
            .join(format!(".spawn-{}.operation", request.id));
        if context
            .state
            .join(format!(".spawn-{}.intent", request.id))
            .exists()
            || !operation_path.exists()
        {
            return Ok(());
        }
        let bytes = multplx_core::filesystem::read_bounded_regular(&operation_path, 1024 * 1024)
            .map_err(|error| error.to_string())?;
        let operation: serde_json::Value =
            serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
        let canonical = fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
            .map_err(|error| error.to_string())?;
        let current =
            multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &canonical)?;
        if let Some(queued) = operation.get("queued_binding") {
            let queued: multplx_domain::lifecycle::subagent_model::TaskRecord =
                serde_json::from_value(queued.clone()).map_err(|error| error.to_string())?;
            if queued != current {
                return Err(
                    "completed queue operation conflicts with canonical binding; retained".into(),
                );
            }
            return fs::remove_file(operation_path).map_err(|error| error.to_string());
        }
        // Omitted request IDs are derived from the exact canonical successor,
        // not from the original attempt at the start of the replacement.
        let derived = admission_record(&request, None, &additional_resources)?
            .1
            .request_id;
        let action_id = operation["request_id"].as_str().unwrap_or(&derived);
        let action = multplx_domain::lifecycle::spawn::read_action(&context, action_id)?
            .ok_or("orphan replacement operation has no committed action; retained")?;
        if action.stage != multplx_domain::lifecycle::spawn::LaunchStage::Running
            || action.task_id != request.id
            || action.binding.attempt != current.attempt
            || action.binding.accepted_brief_revision != current.accepted_brief_revision
            || operation["backend"].as_str() != Some(action.backend.as_str())
            || current
                .prior_attempts
                .last()
                .map(|attempt| attempt.id.as_str())
                != operation["expected_attempt"].as_str()
        {
            return Err("orphan replacement operation is not proven completed; retained".into());
        }
        fs::remove_file(operation_path).map_err(|error| error.to_string())
    })();
    if let Err(error) = retire_completed_operation {
        eprintln!("error: {error}");
        return 1;
    }
    // Automatic recovery may restore only the exact original attempt frozen
    // by this owner, never an attempt inferred from ambient process absence.
    let automatic_recovery = (request.private_home
        && std::env::var("MX_SPAWN_RECOVERY").as_deref() == Ok("1"))
        || (request.backend == "herdr"
            && !request.private_home
            && config.join("herdr-presentation-spaces").is_file()
            && multplx_backend::herdr_presentation::journal_path(&context.state, &request.id)
                .exists());
    let replacement_original_attempt = replacement_attempt.clone().or_else(|| {
        if !automatic_recovery {
            return None;
        }
        multplx_core::filesystem::read_bounded_regular(
            context
                .state
                .join(format!(".spawn-{}.operation", request.id)),
            1024 * 1024,
        )
        .ok()
        .and_then(|bytes| serde_json::from_slice::<serde_json::Value>(&bytes).ok())
        .and_then(|operation| operation["expected_attempt"].as_str().map(str::to_owned))
    });
    let replacement_recovery = if let Some(expected) = replacement_original_attempt.as_deref() {
        match multplx_domain::lifecycle::spawn::recover_replacement_intent(
            &context,
            &mut request,
            expected,
        ) {
            Ok(recovered) => recovered,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    } else {
        None
    };
    let replacement_advanced = replacement_recovery == Some(true);
    let inherited_admission_request = std::env::var("MX_ADMISSION_REQUEST_ID").ok();
    let selected_admission_request = admission_request_id
        .as_deref()
        .or(inherited_admission_request.as_deref());
    let (mut admission_paths, mut admission_record) =
        match admission_record(&request, selected_admission_request, &additional_resources) {
            Ok(value) => value,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
    let recovering_daemon = request.private_home
        && std::env::var("MX_SPAWN_RECOVERY").as_deref() == Ok("1")
        && context.state.join(format!("{}.meta", request.id)).is_file();
    // A single-project coordinator's launch cwd is its private home, while its
    // visual project comes from the accepted domain. Multi-project/idea homes
    // remain control workspaces rather than guessing a selected repository.
    let herdr_project_checkout = if request.backend == "herdr" {
        if let Some(domain) = &request.domain {
            if domain.projects.len() == 1 {
                match multplx_domain::project_registry::read_catalog(&context.home) {
                    Ok(catalog) => catalog
                        .projects
                        .iter()
                        .find(|project| project.project_id == domain.projects[0])
                        .and_then(|project| {
                            project.checkouts.iter().find_map(|checkout| {
                                multplx_domain::project_registry::resolve_checkout(
                                    &context.home,
                                    &checkout.checkout_id,
                                )
                                .ok()
                                .map(|binding| binding.canonical_path)
                            })
                        }),
                    Err(error) => {
                        eprintln!("error: {error}");
                        return 1;
                    }
                }
            } else {
                None
            }
        } else if request.private_home && request.project == request.home {
            match multplx_domain::project_registry::read_catalog(&request.home) {
                Ok(catalog) if catalog.projects.len() == 1 => {
                    // Any verified remembered checkout has the same repository identity;
                    // this chooses visual placement, never the task's execution checkout.
                    catalog.projects[0].checkouts.iter().find_map(|checkout| {
                        multplx_domain::project_registry::resolve_checkout(
                            &request.home,
                            &checkout.checkout_id,
                        )
                        .ok()
                        .map(|project| project.canonical_path)
                    })
                }
                Ok(_) => None,
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            }
        } else {
            Some(request.project.clone())
        }
    } else {
        None
    };
    let herdr_repository = if request.backend == "herdr" {
        match multplx_backend::herdr_project::repository_layout(&config).and_then(|grouped| {
            if grouped && let Some(checkout) = &herdr_project_checkout {
                multplx_backend::herdr_project::repository(checkout)
            } else {
                Ok(None)
            }
        }) {
            Ok(value) => value,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    } else {
        None
    };
    let presentation_enabled = request.backend == "herdr"
        && !request.private_home
        && (herdr_repository.is_none()
            || context
                .state
                .join(format!("{}.herdr-presentation", request.id))
                .exists())
        && config.join("herdr-presentation-spaces").is_file();
    let presentation_journal =
        multplx_backend::herdr_presentation::journal_path(&context.state, &request.id);
    let recovering_projection = presentation_enabled
        && (presentation_journal.exists() || fs::symlink_metadata(&presentation_journal).is_ok());
    let starts_new_attempt =
        recovering_daemon || recovering_projection || replacement_attempt.is_some();
    let mut recovered_preallocation = false;
    let mut recovered_failed_action = false;
    if !starts_new_attempt || replacement_advanced {
        let mut prior_action = match multplx_domain::lifecycle::spawn::read_action(
            &context,
            &admission_record.request_id,
        ) {
            Ok(action) => action,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
        // The task lifecycle lock acquired for this run keeps the absence
        // observation and receipt transition exclusive with another launch of
        // the same task.
        if let Some(action) = prior_action.as_ref()
            && matches!(
                action.stage,
                multplx_domain::lifecycle::spawn::LaunchStage::EndpointCreated
                    | multplx_domain::lifecycle::spawn::LaunchStage::MetadataPublished
            )
            && let Some(endpoint) = action.endpoint.as_deref()
            && multplx_backend::facade::observe_endpoint(
                &action.backend,
                endpoint,
                Some(format!("mx-{}", action.task_id)),
                false,
            )
            .is_ok_and(|observation| !observation.exists)
        {
            if let Err(error) =
                multplx_domain::lifecycle::spawn::reconcile_interrupted_action_after_absence(
                    &context,
                    &admission_record.request_id,
                    endpoint,
                    &mut request,
                    "recorded launch endpoint is absent; exact allocation retained for retry",
                )
            {
                eprintln!("error: {error}");
                return 1;
            }
            prior_action = match multplx_domain::lifecycle::spawn::read_action(
                &context,
                &admission_record.request_id,
            ) {
                Ok(action) => action,
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            };
        }
        if replacement_advanced
            && prior_action.as_ref().is_some_and(|action| {
                !matches!(
                    action.stage,
                    multplx_domain::lifecycle::spawn::LaunchStage::Reserved
                        | multplx_domain::lifecycle::spawn::LaunchStage::Failed
                )
            })
        {
            eprintln!(
                "error: replacement launch endpoint or submission is retained; inspect the exact spawn action before retrying"
            );
            return 1;
        }
        if prior_action.as_ref().is_some_and(|action| {
            action.stage == multplx_domain::lifecycle::spawn::LaunchStage::Failed
        }) {
            if let Err(error) = multplx_domain::lifecycle::spawn::recover_failed_action_binding(
                &context,
                &admission_record.request_id,
                &mut request,
            ) {
                eprintln!("error: {error}");
                return 1;
            }
            let binding = request.binding.as_ref().expect("recovered binding");
            let attempt = binding.attempt.as_ref().expect("validated attempt");
            let owner_state = binding
                .owner_state
                .as_deref()
                .expect("validated owner state");
            if let Err(error) = multplx_backend::headroom::admission_retryable(
                &admission_paths,
                &admission_record.request_id,
                &request.id,
                Path::new(owner_state),
                &attempt.id,
                "recorded launch endpoint absence verified; exact allocation retained for retry",
            ) {
                eprintln!("error: dispatch admission reconciliation failed: {error}");
                return 1;
            }
            recovered_failed_action = true;
            (admission_paths, admission_record) = match self::admission_record(
                &request,
                selected_admission_request,
                &additional_resources,
            ) {
                Ok(value) => value,
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            };
        } else if prior_action.is_none() && !replacement_advanced {
            match multplx_domain::lifecycle::spawn::recover_preallocation_intent(
                &context,
                &admission_record.request_id,
                &mut request,
            ) {
                Ok(recovered) => recovered_preallocation = recovered,
                Err(error) => {
                    eprintln!("error: {error}");
                    return 1;
                }
            }
            if recovered_preallocation {
                (admission_paths, admission_record) = match self::admission_record(
                    &request,
                    selected_admission_request,
                    &additional_resources,
                ) {
                    Ok(value) => value,
                    Err(error) => {
                        eprintln!("error: {error}");
                        return 1;
                    }
                };
            }
        }
    }
    let recovering_request = std::env::var("MX_SPAWN_RECOVERY_REQUEST").as_deref()
        == Ok(admission_record.request_id.as_str());
    let resuming_request = recovering_request
        || recovered_preallocation
        || recovered_failed_action
        || replacement_recovery.is_some();
    let retiring_admission = starts_new_attempt.then(|| {
        let original = fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
            .ok()
            .and_then(|raw| {
                multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &raw).ok()
            });
        let binding = original
            .as_ref()
            .unwrap_or_else(|| request.binding.as_ref().expect("prepared binding"));
        (
            binding.task_id.clone(),
            PathBuf::from(binding.owner_state.as_deref().unwrap_or_default()),
            if replacement_advanced {
                request
                    .binding
                    .as_ref()
                    .expect("reserved replacement")
                    .retained_executions
                    .last()
                    .map(|execution| execution.attempt.id.clone())
                    .unwrap_or_default()
            } else {
                binding
                    .attempt
                    .as_ref()
                    .map(|attempt| attempt.id.clone())
                    .unwrap_or_default()
            },
            if replacement_advanced {
                request
                    .binding
                    .as_ref()
                    .expect("reserved replacement")
                    .retained_executions
                    .last()
                    .and_then(|execution| execution.runtime.endpoint.clone())
            } else {
                binding.runtime.endpoint.clone()
            },
        )
    });
    if !starts_new_attempt {
        match start_spawn_admission(
            &admission_paths,
            &admission_record,
            &mut request,
            single_checkout_request.is_some(),
            resuming_request,
        ) {
            Ok(Some(output)) => {
                if let (Some(spec), Some(prepared)) =
                    (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
                    && spec.json
                {
                    let disposition = if output.starts_with("queued:") {
                        "queued"
                    } else {
                        "active"
                    };
                    print_coordinator_json(
                        spec,
                        prepared,
                        &admission_record.request_id,
                        disposition,
                        request
                            .binding
                            .as_ref()
                            .and_then(|record| record.runtime.endpoint.as_deref()),
                        request.binding.as_ref(),
                        None,
                    );
                } else {
                    print!("{output}");
                }
                return 0;
            }
            Ok(None) => {}
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    }
    let lock_path = context.state.join(format!(".spawn-{}.lock", request.id));
    let lock = match multplx_core::locks::DirectoryLock::acquire_wait(
        lock_path,
        &SystemProcessProbe::default(),
        Duration::from_secs(5),
    ) {
        Ok(lock) => lock,
        Err(error_value) => {
            eprintln!("error: cannot acquire spawn lock: {error_value}");
            return 1;
        }
    };
    if context.state.join(format!("{}.meta", request.id)).exists()
        && !recovering_daemon
        && !recovering_projection
        && !resuming_request
        && replacement_attempt.is_none()
    {
        eprintln!("error: metadata for {} already exists", request.id);
        return 1;
    }
    let intent_path = context.state.join(format!(".spawn-{}.intent", request.id));
    let intent = serde_json::to_vec(request.binding.as_ref().expect("prepared binding"))
        .expect("serializable binding");
    let reusing_intent = intent_path.exists();
    if reusing_intent && fs::read(&intent_path).ok().as_deref() != Some(intent.as_slice()) {
        eprintln!("error: interrupted launch intent conflicts with the retry binding");
        return 1;
    }
    if reusing_intent
        && multplx_domain::lifecycle::spawn::read_action(&context, &admission_record.request_id)
            .ok()
            .flatten()
            .is_some_and(|action| {
                matches!(
                    action.stage,
                    multplx_domain::lifecycle::spawn::LaunchStage::Submitted
                        | multplx_domain::lifecycle::spawn::LaunchStage::Running
                )
            })
    {
        eprintln!(
            "error: launch was already submitted; reconcile its retained endpoint before retrying"
        );
        return 1;
    }
    if reusing_intent && !resuming_request {
        eprintln!(
            "error: interrupted launch intent for {}; reconcile the recorded endpoint/allocation before retrying",
            request.id
        );
        return 1;
    }
    if let Some(expected) = &replacement_attempt
        && !replacement_advanced
        && request
            .binding
            .as_ref()
            .and_then(|binding| binding.attempt.as_ref())
            .is_none_or(|attempt| &attempt.id != expected)
    {
        eprintln!("error: stale replacement attempt");
        return 1;
    }
    if let Ok(meta) = fs::read_to_string(context.state.join(format!("{}.meta", request.id))) {
        let current = match multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &meta)
        {
            Ok(record) => record,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
        if request.binding.as_ref().is_none_or(|binding| {
            ((!replacement_advanced && binding.attempt != current.attempt)
                || (replacement_advanced
                    && current.attempt != binding.attempt
                    && current.attempt.as_ref() != binding.prior_attempts.last()))
                || binding.accepted_brief_revision != current.accepted_brief_revision
        }) {
            eprintln!("error: task binding changed before reservation");
            return 1;
        }
    }
    if starts_new_attempt && !replacement_advanced {
        let binding = request.binding.as_ref().expect("prepared binding");
        if binding
            .attempt
            .as_ref()
            .is_none_or(|attempt| attempt.generation.checked_add(1).is_none())
        {
            eprintln!(
                "error: replacement preflight refused exhausted or missing attempt generation before endpoint isolation"
            );
            return 1;
        }
        if let Some(token) = binding.allocation.as_ref() {
            let eligibility = binding
                .project
                .as_ref()
                .ok_or_else(|| "replacement project missing".to_owned())
                .and_then(multplx_domain::lifecycle::worktree::Store::new)
                .and_then(|store| {
                    store.preflight_same_task_handoff(token, &context.home, &request.id)
                });
            if let Err(error) = eligibility {
                eprintln!(
                    "error: replacement preflight refused before endpoint isolation: {error}"
                );
                return 1;
            }
        }
    }
    if starts_new_attempt {
        // Freeze immutable invocation identity independently of owner-advanced fields.
        let operation_path = context
            .state
            .join(format!(".spawn-{}.operation", request.id));
        let operation = serde_json::to_vec(&serde_json::json!({
            "expected_attempt": replacement_original_attempt.as_deref().or_else(|| request.binding.as_ref().and_then(|binding| binding.attempt.as_ref()).map(|attempt| attempt.id.as_str())), "request_id": selected_admission_request,
            "backend":request.backend, "harness":request.harness, "model":request.model,
            "effort":request.effort, "resources":additional_resources,
            "retry_command":format!("mx spawn {}{}", args.iter().map(|arg| launch_shell_word(&arg.to_string_lossy())).collect::<Vec<_>>().join(" "),
                if replacement_attempt.is_none() {
                    let original = replacement_original_attempt.as_deref().or_else(|| request.binding.as_ref().and_then(|binding| binding.attempt.as_ref()).map(|attempt| attempt.id.as_str())).unwrap_or_default();
                    format!(" --replace-attempt {}", launch_shell_word(original))
                } else { String::new() }),

        }))
        .expect("operation identity");
        if operation_path.exists() {
            let same = (|| -> Result<bool, String> {
                let bytes =
                    multplx_core::filesystem::read_bounded_regular(&operation_path, 1024 * 1024)
                        .map_err(|error| error.to_string())?;
                let mut recorded: serde_json::Value =
                    serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
                let mut expected: serde_json::Value =
                    serde_json::from_slice(&operation).map_err(|error| error.to_string())?;
                // Rendering is advisory; immutable semantic invocation fields
                // decide retries, so equivalent option ordering stays valid.
                recorded
                    .as_object_mut()
                    .ok_or("corrupt replacement operation")?
                    .remove("retry_command");
                recorded
                    .as_object_mut()
                    .expect("operation object")
                    .remove("queued_binding");
                expected
                    .as_object_mut()
                    .expect("operation object")
                    .remove("retry_command");
                Ok(recorded == expected)
            })();
            if !same.is_ok_and(|same| same) {
                eprintln!(
                    "error: replacement invocation conflicts with retained operation identity; inspect .spawn-{}.operation",
                    request.id
                );
                return 1;
            }
        } else if let Err(error) =
            multplx_core::filesystem::atomic_replace(operation_path, &operation, 0o600)
        {
            eprintln!("error: cannot reserve replacement operation: {error}");
            return 1;
        }
    }
    if !reusing_intent
        && let Err(error) = multplx_core::filesystem::atomic_replace(&intent_path, &intent, 0o600)
    {
        eprintln!("error: cannot reserve launch identity: {error}");
        return 1;
    }
    drop(lock);
    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-intent") {
        eprintln!("error: injected interruption after durable launch intent");
        return 1;
    }
    if starts_new_attempt && !replacement_advanced {
        // This path starts a new process. Reconcile and stop the former endpoint
        // before assigning a replacement generation to the same persistent home.
        if request
            .binding
            .as_ref()
            .is_some_and(|binding| binding.runtime.endpoint.is_some())
            && let Err(error) = isolate_prior_execution(
                &context.state.join(format!("{}.meta", request.id)),
                recovering_projection,
            )
        {
            eprintln!("error: cannot isolate prior execution: {error}");
            return 1;
        }
        if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-isolation") {
            eprintln!(
                "error: injected interruption after endpoint isolation; launch intent retained"
            );
            return 1;
        }
        if let Some(binding) = &mut request.binding {
            let prior = binding
                .attempt
                .as_ref()
                .expect("validated attempt")
                .id
                .clone();
            if let Ok(raw) = fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
                && let Ok(original) =
                    multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &raw)
            {
                binding.runtime = original.runtime;
            }
            if let Err(error) = binding.replace_attempt(&prior, true) {
                eprintln!("error: {error}");
                return 1;
            }
            binding.runtime.provider = request.backend.clone();
        }
    }
    if starts_new_attempt && !replacement_advanced {
        let _lock = match multplx_core::locks::DirectoryLock::acquire_wait(
            context.state.join(format!(".spawn-{}.lock", request.id)),
            &SystemProcessProbe::default(),
            Duration::from_secs(5),
        ) {
            Ok(lock) => lock,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
        if fs::read(&intent_path).ok().as_deref() != Some(intent.as_slice()) {
            eprintln!("error: launch reservation ownership changed");
            return 1;
        }
        let replacement = serde_json::to_vec(request.binding.as_ref().expect("prepared binding"))
            .expect("serializable binding");
        if let Err(error) =
            multplx_core::filesystem::atomic_replace(&intent_path, &replacement, 0o600)
        {
            eprintln!("error: {error}");
            return 1;
        }
    }
    if starts_new_attempt
        && std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-replacement-intent")
    {
        eprintln!("error: injected interruption after replacement intent; retained");
        return 1;
    }
    if starts_new_attempt {
        if let Some((task_id, owner_state, attempt_id, Some(endpoint))) = retiring_admission
            && let Err(error) = multplx_backend::headroom::admission_release_execution(
                &admission_paths,
                &task_id,
                &owner_state,
                &attempt_id,
                &endpoint,
            )
        {
            eprintln!("error: could not transfer retired admission: {error}");
            return 1;
        }
        (admission_paths, admission_record) = match self::admission_record(
            &request,
            selected_admission_request,
            &additional_resources,
        ) {
            Ok(value) => value,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        };
        match start_spawn_admission(
            &admission_paths,
            &admission_record,
            &mut request,
            single_checkout_request.is_some(),
            false,
        ) {
            Ok(Some(output)) => {
                // Canonical queue publication must succeed before its completion marker.
                // The metadata identity lock fences reports and accepted brief changes.
                let cleanup = (|| -> Result<(), String> {
                    let _lock = multplx_core::locks::DirectoryLock::acquire_wait(
                        context.state.join(format!(".spawn-{}.lock", request.id)),
                        &SystemProcessProbe::default(),
                        Duration::from_secs(5),
                    )
                    .map_err(|error| error.to_string())?;
                    let _identity = multplx_core::locks::DirectoryLock::acquire_wait(
                        context.state.join(format!(".{}.identity.lock", request.id)),
                        &SystemProcessProbe::default(),
                        Duration::from_secs(5),
                    )
                    .map_err(|error| error.to_string())?;
                    let meta_path = context.state.join(format!("{}.meta", request.id));
                    let raw = fs::read_to_string(&meta_path).map_err(|error| error.to_string())?;
                    let binding = request.binding.as_ref().expect("queued binding");
                    let current =
                        multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &raw)?;
                    if (current.attempt != binding.attempt
                        && current.attempt.as_ref() != binding.prior_attempts.last())
                        || current.accepted_brief_revision != binding.accepted_brief_revision
                        || current.accepted_brief_digest != binding.accepted_brief_digest
                    {
                        return Err("queued task identity changed; retained".into());
                    }
                    // A queued successor has no endpoint yet. Do not retain the old
                    // legacy endpoint beside its canonical empty runtime reference.
                    let raw = raw
                        .lines()
                        .filter(|line| !line.starts_with("window="))
                        .map(|line| format!("{line}\n"))
                        .collect::<String>();
                    let updated =
                        multplx_domain::lifecycle::subagent_model::write_meta(&raw, binding)?;
                    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("before-queued-metadata") {
                        return Err(
                            "injected interruption before queued metadata publication".into()
                        );
                    }
                    multplx_core::filesystem::atomic_replace(&meta_path, updated.as_bytes(), 0o600)
                        .map_err(|error| error.to_string())?;
                    let operation = context
                        .state
                        .join(format!(".spawn-{}.operation", request.id));
                    if operation.exists() {
                        let bytes =
                            multplx_core::filesystem::read_bounded_regular(&operation, 1024 * 1024)
                                .map_err(|error| error.to_string())?;
                        let mut receipt: serde_json::Value =
                            serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
                        receipt["queued_binding"] =
                            serde_json::to_value(request.binding.as_ref().expect("queued binding"))
                                .map_err(|error| error.to_string())?;
                        multplx_core::filesystem::atomic_replace(
                            &operation,
                            &serde_json::to_vec(&receipt).map_err(|error| error.to_string())?,
                            0o600,
                        )
                        .map_err(|error| error.to_string())?;
                    }
                    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-queued-marker") {
                        return Err("injected interruption after queued completion marker".into());
                    }
                    fs::remove_file(&intent_path).map_err(|error| error.to_string())?;
                    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-queued-intent") {
                        return Err("injected interruption after queued intent cleanup".into());
                    }
                    if operation.exists() {
                        fs::remove_file(operation).map_err(|error| error.to_string())?;
                    }
                    Ok(())
                })();
                if let Err(error) = cleanup {
                    eprintln!("error: queued launch cleanup retained: {error}");
                    return 1;
                }
                print!("{output}");
                return 0;
            }
            Ok(None) => {}
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    }
    if recovering_projection
        && request.binding.as_ref().is_some_and(|binding| {
            binding
                .retained_executions
                .last()
                .is_some_and(|execution| execution.allocation.is_some())
        })
    {
        let mut backend = multplx_backend::herdr::HerdrBackend::new(
            multplx_backend::command::SystemCommandRunner,
            std::env::var_os("MX_HERDR_BIN").unwrap_or_else(|| OsString::from("herdr")),
            std::env::var("HERDR_SESSION").unwrap_or_else(|_| "default".to_owned()),
            request.home.clone(),
        );
        if let Err(error) =
            multplx_backend::herdr_presentation::quiesce_projection_before_allocation(
                &mut backend,
                &multplx_backend::herdr_presentation::ProjectionSpawnRequest {
                    state: &context.state,
                    task_id: &request.id,
                    home: &request.home,
                    cwd: &request.home,
                    task_label: &format!("mx-{}", request.id),
                    recovering: true,
                },
            )
        {
            eprintln!("error: cannot quiesce prior projection before allocation: {error}");
            return 1;
        }
    }
    if request.private_home
        && !recovering_daemon
        && request
            .binding
            .as_ref()
            .is_none_or(|b| b.home_allocation.is_none())
    {
        if let Some(commit) =
            multplx_domain::lifecycle::fast_forward::primary_head_commit(&context.root)
        {
            let outcome = multplx_domain::lifecycle::fast_forward::fast_forward(
                &request.home,
                &format!("standing agent {}", request.id),
                &multplx_domain::lifecycle::fast_forward::Base::Commit(commit),
                true,
                true,
            );
            if outcome.status == multplx_domain::lifecycle::fast_forward::Status::Skipped {
                let reason = outcome
                    .line
                    .split_once(": skipped: ")
                    .map_or(outcome.line.as_str(), |(_, reason)| reason);
                eprintln!(
                    "warning: standing agent {} sync skipped before launch: {reason}",
                    request.id
                );
            }
        } else {
            eprintln!(
                "warning: standing agent {} sync skipped before launch: primary default-branch commit cannot be resolved",
                request.id
            );
        }
    }
    let _inherit_lock = if request.private_home && !recovering_daemon {
        let inherit_lock = match multplx_domain::inheritance::acquire_inherit_lock(&request.home) {
            Ok(lock) => lock,
            Err(error_value) => {
                eprintln!(
                    "error: could not acquire standing-agent inheritance lock for {}: {error_value}",
                    request.home.display()
                );
                return 1;
            }
        };
        match multplx_domain::inheritance::propagate_daemon(
            &context.home,
            &request.home,
            Some(&config),
            Some(&context.data),
        ) {
            Ok(outcome) => {
                print!("{}", outcome.stdout);
                eprint!("{}", outcome.stderr);
                if outcome.failed {
                    eprintln!(
                        "warning: standing agent {} inheritance failed for {}",
                        request.id,
                        request.home.display()
                    );
                }
            }
            Err(error_value) => eprintln!(
                "warning: standing agent {} inheritance failed for {}: {error_value}",
                request.id,
                request.home.display()
            ),
        }
        Some(inherit_lock)
    } else {
        None
    };
    drop(_inherit_lock);
    let actor_worktree = if request.private_home && request.output != "implementation" {
        request.home.clone()
    } else if request.single_checkout_override.is_some() {
        request.project.clone()
    } else {
        let binding = request.binding.as_mut().expect("prepared binding");
        let acquisition = (|| -> Result<_, String> {
            use multplx_domain::lifecycle::worktree::{Acquire, Store};
            let project = binding
                .project
                .as_ref()
                .ok_or("allocation requires project binding")?;
            let attempt = binding
                .attempt
                .as_ref()
                .ok_or("allocation requires attempt")?;
            let store = Store::new(project)?;
            let queued_replacement = loaded_queued_binding
                && recovering_request
                && binding.retained_executions.last().is_some_and(|execution| {
                    binding.prior_attempts.last() == Some(&execution.attempt)
                        && execution.attempt.generation.checked_add(1) == Some(attempt.generation)
                });
            let previous = if starts_new_attempt || queued_replacement {
                binding
                    .retained_executions
                    .last()
                    .and_then(|execution| execution.allocation.as_ref())
            } else {
                None
            };
            let allocation = if let Some(current) = binding.allocation.as_ref() {
                store.verify_launch_allocation(current, &context.home)?;
                let owned = store.inspect(&current.allocation_id)?;
                if owned.binding != *current
                    || owned.owner_home
                        != multplx_domain::lifecycle::home_seed::resolved(&context.home)
                {
                    return Err("reserved allocation ownership changed; retained".into());
                }
                owned
            } else if let Some(previous) = previous {
                if store.inspect(&previous.allocation_id)?.owner_home
                    != multplx_domain::lifecycle::home_seed::resolved(&context.home)
                {
                    return Err("replacement allocation belongs to another home".into());
                }
                store.rebind_same_task(
                    previous,
                    &context.home,
                    &attempt.id,
                    &request.id,
                    &attempt.id,
                )?
            } else {
                store.acquire(
                    &Acquire {
                        request_id: &attempt.id,
                        owner_home: &context.home,
                        project,
                        task_id: &request.id,
                        attempt_id: &attempt.id,
                        persistent: request.persistent,
                    },
                    None,
                )?
            };
            binding.allocation = Some(allocation.binding.clone());
            let _lock = multplx_core::locks::DirectoryLock::acquire_wait(
                context.state.join(format!(".spawn-{}.lock", request.id)),
                &SystemProcessProbe::default(),
                Duration::from_secs(5),
            )
            .map_err(|e| e.to_string())?;
            let mut reserved: multplx_domain::lifecycle::subagent_model::TaskRecord =
                serde_json::from_slice(&fs::read(&intent_path).map_err(|e| e.to_string())?)
                    .map_err(|e| e.to_string())?;
            reserved.allocation = binding.allocation.clone();
            if reserved != *binding {
                return Err("launch identity changed during allocation; retained".into());
            }
            multplx_core::filesystem::atomic_replace(
                &intent_path,
                &serde_json::to_vec(binding).map_err(|e| e.to_string())?,
                0o600,
            )
            .map_err(|e| e.to_string())?;
            Ok(PathBuf::from(allocation.binding.path))
        })();
        match acquisition {
            Ok(path) => path,
            Err(error) => {
                eprintln!("error: allocation retained for recovery: {error}");
                return 1;
            }
        }
    };
    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-allocation") {
        eprintln!("error: injected interruption after allocation; launch intent retained");
        return 1;
    }
    if (!request.private_home || request.output == "implementation")
        && let Err(error) = verify_launch_worktree(&context, &request, &actor_worktree)
    {
        eprintln!("error: {error}");
        return 1;
    }
    let binding_for_action = request.binding.as_ref().expect("prepared binding").clone();
    let launch_action = match multplx_domain::lifecycle::spawn::reserve_action(
        &context,
        &admission_record.request_id,
        &request,
    ) {
        Ok(action) => action,
        Err(error) => {
            eprintln!("error: {error}");
            return 1;
        }
    };
    if launch_action.stage == multplx_domain::lifecycle::spawn::LaunchStage::Failed {
        if let Err(error) = multplx_domain::lifecycle::spawn::retry_action_after_absence(
            &context,
            &admission_record.request_id,
            &binding_for_action,
            "prior failed endpoint was removed; retrying the same allocation",
        ) {
            eprintln!("error: {error}");
            return 1;
        }
    } else if launch_action.stage != multplx_domain::lifecycle::spawn::LaunchStage::Reserved {
        eprintln!(
            "error: spawn request {} has a recorded endpoint/action at stage {:?}; retained for reconciliation before retry",
            admission_record.request_id, launch_action.stage
        );
        return 1;
    }
    if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-action-reservation") {
        eprintln!("error: injected interruption after action reservation; retained");
        return 1;
    }
    if request.domain.is_some()
        && let Err(error) =
            multplx_domain::lifecycle::spawn::publish_prelaunch_coordinator(&context, &request)
    {
        if let (Some(spec), Some(prepared)) =
            (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
            && spec.json
        {
            print_coordinator_json(
                spec,
                prepared,
                &admission_record.request_id,
                "retained",
                None,
                request.binding.as_ref(),
                Some(&error),
            );
        }
        eprintln!("error: canonical coordinator binding could not be published: {error}");
        return 1;
    }
    if matches!(request.harness.as_str(), "claude" | "pi") {
        eprintln!(
            "{} native project/extension trust may be required at {}; owned runtime is {}. Review provider consent there; endpoint creation alone does not prove assignment acceptance or hook readiness.",
            request.harness,
            actor_worktree.display(),
            source_root.display()
        );
    }
    let mut created_target = None;
    let mut launch_submission_attempted = false;
    let mut herdr_endpoint = None;
    let mut grouped_herdr_label = None;
    let mut projected_endpoint = None;
    let mut presentation_lock = None;
    let herdr_backend = || {
        multplx_backend::herdr::HerdrBackend::new(
            multplx_backend::command::SystemCommandRunner,
            std::env::var_os("MX_HERDR_BIN").unwrap_or_else(|| OsString::from("herdr")),
            std::env::var("HERDR_SESSION").unwrap_or_else(|_| "default".to_owned()),
            request.home.clone(),
        )
    };
    let result: Result<_, String> = (|| {
        let spec = TaskSpec {
            label: format!("mx-{}", request.id),
            working_directory: actor_worktree.clone(),
        };
        let (target, named_endpoint) = match request.backend.as_str() {
            "tmux" => {
                let mut backend = multplx_backend::tmux::TmuxBackend::system();
                let container = backend
                    .container_ensure()
                    .map_err(|error_value| error_value.to_string())?;
                let target = backend
                    .task_create(&container, &spec)
                    .map_err(|error_value| error_value.to_string())?;
                (target, format!("{}:mx-{}", container.as_str(), request.id))
            }
            "herdr" => 'herdr: {
                let mut backend = herdr_backend();
                if let Some(common_dir) = &herdr_repository
                    && !recovering_daemon
                    && !recovering_projection
                {
                    let (workspace, endpoint, lock) = backend
                        .project_task_create(
                            &admission_record.root_home,
                            common_dir,
                            herdr_project_checkout
                                .as_ref()
                                .expect("repository checkout"),
                            &context.home,
                            &spec,
                        )
                        .map_err(|error_value| error_value.to_string())?;
                    presentation_lock = Some(lock);
                    let session = backend.session().to_owned();
                    let named_endpoint = endpoint.target.endpoint().to_owned();
                    grouped_herdr_label = endpoint.target.expected_label().map(str::to_owned);
                    herdr_endpoint = Some((session, workspace, endpoint.tab_id, endpoint.pane_id));
                    projected_endpoint = herdr_endpoint
                        .as_ref()
                        .map(|(session, _, _, pane)| (session.clone(), pane.clone()));
                    break 'herdr (endpoint.target, named_endpoint);
                }
                if presentation_enabled {
                    use multplx_backend::herdr_presentation::{
                        ProjectionSpawnOutcome, ProjectionSpawnRequest, spawn_projection,
                    };
                    let projection = spawn_projection(
                        &mut backend,
                        &ProjectionSpawnRequest {
                            state: &context.state,
                            task_id: &request.id,
                            home: &request.home,
                            cwd: &actor_worktree,
                            task_label: &spec.label,
                            recovering: recovering_projection,
                        },
                    )
                    .map_err(|error_value| error_value.to_string())?;
                    match projection {
                        ProjectionSpawnOutcome::Projected {
                            target,
                            endpoint,
                            lock,
                            warnings,
                        } => {
                            for warning in warnings {
                                eprintln!("warning: {warning}");
                            }
                            presentation_lock = Some(lock);
                            let named_endpoint = target.endpoint().to_owned();
                            herdr_endpoint = Some((
                                endpoint.session,
                                endpoint.workspace_id,
                                endpoint.tab_id,
                                endpoint.pane_id,
                            ));
                            projected_endpoint = herdr_endpoint
                                .as_ref()
                                .map(|(session, _, _, pane)| (session.clone(), pane.clone()));
                            break 'herdr (target, named_endpoint);
                        }
                        ProjectionSpawnOutcome::Flat { warning } => eprintln!("warning: {warning}"),
                    }
                }
                let container = if recovering_daemon {
                    let prior =
                        fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
                            .unwrap_or_default();
                    let session = prior
                        .lines()
                        .rev()
                        .find_map(|line| line.strip_prefix("herdr_session="))
                        .filter(|value| !value.is_empty())
                        .unwrap_or("default");
                    let workspace = prior
                        .lines()
                        .rev()
                        .find_map(|line| line.strip_prefix("herdr_workspace_id="))
                        .ok_or("recovering Herdr standing agent has no recorded workspace")?;
                    multplx_backend::facade::ContainerId::for_backend(
                        BackendName::Herdr,
                        format!("{session}:{workspace}"),
                    )
                    .map_err(|error_value| error_value.to_string())?
                } else {
                    backend
                        .container_ensure()
                        .map_err(|error_value| error_value.to_string())?
                };
                let seeded_tab = backend.seeded_tab_id().map(str::to_owned);
                let prior = fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
                    .unwrap_or_default();
                let prior_field =
                    |key: &str| prior.lines().rev().find_map(|line| line.strip_prefix(key));
                let endpoint = if recovering_daemon
                    && prior_field("herdr_project_workspace=") == Some("1")
                {
                    let session = container
                        .as_str()
                        .split_once(':')
                        .ok_or("missing session")?
                        .0;
                    presentation_lock = Some(
                        multplx_core::locks::DirectoryLock::acquire_wait(
                            backend
                                .presentation_session_lock_path(session)
                                .map_err(|error| error.to_string())?,
                            &SystemProcessProbe::default(),
                            Duration::from_secs(15),
                        )
                        .map_err(|error| error.to_string())?,
                    );
                    let label = prior_field("herdr_task_label=")
                        .ok_or("grouped recovery has no exact label")?;
                    grouped_herdr_label = Some(label.to_owned());
                    backend.create_task_recover_owned(
                        &container,
                        &TaskSpec {
                            label: label.to_owned(),
                            working_directory: spec.working_directory.clone(),
                        },
                        prior_field("herdr_tab_id=").ok_or("grouped recovery has no exact tab")?,
                        prior_field("herdr_pane_id=")
                            .ok_or("grouped recovery has no exact pane")?,
                    )
                } else {
                    backend.create_task_full(&container, &spec, seeded_tab.as_deref())
                }
                .map_err(|error_value| error_value.to_string())?;
                let named_endpoint = endpoint.target.endpoint().to_owned();
                let (session, workspace) = container
                    .as_str()
                    .split_once(':')
                    .ok_or("Herdr container is missing its session scope")?;
                herdr_endpoint = Some((
                    session.to_owned(),
                    workspace.to_owned(),
                    endpoint.tab_id,
                    endpoint.pane_id,
                ));
                if grouped_herdr_label.is_some() {
                    projected_endpoint = herdr_endpoint
                        .as_ref()
                        .map(|(session, _, _, pane)| (session.clone(), pane.clone()));
                }
                (endpoint.target, named_endpoint)
            }
            "cmux" => {
                let mut backend = multplx_backend::cmux::CmuxBackend::system();
                let container = backend
                    .container_ensure()
                    .map_err(|error_value| error_value.to_string())?;
                let target = backend
                    .task_create(&container, &spec)
                    .map_err(|error_value| error_value.to_string())?;
                let endpoint = target.endpoint().to_owned();
                (target, endpoint)
            }
            _ => unreachable!(),
        };
        created_target = Some(target.clone());
        multplx_domain::lifecycle::spawn::advance_action(
            &context,
            &admission_record.request_id,
            &binding_for_action,
            multplx_domain::lifecycle::spawn::LaunchStage::EndpointCreated,
            Some(&actor_worktree),
            Some(&named_endpoint),
            None,
        )?;
        if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-endpoint") {
            return Err("injected failure after endpoint before metadata".into());
        }
        multplx_domain::lifecycle::spawn::publish_meta_for_worktree(
            &context,
            &request,
            &named_endpoint,
            &actor_worktree,
        )?;
        multplx_domain::lifecycle::spawn::advance_action(
            &context,
            &admission_record.request_id,
            &binding_for_action,
            multplx_domain::lifecycle::spawn::LaunchStage::MetadataPublished,
            Some(&actor_worktree),
            Some(&named_endpoint),
            None,
        )?;
        if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-metadata") {
            return Err("injected failure after canonical metadata commit".into());
        }
        if let Some((session, workspace, tab, pane)) = herdr_endpoint.as_ref() {
            let meta_path = context.state.join(format!("{}.meta", request.id));
            let mut meta = fs::read_to_string(&meta_path)
                .map_err(|error_value| format!("cannot read published metadata: {error_value}"))?;
            meta.push_str(&format!(
                "herdr_session={session}\nherdr_workspace_id={workspace}\nherdr_tab_id={tab}\nherdr_pane_id={pane}\n"
            ));
            if let Some(label) = &grouped_herdr_label {
                meta.push_str(&format!(
                    "herdr_project_workspace=1\nherdr_task_label={label}\n"
                ));
            }
            multplx_core::filesystem::atomic_replace(&meta_path, meta.as_bytes(), 0o600)
                .map_err(|error_value| error_value.to_string())?;
        }
        let brief = if request.private_home {
            request.home.join("data/charter.md")
        } else {
            context.data.join(&request.id).join("brief.md")
        };
        let brief = request
            .binding
            .as_ref()
            .and_then(|binding| binding.accepted_brief_path.as_ref())
            .map(PathBuf::from)
            .unwrap_or(brief);
        let report_server = source_root.join("bin/mx-report-mcp");
        let native_observer = source_root.join("bin/mx-native-observe.sh");
        let native_observer_word = launch_path_word(&native_observer)?;
        let merge_guard = source_root.join("bin/mx-subagent-pretool-check.sh");
        let merge_guard_word = launch_path_word(&merge_guard)?;
        let attempt = request
            .binding
            .as_ref()
            .and_then(|binding| binding.attempt.as_ref())
            .ok_or("launch attempt was not bound")?;
        let task_tmp = multplx_domain::lifecycle::spawn::task_temp_path(&context, &request)?;
        fs::create_dir_all(task_tmp.join("gotmp"))
            .map_err(|error_value| error_value.to_string())?;
        let pi_worker_extension = context.state.join(format!("{}.pi-ext.ts", request.id));
        if request.harness == "pi" && !request.private_home {
            let marker = context.state.join(format!("{}.turn-ended", request.id));
            let marker = serde_json::to_string(&marker).map_err(|error| error.to_string())?;
            let extension = format!(
                "import {{ execFile }} from \"node:child_process\";\n\
                 export default function (pi) {{\n\
                   pi.on(\"turn_end\", () => {{ execFile(\"touch\", [{marker}]); }});\n\
                 }}\n"
            );
            multplx_core::filesystem::atomic_replace(
                &pi_worker_extension,
                extension.as_bytes(),
                0o600,
            )
            .map_err(|error| error.to_string())?;
        }
        let cursor_plugin = task_tmp.join("cursor-turnend-plugin");
        if request.harness == "cursor" {
            fs::create_dir_all(cursor_plugin.join(".cursor-plugin"))
                .and_then(|()| fs::create_dir_all(cursor_plugin.join("hooks")))
                .map_err(|error_value| error_value.to_string())?;
            multplx_core::filesystem::atomic_replace(
                cursor_plugin.join(".cursor-plugin/plugin.json"),
                serde_json::to_string(&serde_json::json!({
                    "name": format!("multplx-turnend-{}", request.id),
                    "version": "1.0.0",
                    "description": "Private Multplx sub-agent turn-end signal.",
                    "hooks": "./hooks/hooks.json"
                }))
                .map_err(|error_value| error_value.to_string())?
                .as_bytes(),
                0o600,
            )
            .map_err(|error_value| error_value.to_string())?;
            let activity = serde_json::json!({
                "command": r#""${CURSOR_PLUGIN_ROOT}/hooks/observe.sh" activity"#,
                "failClosed": false
            });
            let hooks = serde_json::json!({"version":1, "hooks":{
                "sessionStart":[{"command":r#""${CURSOR_PLUGIN_ROOT}/hooks/observe.sh" reconcile"#, "failClosed":false}],
                "preToolUse":[{"command":r#""${CURSOR_PLUGIN_ROOT}/hooks/merge-guard.sh""#, "failClosed":true}, activity],
                "subagentStart":[{"command":r#""${CURSOR_PLUGIN_ROOT}/hooks/observe.sh" start"#, "failClosed":false}],
                "beforeSubmitPrompt":[activity],
                "afterAgentResponse":[activity],
                "postToolUse":[activity],
                "postToolUseFailure":[activity],
                "stop":[{"command":r#""${CURSOR_PLUGIN_ROOT}/hooks/stop.sh""#, "loop_limit":1}, activity]
            }});
            multplx_core::filesystem::atomic_replace(
                cursor_plugin.join("hooks/hooks.json"),
                &serde_json::to_vec(&hooks).map_err(|error| error.to_string())?,
                0o600,
            )
            .map_err(|error_value| error_value.to_string())?;
            let stop = format!(
                "#!/usr/bin/env bash\nset -eu\ncat >/dev/null\ntouch {}\nprintf '%s\\n' '{{}}'\n",
                launch_path_word(&context.state.join(format!("{}.turn-ended", request.id)))?
            );
            multplx_core::filesystem::atomic_replace(
                cursor_plugin.join("hooks/stop.sh"),
                stop.as_bytes(),
                0o700,
            )
            .map_err(|error_value| error_value.to_string())?;
            let observe = "#!/usr/bin/env bash\nset -u\nevent=${1:-}\ncase \"$event\" in start|reconcile|activity) ;; *) cat >/dev/null; exit 0 ;; esac\n\"$MX_RUST_SOURCE_ROOT/bin/mx-native-observe.sh\" --provider cursor --event \"$event\" || true\n";
            multplx_core::filesystem::atomic_replace(
                cursor_plugin.join("hooks/observe.sh"),
                observe.as_bytes(),
                0o700,
            )
            .map_err(|error_value| error_value.to_string())?;
            let guard = "#!/usr/bin/env bash\nset -eu\ncd -- \"$CURSOR_PROJECT_DIR\"\nexec \"$MX_RUST_SOURCE_ROOT/bin/mx-subagent-pretool-check.sh\" --cursor\n";
            multplx_core::filesystem::atomic_replace(
                cursor_plugin.join("hooks/merge-guard.sh"),
                guard.as_bytes(),
                0o700,
            )
            .map_err(|error_value| error_value.to_string())?;
        }
        let (skill_projects, origin) = if request.private_home && request.output != "implementation"
        {
            // A private catalog can outlive a domain revision. Only expose
            // projects still bound to this coordinator or standing worker.
            let binding = request.binding.as_ref();
            let domain = binding
                .and_then(|b| b.domain.as_ref())
                .map(|d| d.projects.as_slice());
            let projects = match (domain, binding.and_then(|b| b.project.as_ref())) {
                (None, Some(project)) => vec![project.canonical_path.clone()],
                (scope, _) => skills::registered(&request.home, scope)?,
            };
            (projects, None)
        } else if let Some(project) = request.binding.as_ref().and_then(|b| b.project.as_ref()) {
            (
                vec![actor_worktree.clone()],
                Some(project.canonical_path.clone()),
            )
        } else {
            (Vec::new(), None)
        };
        let skill_scope =
            serde_json::to_string(&(&skill_projects, &origin)).map_err(|e| e.to_string())?;
        let projection = multplx_core::skills::Catalog::scoped(
            &source_root,
            &admission_record.root_home,
            &skill_projects,
            origin,
        )?
        .project(&request.harness, &actor_worktree, Some(&task_tmp))?;
        let claude_observer_settings = task_tmp.join("native-observer-claude.json");
        if request.harness == "claude" {
            let command = |event: &str| {
                format!(
                    "{} --provider claude --event {} || true",
                    native_observer_word, event
                )
            };
            let mut settings = serde_json::json!({"hooks":{
                "SessionStart":[{"matcher":"startup|resume|clear","hooks":[{"type":"command","command":command("reconcile"),"timeout":5}]}],
                "PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":format!("{merge_guard_word} --claude"),"timeout":10}]}],
                "SubagentStart":[{"matcher":".*","hooks":[{"type":"command","command":command("start"),"async":true,"timeout":5}]}],
                "SubagentStop":[{"matcher":".*","hooks":[{"type":"command","command":command("result"),"async":true,"timeout":5}]}]
            }});
            if !projection.claude_overrides.is_empty() {
                settings["skillOverrides"] = serde_json::json!(projection.claude_overrides);
            }
            multplx_core::filesystem::atomic_replace(
                &claude_observer_settings,
                serde_json::to_string(&settings)
                    .map_err(|error_value| error_value.to_string())?
                    .as_bytes(),
                0o600,
            )
            .map_err(|error_value| error_value.to_string())?;
        }
        let mcp_config = task_tmp.join("report-mcp.json");
        let report_home = if request.private_home {
            request.home.clone()
        } else {
            logical_home.clone()
        };
        let runtime_binary = worker_runtime_binary()?;
        let mcp_json = serde_json::json!({"mcpServers":{"multplx_status":{"type":"stdio","command":report_server,"args":[],"env":{"MX_TASK_ID":request.id,"MX_HOME":report_home,"MX_REPORT_STATE_OVERRIDE":context.state,"MX_ATTEMPT_ID":attempt.id,"MX_ATTEMPT_GENERATION":attempt.generation.to_string(),"MX_BRIEF_REVISION":attempt.brief_revision.to_string(),"MX_RUST_SOURCE_ROOT":source_root,"MX_RUST_BIN":&runtime_binary,"MX_LAUNCH_BIN_PATH":&runtime_binary,"MX_MULTICALL_EXPLICIT":"1"}}}});
        multplx_core::filesystem::atomic_replace(
            &mcp_config,
            serde_json::to_string(&mcp_json)
                .map_err(|error_value| error_value.to_string())?
                .as_bytes(),
            0o600,
        )
        .map_err(|error_value| error_value.to_string())?;
        let path_text = |path: &Path| {
            path.to_str()
                .map(str::to_owned)
                .ok_or_else(|| format!("launch path is not valid UTF-8: {}", path.display()))
        };
        let report_server_text = path_text(&report_server)?;
        let report_home_text = path_text(&report_home)?;
        let state_text = path_text(&context.state)?;
        let home_text = path_text(&request.home)?;
        let root_home_text = path_text(&admission_record.root_home)?;
        let runtime_binary_word = launch_path_word(&runtime_binary)?;
        let harness_word = worker_harness_word(&request.harness)?;
        let worker_bridge_environment = [
            "MX_SHIM_DIR",
            "MX_REAL_CLAUDE",
            "MX_REAL_CODEX",
            "MX_REAL_CURSOR_AGENT",
            "MX_REAL_PI",
        ]
        .into_iter()
        .filter_map(|name| {
            std::env::var(name)
                .ok()
                .filter(|value| !value.is_empty())
                .map(|value| launch_environment(name, &value))
        })
        .collect::<Vec<_>>()
        .join(" ");
        // Keep the accepted brief untouched and deliver runtime metadata in
        // the same positional argument, never as a second queued message.
        let mut brief_command = projection
            .arguments
            .iter()
            .map(|argument| format!("{} ", launch_shell_word(argument)))
            .collect::<String>();
        brief_command.push_str(&format!(
            "\"$(MX_MULTICALL_EXPLICIT=1 {runtime_binary_word} operational-input encode launch-brief < {})\"",
            launch_path_word(&brief)?
        ));
        if !projection.context.is_empty() {
            brief_command.push_str(&launch_shell_word(&projection.context));
        }
        let launch_path = std::env::var_os("PATH");
        let mut common_environment = format!(
            "{} {} {} {} {} {} {} {} {} {} {}",
            launch_environment_block(&home_text, &request.id, &state_text, launch_path.as_deref())?,
            launch_environment("MX_ATTEMPT_ID", &attempt.id),
            launch_environment("MX_ATTEMPT_GENERATION", &attempt.generation.to_string()),
            launch_environment("MX_BRIEF_REVISION", &attempt.brief_revision.to_string()),
            launch_environment("MX_ROOT_HOME", &root_home_text),
            launch_environment("MX_CURRENT_ADMISSION_ID", &admission_record.request_id),
            launch_environment("MX_RUST_SOURCE_ROOT", &path_text(&source_root)?),
            launch_environment("MX_RUST_BIN", &path_text(&runtime_binary)?),
            launch_environment("MX_LAUNCH_BIN_PATH", &path_text(&runtime_binary)?),
            launch_environment("MX_MULTICALL_EXPLICIT", "1"),
            worker_bridge_environment
        );
        common_environment.push(' ');
        common_environment.push_str(&launch_environment("MX_SKILL_SCOPE", &skill_scope));
        if request.private_home {
            common_environment.push(' ');
            common_environment.push_str(&private_home_environment(&request.home, &source_root)?);
        }
        let model = if request.model == "default" {
            String::new()
        } else {
            format!("--model {} ", launch_shell_word(&request.model))
        };
        let effort = if request.effort == "default" {
            String::new()
        } else {
            format!("--effort {} ", launch_shell_word(&request.effort))
        };
        let codex_effort = if request.effort == "default" || request.effort == "max" {
            String::new()
        } else {
            let value = format!(
                "model_reasoning_effort={}",
                serde_json::to_string(&request.effort)
                    .map_err(|error_value| error_value.to_string())?
            );
            format!("-c {} ", launch_shell_word(&value))
        };
        let codex_mcp_value = format!(
            "mcp_servers.multplx_status={{command={},args=[],env={{MX_TASK_ID={},MX_HOME={},MX_REPORT_STATE_OVERRIDE={},MX_ATTEMPT_ID={},MX_ATTEMPT_GENERATION={},MX_BRIEF_REVISION={},MX_RUST_SOURCE_ROOT={},MX_RUST_BIN={},MX_LAUNCH_BIN_PATH={},MX_MULTICALL_EXPLICIT=\"1\"}}}}",
            serde_json::to_string(&report_server_text)
                .map_err(|error_value| error_value.to_string())?,
            serde_json::to_string(&request.id).map_err(|error_value| error_value.to_string())?,
            serde_json::to_string(&report_home_text)
                .map_err(|error_value| error_value.to_string())?,
            serde_json::to_string(&state_text).map_err(|error_value| error_value.to_string())?,
            serde_json::to_string(&attempt.id).map_err(|error| error.to_string())?,
            serde_json::to_string(&attempt.generation.to_string())
                .map_err(|error| error.to_string())?,
            serde_json::to_string(&attempt.brief_revision.to_string())
                .map_err(|error| error.to_string())?,
            serde_json::to_string(&path_text(&source_root)?).map_err(|error| error.to_string())?,
            serde_json::to_string(&path_text(&runtime_binary)?)
                .map_err(|error| error.to_string())?,
            serde_json::to_string(&path_text(&runtime_binary)?)
                .map_err(|error| error.to_string())?
        );
        let codex_mcp = format!("-c {} ", launch_shell_word(&codex_mcp_value));
        let codex_native_hooks = if request.harness == "codex" {
            multplx_core::codex_hooks::arguments(&source_root, &runtime_binary)?
                .iter()
                .map(|argument| {
                    argument
                        .to_str()
                        .map(launch_shell_word)
                        .ok_or("Codex hook argument is not UTF-8")
                })
                .collect::<Result<Vec<_>, _>>()?
                .join(" ")
                + " "
        } else {
            String::new()
        };
        // A reused terminal server can carry stale paths for any provider.
        // Rebuild the allowlisted directory context from this admission.
        for (name, path) in admission_record
            .directories
            .entries(admission_record.codex_home.as_deref())
        {
            if let Some(path) = path {
                common_environment.push(' ');
                common_environment.push_str(&launch_environment(name, path));
            }
        }
        let environment = match request.harness.as_str() {
            "codex" => {
                format!("{common_environment} MX_CODEX_IDLE_CLI=1 MX_CODEX_SHARED_WORKER_HOOKS=1")
            }
            "claude" => format!("{common_environment} CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=false"),
            _ => common_environment,
        };
        let unset_environment: &[&str] = &[
            "CLAUDE_CONFIG_DIR",
            "PI_CODING_AGENT_DIR",
            "CODEX_HOME",
            "CODEX_THREAD_ID",
            "CODEX_SESSION_ID",
        ];
        let launch = match request.harness.as_str() {
            "codex" => format!(
                "{harness_word} {codex_mcp}{codex_native_hooks}{model}{codex_effort}--dangerously-bypass-approvals-and-sandbox {brief_command}"
            ),
            "claude" => format!(
                "{harness_word} --dangerously-skip-permissions --mcp-config {} --settings {} {model}{effort}{brief_command}",
                launch_path_word(&mcp_config)?,
                launch_path_word(&claude_observer_settings)?
            ),
            "pi" => format!(
                "{harness_word} {model}{}{}-e {} -e {} {brief_command}",
                if request.effort != "default" {
                    format!("--thinking {} ", launch_shell_word(&request.effort))
                } else {
                    String::new()
                },
                if request.private_home {
                    format!(
                        "-e {} -e {} ",
                        launch_path_word(
                            &request
                                .home
                                .join(".pi/extensions/mx-primary-turnend-guard.ts")
                        )?,
                        launch_path_word(
                            &request.home.join(".pi/extensions/mx-primary-pi-watch.ts")
                        )?
                    )
                } else {
                    format!("-e {} ", launch_path_word(&pi_worker_extension)?)
                },
                launch_path_word(
                    &source_root.join(".pi/extensions/mx-native-delegation-observe.ts")
                )?,
                launch_path_word(&source_root.join(".pi/extensions/mx-remote-merge-guard.ts"))?
            ),
            "cursor" => {
                let cursor_model = if request.model == "default" {
                    String::new()
                } else if request.effort == "default" || request.model.contains('[') {
                    format!("--model {} ", launch_shell_word(&request.model))
                } else {
                    format!(
                        "--model {} ",
                        launch_shell_word(&format!("{}[effort={}]", request.model, request.effort))
                    )
                };
                format!(
                    "{harness_word} --sandbox enabled --trust --plugin-dir {} {cursor_model}{brief_command}",
                    launch_path_word(&cursor_plugin)?
                )
            }
            other => return Err(format!("unknown harness '{other}'")),
        };
        let launch_identity = serde_json::to_string(&serde_json::json!({
            "task": request.id, "attempt": attempt, "endpoint": named_endpoint,
            "brief_revision": request.binding.as_ref().and_then(|binding| binding.accepted_brief_revision),
            "nonce": multplx_domain::maintainer_override::sha256_text(&format!("{}:{}:{:?}", std::process::id(), named_endpoint, std::time::SystemTime::now()))
        })).map_err(|error| error.to_string())?;
        let short_launch = write_verified_launch_script(
            &task_tmp,
            &launch,
            &launch_identity,
            &environment,
            unset_environment,
        )?;
        multplx_domain::lifecycle::spawn::advance_action(
            &context,
            &admission_record.request_id,
            &binding_for_action,
            multplx_domain::lifecycle::spawn::LaunchStage::Submitted,
            Some(&actor_worktree),
            Some(&named_endpoint),
            None,
        )?;
        launch_submission_attempted = true;
        if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-submission-intent") {
            return Err(
                "injected interruption after submission intent; execution uncertain".into(),
            );
        }
        match target.backend() {
            BackendName::Tmux => {
                let mut backend = multplx_backend::tmux::TmuxBackend::system();
                backend
                    .send_literal(&target, &short_launch)
                    .and_then(|()| backend.send_key(&target, "Enter"))
            }
            BackendName::Herdr => {
                let mut backend = herdr_backend();
                backend
                    .send_literal(&target, &short_launch)
                    .and_then(|()| backend.send_key(&target, "Enter"))
            }
            BackendName::Cmux => {
                let mut backend = multplx_backend::cmux::CmuxBackend::system();
                backend
                    .send_literal(&target, &short_launch)
                    .and_then(|()| backend.send_key(&target, "Enter"))
            }
        }
        .map_err(|error_value| error_value.to_string())?;
        if std::env::var("MX_SPAWN_FAULT").as_deref() == Ok("after-submission") {
            return Err("injected interruption after submission; execution uncertain".into());
        }
        for _ in 0..2 {
            std::thread::sleep(Duration::from_millis(150));
            match target.backend() {
                BackendName::Tmux => {
                    multplx_backend::tmux::TmuxBackend::system().target_ready(&target)
                }
                BackendName::Herdr => herdr_backend().target_ready(&target),
                BackendName::Cmux => {
                    multplx_backend::cmux::CmuxBackend::system().target_ready(&target)
                }
            }
            .map_err(|error_value| {
                format!(
                    "launch endpoint {} did not survive command submission: {error_value}",
                    target.endpoint()
                )
            })?;
        }
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while !launch_process_started(&task_tmp, &launch_identity, &request.harness) {
            if std::time::Instant::now() >= deadline {
                let diagnostic = launch_process_diagnostic(&task_tmp);
                return Err(format!(
                    "harness process startup is unverified after submission: {diagnostic}; retain endpoint and launch intent, inspect before retry (shell receipt is not model acceptance)"
                ));
            }
            std::thread::sleep(Duration::from_millis(100));
        }
        if let Err(error) =
            workspace_message::record_launch_process(&task_tmp, &launch_identity, &request.harness)
        {
            eprintln!("warning: direct workspace messaging could not bind this launch: {error}");
        }
        {
            let _identity_lock = multplx_core::locks::DirectoryLock::acquire_wait(
                context.state.join(format!(".{}.identity.lock", request.id)),
                &SystemProcessProbe::default(),
                Duration::from_secs(5),
            )
            .map_err(|error| error.to_string())?;
            let meta_path = context.state.join(format!("{}.meta", request.id));
            let meta = fs::read_to_string(&meta_path).map_err(|error| error.to_string())?;
            let mut record =
                multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &meta)?;
            if request.binding.as_ref().is_none_or(|binding| {
                binding.attempt != record.attempt
                    || binding.accepted_brief_revision != record.accepted_brief_revision
            }) {
                return Err("task binding changed during launch; retain current owner".into());
            }
            record.schedule.state = multplx_domain::lifecycle::subagent_model::WorkState::Running;
            record.schedule.waiting_condition = None;
            let meta = multplx_domain::lifecycle::subagent_model::write_meta(&meta, &record)?;
            multplx_core::filesystem::atomic_replace(&meta_path, meta.as_bytes(), 0o600)
                .map_err(|error| error.to_string())?;
        }
        multplx_domain::lifecycle::spawn::advance_action(
            &context,
            &admission_record.request_id,
            &binding_for_action,
            multplx_domain::lifecycle::spawn::LaunchStage::Running,
            Some(&actor_worktree),
            Some(&named_endpoint),
            None,
        )?;
        let task = multplx_core::identifiers::TaskId::parse(&request.id)
            .map_err(|error_value| error_value.to_string())?;
        let timestamp = {
            let now = time::OffsetDateTime::now_utc();
            format!(
                "{:04}-{:02}-{:02}T{:02}:{:02}:{:02}Z",
                now.year(),
                u8::from(now.month()),
                now.day(),
                now.hour(),
                now.minute(),
                now.second()
            )
        };
        let detail = serde_json::json!({
            "kind": request.kind,
            "backend": request.backend,
            "worktree": actor_worktree,
            "branch": request.single_checkout_base_branch.as_deref().unwrap_or("")
        });
        if let Some(warning) = multplx_core::journal::JournalWriter::new(&context.state).try_emit(
            &task,
            multplx_core::journal::JournalEvent::TaskSpawned,
            &detail,
            "mx-spawn",
            &timestamp,
        ) {
            eprintln!("{warning}");
        }
        if request.private_home
            && !multplx_domain::inheritance::discard_pending(
                &request.home,
                Some(&request.id),
                Some(&context.home),
            )
        {
            if multplx_domain::inheritance::quarantine_pending(
                &request.home,
                Some(&request.id),
                Some(&context.home),
            ) {
                eprintln!(
                    "CONFIG_REREAD: standing agent {}: quarantined pre-relaunch generations after cleanup failure",
                    request.id
                );
            } else {
                eprintln!(
                    "CONFIG_REREAD: standing agent {}: cleanup failed; pre-relaunch generations were force-cleared where possible",
                    request.id
                );
            }
        }
        let _intent_lock = multplx_core::locks::DirectoryLock::acquire_wait(
            context.state.join(format!(".spawn-{}.lock", request.id)),
            &SystemProcessProbe::default(),
            Duration::from_secs(5),
        )
        .map_err(|error| error.to_string())?;
        let expected = serde_json::to_vec(request.binding.as_ref().expect("prepared binding"))
            .map_err(|error| error.to_string())?;
        if fs::read(&intent_path).ok().as_deref() != Some(expected.as_slice()) {
            return Err("launch reservation ownership changed".into());
        }
        // Running action fences any retry if interrupted between these removals.
        let operation = context
            .state
            .join(format!(".spawn-{}.operation", request.id));
        if operation.exists() {
            fs::remove_file(operation).map_err(|error| error.to_string())?;
        }
        fs::remove_file(&intent_path).map_err(|error| error.to_string())?;
        Ok(named_endpoint)
    })();
    match result {
        Ok(endpoint) => {
            drop(presentation_lock);
            if let (Some(store), Some(request_id)) = (
                single_checkout_store.as_ref(),
                single_checkout_request.as_deref(),
            ) && let Err(error_value) = store.result(
                request_id,
                true,
                &format!(
                    "single-checkout task {} launched in {}",
                    request.id,
                    request.project.display()
                ),
            ) {
                eprintln!("error: could not record single-checkout result: {error_value}");
                return 1;
            }
            let allocation_id = request
                .binding
                .as_ref()
                .and_then(|binding| binding.allocation.as_ref())
                .map(|allocation| allocation.allocation_id.clone());
            if let Err(error) = multplx_backend::headroom::admission_finish(
                &admission_paths,
                &admission_record.request_id,
                Some(endpoint.clone()),
                allocation_id,
                None,
            ) {
                eprintln!(
                    "error: launch succeeded but admission receipt could not be finalized: {error}"
                );
                return 1;
            }
            let reported_worktree =
                fs::read_to_string(context.state.join(format!("{}.meta", request.id)))
                    .ok()
                    .and_then(|text| {
                        text.lines()
                            .find_map(|line| line.strip_prefix("worktree="))
                            .map(str::to_owned)
                    })
                    .unwrap_or_else(|| request.project.display().to_string());
            if let Some(domain) = request
                .binding
                .as_ref()
                .and_then(|record| record.domain.as_ref())
            {
                let binding = request.binding.as_ref().expect("domain binding");
                if let (Some(spec), Some(prepared)) =
                    (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
                    && spec.json
                {
                    print_coordinator_json(
                        spec,
                        prepared,
                        &admission_record.request_id,
                        "running",
                        Some(&endpoint),
                        Some(binding),
                        None,
                    );
                } else {
                    println!(
                        "spawned {} coordinator={} domain={} home={} parent={} root={} assignment_generation={} scope_revision={} persistent={} harness={} kind={} window={endpoint}",
                        request.id,
                        domain.coordinator_id,
                        domain.domain_id,
                        request.home.display(),
                        binding.parent_id.as_deref().unwrap_or("unknown"),
                        binding.root_id.as_deref().unwrap_or("unknown"),
                        domain.assignment_generation,
                        domain.scope_revision,
                        request.persistent,
                        request.harness,
                        request.kind,
                    );
                }
            } else {
                println!(
                    "spawned {} harness={} kind={} mode={} yolo={} window={endpoint} worktree={}",
                    request.id,
                    request.harness,
                    request.kind,
                    request.mode,
                    if request.yolo { "on" } else { "off" },
                    reported_worktree
                );
            }
            0
        }
        Err(error_value) => {
            let mut endpoint_absent = created_target.is_none();
            if !launch_submission_attempted
                && let Some((session, pane)) = projected_endpoint.as_ref()
            {
                endpoint_absent = herdr_backend()
                    .close_pane_focus_preserving(session, pane, None)
                    .is_ok();
            }
            drop(presentation_lock);
            if !launch_submission_attempted
                && projected_endpoint.is_none()
                && let Some(target) = created_target.as_ref()
            {
                match target.backend() {
                    BackendName::Tmux => {
                        endpoint_absent = matches!(
                            multplx_backend::tmux::TmuxBackend::system().kill_verified(target),
                            KillOutcome::Gone
                        );
                    }
                    BackendName::Herdr => {
                        endpoint_absent =
                            matches!(herdr_backend().kill_verified(target), KillOutcome::Gone);
                    }
                    BackendName::Cmux => {
                        endpoint_absent = matches!(
                            multplx_backend::cmux::CmuxBackend::system().kill_verified(target),
                            KillOutcome::Gone
                        );
                    }
                }
            }
            let _identity_lock = multplx_core::locks::DirectoryLock::acquire_wait(
                context.state.join(format!(".{}.identity.lock", request.id)),
                &SystemProcessProbe::default(),
                Duration::from_secs(5),
            );
            if _identity_lock.is_err() {
                eprintln!("error: {error_value}; launch intent retained for reconciliation");
                return 1;
            }
            let meta_path = context.state.join(format!("{}.meta", request.id));
            if let Ok(meta) = fs::read_to_string(&meta_path)
                && let Ok(mut record) =
                    multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &meta)
            {
                if request.binding.as_ref().is_none_or(|binding| {
                    binding.attempt != record.attempt
                        || binding.accepted_brief_revision != record.accepted_brief_revision
                }) {
                    eprintln!("error: {error_value}; task has a newer binding, retained");
                    return 1;
                }
                record.schedule.state =
                    multplx_domain::lifecycle::subagent_model::WorkState::WaitingExternal;
                record.schedule.waiting_condition = Some(format!(
                    "launch failed; reconcile retained endpoint/worktree: {error_value}"
                ));
                if let Ok(text) =
                    multplx_domain::lifecycle::subagent_model::write_meta(&meta, &record)
                {
                    let _ = multplx_core::filesystem::atomic_replace(
                        &meta_path,
                        text.as_bytes(),
                        0o600,
                    );
                }
            }
            if !launch_submission_attempted
                && let Some(record) = request.single_checkout_record.as_deref()
            {
                let _ = fs::remove_file(record);
            }
            if (!launch_submission_attempted || endpoint_absent)
                && let (Some(store), Some(request_id)) = (
                    single_checkout_store.as_ref(),
                    single_checkout_request.as_deref(),
                )
            {
                let _ = store.result(
                    request_id,
                    false,
                    &format!("single-checkout spawn failed: {error_value}"),
                );
            }
            let allocation_id = request
                .binding
                .as_ref()
                .and_then(|binding| binding.allocation.as_ref())
                .map(|allocation| allocation.allocation_id.clone());
            if endpoint_absent {
                let _ = multplx_domain::lifecycle::spawn::advance_action(
                    &context,
                    &admission_record.request_id,
                    &binding_for_action,
                    multplx_domain::lifecycle::spawn::LaunchStage::Failed,
                    Some(&actor_worktree),
                    None,
                    Some(&error_value),
                );
            }
            let admission_error = multplx_backend::headroom::admission_finish(
                &admission_paths,
                &admission_record.request_id,
                None,
                allocation_id,
                Some(format!(
                    "launch failed; reconcile endpoint and retained allocation: {error_value}"
                )),
            );
            if admission_error.is_ok()
                && endpoint_absent
                && let (Some(attempt), Some(owner_state)) = (
                    binding_for_action.attempt.as_ref(),
                    binding_for_action.owner_state.as_deref(),
                )
            {
                let _ = multplx_backend::headroom::admission_retryable(
                    &admission_paths,
                    &admission_record.request_id,
                    &request.id,
                    Path::new(owner_state),
                    &attempt.id,
                    "launch endpoint absence verified; exact allocation retained for retry",
                );
            }
            if let (Some(spec), Some(prepared)) =
                (coordinator_spec.as_ref(), prepared_coordinator.as_ref())
                && spec.json
            {
                print_coordinator_json(
                    spec,
                    prepared,
                    &admission_record.request_id,
                    "retained",
                    created_target.as_ref().map(|target| target.endpoint()),
                    request.binding.as_ref(),
                    Some(&error_value),
                );
            }
            eprintln!("error: {error_value}");
            1
        }
    }
}

#[cfg(test)]
fn run_teardown(args: &[OsString]) -> i32 {
    run_teardown_with_route(args, None)
}

fn run_teardown_with_route(args: &[OsString], route: Option<(PathBuf, PathBuf)>) -> i32 {
    if args.len() == 1 && matches!(args[0].to_str(), Some("-h" | "--help")) {
        print!("{}", multplx_domain::lifecycle::teardown::USAGE);
        return 0;
    }
    if multplx_core::gate_refuse::is_gate_agent(
        std::env::var_os("DEEP_REVIEW_GATE").is_some(),
        std::env::var("MX_GATE_REFUSE_BYPASS").as_deref() == Ok("1"),
    ) {
        eprintln!("{}", multplx_core::gate_refuse::REFUSAL_MESSAGE);
        return i32::from(multplx_core::gate_refuse::REFUSAL_EXIT);
    }
    let (root, active_home, active_data) = active_paths();
    let (home, state, data) = route.map_or_else(
        || {
            let state = std::env::var_os("MX_STATE_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| active_home.join("state"));
            (active_home, state, active_data)
        },
        |(home, state)| {
            let data = home.join("data");
            (home, state, data)
        },
    );
    let context = multplx_domain::lifecycle::teardown::Context {
        root,
        state,
        home,
        data,
    };
    let admission_release = args
        .first()
        .and_then(|value| value.to_str())
        .and_then(|id| {
            let raw = fs::read_to_string(context.state.join(format!("{id}.meta"))).ok()?;
            let record = multplx_domain::lifecycle::subagent_model::read_meta(id, &raw).ok()?;
            let admission = multplx_domain::lifecycle::spawn::admission_context(&record).ok()?;
            let attempt = record.attempt.as_ref()?.id.clone();
            let endpoint = record.runtime.endpoint.as_ref()?.clone();
            Some((
                multplx_backend::headroom::HeadroomPaths::for_root(&admission.root_home),
                record.task_id.clone(),
                PathBuf::from(record.owner_state.as_ref()?),
                attempt,
                endpoint,
            ))
        });
    let output = if let [raw_id, flag, raw_request] = args
        && flag == "--override"
    {
        let Some(id) = raw_id.to_str() else {
            eprintln!("error: task id is not valid UTF-8");
            return 2;
        };
        let Some(request) = raw_request.to_str() else {
            eprintln!("error: override request id is not valid UTF-8");
            return 2;
        };
        let binding_value = match authority::cleanup_binding(id) {
            Ok(value) => value,
            Err(error_value) => {
                eprintln!("error: {error_value}");
                return 1;
            }
        };
        let field = |name: &str| {
            binding_value
                .get(name)
                .and_then(serde_json::Value::as_str)
                .unwrap_or_default()
        };
        let binding = multplx_domain::maintainer_override::Binding {
            boundary: field("boundary"),
            task: field("task"),
            project: field("project"),
            operation: field("operation"),
            target: field("target"),
            expected_state_digest: field("expected_state_digest"),
        };
        let store = multplx_domain::maintainer_override::OverrideStore::new(&context.state);
        if let Err(error_value) = store.consume(request, &binding) {
            eprintln!("error: {error_value}");
            return 1;
        }
        let output =
            multplx_domain::lifecycle::teardown::run_override(id, &context, kill_teardown_endpoint);
        let detail = format!(
            "cleanup.discard-unlanded teardown exited with status {}",
            output.status
        );
        if let Err(error_value) = store.result(request, output.status == 0, &detail) {
            eprintln!("warning: could not record teardown override outcome: {error_value}");
            if output.status == 0 {
                return 1;
            }
        }
        output
    } else if args.iter().any(|value| value == "--force") {
        multplx_domain::lifecycle::teardown::Output {
            status: 2,
            stdout: String::new(),
            stderr: "REFUSED: --force is not an authority source; request and consume an exact cleanup.discard-unlanded grant.\n".to_owned(),
        }
    } else {
        let scout_preflight = (|| -> Result<(), String> {
            let [raw_id] = args else {
                return Ok(());
            };
            let Some(id) = raw_id.to_str() else {
                return Ok(());
            };
            let meta = context.state.join(format!("{id}.meta"));
            let raw = match fs::read_to_string(&meta) {
                Ok(raw) => raw,
                Err(_) => return Ok(()),
            };
            let is_scout = raw.lines().rev().any(|line| line == "kind=scout");
            if !is_scout {
                return Ok(());
            }
            let report = context.data.join(id).join("report.md");
            if !report.is_file() {
                return Err(format!(
                    "REFUSED: scout task {id} has no report at {}.",
                    report.display()
                ));
            }
            authority::verify_decision_completion(id).map_err(|_| {
                format!(
                    "REFUSED: scout task {id} has not passed the unresolved-decision completion gate."
                )
            })
        })();
        match scout_preflight {
            Ok(()) => {
                multplx_domain::lifecycle::teardown::run(args, &context, kill_teardown_endpoint)
            }
            Err(message) => multplx_domain::lifecycle::teardown::Output {
                status: 1,
                stdout: String::new(),
                stderr: format!("{message}\n"),
            },
        }
    };
    if output.status == 0
        && let Some((paths, task_id, owner_state, attempt_id, endpoint)) = admission_release
        && let Err(error) = multplx_backend::headroom::admission_release_execution(
            &paths,
            &task_id,
            &owner_state,
            &attempt_id,
            &endpoint,
        )
    {
        eprintln!("warning: retired task admission could not be released: {error}");
    }
    print!("{}", output.stdout);
    eprint!("{}", output.stderr);
    output.status
}

fn verify_launch_worktree(
    context: &multplx_domain::lifecycle::spawn::Context,
    request: &multplx_domain::lifecycle::spawn::Request,
    worktree: &Path,
) -> Result<(), String> {
    let binding = request
        .binding
        .as_ref()
        .ok_or("launch has no task binding")?;
    let project = binding
        .project
        .as_ref()
        .ok_or("launch has no project binding")?;
    multplx_domain::project_registry::validate_binding(&context.home, project)?;
    let git = |arguments: &[&str]| -> Result<String, String> {
        use multplx_backend::command::{CommandRequest, CommandRunner, SystemCommandRunner};
        let mut command = CommandRequest::new(
            "git",
            [OsString::from("-C"), worktree.as_os_str().to_owned()]
                .into_iter()
                .chain(arguments.iter().map(OsString::from)),
        );
        command.env.push(("GIT_TERMINAL_PROMPT".into(), "0".into()));
        let output = SystemCommandRunner
            .run(&command)
            .map_err(|error| error.to_string())?;
        if !output.status.success() {
            return Err("cannot verify allocated worktree Git identity".into());
        }
        String::from_utf8(output.stdout)
            .map(|value| value.trim().to_owned())
            .map_err(|_| "worktree Git identity is not UTF-8".into())
    };
    let common = git(&["rev-parse", "--path-format=absolute", "--git-common-dir"])?;
    if fs::canonicalize(common).ok().as_ref() != Some(&project.common_git_dir) {
        return Err(
            "allocated worktree belongs to a different repository than the accepted binding".into(),
        );
    }
    let head = git(&["rev-parse", "HEAD"])?;
    if head == project.starting_revision {
        return Ok(());
    }
    // A proven replacement may continue retained commits in its exact previous
    // worktree. A fresh or queued allocation must start at the accepted base.
    if let Ok(meta) = fs::read_to_string(context.state.join(format!("{}.meta", request.id))) {
        let previous = multplx_domain::lifecycle::subagent_model::read_meta(&request.id, &meta)?;
        let previous_worktree = meta.lines().find_map(|line| line.strip_prefix("worktree="));
        if previous.project.as_ref() == Some(project)
            && previous
                .attempt
                .as_ref()
                .is_some_and(|attempt| binding.prior_attempts.last() == Some(attempt))
            && previous_worktree.and_then(|path| fs::canonicalize(path).ok())
                == fs::canonicalize(worktree).ok()
            && git(&[
                "merge-base",
                "--is-ancestor",
                &project.starting_revision,
                &head,
            ])
            .is_ok()
        {
            return Ok(());
        }
    }
    Err(format!(
        "allocated worktree HEAD {head} differs from accepted starting revision {}; retain the allocation and explicitly reconcile the base",
        project.starting_revision
    ))
}

fn isolate_prior_execution(meta: &Path, preserve_projection: bool) -> Result<(), String> {
    use multplx_backend::facade::{
        AgentState, BackendName, BackendTarget, KillOutcome, RuntimeBackend, backend_of_meta,
        target_of_meta,
    };
    let backend = backend_of_meta(meta).map_err(|error| error.to_string())?;
    let endpoint = target_of_meta(meta)
        .map_err(|error| error.to_string())?
        .ok_or("prior attempt has no verifiable endpoint")?;
    let target = BackendTarget::new(backend, endpoint, None).map_err(|error| error.to_string())?;
    let mut adapter: Box<dyn RuntimeBackend> = match backend {
        BackendName::Tmux => Box::new(multplx_backend::tmux::TmuxBackend::system()),
        BackendName::Herdr => Box::new(multplx_backend::herdr::HerdrBackend::system()),
        BackendName::Cmux => Box::new(multplx_backend::cmux::CmuxBackend::system()),
    };
    let observed = adapter
        .observe_agent(&target)
        .map_err(|error| error.to_string())?;
    if observed == AgentState::Missing
        || (preserve_projection && backend == BackendName::Herdr && observed == AgentState::Dead)
    {
        // A dead projected pane has no agent. Its exact journal remains available
        // to the presentation reconciler, which owns removing that empty husk.
        return Ok(());
    }
    if matches!(
        observed,
        AgentState::Unreadable | AgentState::Unverified | AgentState::Ambiguous
    ) {
        return Err("prior execution is not sufficiently observed to isolate".into());
    }
    match adapter.kill_verified(&target) {
        KillOutcome::Gone => Ok(()),
        KillOutcome::StillPresent | KillOutcome::Unknown => {
            Err("prior endpoint removal was not verified; retaining launch intent".into())
        }
    }
}

pub(crate) fn kill_teardown_endpoint(meta: &Path) -> Result<(), String> {
    use multplx_backend::facade::{
        BackendName, BackendTarget, KillOutcome, RuntimeBackend, backend_of_meta, target_of_meta,
    };
    if !meta.exists() {
        return Ok(());
    }
    let admission = fs::read_to_string(meta)
        .ok()
        .and_then(|raw| {
            let id = meta.file_stem()?.to_str()?;
            multplx_domain::lifecycle::subagent_model::read_meta(id, &raw).ok()
        })
        .and_then(|record| {
            let context = multplx_domain::lifecycle::spawn::admission_context(&record).ok()?;
            Some((
                multplx_backend::headroom::HeadroomPaths::for_root(&context.root_home),
                record.task_id,
                PathBuf::from(record.owner_state?),
                record.attempt?.id,
                record.runtime.endpoint?,
            ))
        });
    let release_admission = || -> Result<(), String> {
        if let Some((paths, task_id, owner_state, attempt_id, endpoint)) = &admission {
            multplx_backend::headroom::admission_release_execution(
                paths,
                task_id,
                owner_state,
                attempt_id,
                endpoint,
            )
            .map_err(|error| error.to_string())?;
        }
        Ok(())
    };
    let backend = backend_of_meta(meta).map_err(|error_value| error_value.to_string())?;
    let Some(endpoint) = target_of_meta(meta).map_err(|error_value| error_value.to_string())?
    else {
        return Ok(());
    };
    let id = meta
        .file_stem()
        .and_then(OsStr::to_str)
        .ok_or_else(|| format!("task metadata path is not valid UTF-8: {}", meta.display()))?;
    let state = meta
        .parent()
        .ok_or("task metadata has no state directory")?;
    if backend == BackendName::Herdr {
        let raw = fs::read_to_string(meta).unwrap_or_default();
        let value = |key: &str| {
            raw.lines()
                .rev()
                .find_map(|line| line.strip_prefix(&format!("{key}=")))
                .unwrap_or_default()
        };
        let journal = state.join(format!("{id}.herdr-presentation"));
        let session = value("herdr_session");
        let workspace = value("herdr_workspace_id");
        let pane = value("herdr_pane_id");
        if journal.exists()
            && !session.is_empty()
            && !workspace.is_empty()
            && !pane.is_empty()
            && endpoint == format!("{session}:{pane}")
        {
            let mut herdr = multplx_backend::herdr::HerdrBackend::system();
            // Pane close may temporarily steal global session focus. Keep the
            // snapshot, exact close, restoration and journal retirement in the
            // same session transaction as projected spawn and recovery.
            let _presentation_lock = multplx_core::locks::DirectoryLock::acquire_wait(
                herdr
                    .presentation_session_lock_path(session)
                    .map_err(|error| error.to_string())?,
                &SystemProcessProbe::default(),
                Duration::from_secs(15),
            )
            .map_err(|error| format!("cannot serialize projected teardown: {error}"))?;
            if herdr.projection_endpoint_matches_journal(session, workspace, &journal, id) {
                let _ = herdr.close_pane_focus_preserving(session, pane, None);
                if herdr.pane_agent_state(session, pane)
                    == multplx_backend::herdr::PaneAgentState::Dead
                {
                    let _ = fs::remove_file(&journal);
                } else {
                    return Err(format!(
                        "exact herdr task-pane close could not be confirmed for {id}; retained the presentation journal"
                    ));
                }
                let _ = multplx_backend::herdr::clear_transition(state, &endpoint);
                return release_admission();
            }
        }
    }
    let provider_endpoint = if backend == BackendName::Tmux && !endpoint.contains(':') {
        format!("broker:{endpoint}")
    } else {
        endpoint.clone()
    };
    let target = BackendTarget::new(backend, provider_endpoint, Some(format!("mx-{id}")))
        .map_err(|error_value| error_value.to_string())?;
    let outcome = match backend {
        BackendName::Tmux => multplx_backend::tmux::TmuxBackend::system().kill_verified(&target),
        BackendName::Herdr => {
            multplx_backend::herdr::HerdrBackend::system().kill_explicit_owned(&target, meta)
        }
        BackendName::Cmux => multplx_backend::cmux::CmuxBackend::system().kill_verified(&target),
    };
    if backend == BackendName::Herdr {
        let _ = multplx_backend::herdr::clear_transition(state, target.endpoint());
    }
    match outcome {
        KillOutcome::Gone => release_admission(),
        KillOutcome::StillPresent => Err(format!(
            "runtime endpoint {} is still present after teardown kill",
            target.endpoint()
        )),
        KillOutcome::Unknown => Err(format!(
            "runtime endpoint {} post-kill state could not be verified; retained lifecycle state",
            target.endpoint()
        )),
    }
}

fn run_fast_forward(args: &[OsString]) -> i32 {
    use multplx_domain::lifecycle::fast_forward::{self, Base, Context, Status};
    let values: Vec<String> = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect();
    let Some(operation) = values.first().map(String::as_str) else {
        eprintln!("usage: mx fast-forward <default-branch|primary-head|validate-home|target> ...");
        return 2;
    };
    match operation {
        "default-branch" if values.len() == 2 => {
            if let Some(branch) = fast_forward::default_branch(Path::new(&values[1])) {
                println!("{branch}");
                0
            } else {
                1
            }
        }
        "primary-head" if values.len() == 2 => {
            if let Some(commit) = fast_forward::primary_head_commit(Path::new(&values[1])) {
                println!("{commit}");
                0
            } else {
                1
            }
        }
        "validate-home" if values.len() == 5 => {
            let context = Context {
                root: PathBuf::from(&values[1]),
                home: PathBuf::from(&values[2]),
                marker: std::env::var("SUB_HOME_MARKER")
                    .unwrap_or_else(|_| multplx_core::agent_home::MARKER.to_owned()),
            };
            match fast_forward::validate_daemon_home(&context, &values[3], Path::new(&values[4])) {
                Ok(path) => {
                    println!("{}", path.display());
                    0
                }
                Err(error) => {
                    println!("{error}");
                    1
                }
            }
        }
        "target" if values.len() == 6 => {
            let base = if values[3] == "origin" {
                Base::Origin
            } else {
                Base::Commit(values[3].clone())
            };
            let outcome = fast_forward::fast_forward(
                Path::new(&values[1]),
                &values[2],
                &base,
                values[4] == "yes",
                values[5] == "yes",
            );
            let status = match outcome.status {
                Status::Updated => "updated",
                Status::Current => "current",
                Status::Skipped => "skipped",
            };
            println!(
                "{status}\t{}\t{}",
                outcome.instructions.join(", "),
                outcome.line
            );
            0
        }
        _ => {
            eprintln!("error: invalid fast-forward operation or arguments");
            2
        }
    }
}

fn run_parent_channel(args: &[OsString]) -> i32 {
    const USAGE: &str = "Inspect and advance this home's durable parent channel.\n\nUsage:\n  mx parent-channel inspect\n  mx parent-channel relay [--limit <count>]\n  mx parent-channel answer --task <id> --question <id> --brief-revision <n> [--workflow-revision <id>] --answer-id <id> --answer <one-line-text>\n  mx parent-channel recover-answer <task-id> <answer-id> (--retry-unsent | --abandon) <submission-token>\n\nAnswers are delivered through the recorded current worker route. Inspect their delivery in task-model inspect --compact. Retry an uncertain submission only after verifying that no input was submitted and no answer text remains staged. Pass the exact submission token to abandon uncertainty, or the current correlation ID to abandon a pending, unstaged delivery. Abandonment retains the accepted decision and ends automatic delivery. Relay reconciles this home's answer deliveries and preserves original report identities.\n";
    let values = args
        .iter()
        .map(|value| value.to_str().map(str::to_owned))
        .collect::<Option<Vec<_>>>();
    let Some(values) = values else {
        eprintln!("error: parent-channel arguments must be UTF-8");
        return 2;
    };
    if values.is_empty()
        || values
            .iter()
            .any(|value| matches!(value.as_str(), "-h" | "--help"))
    {
        print!("{USAGE}");
        return 0;
    }
    let (_, home, _) = active_paths();
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    let result = match values[0].as_str() {
        "inspect" if values.len() == 1 => {
            multplx_domain::lifecycle::parent_channel::inspect(&state)
                .and_then(|health| serde_json::to_string_pretty(&health).map_err(|e| e.to_string()))
        }
        "relay" => {
            let limit = match values.as_slice() {
                [_] => 64,
                [_, flag, value] if flag == "--limit" => match value.parse::<usize>() {
                    Ok(value @ 1..=1024) => value,
                    _ => {
                        eprintln!("error: --limit must be an integer from 1 through 1024");
                        return 2;
                    }
                },
                _ => {
                    eprint!("{USAGE}");
                    return 2;
                }
            };
            multplx_domain::lifecycle::parent_channel::relay(&state, limit).and_then(|health| {
                reconcile_answer_deliveries(&state, limit.min(8))?;
                serde_json::to_string_pretty(&health).map_err(|error| error.to_string())
            })
        }
        "answer" => {
            let mut task = None;
            let mut question = None;
            let mut brief_revision = None;
            let mut workflow_revision = None;
            let mut answer_id = None;
            let mut answer = None;
            let mut index = 1;
            while index < values.len() {
                let Some(value) = values.get(index + 1).cloned() else {
                    eprintln!("error: {} requires a value", values[index]);
                    return 2;
                };
                match values[index].as_str() {
                    "--task" => task = Some(value),
                    "--question" => question = Some(value),
                    "--brief-revision" => brief_revision = value.parse::<u64>().ok(),
                    "--workflow-revision" => workflow_revision = Some(value),
                    "--answer-id" => answer_id = Some(value),
                    "--answer" => answer = Some(value),
                    option => {
                        eprintln!("error: unknown parent-channel answer option '{option}'");
                        return 2;
                    }
                }
                index += 2;
            }
            let (Some(task), Some(question), Some(brief_revision), Some(answer_id), Some(answer)) =
                (task, question, brief_revision, answer_id, answer)
            else {
                eprint!("{USAGE}");
                return 2;
            };
            multplx_domain::lifecycle::parent_channel::record_human_answer(
                &state,
                &task,
                &question,
                brief_revision,
                workflow_revision.as_deref(),
                &answer_id,
                &answer,
            )
            .and_then(|record| {
                let delivery =
                    multplx_domain::lifecycle::answer_delivery::inspect_answer(&state, &record)?;
                let mut value = serde_json::to_value(record).map_err(|error| error.to_string())?;
                value["delivery"] =
                    serde_json::to_value(delivery).map_err(|error| error.to_string())?;
                serde_json::to_string_pretty(&value).map_err(|error| error.to_string())
            })
        }
        "recover-answer" => match values.as_slice() {
            [_, task, answer, action, token]
                if matches!(action.as_str(), "--retry-unsent" | "--abandon") =>
            {
                multplx_domain::lifecycle::answer_delivery::recover(
                    &state,
                    task,
                    answer,
                    token,
                    action == "--retry-unsent",
                )
                .and_then(|view| {
                    serde_json::to_string_pretty(&view).map_err(|error| error.to_string())
                })
            }
            _ => {
                eprint!("{USAGE}");
                return 2;
            }
        },
        _ => {
            eprint!("{USAGE}");
            return 2;
        }
    };
    match result {
        Ok(output) => {
            println!("{output}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

fn run_pending_reply(args: &[OsString]) -> i32 {
    use multplx_domain::lifecycle::pending_reply;
    let values: Vec<String> = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect();
    let result: Result<Option<String>, String> = match values.first().map(String::as_str) {
        Some("extract") if values.len() == 2 => Ok(pending_reply::extract_correlation(&values[1])),
        Some("reusable") if values.len() == 4 => {
            if pending_reply::reusable(Path::new(&values[1]), &values[2], &values[3]) {
                Ok(None)
            } else {
                Err(String::new())
            }
        }
        Some("embed") if values.len() == 3 => {
            Ok(Some(pending_reply::embed(&values[1], &values[2])))
        }
        Some("create") if values.len() == 5 => pending_reply::create(
            Path::new(&values[1]),
            Path::new(&values[2]),
            &values[3],
            &values[4],
        )
        .map(Some),
        Some("prepare") if values.len() == 3 => {
            pending_reply::prepare_delivery(Path::new(&values[1]), &values[2]).map(|()| None)
        }
        Some("confirm") if values.len() == 3 => {
            pending_reply::confirm_delivery(Path::new(&values[1]), &values[2]).map(|()| None)
        }
        Some("ack") if values.len() == 3 => {
            pending_reply::acknowledge(Path::new(&values[1]), &values[2]).map(|()| None)
        }
        Some("complete") if values.len() == 3 => {
            pending_reply::complete(Path::new(&values[1]), &values[2]).map(|()| None)
        }
        Some("discard") if values.len() == 3 => {
            pending_reply::discard_undelivered(Path::new(&values[1]), &values[2]).map(|()| None)
        }
        _ => {
            eprintln!("error: invalid pending-reply operation or arguments");
            return 2;
        }
    };
    match result {
        Ok(Some(value)) => {
            print!("{value}");
            0
        }
        Ok(None) => 0,
        Err(error) => {
            if !error.is_empty() {
                eprintln!("{error}");
            }
            1
        }
    }
}

fn run_backend(command: BackendCommand) -> i32 {
    use multplx_backend::facade::RuntimeBackend;

    let mut backend = multplx_backend::tmux::TmuxBackend::system();
    let result: Result<(), String> = (|| {
        match command {
            BackendCommand::ToolCheck => backend.tool_check().map_err(|error| error.to_string())?,
            BackendCommand::VersionCheck => println!(
                "{}",
                backend.version_check().map_err(|error| error.to_string())?
            ),
            BackendCommand::ContainerEnsure => println!(
                "{}",
                backend
                    .container_ensure()
                    .map_err(|error| error.to_string())?
                    .as_str()
            ),
            BackendCommand::TaskCreate {
                container,
                label,
                working_directory,
            } => {
                let container = multplx_backend::facade::ContainerId::parse(container)
                    .map_err(|error| error.to_string())?;
                let task = multplx_backend::facade::TaskSpec {
                    label,
                    working_directory,
                };
                println!(
                    "{}",
                    backend
                        .task_create(&container, &task)
                        .map_err(|error| error.to_string())?
                        .endpoint()
                );
            }
            BackendCommand::TargetReady { target } => backend
                .target_ready(&tmux_target(&target)?)
                .map_err(|error| error.to_string())?,
            BackendCommand::CurrentPath { target } => println!(
                "{}",
                backend
                    .current_path(&tmux_target(&target)?)
                    .map_err(|error| error.to_string())?
                    .display()
            ),
            BackendCommand::CurrentCommand { target } => {
                let target = tmux_target(&target)?;
                println!(
                    "{}",
                    backend
                        .current_command(&target)
                        .map_err(|error| error.to_string())?
                );
            }
            BackendCommand::Capture { target, lines } => {
                let bytes = backend
                    .capture(&multplx_backend::facade::CaptureRequest {
                        target: tmux_target(&target)?,
                        lines,
                        byte_limit: 256 * 1024,
                    })
                    .map_err(|error| error.to_string())?;
                io::stdout()
                    .write_all(&bytes)
                    .map_err(|error| error.to_string())?;
            }
            BackendCommand::ComposerState { target } => println!(
                "{}",
                backend
                    .composer_state(&tmux_target(&target)?)
                    .map_err(|error| error.to_string())?
                    .as_str()
            ),
            BackendCommand::SendLiteral { target, text } => backend
                .send_literal(&tmux_target(&target)?, &text)
                .map_err(|error| error.to_string())?,
            BackendCommand::SendKey { target, key } => backend
                .send_key(&tmux_target(&target)?, &key)
                .map_err(|error| error.to_string())?,
            BackendCommand::SendSubmit {
                target,
                text,
                retries,
                enter_delay,
                settle,
            } => {
                let target = tmux_target(&target)?;
                match backend.send_submit(
                    &target,
                    multplx_backend::facade::SubmitRequest {
                        text: &text,
                        retries,
                        enter_delay: parse_seconds(&enter_delay)?,
                        settle: parse_seconds(&settle)?,
                    },
                ) {
                    Ok(state) => print!("{}", state.as_str()),
                    Err(_) => print!("send-failed"),
                }
            }
            BackendCommand::SendTextLine { target, text } => backend
                .send_text_line(&tmux_target(&target)?, &text)
                .map_err(|error| error.to_string())?,
            BackendCommand::Kill { target } => {
                backend.kill_best_effort(&tmux_target(&target)?);
            }
            BackendCommand::AgentState { target } => {
                println!("{}", backend.agent_state(&tmux_target(&target)?).as_str())
            }
            BackendCommand::AgentAlive { target } => println!(
                "{}",
                backend.agent_state(&tmux_target(&target)?).alive_token()
            ),
            BackendCommand::ListLive { container } => {
                let container = container
                    .map(multplx_backend::facade::ContainerId::parse)
                    .transpose()
                    .map_err(|error| error.to_string())?;
                for target in backend
                    .list_live(container.as_ref())
                    .map_err(|error| error.to_string())?
                {
                    println!("{}", target.target.endpoint());
                }
            }
            BackendCommand::ResolveBare { name } => {
                let found = backend
                    .list_live(None)
                    .map_err(|error| error.to_string())?
                    .into_iter()
                    .find(|target| target.label == name)
                    .ok_or_else(|| format!("no window named {name}"))?;
                println!("{}", found.target.endpoint());
            }
        }
        Ok(())
    })();
    match result {
        Ok(()) => 0,
        Err(error) => backend_error(error),
    }
}

fn cmux_target(
    value: &str,
    expected: Option<String>,
) -> Result<multplx_backend::facade::BackendTarget, String> {
    multplx_backend::facade::BackendTarget::new(
        multplx_backend::facade::BackendName::Cmux,
        value,
        expected,
    )
    .map_err(|error| error.to_string())
}

fn run_cmux(args: &[OsString]) -> i32 {
    use multplx_backend::facade::{
        CaptureRequest, ContainerId, RuntimeBackend, SubmitRequest, TaskSpec,
    };

    let command = args
        .first()
        .and_then(|value| value.to_str())
        .unwrap_or_default();
    let result: Result<i32, String> = (|| {
        let mut backend = multplx_backend::cmux::CmuxBackend::system();
        let expected = |index: usize| {
            args.get(index)
                .and_then(|value| value.to_str())
                .filter(|value| !value.is_empty())
                .map(str::to_owned)
        };
        match command {
            "bin" => {
                require_len(args, 1)?;
                if backend.executable_available() {
                    print!("{}", backend.executable().to_string_lossy());
                    Ok(0)
                } else {
                    Ok(1)
                }
            }
            "password" => {
                require_len(args, 1)?;
                if let Some(value) = backend.socket_password() {
                    print!("{value}");
                }
                Ok(0)
            }
            "cli" => {
                if args.len() < 2 {
                    return Err("cli requires cmux arguments".to_owned());
                }
                let output = backend
                    .cli(args[1..].iter().cloned())
                    .map_err(|error| error.to_string())?;
                io::stdout()
                    .write_all(&output.stdout)
                    .map_err(|error| error.to_string())?;
                io::stderr()
                    .write_all(&output.stderr)
                    .map_err(|error| error.to_string())?;
                Ok(output.status.code().unwrap_or(1))
            }
            "tool-check" => {
                require_len(args, 1)?;
                backend.tool_check().map_err(|error| error.to_string())?;
                Ok(0)
            }
            "version-check" => {
                require_len(args, 1)?;
                backend.version_check().map_err(|error| error.to_string())?;
                Ok(0)
            }
            "ping-state" => {
                require_len(args, 1)?;
                print!("{}", backend.ping_state().as_str());
                Ok(0)
            }
            "ensure-running" => {
                require_len(args, 1)?;
                backend
                    .ensure_running()
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "container-ensure" => {
                require_len(args, 1)?;
                backend
                    .container_ensure()
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "home-label" => {
                require_len(args, 1)?;
                print!(
                    "{}",
                    backend.home_label().map_err(|error| error.to_string())?
                );
                Ok(0)
            }
            "scoped-title" => {
                let label = utf8_arg(args, 1, "label")?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .scoped_title(label)
                        .map_err(|error| error.to_string())?
                );
                Ok(0)
            }
            "workspace-id-for-label" => {
                let label = utf8_arg(args, 1, "label")?;
                require_len(args, 2)?;
                if let Some(value) = backend
                    .workspace_id_for_label(label)
                    .map_err(|error| error.to_string())?
                {
                    print!("{value}");
                }
                Ok(0)
            }
            "surface-id-for-workspace" => {
                let workspace = utf8_arg(args, 1, "workspace")?;
                require_len(args, 2)?;
                if let Some(value) = backend
                    .surface_id_for_workspace(workspace)
                    .map_err(|error| error.to_string())?
                {
                    print!("{value}");
                }
                Ok(0)
            }
            "create-task" => {
                let label = utf8_arg(args, 1, "label")?.to_owned();
                let cwd = PathBuf::from(
                    args.get(2)
                        .ok_or_else(|| "missing working directory".to_owned())?,
                );
                require_len(args, 3)?;
                let container =
                    ContainerId::for_backend(multplx_backend::facade::BackendName::Cmux, "cmux")
                        .map_err(|error| error.to_string())?;
                let target = backend
                    .task_create(
                        &container,
                        &TaskSpec {
                            label,
                            working_directory: cwd,
                        },
                    )
                    .map_err(|error| error.to_string())?;
                let (workspace, surface) = multplx_backend::cmux::parse_target(target.endpoint())
                    .map_err(|error| error.to_string())?;
                print!("{workspace} {surface}");
                Ok(0)
            }
            "parse-target" => {
                let target = utf8_arg(args, 1, "target")?;
                require_len(args, 2)?;
                let (workspace, surface) = multplx_backend::cmux::parse_target(target)
                    .map_err(|error| error.to_string())?;
                print!("{workspace}\t{surface}");
                Ok(0)
            }
            "surface-exists" => {
                let workspace = utf8_arg(args, 1, "workspace")?;
                let surface = utf8_arg(args, 2, "surface")?;
                require_len(args, 3)?;
                Ok(
                    if backend.surface_exists(workspace, surface).unwrap_or(false) {
                        0
                    } else {
                        1
                    },
                )
            }
            "target-ready" => {
                let target = utf8_arg(args, 1, "target")?;
                let target = cmux_target(target, expected(2))?;
                backend
                    .target_ready(&target)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "current-path" => {
                let target = utf8_arg(args, 1, "target")?;
                let target = cmux_target(target, expected(2))?;
                let path = backend
                    .current_path(&target)
                    .map_err(|error| error.to_string())?;
                print!("{}", path.display());
                Ok(0)
            }
            "send-literal" => {
                let target = utf8_arg(args, 1, "target")?;
                let text = utf8_arg(args, 2, "text")?;
                let target = cmux_target(target, expected(3))?;
                backend
                    .send_literal(&target, text)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "normalize-key" => {
                let key = utf8_arg(args, 1, "key")?;
                require_len(args, 2)?;
                print!("{}", multplx_backend::cmux::normalize_key(key));
                Ok(0)
            }
            "send-key" => {
                let target = utf8_arg(args, 1, "target")?;
                let key = utf8_arg(args, 2, "key")?;
                let target = cmux_target(target, expected(3))?;
                backend
                    .send_key(&target, key)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "send-text-line" => {
                let target = utf8_arg(args, 1, "target")?;
                let text = utf8_arg(args, 2, "text")?;
                let target = cmux_target(target, expected(3))?;
                backend
                    .send_text_line(&target, text)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "capture" => {
                let target = utf8_arg(args, 1, "target")?;
                let lines = args
                    .get(2)
                    .and_then(|value| value.to_str())
                    .and_then(|value| value.parse::<u32>().ok())
                    .unwrap_or(200);
                let target = cmux_target(target, expected(3))?;
                let bytes = backend
                    .capture(&CaptureRequest {
                        target,
                        lines,
                        byte_limit: 256 * 1024,
                    })
                    .map_err(|error| error.to_string())?;
                io::stdout()
                    .write_all(&bytes)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "composer-state" => {
                let target = utf8_arg(args, 1, "target")?;
                let target = cmux_target(target, expected(2))?;
                print!(
                    "{}",
                    backend
                        .composer_state(&target)
                        .unwrap_or(multplx_core::composer::ComposerState::Unknown)
                        .as_str()
                );
                Ok(0)
            }
            "send-submit" => {
                let target = utf8_arg(args, 1, "target")?;
                let text = utf8_arg(args, 2, "text")?;
                let retries = utf8_arg(args, 3, "retries")?
                    .parse::<usize>()
                    .map_err(|_| "invalid retries".to_owned())?;
                let enter_delay = parse_seconds(utf8_arg(args, 4, "enter delay")?)?;
                let settle = parse_seconds(utf8_arg(args, 5, "settle")?)?;
                let target = cmux_target(target, expected(6))?;
                match backend.send_submit(
                    &target,
                    SubmitRequest {
                        text,
                        retries,
                        enter_delay,
                        settle,
                    },
                ) {
                    Ok(state) => print!("{}", state.as_str()),
                    Err(_) => print!("send-failed"),
                }
                Ok(0)
            }
            "window-of-workspace" => {
                let workspace = utf8_arg(args, 1, "workspace")?;
                require_len(args, 2)?;
                if let Some((window, count)) = backend
                    .window_of_workspace(workspace)
                    .map_err(|error| error.to_string())?
                {
                    print!("{window} {count}");
                }
                Ok(0)
            }
            "kill" => {
                let target = utf8_arg(args, 1, "target")?;
                let target = cmux_target(target, expected(3))?;
                backend.kill_best_effort(&target);
                Ok(0)
            }
            "list-live" => {
                require_len(args, 1)?;
                for item in backend.list_live(None).map_err(|error| error.to_string())? {
                    println!("{}\t{}", item.target.endpoint(), item.label);
                }
                Ok(0)
            }
            _ => Err(format!("unknown cmux command: {command}")),
        }
    })();
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

fn run_harness(args: &[OsString]) -> i32 {
    if args.len() == 1 && matches!(args[0].to_str(), Some("--help" | "-h" | "help")) {
        println!(
            "Usage: mx harness [subagent|actor|standing-agent|persistent-subagent|daemon|standing-agent-model|persistent-subagent-model|daemon-model|standing-agent-effort|persistent-subagent-effort|daemon-effort]\nWithout arguments, detect the current harness. Selectors read configured dispatch defaults."
        );
        return 0;
    }
    if args.len() > 1
        || args.first().is_some_and(|arg| {
            !matches!(
                arg.to_str(),
                Some(
                    "subagent"
                        | "actor"
                        | "standing-agent"
                        | "persistent-subagent"
                        | "daemon"
                        | "standing-agent-model"
                        | "persistent-subagent-model"
                        | "daemon-model"
                        | "standing-agent-effort"
                        | "persistent-subagent-effort"
                        | "daemon-effort"
                )
            )
        })
    {
        eprintln!("error: unknown harness arguments; use mx harness --help");
        return 2;
    }
    let root = std::env::var_os("MX_ROOT_OVERRIDE")
        .map(PathBuf::from)
        .or_else(|| std::env::current_dir().ok())
        .unwrap_or_else(|| PathBuf::from("."));
    let home = std::env::var_os("MX_HOME")
        .map(PathBuf::from)
        .unwrap_or(root);
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("config"));
    let worker = if args.is_empty() {
        None
    } else {
        match models::active_defaults(&config, None) {
            Ok(choices) => choices.worker,
            Err(error) => {
                eprintln!("error: {error}");
                return 1;
            }
        }
    };
    let settings = multplx_backend::harness::HarnessConfig::new(config);
    let own = multplx_backend::harness::detect();
    let value = match args
        .first()
        .and_then(|value| value.to_str())
        .unwrap_or_default()
    {
        "subagent" | "actor" => Some(worker.map_or_else(|| settings.actor(own), |w| w.harness)),
        "standing-agent" | "persistent-subagent" | "daemon" => {
            Some(worker.map_or_else(|| settings.daemon(own), |w| w.harness))
        }
        "standing-agent-model" | "persistent-subagent-model" | "daemon-model" => worker
            .map_or_else(
                || settings.daemon_model(),
                |w| (w.model != "default").then_some(w.model),
            ),
        "standing-agent-effort" | "persistent-subagent-effort" | "daemon-effort" => worker
            .map_or_else(
                || settings.daemon_effort(),
                |w| (w.effort != "default").then_some(w.effort),
            ),
        _ => Some(own.to_string()),
    };
    if let Some(value) = value {
        println!("{value}");
    }
    0
}

fn run_launch_harness(args: &[OsString]) -> i32 {
    let Some(harness) = args.first().and_then(|value| value.to_str()) else {
        eprintln!("multplx: harness must be claude, codex, cursor, or pi");
        return 2;
    };
    multplx_backend::harness_launch::run(harness, &args[1..])
}

fn run_headroom(args: &[OsString]) -> i32 {
    let result: Result<String, String> = (|| {
        let paths = shared_headroom_paths()?;
        match args.first().and_then(|value| value.to_str()).unwrap_or_default() {
            "--json" if args.len() == 1 => serde_json::to_string(&multplx_backend::headroom::evaluate(&paths).map_err(|error| error.to_string())?).map(|value| format!("{value}\n")).map_err(|error| error.to_string()),
            "--queue" if args.len() == 1 => multplx_backend::headroom::queue_list(&paths).map_err(|error| error.to_string()),
            "--queue-cancel" if args.len() == 2 => multplx_backend::headroom::queue_cancel(&paths, utf8_arg(args, 1, "request id")?).map_err(|error| error.to_string()),
            "--queue-priority" if args.len() == 3 => {
                let id = utf8_arg(args, 1, "request id")?;
                let priority = utf8_arg(args, 2, "priority")?.parse::<i32>()
                    .map_err(|_| "priority must be a signed 32-bit integer".to_owned())?;
                multplx_backend::headroom::queue_priority(&paths, id, priority).map_err(|error| error.to_string())
            }
            "--queue-drain" if args.len() == 1 => multplx_backend::headroom::queue_drain(&paths).map_err(|error| error.to_string()),
            "--queue-add" if args.len() >= 3 => queue_spawn(&args[1..], None, None, true).map(|value| value.unwrap_or_default()),
            "--json" => Err("--json takes no arguments".to_owned()),
            "--queue" => Err("--queue takes no arguments".to_owned()),
            "--queue-cancel" => Err("--queue-cancel requires exactly one request id".to_owned()),
            "--queue-priority" => Err("--queue-priority requires a request id and signed priority".to_owned()),
            "--queue-drain" => Err("--queue-drain takes no arguments".to_owned()),
            "--queue-add" => Err("--queue-add requires task id and project".to_owned()),
            "-h" | "--help" => Ok("Configured concurrency capacity and durable root-scoped admission queue. Default: 20 running sub-agents across all harnesses; configure config/api-capacity.\n\nUsage:\n  mx-headroom.sh --json\n  mx-headroom.sh --queue\n  mx-headroom.sh --queue-add <id> <project> [profile flags]\n  mx-headroom.sh --queue-cancel <request-id>\n  mx-headroom.sh --queue-priority <request-id> <signed-priority>\n  mx-headroom.sh --queue-drain\n".to_owned()),
            _ => Err("usage: mx-headroom.sh --json|--queue|--queue-add|--queue-cancel|--queue-priority|--queue-drain".to_owned()),
        }
    })();
    match result {
        Ok(output) => {
            print!("{output}");
            0
        }
        Err(error) => {
            eprintln!("mx-headroom: {error}");
            1
        }
    }
}

fn run_herdr(args: &[OsString]) -> i32 {
    use multplx_backend::facade::{
        BackendName, BackendTarget, CaptureRequest, ContainerId, RuntimeBackend, SubmitRequest,
        TaskSpec,
    };
    use multplx_backend::herdr::{
        HerdrBackend, PaneAgentState, clear_transition, commit_transition,
    };
    use multplx_backend::herdr_presentation::{
        FocusSnapshot, ProjectionBinding, ProjectionJournal, ReclaimOutcome, bind_journal,
        concise_task_label, create_journal, home_identity, journal_path, projection_id,
        projection_workspace_label, read_journal, replace_journal_endpoint, write_journal_v2,
    };
    use multplx_core::transition::TransitionRecord;

    let command = args
        .first()
        .and_then(|value| value.to_str())
        .unwrap_or_default();
    let result: Result<i32, String> = (|| {
        let mut backend = HerdrBackend::system();
        let target = |value: &str| {
            BackendTarget::new(BackendName::Herdr, value.to_owned(), None)
                .map_err(|error| error.to_string())
        };
        match command {
            "cli" => {
                let session = utf8_arg(args, 1, "session")?;
                if args.len() < 3 {
                    return Err("cli requires Herdr arguments".to_owned());
                }
                let output = backend
                    .scoped_cli(session, &args[2..])
                    .map_err(|error| error.to_string())?;
                io::stdout()
                    .write_all(&output.stdout)
                    .map_err(|error| error.to_string())?;
                io::stderr()
                    .write_all(&output.stderr)
                    .map_err(|error| error.to_string())?;
                Ok(output.status.code().unwrap_or(1))
            }
            "workspace-label" => {
                require_len(args, 1)?;
                print!(
                    "{}",
                    backend
                        .workspace_label()
                        .map_err(|error| error.to_string())?
                );
                Ok(0)
            }
            "tool-check" => {
                require_len(args, 1)?;
                backend.tool_check().map_err(|error| error.to_string())?;
                Ok(0)
            }
            "version-check" => {
                require_len(args, 1)?;
                backend.version_check().map_err(|error| error.to_string())?;
                Ok(0)
            }
            "server-ensure" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                backend
                    .server_ensure(session)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "workspace-find" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                if let Some(workspace) = backend.workspace_find(session) {
                    print!("{workspace}");
                }
                Ok(0)
            }
            "container-ensure" => {
                let cwd = args
                    .get(1)
                    .map(PathBuf::from)
                    .unwrap_or(std::env::current_dir().map_err(|error| error.to_string())?);
                require_len(args, if args.get(1).is_some() { 2 } else { 1 })?;
                backend.version_check().map_err(|error| error.to_string())?;
                let session = backend.session().to_owned();
                backend
                    .server_ensure(&session)
                    .map_err(|error| error.to_string())?;
                let workspace = backend
                    .workspace_ensure(&session, &cwd)
                    .map_err(|error| error.to_string())?;
                print!(
                    "{session}:{workspace}\t{}",
                    backend.seeded_tab_id().unwrap_or_default()
                );
                Ok(0)
            }
            "task-create" => {
                let container =
                    ContainerId::for_backend(BackendName::Herdr, utf8_arg(args, 1, "container")?)
                        .map_err(|error| error.to_string())?;
                let label = utf8_arg(args, 2, "label")?.to_owned();
                let cwd = PathBuf::from(
                    args.get(3)
                        .ok_or_else(|| "missing working directory".to_owned())?,
                );
                let seed = args
                    .get(4)
                    .and_then(|value| value.to_str())
                    .filter(|value| !value.is_empty());
                require_len(args, if args.get(4).is_some() { 5 } else { 4 })?;
                let endpoint = backend
                    .create_task_full(
                        &container,
                        &TaskSpec {
                            label,
                            working_directory: cwd,
                        },
                        seed,
                    )
                    .map_err(|error| error.to_string())?;
                print!("{} {}", endpoint.tab_id, endpoint.pane_id);
                Ok(0)
            }
            "target-ready" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                backend
                    .target_ready(&target)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "current-path" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .current_path(&target)
                        .map_err(|error| error.to_string())?
                        .display()
                );
                Ok(0)
            }
            "capture" | "capture-ansi" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                let lines = utf8_arg(args, 2, "lines")?.parse::<u32>().unwrap_or(200);
                require_len(args, 3)?;
                let bytes = if command == "capture" {
                    backend.capture(&CaptureRequest {
                        target,
                        lines,
                        byte_limit: 256 * 1024,
                    })
                } else {
                    backend.capture_ansi(&target, lines)
                }
                .map_err(|error| error.to_string())?;
                io::stdout()
                    .write_all(&bytes)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "composer-state" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .composer_state(&target)
                        .map_err(|error| error.to_string())?
                        .as_str()
                );
                Ok(0)
            }
            "send-literal" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                let text = utf8_arg(args, 2, "text")?;
                require_len(args, 3)?;
                backend
                    .send_literal(&target, text)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "send-key" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                let key = utf8_arg(args, 2, "key")?;
                require_len(args, 3)?;
                backend
                    .send_key(&target, key)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "send-text-line" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                let text = utf8_arg(args, 2, "text")?;
                require_len(args, 3)?;
                backend
                    .send_text_line(&target, text)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "send-submit" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                let text = utf8_arg(args, 2, "text")?;
                let retries = utf8_arg(args, 3, "retries")?
                    .parse()
                    .map_err(|_| "invalid retries".to_owned())?;
                let enter_delay = parse_seconds(utf8_arg(args, 4, "enter delay")?)?;
                let settle = parse_seconds(utf8_arg(args, 5, "settle")?)?;
                require_len(args, 6)?;
                match backend.send_submit(
                    &target,
                    SubmitRequest {
                        text,
                        retries,
                        enter_delay,
                        settle,
                    },
                ) {
                    Ok(state) => print!("{}", state.as_str()),
                    Err(_) => print!("send-failed"),
                }
                Ok(0)
            }
            "native-state" | "busy-state" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                let state = backend.native_state(&target).ok();
                if command == "native-state" {
                    print!(
                        "{}",
                        state.map_or("unknown", |state| match state {
                            multplx_backend::facade::NativeState::Idle => "idle",
                            multplx_backend::facade::NativeState::Working => "working",
                            multplx_backend::facade::NativeState::Blocked => "blocked",
                            multplx_backend::facade::NativeState::Done => "done",
                        })
                    );
                } else {
                    print!(
                        "{}",
                        match state {
                            Some(multplx_backend::facade::NativeState::Working) => "busy",
                            Some(
                                multplx_backend::facade::NativeState::Idle
                                | multplx_backend::facade::NativeState::Blocked
                                | multplx_backend::facade::NativeState::Done,
                            ) => "idle",
                            None => "unknown",
                        }
                    );
                }
                Ok(0)
            }
            "pane-agent-state" => {
                let session = utf8_arg(args, 1, "session")?;
                let pane = utf8_arg(args, 2, "pane")?;
                require_len(args, 3)?;
                print!("{}", backend.pane_agent_state(session, pane).as_str());
                Ok(0)
            }
            "agent-state" | "agent-alive" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                let state = backend.agent_state(&target);
                print!(
                    "{}",
                    if command == "agent-state" {
                        state.as_str()
                    } else {
                        state.alive_token()
                    }
                );
                Ok(0)
            }
            "kill" => {
                let target = target(utf8_arg(args, 1, "target")?)?;
                require_len(args, 2)?;
                let _ = backend.kill_verified(&target);
                Ok(0)
            }
            "list-live" => {
                let session = args
                    .get(1)
                    .and_then(|value| value.to_str())
                    .unwrap_or(backend.session())
                    .to_owned();
                require_len(args, if args.get(1).is_some() { 2 } else { 1 })?;
                for live in backend
                    .list_live_scoped(&session)
                    .map_err(|error| error.to_string())?
                {
                    println!("{}\t{}", live.target.endpoint(), live.label);
                }
                Ok(0)
            }
            "events-capable" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                Ok(if backend.events_capable(session) {
                    0
                } else {
                    1
                })
            }
            "event-reader" => {
                let socket = PathBuf::from(
                    args.get(1)
                        .ok_or_else(|| "missing socket path".to_owned())?,
                );
                let timeout = parse_seconds(utf8_arg(args, 2, "timeout")?)?;
                if args.len() < 4 {
                    return Err("at least one pane is required".to_owned());
                }
                let panes = args[3..]
                    .iter()
                    .map(|value| value.to_string_lossy().into_owned())
                    .collect::<Vec<_>>();
                match multplx_backend::herdr_wire::event_wait(&socket, timeout, &panes, |line| {
                    writeln!(io::stdout(), "{line}")?;
                    io::stdout().flush()
                }) {
                    Ok(()) => Ok(0),
                    Err(
                        multplx_backend::herdr_wire::WireError::Invalid(_)
                        | multplx_backend::herdr_wire::WireError::Connect(_)
                        | multplx_backend::herdr_wire::WireError::Send(_),
                    ) => Ok(2),
                    Err(multplx_backend::herdr_wire::WireError::Protocol(_)) => Ok(3),
                    Err(multplx_backend::herdr_wire::WireError::Receive(_)) => Ok(4),
                }
            }
            "workspace-move" => {
                let socket = PathBuf::from(
                    args.get(1)
                        .ok_or_else(|| "missing socket path".to_owned())?,
                );
                let workspace = utf8_arg(args, 2, "workspace")?;
                let index = utf8_arg(args, 3, "insert index")?
                    .parse::<u64>()
                    .map_err(|_| "invalid insert index".to_owned())?;
                require_len(args, 4)?;
                match multplx_backend::herdr_wire::workspace_move(&socket, workspace, index) {
                    Ok(value) => {
                        println!(
                            "{}",
                            serde_json::to_string(&value).map_err(|error| error.to_string())?
                        );
                        Ok(0)
                    }
                    Err(
                        multplx_backend::herdr_wire::WireError::Invalid(_)
                        | multplx_backend::herdr_wire::WireError::Connect(_),
                    ) => Ok(2),
                    Err(
                        multplx_backend::herdr_wire::WireError::Send(_)
                        | multplx_backend::herdr_wire::WireError::Receive(_),
                    ) => Ok(3),
                    Err(multplx_backend::herdr_wire::WireError::Protocol(_)) => Ok(4),
                }
            }
            "wait-transition" => {
                let session = utf8_arg(args, 1, "session")?;
                let timeout = parse_seconds(utf8_arg(args, 2, "timeout")?)?;
                let state =
                    PathBuf::from(args.get(3).ok_or_else(|| "missing state dir".to_owned())?);
                if args.len() < 5 {
                    return Ok(2);
                }
                let windows = args[4..]
                    .iter()
                    .map(|value| value.to_string_lossy().into_owned())
                    .collect::<Vec<_>>();
                match backend.wait_transition_in_state(session, timeout, &state, &windows) {
                    Ok(Some(record)) => {
                        print!("{}", record.render());
                        Ok(0)
                    }
                    Ok(None) => Ok(1),
                    Err(_) => Ok(2),
                }
            }
            "transition-commit" => {
                let state = PathBuf::from(args.get(1).ok_or_else(|| "missing state".to_owned())?);
                let session = utf8_arg(args, 2, "session")?;
                let record = TransitionRecord::parse(utf8_arg(args, 3, "record")?)
                    .map_err(|error| error.to_string())?;
                require_len(args, 4)?;
                commit_transition(&state, session, &record).map_err(|error| error.to_string())?;
                Ok(0)
            }
            "transition-clear" => {
                let state = PathBuf::from(args.get(1).ok_or_else(|| "missing state".to_owned())?);
                let window = utf8_arg(args, 2, "window")?;
                require_len(args, 3)?;
                clear_transition(&state, window).map_err(|error| error.to_string())?;
                Ok(0)
            }
            "projection-id" => {
                require_len(args, 1)?;
                print!("{}", projection_id().map_err(|error| error.to_string())?);
                Ok(0)
            }
            "projection-label" => {
                let task = utf8_arg(args, 1, "task")?;
                let token = utf8_arg(args, 2, "token")?;
                require_len(args, 3)?;
                print!("{}", projection_workspace_label(task, token));
                Ok(0)
            }
            "concise-task-label" => {
                let task = utf8_arg(args, 1, "task")?;
                require_len(args, 2)?;
                print!("{}", concise_task_label(task));
                Ok(0)
            }
            "normalize-key" => {
                let key = utf8_arg(args, 1, "key")?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    match key {
                        "Enter" | "enter" => "enter",
                        "Escape" | "escape" | "Esc" | "esc" => "escape",
                        "C-c" | "c-c" | "ctrl+c" | "Ctrl+C" => "ctrl+c",
                        other => other,
                    }
                );
                Ok(0)
            }
            "journal-path" => {
                let state = PathBuf::from(args.get(1).ok_or_else(|| "missing state".to_owned())?);
                let task = utf8_arg(args, 2, "task")?;
                require_len(args, 3)?;
                print!("{}", journal_path(&state, task).display());
                Ok(0)
            }
            "journal-create" => {
                let state = PathBuf::from(args.get(1).ok_or_else(|| "missing state".to_owned())?);
                let task = utf8_arg(args, 2, "task")?;
                require_len(args, 3)?;
                let token = projection_id().map_err(|error| error.to_string())?;
                create_journal(&state, task, &token).map_err(|error| error.to_string())?;
                print!("{token}");
                Ok(0)
            }
            "journal-snapshot" => {
                let path = PathBuf::from(args.get(1).ok_or_else(|| "missing journal".to_owned())?);
                let task = utf8_arg(args, 2, "task")?;
                require_len(args, 3)?;
                match read_journal(&path, task).map_err(|error| error.to_string())? {
                    ProjectionJournal::V1 {
                        task_id,
                        projection_id,
                    } => print!("1\t{task_id}\t{projection_id}"),
                    ProjectionJournal::V2(binding) => print!(
                        "2\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}\t{}",
                        binding.task_id,
                        binding.projection_id,
                        binding.home.display(),
                        binding.session,
                        binding.workspace_id,
                        binding.tab_id,
                        binding.pane_id,
                        binding.parent_workspace_id,
                        binding.parent_label,
                        binding.workspace_label,
                        binding.task_label
                    ),
                }
                Ok(0)
            }
            "journal-bind" => {
                require_len(args, 12)?;
                let path = PathBuf::from(&args[1]);
                let binding = ProjectionBinding {
                    task_id: utf8_arg(args, 2, "task")?.to_owned(),
                    projection_id: read_journal(&path, utf8_arg(args, 2, "task")?)
                        .map_err(|error| error.to_string())?
                        .projection_id()
                        .to_owned(),
                    home: home_identity(Path::new(
                        args.get(3).ok_or_else(|| "missing home".to_owned())?,
                    ))
                    .map_err(|error| error.to_string())?,
                    session: utf8_arg(args, 4, "session")?.to_owned(),
                    workspace_id: utf8_arg(args, 5, "workspace")?.to_owned(),
                    tab_id: utf8_arg(args, 6, "tab")?.to_owned(),
                    pane_id: utf8_arg(args, 7, "pane")?.to_owned(),
                    parent_workspace_id: utf8_arg(args, 8, "parent workspace")?.to_owned(),
                    parent_label: utf8_arg(args, 9, "parent label")?.to_owned(),
                    workspace_label: utf8_arg(args, 10, "workspace label")?.to_owned(),
                    task_label: utf8_arg(args, 11, "task label")?.to_owned(),
                };
                bind_journal(&path, binding).map_err(|error| error.to_string())?;
                Ok(0)
            }
            "journal-write-v2" => {
                require_len(args, 13)?;
                write_journal_v2(
                    Path::new(&args[1]),
                    ProjectionBinding {
                        task_id: utf8_arg(args, 2, "task")?.to_owned(),
                        projection_id: utf8_arg(args, 3, "projection id")?.to_owned(),
                        home: home_identity(Path::new(
                            args.get(4).ok_or_else(|| "missing home".to_owned())?,
                        ))
                        .map_err(|error| error.to_string())?,
                        session: utf8_arg(args, 5, "session")?.to_owned(),
                        workspace_id: utf8_arg(args, 6, "workspace")?.to_owned(),
                        tab_id: utf8_arg(args, 7, "tab")?.to_owned(),
                        pane_id: utf8_arg(args, 8, "pane")?.to_owned(),
                        parent_workspace_id: utf8_arg(args, 9, "parent workspace")?.to_owned(),
                        parent_label: utf8_arg(args, 10, "parent label")?.to_owned(),
                        workspace_label: utf8_arg(args, 11, "workspace label")?.to_owned(),
                        task_label: utf8_arg(args, 12, "task label")?.to_owned(),
                    },
                )
                .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "journal-replace" => {
                require_len(args, 7)?;
                replace_journal_endpoint(
                    Path::new(&args[1]),
                    utf8_arg(args, 2, "task")?,
                    utf8_arg(args, 3, "old tab")?,
                    utf8_arg(args, 4, "old pane")?,
                    utf8_arg(args, 5, "new tab")?,
                    utf8_arg(args, 6, "new pane")?,
                )
                .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "home-identity" => {
                require_len(args, 2)?;
                print!(
                    "{}",
                    home_identity(Path::new(&args[1]))
                        .map_err(|error| error.to_string())?
                        .display()
                );
                Ok(0)
            }
            "focus-snapshot" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .focus_snapshot(session)
                        .map_err(|error| error.to_string())?
                        .render()
                );
                Ok(0)
            }
            "focus-restore" => {
                let session = utf8_arg(args, 1, "session")?;
                let raw = utf8_arg(args, 2, "snapshot")?;
                require_len(args, 3)?;
                let (workspace_id, tab_id) = raw
                    .split_once('\t')
                    .ok_or_else(|| "malformed focus snapshot".to_owned())?;
                backend
                    .focus_restore(
                        session,
                        &FocusSnapshot {
                            workspace_id: workspace_id.to_owned(),
                            tab_id: tab_id.to_owned(),
                        },
                    )
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "close-pane-focus" => {
                let session = utf8_arg(args, 1, "session")?;
                let pane = utf8_arg(args, 2, "pane")?;
                let required = args
                    .get(3)
                    .and_then(|value| value.to_str())
                    .filter(|value| !value.is_empty())
                    .map(|value| match value {
                        "dead" => Ok(PaneAgentState::Dead),
                        "no-agent" => Ok(PaneAgentState::NoAgent),
                        "live" => Ok(PaneAgentState::Live),
                        "unknown" => Ok(PaneAgentState::Unknown),
                        _ => Err("invalid pane state".to_owned()),
                    })
                    .transpose()?;
                require_len(args, if args.get(3).is_some() { 4 } else { 3 })?;
                backend
                    .close_pane_focus_preserving(session, pane, required)
                    .map_err(|error| error.to_string())?;
                Ok(0)
            }
            "presentation-lock-path" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .presentation_session_lock_path(session)
                        .map_err(|error| error.to_string())?
                        .display()
                );
                Ok(0)
            }
            "presentation-socket-path" => {
                let session = utf8_arg(args, 1, "session")?;
                require_len(args, 2)?;
                print!(
                    "{}",
                    backend
                        .presentation_session_socket_path(session)
                        .map_err(|error| error.to_string())?
                        .display()
                );
                Ok(0)
            }
            "parent-workspace" => {
                let session = utf8_arg(args, 1, "session")?;
                let label = utf8_arg(args, 2, "label")?;
                require_len(args, 3)?;
                print!(
                    "{}",
                    backend
                        .parent_workspace_exact(session, label)
                        .map_err(|error| error.to_string())?
                );
                Ok(0)
            }
            "projection-create" => {
                require_len(args, 4)?;
                let endpoint = backend
                    .projection_create_task(
                        Path::new(&args[1]),
                        utf8_arg(args, 2, "workspace label")?,
                        utf8_arg(args, 3, "task label")?,
                    )
                    .map_err(|error| error.to_string())?;
                print!(
                    "{}\t{}\t{}\t{}\t{}\t{}",
                    endpoint.session,
                    endpoint.workspace_id,
                    endpoint.seeded_tab_id,
                    endpoint.seeded_pane_id,
                    endpoint.tab_id,
                    endpoint.pane_id
                );
                Ok(0)
            }
            "projection-order" => {
                let session = utf8_arg(args, 1, "session")?;
                let workspace = utf8_arg(args, 2, "workspace")?;
                let parent = utf8_arg(args, 3, "parent")?;
                require_len(args, 4)?;
                // Best effort by contract: stable warnings belong to the shell adapter.
                Ok(
                    if backend
                        .order_projection_best_effort(session, workspace, parent)
                        .is_ok()
                    {
                        0
                    } else {
                        1
                    },
                )
            }
            "projection-live-binding" => {
                require_len(args, 10)?;
                let session = utf8_arg(args, 1, "session")?;
                let binding = ProjectionBinding {
                    task_id: "compat".to_owned(),
                    projection_id: utf8_arg(args, 2, "token")?.to_owned(),
                    home: PathBuf::from("/"),
                    session: session.to_owned(),
                    workspace_id: utf8_arg(args, 3, "workspace")?.to_owned(),
                    tab_id: utf8_arg(args, 4, "tab")?.to_owned(),
                    pane_id: utf8_arg(args, 5, "pane")?.to_owned(),
                    parent_workspace_id: utf8_arg(args, 6, "parent workspace")?.to_owned(),
                    parent_label: utf8_arg(args, 7, "parent label")?.to_owned(),
                    workspace_label: utf8_arg(args, 8, "workspace label")?.to_owned(),
                    task_label: utf8_arg(args, 9, "task label")?.to_owned(),
                };
                Ok(
                    if backend.projection_live_binding_matches(session, &binding) {
                        0
                    } else {
                        1
                    },
                )
            }
            "projection-recovery-allows-flat" => {
                require_len(args, 4)?;
                Ok(
                    if backend.projection_recovery_allows_flat(
                        utf8_arg(args, 1, "session")?,
                        Path::new(&args[2]),
                        utf8_arg(args, 3, "task")?,
                    ) {
                        0
                    } else {
                        1
                    },
                )
            }
            "projection-endpoint-matches" => {
                require_len(args, 5)?;
                Ok(
                    if backend.projection_endpoint_matches_journal(
                        utf8_arg(args, 1, "session")?,
                        utf8_arg(args, 2, "workspace")?,
                        Path::new(&args[3]),
                        utf8_arg(args, 4, "task")?,
                    ) {
                        0
                    } else {
                        1
                    },
                )
            }
            "projection-reclaim" => {
                require_len(args, 11)?;
                match backend.projection_reclaim_task(
                    utf8_arg(args, 1, "session")?,
                    Path::new(&args[2]),
                    utf8_arg(args, 3, "task")?,
                    Path::new(&args[4]),
                    utf8_arg(args, 5, "workspace")?,
                    utf8_arg(args, 6, "tab")?,
                    utf8_arg(args, 7, "pane")?,
                    utf8_arg(args, 8, "parent label")?,
                    utf8_arg(args, 9, "task label")?,
                    Path::new(&args[10]),
                ) {
                    ReclaimOutcome::Reclaimed { tab_id, pane_id } => {
                        print!("{tab_id}\t{pane_id}");
                        Ok(0)
                    }
                    ReclaimOutcome::Flat => Ok(2),
                    ReclaimOutcome::Refuse => Ok(1),
                }
            }
            _ => Err(format!("unknown Herdr command: {command}")),
        }
    })();
    match result {
        Ok(status) => status,
        Err(error) => {
            eprintln!("mx herdr: {error}");
            1
        }
    }
}

fn utf8_arg<'a>(args: &'a [OsString], index: usize, name: &str) -> Result<&'a str, String> {
    args.get(index)
        .and_then(|value| value.to_str())
        .ok_or_else(|| format!("missing or non-UTF-8 {name}"))
}

fn require_len(args: &[OsString], expected: usize) -> Result<(), String> {
    if args.len() == expected {
        Ok(())
    } else {
        Err(format!(
            "expected {} arguments, got {}",
            expected.saturating_sub(1),
            args.len().saturating_sub(1)
        ))
    }
}

fn run_peek(target: &str, lines: u32) -> i32 {
    use multplx_backend::facade::RuntimeBackend;

    let (_, home, _) = active_paths();
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    let mut resolver = multplx_backend::tmux::TmuxBackend::system();
    let resolved = match multplx_backend::facade::resolve_selector(target, &state, &mut resolver) {
        Ok(resolved) => resolved,
        Err(error) => return backend_error(error),
    };
    let request = multplx_backend::facade::CaptureRequest {
        target: resolved,
        lines,
        byte_limit: 256 * 1024,
    };
    let result = match request.target.backend() {
        multplx_backend::facade::BackendName::Tmux => resolver.capture(&request),
        multplx_backend::facade::BackendName::Herdr => {
            multplx_backend::herdr::HerdrBackend::system().capture(&request)
        }
        multplx_backend::facade::BackendName::Cmux => {
            multplx_backend::cmux::CmuxBackend::system().capture(&request)
        }
    };
    match result {
        Ok(bytes) => match io::stdout().write_all(&bytes) {
            Ok(()) => 0,
            Err(error) => backend_error(error),
        },
        Err(error) => backend_error(error),
    }
}

fn run_actor_state(id: &str) -> i32 {
    let task = match multplx_core::identifiers::TaskId::parse(id) {
        Ok(task) => task,
        Err(_) => {
            eprintln!("usage: mx-actor-state.sh <id>");
            return 2;
        }
    };
    let (_, home, _) = active_paths();
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    let request = multplx_backend::actor_state::ActorStateRequest::from_environment(state, task);
    let name =
        match multplx_backend::facade::backend_of_meta(&request.state.join(format!("{id}.meta"))) {
            Ok(name) => name,
            Err(error) => return backend_error(error),
        };
    let mut backend = multplx_backend::facade::system_backend(name);
    let mut runner = multplx_backend::command::SystemCommandRunner;
    match multplx_backend::actor_state::reconcile(&request, backend.as_mut(), &mut runner) {
        Ok(output) => {
            for warning in output.warnings {
                eprintln!("{warning}");
            }
            print!("{}", output.line);
            0
        }
        Err(error) => backend_error(error),
    }
}

fn active_paths() -> (PathBuf, PathBuf, PathBuf) {
    let installed = if std::env::var_os("MX_ROOT_OVERRIDE").is_some()
        && std::env::var_os("MX_HOME").is_some()
    {
        None
    } else {
        match launcher::installed_runtime_paths() {
            Ok(paths) => paths,
            Err(message) => {
                eprintln!("mx: refusing invalid installed runtime binding: {message}");
                std::process::exit(2);
            }
        }
    };
    let root = std::env::var_os("MX_ROOT_OVERRIDE")
        .or_else(|| std::env::var_os("MX_RUST_SOURCE_ROOT"))
        .map(PathBuf::from)
        .or_else(|| installed.as_ref().map(|(root, _)| root.clone()))
        .unwrap_or_else(|| std::env::current_dir().unwrap_or_else(|_| PathBuf::from(".")));
    let home = std::env::var_os("MX_HOME")
        .map(PathBuf::from)
        .or_else(|| installed.map(|(_, home)| home))
        .unwrap_or_else(|| root.clone());
    let data = std::env::var_os("MX_DATA_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("data"));
    (root, home, data)
}

fn runtime_root(logical_root: &Path) -> PathBuf {
    std::env::var_os("MX_RUST_SOURCE_ROOT")
        .map(PathBuf::from)
        .unwrap_or_else(|| logical_root.to_owned())
}

fn run_backlog(args: &[OsString]) -> i32 {
    let (_, _, data) = active_paths();
    match multplx_domain::backlog::run_cli(args, data.join("backlog.md")) {
        Ok(output) => {
            print!("{output}");
            0
        }
        Err(error) => {
            if error.usage {
                eprint!("{}", multplx_domain::backlog::USAGE);
            } else if !error.message.is_empty() {
                if error.message.starts_with("mx-backlog:") {
                    eprintln!("{}", error.message);
                } else {
                    eprintln!("mx-backlog: {}", error.message);
                }
            }
            error.code
        }
    }
}

fn run_backlog_handoff(id: &str, keys: &[String]) -> i32 {
    let (root, home, data) = active_paths();
    match multplx_domain::handoff::run(&root, &home, &data, id, keys) {
        Ok(output) => {
            print!("{output}");
            0
        }
        Err(error) => {
            eprintln!("{}", error.message);
            1
        }
    }
}

fn run_project_mode(name: &str) -> i32 {
    let (_, _, data) = active_paths();
    let resolution = multplx_domain::project_registry::resolve(&data.join("projects.md"), name);
    if let Some(warning) = resolution.warning.as_deref() {
        eprintln!("{warning}");
    }
    print!("{}", resolution.render());
    0
}

const OPERATIONAL_USAGE: &str = "Usage:\n  bin/mx-operational-input.sh encode <kind>  # body on stdin\n  bin/mx-operational-input.sh kind           # current input on stdin\n  bin/mx-operational-input.sh classify       # current or legacy input on stdin\n  bin/mx-operational-input.sh body           # current input on stdin\n\nCurrent construction kinds:\n  session-start watcher turn-end-guard away-supervisor from-parent launch-brief\n\nThe from-parent kind emits [mx-from-parent] plus U+2063. The exact old marked carrier and from-broker kind are read compatibility only.\n";

const REQUEST_USAGE: &str = "Usage:\n  mx request connection\n  mx request submit --batch <id> --request <id> --task <id> --client <id> --project <id> --checkout <id> --start <revision> --brief <n> --scope <text> [--depends <task-id>]... [--artifact <path>] [--parent-task <id> --parent-home <path>] [--attempt <id> --generation <n>]\n  mx request get <request-id>\n  mx request acknowledge <request-id>\n  mx request response <request-id> --id <response-id> --summary <text> [--artifact <path>]\n  mx request complete <request-id> --id <completion-id> --summary <text> [--artifact <path>]\n\nSubmit returns the durable per-item receipt. Reusing the same request ID and bindings converges; changed bindings fail. One batch may contain independent project-bound items. Delivery, acknowledgement, response and completion are separate facts.\n";

fn request_connected_owner(
    state: &Path,
    processes: &SystemProcessProbe,
) -> Result<Option<multplx_core::process::ProcessIdentity>, String> {
    use multplx_core::process::ProcessProbe;
    use multplx_core::session_lock::{SessionLockStatus, harness_regex, status};

    match status(state.join(".lock"), processes, &harness_regex()) {
        SessionLockStatus::Held(pid) => processes
            .identity(pid)
            .map(Some)
            .map_err(|error| error.to_string()),
        SessionLockStatus::Free | SessionLockStatus::Stale(_) => Ok(None),
        SessionLockStatus::Unreadable => Err("orchestrator connection record is unreadable".into()),
    }
}

fn request_option(values: &[String], name: &str) -> Result<Option<String>, String> {
    let matches = values
        .windows(2)
        .filter(|pair| pair[0] == name)
        .map(|pair| pair[1].clone())
        .collect::<Vec<_>>();
    if matches.len() > 1 {
        return Err(format!("{name} may be supplied once"));
    }
    Ok(matches.into_iter().next())
}

fn request_required(values: &[String], name: &str) -> Result<String, String> {
    request_option(values, name)?.ok_or_else(|| format!("{name} is required"))
}

fn request_result(
    values: &[String],
) -> Result<multplx_domain::operational_input::RequestResult, String> {
    if values.len() < 4 || !values.len().is_multiple_of(2) {
        return Err("request result options require values".into());
    }
    for index in (0..values.len()).step_by(2) {
        if !matches!(values[index].as_str(), "--id" | "--summary" | "--artifact") {
            return Err(format!("unknown request result option: {}", values[index]));
        }
    }
    Ok(multplx_domain::operational_input::RequestResult {
        id: request_required(values, "--id")?,
        recorded_at: SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .unwrap_or_default()
            .as_secs(),
        summary: request_required(values, "--summary")?,
        artifact: request_option(values, "--artifact")?,
    })
}

fn run_request(args: &[OsString]) -> i32 {
    use multplx_domain::operational_input::{RequestStore, RequestSubmission};

    let values = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    if values.is_empty() || matches!(values.first().map(String::as_str), Some("-h" | "--help")) {
        print!("{REQUEST_USAGE}");
        return 0;
    }
    let result: Result<String, String> = (|| {
        let (home, state) = wake_state()?;
        let processes = SystemProcessProbe::default();
        let store = RequestStore::new(&state, &home);
        match values[0].as_str() {
            "connection" if values.len() == 1 => {
                let owner = request_connected_owner(&state, &processes)?;
                let connected = owner.is_some();
                let provider = detect_primary_harness(&runtime_root(&active_paths().0));
                serde_json::to_string(&serde_json::json!({
                    "schema": "mx-orchestrator-connection.v1",
                    "home": fs::canonicalize(&home).map_err(|error| error.to_string())?,
                    "state": fs::canonicalize(&state).map_err(|error| error.to_string())?,
                    "owner": owner,
                    "connected": connected,
                    "provider": if provider == "unknown" { serde_json::Value::Null } else { serde_json::Value::String(provider) },
                    "endpoint": serde_json::Value::Null,
                    "attachment": "unavailable",
                    "attachment_detail": "no validated primary conversation endpoint is recorded; durable request submission remains available",
                }))
                .map_err(|error| error.to_string())
            }
            "get" if values.len() == 2 => {
                serde_json::to_string(&store.get(&values[1])?).map_err(|error| error.to_string())
            }
            "submit" => {
                const OPTIONS: &[&str] = &[
                    "--batch",
                    "--request",
                    "--task",
                    "--client",
                    "--project",
                    "--checkout",
                    "--start",
                    "--brief",
                    "--scope",
                    "--depends",
                    "--artifact",
                    "--parent-task",
                    "--parent-home",
                    "--attempt",
                    "--generation",
                ];
                if values.len() < 3 || !(values.len() - 1).is_multiple_of(2) {
                    return Err("submit options require values".into());
                }
                for index in (1..values.len()).step_by(2) {
                    if !OPTIONS.contains(&values[index].as_str()) {
                        return Err(format!("unknown submit option: {}", values[index]));
                    }
                }
                let owner = request_connected_owner(&state, &processes)?;
                let dependencies = values
                    .windows(2)
                    .filter(|pair| pair[0] == "--depends")
                    .map(|pair| pair[1].clone())
                    .collect::<Vec<_>>();
                let parent_task = request_option(&values, "--parent-task")?;
                let parent_home = request_option(&values, "--parent-home")?;
                let attempt = request_option(&values, "--attempt")?;
                let generation = request_option(&values, "--generation")?
                    .map(|value| {
                        value
                            .parse::<u64>()
                            .map_err(|_| "--generation must be positive")
                    })
                    .transpose()?
                    .filter(|value| *value > 0);
                if parent_task.is_some() != parent_home.is_some()
                    || attempt.is_some() != generation.is_some()
                {
                    return Err(
                        "parent task/home and attempt/generation must be supplied together".into(),
                    );
                }
                let brief = request_required(&values, "--brief")?
                    .parse::<u64>()
                    .ok()
                    .filter(|value| *value > 0)
                    .ok_or("--brief must be positive")?;
                let batch_id = request_required(&values, "--batch")?;
                let request_id = request_required(&values, "--request")?;
                let task_id = request_required(&values, "--task")?;
                let client_id = request_required(&values, "--client")?;
                let project_id = request_required(&values, "--project")?;
                let checkout_id = request_required(&values, "--checkout")?;
                let starting_revision = request_required(&values, "--start")?;
                let scope = request_required(&values, "--scope")?;
                let context_artifact = request_option(&values, "--artifact")?;
                let previously_accepted = store.get(&request_id).ok();
                let binding =
                    multplx_domain::project_registry::resolve_checkout(&home, &checkout_id)?;
                if binding.project_id != project_id
                    || binding.checkout_id != checkout_id
                    || (previously_accepted.is_none()
                        && binding.starting_revision != starting_revision)
                {
                    return Err(format!(
                        "request project binding does not match validated checkout: project={} checkout={} start={}",
                        binding.project_id, binding.checkout_id, binding.starting_revision
                    ));
                }
                let request = RequestSubmission {
                    batch_id: &batch_id,
                    request_id: &request_id,
                    task_id: &task_id,
                    client_id: &client_id,
                    recipient_owner: owner.as_ref(),
                    parent_task_id: parent_task.as_deref(),
                    parent_home: parent_home.as_deref(),
                    attempt_id: attempt.as_deref(),
                    attempt_generation: generation,
                    project_id: &project_id,
                    checkout_id: &checkout_id,
                    starting_revision: &starting_revision,
                    brief_revision: brief,
                    scope: &scope,
                    dependencies: &dependencies,
                    context_artifact: context_artifact.as_deref(),
                };
                let accepted = store.submit(&request, SystemTime::now(), None)?;
                let key = format!("request-{}", accepted.request.request_id);
                let payload = format!(
                    "request: batch={} request={} task={} project={} brief={}",
                    accepted.request.batch_id,
                    accepted.request.request_id,
                    accepted.request.task_id,
                    accepted.request.project_id,
                    accepted.request.brief_revision
                );
                let (wake, _) = multplx_core::wake::WakeQueue::new(&state)
                    .append_once(
                        multplx_core::wake::WakeKind::Signal,
                        &key,
                        &payload,
                        SystemTime::now(),
                        &processes,
                    )
                    .map_err(|error| error.to_string())?;
                let recorded = store.record_notification(
                    &accepted.request.request_id,
                    &format!("wake-{:020}", wake.sequence),
                )?;
                serde_json::to_string(&recorded).map_err(|error| error.to_string())
            }
            "acknowledge" if values.len() == 2 => {
                let (owner, _) = wake_handler_owner(&state, &processes)?;
                serde_json::to_string(&store.acknowledge(&values[1], &owner, SystemTime::now())?)
                    .map_err(|error| error.to_string())
            }
            "response" if values.len() >= 6 => {
                let (owner, _) = wake_handler_owner(&state, &processes)?;
                serde_json::to_string(&store.record_response(
                    &values[1],
                    &owner,
                    request_result(&values[2..])?,
                )?)
                .map_err(|error| error.to_string())
            }
            "complete" if values.len() >= 6 => {
                let (owner, _) = wake_handler_owner(&state, &processes)?;
                serde_json::to_string(&store.record_completion(
                    &values[1],
                    &owner,
                    request_result(&values[2..])?,
                )?)
                .map_err(|error| error.to_string())
            }
            _ => Err("invalid request operation or arguments".into()),
        }
    })();
    match result {
        Ok(output) => {
            println!("{output}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            eprint!("{REQUEST_USAGE}");
            1
        }
    }
}

fn run_operational_input(args: &[OsString]) -> i32 {
    let values = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    let Some(command) = values.first().map(String::as_str) else {
        eprint!("{OPERATIONAL_USAGE}");
        return 2;
    };
    if matches!(command, "-h" | "--help" | "help") {
        print!("{OPERATIONAL_USAGE}");
        return 0;
    }
    let valid_shape = matches!(
        (command, values.len()),
        ("encode", 2) | ("kind" | "classify" | "body", 1)
    );
    if !valid_shape {
        eprint!("{OPERATIONAL_USAGE}");
        return 2;
    }
    let input = match read_stdin() {
        Ok(bytes) => String::from_utf8_lossy(&bytes).into_owned(),
        Err(_) => return 2,
    };
    use multplx_domain::operational_input as protocol;
    match (command, values.get(1), values.len()) {
        ("encode", Some(kind), 2) => {
            let Some(kind) = protocol::Kind::parse(kind) else {
                return 2;
            };
            let Some(output) = protocol::construct(kind, &input) else {
                return 2;
            };
            print!("{output}");
            0
        }
        ("kind", None, 1) => protocol::current_kind(&input).map_or(1, |kind| {
            println!("{kind}");
            0
        }),
        ("classify", None, 1) => protocol::classify(&input).map_or(1, |kind| {
            println!("{kind}");
            0
        }),
        ("body", None, 1) => protocol::body(&input).map_or(1, |body| {
            print!("{body}");
            0
        }),
        _ => {
            eprint!("{OPERATIONAL_USAGE}");
            2
        }
    }
}

fn inherit_outcome(outcome: multplx_domain::inheritance::Outcome) -> i32 {
    if let Some(report) = std::env::var_os("MX_CONFIG_INHERIT_REPORT") {
        outcome.append_report(Some(Path::new(&report)));
    }
    print!("{}", outcome.stdout);
    eprint!("{}", outcome.stderr);
    i32::from(outcome.failed)
}

fn run_config_inherit(args: &[OsString]) -> i32 {
    use multplx_domain::inheritance as inherit;
    let values = args
        .iter()
        .map(|value| value.to_string_lossy().into_owned())
        .collect::<Vec<_>>();
    let value = |index: usize| values.get(index).map(PathBuf::from);
    let Some(command) = values.first().map(String::as_str) else {
        return 2;
    };
    let result: Result<i32, String> = match command {
        "file-mode" if values.len() == 2 => std::fs::metadata(&values[1])
            .map(|metadata| {
                use std::os::unix::fs::PermissionsExt;
                println!("{:o}", metadata.permissions().mode() & 0o7777);
                0
            })
            .map_err(|error| error.to_string()),
        "file-device" if values.len() == 2 => std::fs::metadata(&values[1])
            .map(|metadata| {
                use std::os::unix::fs::MetadataExt;
                println!("{}", metadata.dev());
                0
            })
            .map_err(|error| error.to_string()),
        "file-links" if values.len() == 2 => std::fs::metadata(&values[1])
            .map(|metadata| {
                use std::os::unix::fs::MetadataExt;
                println!("{}", metadata.nlink());
                0
            })
            .map_err(|error| error.to_string()),
        "sha256" if values.len() == 2 => inherit::sha256(Path::new(&values[1]))
            .map(|hash| {
                println!("{hash}");
                0
            })
            .map_err(|error| error.to_string()),
        "propagate-config" if values.len() == 3 => {
            inherit::propagate_config(Path::new(&values[1]), Path::new(&values[2]))
                .map(inherit_outcome)
                .map_err(|error| error.to_string())
        }
        "propagate-shared" if values.len() == 3 => Ok(inherit_outcome(inherit::propagate_shared(
            Path::new(&values[1]),
            Path::new(&values[2]),
        ))),
        "propagate-daemon" if (3..=5).contains(&values.len()) => inherit::propagate_daemon(
            Path::new(&values[1]),
            Path::new(&values[2]),
            value(3).as_deref(),
            value(4).as_deref(),
        )
        .map(inherit_outcome)
        .map_err(|error| error.to_string()),
        "changed-items" if values.len() == 2 => inherit::changed_items(Path::new(&values[1]))
            .map(|items| {
                for item in items {
                    println!("{item}");
                }
                0
            })
            .map_err(|error| error.to_string()),
        "lock-path" if values.len() == 2 => {
            println!("{}", inherit::inherit_lock(Path::new(&values[1])).display());
            Ok(0)
        }
        "retry-dir" if values.len() == 3 => {
            println!(
                "{}",
                inherit::retry_dir(Path::new(&values[1]), &values[2]).display()
            );
            Ok(0)
        }
        "pending-stages" if values.len() == 3 => {
            for path in inherit::pending_stages(Path::new(&values[1]), &values[2]) {
                println!("{}", path.display());
            }
            Ok(0)
        }
        "pending-reports" if values.len() == 3 => {
            for path in inherit::pending_reports(Path::new(&values[1]), &values[2]) {
                println!("{}", path.display());
            }
            Ok(0)
        }
        "has-staged" if values.len() == 3 => Ok(i32::from(
            inherit::pending_stages(Path::new(&values[1]), &values[2]).is_empty()
                && inherit::pending_reports(Path::new(&values[1]), &values[2]).is_empty(),
        )),
        "queue-full" if values.len() == 3 => Ok(i32::from(!inherit::retry_queue_full(
            Path::new(&values[1]),
            &values[2],
        ))),
        "new-stage" if values.len() == 3 => inherit::next_stage(Path::new(&values[1]), &values[2])
            .map(|path| {
                println!("{}", path.display());
                0
            })
            .map_err(|error| error.to_string()),
        "save-report" if values.len() == 3 => {
            inherit::save_retry_report(Path::new(&values[1]), Path::new(&values[2]))
                .map(|path| {
                    println!("{}", path.display());
                    0
                })
                .map_err(|error| error.to_string())
        }
        "write-instruction" if values.len() == 4 => inherit::write_reread_instruction(
            Path::new(&values[1]),
            Path::new(&values[2]),
            Path::new(&values[3]),
        )
        .map(|written| i32::from(!written))
        .map_err(|error| error.to_string()),
        "mark-pending" if values.len() == 3 => {
            inherit::mark_pending_at(Path::new(&values[1]), Path::new(&values[2]))
                .map(|()| 0)
                .map_err(|error| error.to_string())
        }
        "publish-stage" if values.len() == 3 => {
            inherit::publish_stage(Path::new(&values[1]), Path::new(&values[2]))
                .map(|path| {
                    println!("{}", path.display());
                    0
                })
                .map_err(|error| error.to_string())
        }
        "has-pending" if values.len() == 2 => {
            Ok(i32::from(!inherit::has_pending(Path::new(&values[1]))))
        }
        "pending-instructions" if values.len() == 2 => {
            for path in inherit::pending_instructions(Path::new(&values[1])) {
                println!("{}", path.display());
            }
            Ok(0)
        }
        "cleanup-sent" if values.len() == 2 => {
            inherit::cleanup_sent(Path::new(&values[1]));
            Ok(0)
        }
        "discard-pending" if (2..=4).contains(&values.len()) => {
            Ok(i32::from(!inherit::discard_pending(
                Path::new(&values[1]),
                values.get(2).map(String::as_str),
                values.get(3).map(Path::new),
            )))
        }
        "quarantine-pending" if (2..=4).contains(&values.len()) => {
            Ok(i32::from(!inherit::quarantine_pending(
                Path::new(&values[1]),
                values.get(2).map(String::as_str),
                values.get(3).map(Path::new),
            )))
        }
        "send-reread" if values.len() == 4 => {
            let (root, source_home, _) = active_paths();
            let send_root = runtime_root(&root);
            let state = std::env::var_os("MX_STATE_OVERRIDE")
                .map(PathBuf::from)
                .unwrap_or_else(|| source_home.join("state"));
            let context = inherit::RereadContext {
                id: &values[1],
                destination_home: Path::new(&values[2]),
                report: Path::new(&values[3]),
                source_home: &source_home,
                root: &send_root,
                state: &state,
                skip_pending: std::env::var("MX_CONFIG_REREAD_SKIP_PENDING").as_deref() == Ok("1"),
            };
            let (ok, output) = inherit::send_reread(&context);
            print!("{output}");
            Ok(i32::from(!ok))
        }
        "retry-pending" if values.len() == 3 => {
            let report = tempfile::NamedTempFile::new().map_err(|error| error.to_string());
            report.map(|report| {
                let mut call = vec![OsString::from("send-reread")];
                call.push(values[1].clone().into());
                call.push(values[2].clone().into());
                call.push(report.path().as_os_str().to_owned());
                run_config_inherit(&call)
            })
        }
        _ => Ok(2),
    };
    match result {
        Ok(code) => code,
        Err(error) => {
            eprintln!("{error}");
            1
        }
    }
}

const CONFIG_PUSH_USAGE: &str = "Usage: mx-config-push.sh [--help]\n\nPush the primary Multplx home's declared inherited local material into each\nlive persistent sub-agent home.\n\nThis is local-material-only:\n  - does not fast-forward tracked files\n  - after successful config/* changes, writes a generation-specific\n    literal-content reread instruction and sends its pointer to that live persistent sub-agent\n    (no message when config is unchanged unless a previous send failure is pending)\n  - reports each live home and each inheritable item as pushed, unchanged,\n    skipped, or error\n  - exits non-zero for real propagation errors or reread-send failures\n\nLive homes come from state/*.meta records with the legacy kind=daemon projection.\nThe selected data/agents.md registry (or existing data/daemons.md layout) is only a fallback for missing home= fields in older or\nincomplete meta records.\n\nEnvironment overrides follow the rest of the orchestrator runtime:\n  MX_HOME            active Multplx home\n  MX_ROOT_OVERRIDE  Multplx repo root\n  MX_STATE_OVERRIDE state dir\n  MX_DATA_OVERRIDE  data dir\n  MX_CONFIG_OVERRIDE config dir\n";

fn last_field(text: &str, key: &str) -> String {
    text.lines()
        .filter_map(|line| line.strip_prefix(&format!("{key}=")))
        .next_back()
        .unwrap_or("")
        .to_owned()
}

fn registry_home(path: &Path, id: &str) -> String {
    let Ok(text) = std::fs::read_to_string(path) else {
        return String::new();
    };
    let Some(line) = text
        .lines()
        .rfind(|line| *line == format!("- {id}") || line.starts_with(&format!("- {id} ")))
    else {
        return String::new();
    };
    let Some(start) = line.rfind("(home:") else {
        return String::new();
    };
    line[start + 6..]
        .trim_start()
        .split_once(';')
        .map_or("", |(home, _)| home.trim_end())
        .to_owned()
}

fn live_daemons(state: &Path, registry: &Path) -> Vec<(String, String, PathBuf)> {
    let mut metadata = std::fs::read_dir(state)
        .ok()
        .into_iter()
        .flatten()
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().and_then(OsStr::to_str) == Some("meta") && path.is_file())
        .collect::<Vec<_>>();
    metadata.sort();
    metadata
        .into_iter()
        .filter_map(|path| {
            let text = std::fs::read_to_string(&path).ok()?;
            if !text.lines().any(|line| line == "kind=daemon") {
                return None;
            }
            let id = path.file_stem()?.to_string_lossy().into_owned();
            let mut home = last_field(&text, "home");
            if home.is_empty() {
                home = registry_home(registry, &id);
            }
            Some((id, home, path))
        })
        .collect()
}

fn run_config_push(args: &[OsString]) -> i32 {
    let values = args
        .iter()
        .map(|value| value.to_string_lossy())
        .collect::<Vec<_>>();
    if values
        .first()
        .is_some_and(|value| matches!(value.as_ref(), "-h" | "--help"))
    {
        print!("{CONFIG_PUSH_USAGE}");
        return 0;
    }
    if !values.is_empty() {
        eprintln!("usage: mx-config-push.sh [--help]");
        return 2;
    }
    use multplx_domain::inheritance as inherit;
    let (root, home, data) = active_paths();
    let send_root = runtime_root(&root);
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("config"));
    let registry = match multplx_core::agent_home::registry_path(&data) {
        Ok(path) => path,
        Err(error) => {
            eprintln!("{error}");
            return 1;
        }
    };
    let records = live_daemons(&state, &registry);
    if records.is_empty() {
        println!("config-push: no live persistent sub-agent homes found");
        return 0;
    }
    println!(
        "config-push: {} -> live persistent sub-agent homes",
        home.display()
    );
    let mut seen = std::collections::BTreeSet::new();
    let mut failed = false;
    for (id, raw_home, metadata) in records {
        if raw_home.is_empty() {
            println!(
                "standing agent {id}: skipped - no home= in {} and no registry home",
                metadata.display()
            );
            continue;
        }
        let validated = match inherit::validate_daemon_home(&id, Path::new(&raw_home), &home, &root)
        {
            Ok(home) => home,
            Err(error) => {
                println!("standing agent {id} ({raw_home}): skipped - unsafe home: {error}");
                continue;
            }
        };
        let target = validated.path;
        if !seen.insert(target.clone()) {
            println!(
                "standing agent {id} ({}): skipped - already processed for another live meta",
                target.display()
            );
            continue;
        }
        println!("standing agent {id} ({}):", target.display());
        if std::process::Command::new("git")
            .args([
                "-C",
                target.to_string_lossy().as_ref(),
                "status",
                "--porcelain",
            ])
            .output()
            .is_ok_and(|output| {
                String::from_utf8_lossy(&output.stdout)
                    .lines()
                    .any(|line| !matches!(line, "?? .mx-agent-home" | "?? .mx-daemon-home"))
            })
        {
            println!("  home: dirty working tree - local-material push continuing");
        }
        let _lock = match inherit::acquire_inherit_lock(&target) {
            Ok(lock) => lock,
            Err(_) => {
                println!("  config-reread: error - could not acquire per-home lock");
                failed = true;
                continue;
            }
        };
        if inherit::retry_queue_full(&home, &id) {
            let retry = tempfile::NamedTempFile::new();
            if let Ok(retry) = retry {
                let context = inherit::RereadContext {
                    id: &id,
                    destination_home: &target,
                    report: retry.path(),
                    source_home: &home,
                    root: &send_root,
                    state: &state,
                    skip_pending: false,
                };
                let (_, output) = inherit::send_reread(&context);
                print!("{output}");
            }
            if inherit::retry_queue_full(&home, &id) {
                println!("  config-reread: error - retry instruction queue is full");
                failed = true;
                continue;
            }
        }
        let report = match tempfile::NamedTempFile::new() {
            Ok(report) => report,
            Err(_) => {
                println!("  home: error - could not create report file");
                failed = true;
                continue;
            }
        };
        let outcome = match inherit::propagate_daemon(&home, &target, Some(&config), Some(&data)) {
            Ok(outcome) => outcome,
            Err(error) => {
                println!("  home: error - {error}");
                failed = true;
                continue;
            }
        };
        outcome.append_report(Some(report.path()));
        print!("{}", outcome.stdout);
        eprint!("{}", outcome.stderr);
        failed |= outcome.failed;
        for row in &outcome.rows {
            if row.reason.is_empty() {
                println!("  {}: {}", row.item, row.status.as_str());
            } else {
                println!("  {}: {} - {}", row.item, row.status.as_str(), row.reason);
            }
        }
        let pending = inherit::has_pending(&target)
            || !inherit::pending_stages(&home, &id).is_empty()
            || !inherit::pending_reports(&home, &id).is_empty();
        let changed = inherit::changed_items(report.path()).unwrap_or_default();
        let context = inherit::RereadContext {
            id: &id,
            destination_home: &target,
            report: report.path(),
            source_home: &home,
            root: &send_root,
            state: &state,
            skip_pending: false,
        };
        let (sent, output) = inherit::send_reread(&context);
        if sent && (!changed.is_empty() || pending) {
            println!("  config-reread: sent");
        }
        print!("{output}");
        if !sent {
            failed = true;
            if output.is_empty() {
                println!("  config-reread: send failed");
            }
        }
    }
    i32::from(failed)
}

fn read_stdin() -> Result<Vec<u8>, String> {
    let mut bytes = Vec::new();
    io::stdin()
        .read_to_end(&mut bytes)
        .map_err(|error| error.to_string())?;
    Ok(bytes)
}

fn supervisor_environment() -> multplx_core::supervisor_target::SupervisorEnvironment {
    let nonempty = |name: &str| std::env::var(name).ok().filter(|value| !value.is_empty());
    multplx_core::supervisor_target::SupervisorEnvironment {
        target: nonempty("MX_SUPERVISOR_TARGET"),
        backend: nonempty("MX_SUPERVISOR_BACKEND"),
        tmux_pane: nonempty("TMUX_PANE"),
        herdr_environment: std::env::var("HERDR_ENV").as_deref() == Ok("1"),
        herdr_pane_id: nonempty("HERDR_PANE_ID"),
        herdr_session: nonempty("HERDR_SESSION"),
    }
}

fn run_primitive(command: PrimitiveCommand) -> Result<i32, String> {
    use multplx_core::classification::{Heuristic, NativeState, RunStep};

    match command {
        PrimitiveCommand::BackendLegacyHomeTag { root, home } => {
            print!(
                "{}",
                multplx_core::backend_hometag::legacy_home_tag(root, home)
                    .map_err(|error| error.to_string())?
            );
        }
        PrimitiveCommand::AgentHomeId { home } => {
            if let Some(id) =
                multplx_core::agent_home::identity(home).map_err(|error| error.to_string())?
            {
                print!("{id}");
            }
        }
        PrimitiveCommand::AgentRegistryPath { data } => {
            print!(
                "{}",
                multplx_core::agent_home::registry_path(data)
                    .map_err(|error| error.to_string())?
                    .display()
            );
        }
        PrimitiveCommand::BackendHomeTag { root, home } => {
            print!(
                "{}",
                multplx_core::backend_hometag::home_tag(root, home)
                    .map_err(|error| error.to_string())?
            );
        }
        PrimitiveCommand::TaskId { value } => {
            print!(
                "{}",
                multplx_core::identifiers::TaskId::parse(value)
                    .map_err(|error| error.to_string())?
            );
        }
        PrimitiveCommand::AtomicReplace { path, mode } => {
            let mode = u32::from_str_radix(mode.trim_start_matches("0o"), 8)
                .map_err(|_| "mode must be octal".to_owned())?;
            let bytes = read_stdin()?;
            multplx_core::filesystem::atomic_replace(path, &bytes, mode)
                .map_err(|error| error.to_string())?;
        }
        PrimitiveCommand::ProcessIdentity { pid } => {
            let identity =
                multplx_core::process::identity(pid).map_err(|error| error.to_string())?;
            println!("{}", identity.marker);
        }
        PrimitiveCommand::CheckRegistered { state, task } => {
            let task = multplx_core::identifiers::TaskId::parse(task)
                .map_err(|error| error.to_string())?;
            if !multplx_core::checks::registered(state, &task).map_err(|error| error.to_string())? {
                return Ok(1);
            }
        }
        PrimitiveCommand::ComposerClassify {
            bordered,
            content,
            idle_regex,
            insensitive,
            plain_content,
        } => {
            let state = multplx_core::composer::classify_content(
                bordered == "1" || bordered == "true",
                &content,
                idle_regex.as_deref(),
                insensitive,
                plain_content.as_deref(),
            )
            .map_err(|error| error.to_string())?;
            print!("{}", state.as_str());
        }
        PrimitiveCommand::ComposerStripAnsi => {
            let input = read_stdin()?;
            let mut output = multplx_core::composer::strip_ansi(&input);
            if !input.is_empty() && !output.ends_with(b"\n") {
                output.push(b'\n');
            }
            io::Write::write_all(&mut io::stdout(), &output).map_err(|error| error.to_string())?;
        }
        PrimitiveCommand::ComposerStripGhost { luma_max } => {
            let input = read_stdin()?;
            let mut output = multplx_core::composer::strip_ghost(&input, luma_max);
            if !input.is_empty() && !output.ends_with(b"\n") {
                output.push(b'\n');
            }
            io::Write::write_all(&mut io::stdout(), &output).map_err(|error| error.to_string())?;
        }
        PrimitiveCommand::SignalResolve {
            native,
            run_step,
            self_report,
            heuristic,
        } => {
            print!(
                "{}",
                multplx_core::classification::resolve_signal(
                    NativeState::parse(&native),
                    RunStep::parse(&run_step),
                    &self_report,
                    Heuristic::parse(&heuristic),
                    "paused",
                )
            );
        }
        PrimitiveCommand::StatusOpenDecisions { path } => {
            let bytes = multplx_core::filesystem::read_bounded_regular(
                path,
                multplx_core::classification::STATUS_READ_LIMIT,
            )
            .map_err(|error| error.to_string())?;
            let text = String::from_utf8(bytes).map_err(|_| "status is not UTF-8".to_owned())?;
            print!(
                "{}",
                multplx_core::classification::render_open_statuses(
                    &multplx_core::classification::open_decisions(
                        &text,
                        "resolved",
                        "maintainer-held"
                    )
                )
            );
        }
        PrimitiveCommand::GateRefuse => {
            let gate = std::env::var_os("DEEP_REVIEW_GATE").is_some();
            let bypass = std::env::var("MX_GATE_REFUSE_BYPASS").as_deref() == Ok("1");
            if multplx_core::gate_refuse::is_gate_agent(gate, bypass) {
                eprintln!("{}", multplx_core::gate_refuse::REFUSAL_MESSAGE);
                return Ok(i32::from(multplx_core::gate_refuse::REFUSAL_EXIT));
            }
        }
        PrimitiveCommand::JournalEmit {
            state,
            task,
            event,
            detail,
            source,
            timestamp,
        } => {
            let writer = multplx_core::journal::JournalWriter::new(state);
            let task = multplx_core::identifiers::TaskId::parse(task)
                .map_err(|error| error.to_string())?;
            let event = multplx_core::journal::JournalEvent::parse(&event)
                .map_err(|error| error.to_string())?;
            let detail = serde_json::from_str(&detail).map_err(|error| error.to_string())?;
            writer
                .emit(&task, event, &detail, &source, &timestamp)
                .map_err(|error| error.to_string())?;
        }
        PrimitiveCommand::GitLockStale {
            lock,
            companion,
            minimum_age,
            now_epoch,
        } => {
            let stale = multplx_core::locks::git_lock_is_provably_stale(
                lock,
                companion.as_deref(),
                Duration::from_secs(minimum_age),
                UNIX_EPOCH + Duration::from_secs(now_epoch),
                &multplx_core::locks::LsofProbe,
            )
            .map_err(|error| error.to_string())?;
            if !stale {
                return Ok(1);
            }
        }
        PrimitiveCommand::MarkerMark => {
            let input =
                String::from_utf8(read_stdin()?).map_err(|_| "message is not UTF-8".to_owned())?;
            print!("{}", multplx_core::marker::mark_from_parent(&input));
        }
        PrimitiveCommand::MarkerIs => {
            let input =
                String::from_utf8(read_stdin()?).map_err(|_| "message is not UTF-8".to_owned())?;
            if !multplx_core::marker::is_from_parent(&input) {
                return Ok(1);
            }
        }
        PrimitiveCommand::PrimaryScope { root, state } => {
            if !multplx_core::primary_scope::matches(root, state) {
                return Ok(1);
            }
        }
        PrimitiveCommand::ProbeInstall { tool } => {
            let command = multplx_core::probe::install_command(&tool)
                .or_else(|| multplx_core::probe::manual_install_url(&tool))
                .ok_or_else(|| format!("unknown tool: {tool}"))?;
            println!("{command}");
        }
        PrimitiveCommand::SessionLockStatus { path } => {
            let status = multplx_core::session_lock::status(
                path,
                &SystemProcessProbe::default(),
                &multplx_core::session_lock::harness_regex(),
            );
            println!("{}", status.render());
        }
        PrimitiveCommand::SupervisionStatus {
            state,
            grace,
            now_epoch,
        } => {
            let status = multplx_core::supervision::inspect(
                state,
                Duration::from_secs(grace),
                UNIX_EPOCH + Duration::from_secs(now_epoch),
            );
            println!(
                "{}\t{}\t{}\t{}\t{}",
                status.in_flight,
                status.needed,
                status.watcher_fresh,
                status.beacon_description,
                status.queue_pending
            );
        }
        PrimitiveCommand::SupervisorTarget => {
            let discovery = multplx_core::supervisor_target::target(&supervisor_environment());
            print!("{}", discovery.value);
            if !discovery.detected {
                return Ok(1);
            }
        }
        PrimitiveCommand::SupervisorBackend => {
            let discovery = multplx_core::supervisor_target::backend(&supervisor_environment());
            print!("{}", discovery.value);
            if !discovery.detected {
                return Ok(1);
            }
        }
        PrimitiveCommand::Tangle { root } => {
            if let Some(branch) = multplx_core::tangle::primary_tangle_branch(root)
                .map_err(|error| error.to_string())?
            {
                println!("{branch}");
            } else {
                return Ok(1);
            }
        }
        PrimitiveCommand::TransitionRecord {
            pane_id,
            workspace_id,
            from_status,
            to_status,
            agent,
        } => {
            print!(
                "{}",
                multplx_core::transition::TransitionRecord::new(
                    &pane_id,
                    &workspace_id,
                    &from_status,
                    &to_status,
                    &agent
                )
                .render()
            );
        }
        PrimitiveCommand::TransitionPolicy { to_status } => {
            print!("{}", multplx_core::transition::policy(&to_status).as_str());
        }
        PrimitiveCommand::WakeAppend {
            state,
            kind,
            key,
            payload,
            epoch,
        } => {
            let queue = multplx_core::wake::WakeQueue::new(state);
            queue
                .append(
                    multplx_core::wake::WakeKind::parse(&kind)
                        .map_err(|error| error.to_string())?,
                    &key,
                    &payload,
                    UNIX_EPOCH + Duration::from_secs(epoch),
                    &SystemProcessProbe::default(),
                )
                .map_err(|error| error.to_string())?;
        }
        PrimitiveCommand::WakeDedupe { path } => {
            let text = std::fs::read_to_string(path).map_err(|error| error.to_string())?;
            let records = text
                .lines()
                .map(multplx_core::wake::WakeRecord::parse)
                .collect::<std::result::Result<Vec<_>, _>>()
                .map_err(|error| error.to_string())?;
            for record in multplx_core::wake::dedupe(&records) {
                print!("{}", record.render());
            }
        }
    }
    Ok(0)
}

fn multicall_alias(program: &OsStr) -> Option<OsString> {
    let file_name = Path::new(program).file_name()?.to_str()?;
    if file_name == "multplx" {
        return Some(OsString::from("launcher"));
    }
    file_name.strip_prefix("mx-").map(OsString::from)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::ffi::{OsStr, OsString};

    fn args(values: &[&str]) -> Vec<OsString> {
        values.iter().map(OsString::from).collect()
    }

    fn run_git(dir: &Path, values: &[&str]) -> String {
        let output = std::process::Command::new("git")
            .arg("-C")
            .arg(dir)
            .args(values)
            .output()
            .expect("git");
        assert!(
            output.status.success(),
            "{}",
            String::from_utf8_lossy(&output.stderr)
        );
        String::from_utf8_lossy(&output.stdout).trim().to_owned()
    }

    #[test]
    fn extracts_multicall_alias_from_executable_name() {
        assert_eq!(
            multicall_alias(OsStr::new("/tmp/mx-shadow-diagnostic")),
            Some(OsString::from("shadow-diagnostic"))
        );
    }
    #[test]
    fn leaves_canonical_binary_without_an_alias() {
        assert_eq!(multicall_alias(OsStr::new("/tmp/mx")), None);
        assert!(parse_seconds("-1").is_err());
        assert!(parse_seconds("NaN").is_err());
    }

    #[test]
    fn terminal_harness_identity_handles_owned_wrappers_and_spaced_scripts() {
        use multplx_core::process::AncestryRow;
        let row = |command: &str, arguments: &str| AncestryRow {
            parent_pid: 1,
            command: command.into(),
            arguments: arguments.into(),
        };
        assert!(harness_process_row_matches(
            &row(
                "/usr/bin/node",
                "/opt/cursor/agent --use-system-ca /opt/cursor/index.js --model x"
            ),
            "cursor",
            None
        ));
        assert!(harness_process_row_matches(
            &row(
                "/opt/cursor/agent",
                "/opt/cursor/agent --use-system-ca /opt/cursor/index.js"
            ),
            "cursor",
            None
        ));
        assert!(!harness_process_row_matches(
            &row("/usr/bin/node", "node /other/index.js --provider codex"),
            "codex",
            None
        ));
        assert!(!harness_process_row_matches(
            &row("/bin/sh", "sh /tmp/codex"),
            "codex",
            None
        ));
        let dir = tempfile::tempdir().unwrap();
        let spaced = dir.path().join("runtime with spaces");
        fs::create_dir(&spaced).unwrap();
        let codex = spaced.join("codex");
        fs::write(&codex, "fixture").unwrap();
        assert!(harness_process_row_matches(
            &row(
                "Python",
                &format!("python3 {} --model fixture", codex.display())
            ),
            "codex",
            Some(&codex)
        ));
        let cli = spaced.join("cli.js");
        fs::write(&cli, "fixture").unwrap();
        let pi = dir.path().join("pi");
        std::os::unix::fs::symlink(&cli, &pi).unwrap();
        assert!(harness_process_row_matches(
            &row(
                "/usr/bin/node",
                &format!("node {} --thinking medium", cli.display())
            ),
            "pi",
            Some(&pi)
        ));
        assert!(!harness_process_row_matches(
            &row(
                "/usr/bin/node",
                &format!("node /foreign/cli.js --prompt {}", cli.display())
            ),
            "pi",
            Some(&pi)
        ));
    }

    #[test]
    fn launcher_diagnostic_distinguishes_missing_receipt_from_live_wrapper() {
        let dir = tempfile::tempdir().unwrap();
        assert!(launch_process_diagnostic(dir.path()).contains("no launcher PID receipt"));
        fs::write(
            dir.path().join("launch-started"),
            format!("identity\n{}\n", std::process::id()),
        )
        .unwrap();
        let diagnostic = launch_process_diagnostic(dir.path());
        assert!(
            diagnostic.contains("still reports executable"),
            "{diagnostic}"
        );
        assert!(
            !diagnostic.contains("--"),
            "must not expose command arguments"
        );
    }

    #[test]
    fn terminal_start_receipt_requires_same_live_harness_process() {
        use std::io::Write;
        use std::process::{Command, Stdio};
        let dir = tempfile::tempdir().unwrap();
        let harness = dir.path().join("codex");
        fs::write(&harness, "import time\ntime.sleep(2)\n").unwrap();
        let launch = format!("python3 {}", launch_path_word(&harness).unwrap());
        let _script =
            write_verified_launch_script(dir.path(), &launch, "exact-attempt-endpoint", "", &[])
                .unwrap();
        let delayed = fs::read_to_string(dir.path().join("launch.sh"))
            .unwrap()
            .replace("exec ", "read -r _mx_test_release\nexec ");
        fs::write(dir.path().join("launch.sh"), delayed).unwrap();
        let mut child = Command::new("sh")
            .arg(dir.path().join("launch.sh"))
            .stdin(Stdio::piped())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .spawn()
            .unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        let receipt = dir.path().join("launch-started");
        while !receipt.exists() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert_eq!(
            fs::read_to_string(&receipt).unwrap(),
            format!("exact-attempt-endpoint\n{}\n", child.id())
        );
        assert!(!launch_process_started(
            dir.path(),
            "exact-attempt-endpoint",
            "codex"
        ));
        // The receipt exists, but the owned shell cannot become the harness
        // until this process releases it. Scheduler delay cannot skip the check.
        child.stdin.take().unwrap().write_all(b"release\n").unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(1);
        while !launch_process_started(dir.path(), "exact-attempt-endpoint", "codex")
            && std::time::Instant::now() < deadline
        {
            std::thread::sleep(Duration::from_millis(20));
        }
        assert!(launch_process_started(
            dir.path(),
            "exact-attempt-endpoint",
            "codex"
        ));
        assert!(!launch_process_started(dir.path(), "old-attempt", "codex"));
        assert!(!launch_process_started(
            dir.path(),
            "exact-attempt-endpoint",
            "claude"
        ));
        child.kill().unwrap();
        child.wait().unwrap();
        assert!(!launch_process_started(
            dir.path(),
            "exact-attempt-endpoint",
            "codex"
        ));
        let _script =
            write_verified_launch_script(dir.path(), "/missing-harness", "failed-exec", "", &[])
                .unwrap();
        assert!(
            !Command::new("sh")
                .arg(dir.path().join("launch.sh"))
                .stderr(Stdio::null())
                .status()
                .unwrap()
                .success()
        );
        assert!(!launch_process_started(dir.path(), "failed-exec", "codex"));
        fs::write(&harness, "import sys\nsys.exit(0)\n").unwrap();
        write_verified_launch_script(dir.path(), &launch, "quick-exit", "", &[]).unwrap();
        assert!(
            Command::new("sh")
                .arg(dir.path().join("launch.sh"))
                .status()
                .unwrap()
                .success()
        );
        assert!(!launch_process_started(dir.path(), "quick-exit", "codex"));
        let _script =
            write_verified_launch_script(dir.path(), "sh -c 'sleep 1'", "shell-only", "", &[])
                .unwrap();
        let mut child = Command::new("sh")
            .arg(dir.path().join("launch.sh"))
            .spawn()
            .unwrap();
        std::thread::sleep(Duration::from_millis(50));
        assert!(!launch_process_started(dir.path(), "shell-only", "codex"));
        child.kill().unwrap();
        child.wait().unwrap();
    }

    #[test]
    fn direct_terminal_launch_preserves_arguments_environment_and_pid() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::Command;

        let dir = tempfile::Builder::new()
            .prefix("mx launch's ")
            .tempdir()
            .unwrap();
        let capture = dir.path().join("received.json");
        let provider = dir.path().join("provider's capture.py");
        fs::write(
            &provider,
            "import json, os, sys\nfrom pathlib import Path\nPath(os.environ['MX_CAPTURE_PATH']).write_text(json.dumps({'argv': sys.argv[1:], 'pid': os.getpid(), 'env': {key: os.environ.get(key) for key in ['MX_TEST_VALUE', 'CODEX_HOME', 'CODEX_THREAD_ID', 'CODEX_SESSION_ID', 'MX_KEEP']}}))\n",
        )
        .unwrap();
        let arguments = [
            "",
            "space and 'quote'",
            "literal $(false); `false`\nnext line",
        ];
        let environment_value = "value with spaces, 'quotes', $(false) and\na newline";
        let environment = [
            launch_environment("MX_CAPTURE_PATH", capture.to_str().unwrap()),
            launch_environment("MX_TEST_VALUE", environment_value),
            launch_environment("CODEX_HOME", "/explicit provider's home"),
        ]
        .join(" ");
        let launch = format!(
            "python3 {} {}",
            launch_path_word(&provider).unwrap(),
            arguments
                .iter()
                .map(|value| launch_shell_word(value))
                .collect::<Vec<_>>()
                .join(" ")
        );
        write_verified_launch_script(
            dir.path(),
            &launch,
            "direct-provider-attempt",
            &environment,
            &["CODEX_HOME", "CODEX_THREAD_ID", "CODEX_SESSION_ID"],
        )
        .unwrap();
        let script = dir.path().join("launch.sh");
        assert!(!fs::read_to_string(&script).unwrap().contains("exec env "));
        let mut child = Command::new("sh")
            .arg(&script)
            .env("CODEX_HOME", "/stale inherited home")
            .env("CODEX_THREAD_ID", "stale-thread")
            .env("CODEX_SESSION_ID", "stale-session")
            .env("MX_KEEP", "inherited value")
            .spawn()
            .unwrap();
        let pid = child.id();
        assert!(child.wait().unwrap().success());
        let received: serde_json::Value =
            serde_json::from_slice(&fs::read(&capture).unwrap()).unwrap();
        assert_eq!(received["argv"], serde_json::json!(arguments));
        assert_eq!(received["pid"], pid);
        assert_eq!(received["env"]["MX_TEST_VALUE"], environment_value);
        assert_eq!(received["env"]["CODEX_HOME"], "/explicit provider's home");
        assert!(received["env"]["CODEX_THREAD_ID"].is_null());
        assert!(received["env"]["CODEX_SESSION_ID"].is_null());
        assert_eq!(received["env"]["MX_KEEP"], "inherited value");
        assert_eq!(
            fs::read_to_string(dir.path().join("launch-started")).unwrap(),
            format!("direct-provider-attempt\n{pid}\n")
        );
        assert_eq!(
            fs::metadata(capture).unwrap().permissions().mode() & 0o777,
            0o600
        );
    }

    #[test]
    fn explicit_provider_paths_must_be_absolute_utf8_and_shell_quoted() {
        use std::os::unix::ffi::OsStrExt;
        for name in ["CODEX_HOME", "CLAUDE_CONFIG_DIR", "PI_CODING_AGENT_DIR"] {
            assert_eq!(provider_directory(name, None).unwrap(), None);
            assert_eq!(
                provider_directory(name, Some(OsStr::new(""))).unwrap(),
                None
            );
            let path = provider_directory(name, Some(OsStr::new("/tmp/Codex's home")))
                .unwrap()
                .unwrap();
            assert_eq!(
                launch_environment(name, &path),
                format!("{name}='/tmp/Codex'\\''s home'")
            );
            assert!(
                provider_directory(name, Some(OsStr::new("relative")))
                    .unwrap_err()
                    .contains("must be absolute")
            );
            assert!(
                provider_directory(name, Some(OsStr::from_bytes(&[b'/', 0xff])))
                    .unwrap_err()
                    .contains("not valid UTF-8")
            );
        }
    }

    #[test]
    fn launch_transport_quotes_every_data_word_and_rejects_non_utf8_paths() {
        use std::os::unix::ffi::{OsStrExt, OsStringExt};
        use std::os::unix::fs::PermissionsExt;

        assert_eq!(launch_shell_word("plain"), "'plain'");
        assert_eq!(
            launch_shell_word("apostrophe'; printf injected; #"),
            "'apostrophe'\\''; printf injected; #'"
        );
        assert_eq!(
            launch_environment("MX_HOME", "/tmp/home with space"),
            "MX_HOME='/tmp/home with space'"
        );
        assert_eq!(
            launch_environment_block(
                "/tmp/home with space",
                "task",
                "/tmp/state",
                Some(OsStr::new("/tmp/fake bin:/usr/bin"))
            )
            .expect("environment"),
            "MX_HOME='/tmp/home with space' MX_TASK_ID='task' MX_REPORT_STATE_OVERRIDE='/tmp/state' PATH='/tmp/fake bin:/usr/bin'"
        );
        assert_eq!(
            launch_environment_block("/tmp/home", "task", "/tmp/state", None)
                .expect("environment without PATH"),
            "MX_HOME='/tmp/home' MX_TASK_ID='task' MX_REPORT_STATE_OVERRIDE='/tmp/state'"
        );
        assert!(
            launch_environment_block(
                "/tmp/home",
                "task",
                "/tmp/state",
                Some(OsStr::from_bytes(&[0xff]))
            )
            .expect_err("non-UTF-8 PATH")
            .contains("not valid UTF-8")
        );
        assert_eq!(
            launch_path_word(Path::new("/tmp/λ's path")).expect("path"),
            "'/tmp/λ'\\''s path'"
        );
        assert!(
            launch_path_word(Path::new(&OsString::from_vec(vec![b'/', 0xff])))
                .expect_err("non-UTF-8")
                .contains("not valid UTF-8")
        );

        let task_tmp = tempfile::tempdir().expect("task temp");
        let long_launch = format!("env PAYLOAD='{}' command", "x".repeat(8192));
        let submitted = write_terminal_launch_script(task_tmp.path(), &long_launch)
            .expect("persist long tmux launch");
        assert_eq!(
            submitted,
            launch_path_word(&task_tmp.path().join("launch.sh")).expect("quoted script path")
        );
        assert_eq!(
            fs::read_to_string(task_tmp.path().join("launch.sh")).expect("launch script"),
            format!("#!/bin/sh\n{long_launch}\n")
        );
        assert_eq!(
            fs::metadata(task_tmp.path().join("launch.sh"))
                .expect("launch metadata")
                .permissions()
                .mode()
                & 0o777,
            0o700
        );

        let config = tempfile::tempdir().expect("config");
        assert_eq!(configured_spawn_backend(config.path()), None);
        fs::write(config.path().join("backend"), " \n\t\n her dr \n tmux\n")
            .expect("backend config");
        assert_eq!(
            configured_spawn_backend(config.path()).as_deref(),
            Some("herdr")
        );
    }

    #[test]
    fn private_home_environment_rebinds_parent_overrides_to_the_private_context() {
        let home = Path::new("/private/coordinator home");
        let runtime = Path::new("/Applications/Multplx/runtime");
        assert_eq!(
            private_home_environment(home, runtime).expect("private home environment"),
            "MX_ROOT_OVERRIDE='/Applications/Multplx/runtime' MX_STATE_OVERRIDE='/private/coordinator home/state' MX_DATA_OVERRIDE='/private/coordinator home/data' MX_PROJECTS_OVERRIDE='/private/coordinator home/projects' MX_CONFIG_OVERRIDE='/private/coordinator home/config'"
        );
    }

    #[test]
    fn lifecycle_command_helpers_cover_success_and_refusal_contracts() {
        let temp = tempfile::tempdir().expect("tempdir");
        let status = temp.path().join("state/daemon.status");
        assert_eq!(run_daemon_report(&args(&[])), 2);
        assert_eq!(
            run_daemon_report(&args(&[status.to_str().unwrap(), "done", "bad", "note"])),
            1
        );
        assert_eq!(
            run_daemon_report(&args(&[
                status.to_str().unwrap(),
                "done",
                "corr=0123456789abcdef",
                "all",
                "good"
            ])),
            0
        );
        assert_eq!(
            run_daemon_report(&args(&[
                "--doc",
                status.to_str().unwrap(),
                "done",
                "0123456789abcdef",
                "data/report.md",
                "details"
            ])),
            0
        );
        let report = fs::read_to_string(&status).expect("status");
        assert!(report.contains("all good (via-helper)"));
        assert!(report.contains("details (data/report.md via-helper)"));

        let repo = temp.path().join("repo");
        fs::create_dir(&repo).expect("repo");
        run_git(&repo, &["init", "-b", "main", "--quiet"]);
        fs::write(repo.join("file"), "x").expect("file");
        run_git(&repo, &["add", "."]);
        run_git(
            &repo,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                "base",
                "--quiet",
            ],
        );
        let head = run_git(&repo, &["rev-parse", "HEAD"]);
        assert_eq!(run_fast_forward(&args(&[])), 2);
        assert_eq!(
            run_fast_forward(&args(&["default-branch", repo.to_str().unwrap()])),
            0
        );
        assert_eq!(
            run_fast_forward(&args(&["primary-head", repo.to_str().unwrap()])),
            0
        );
        assert_eq!(
            run_fast_forward(&args(&[
                "target",
                repo.to_str().unwrap(),
                "repo",
                &head,
                "no",
                "no"
            ])),
            0
        );
        fs::write(repo.join("file"), "two").expect("second file");
        run_git(&repo, &["add", "."]);
        run_git(
            &repo,
            &[
                "-c",
                "user.name=Test",
                "-c",
                "user.email=test@example.invalid",
                "commit",
                "-m",
                "second",
                "--quiet",
            ],
        );
        let second = run_git(&repo, &["rev-parse", "HEAD"]);
        run_git(&repo, &["reset", "--hard", &head, "--quiet"]);
        assert_eq!(
            run_fast_forward(&args(&[
                "target",
                repo.to_str().unwrap(),
                "repo",
                &second,
                "no",
                "no"
            ])),
            0
        );
        assert_eq!(run_fast_forward(&args(&["unknown"])), 2);

        let root = temp.path().join("root");
        let home = temp.path().join("home");
        let daemon = temp.path().join("daemon");
        for dir in [&root, &home, &daemon] {
            fs::create_dir(dir).expect("dir");
        }
        fs::create_dir(daemon.join("bin")).expect("bin");
        fs::write(daemon.join("AGENTS.md"), "x").expect("agents");
        fs::write(daemon.join(".mx-daemon-home"), "helper\n").expect("marker");
        assert_eq!(
            run_fast_forward(&args(&[
                "validate-home",
                root.to_str().unwrap(),
                home.to_str().unwrap(),
                "helper",
                daemon.to_str().unwrap()
            ])),
            0
        );
        assert_eq!(
            run_fast_forward(&args(&[
                "validate-home",
                root.to_str().unwrap(),
                home.to_str().unwrap(),
                "other",
                daemon.to_str().unwrap()
            ])),
            1
        );
    }

    #[test]
    fn routed_spawn_authority_accepts_only_the_recorded_successor_home() {
        use multplx_domain::lifecycle::subagent_model::{
            ArtifactKind, AssignmentRole, TaskRecord, qualified_task_id, write_meta,
        };

        let temp = tempfile::tempdir().unwrap();
        let root_home = temp.path().join("root");
        let old_home = temp.path().join("old-owner");
        let old_state = temp.path().join("old-authority");
        let successor_home = temp.path().join("successor-runtime");
        for home in [&root_home, &old_home, &successor_home] {
            fs::create_dir_all(home.join("state")).unwrap();
        }
        fs::create_dir(&old_state).unwrap();
        let mut successor = TaskRecord::new(
            "successor".into(),
            AssignmentRole::SubOrchestrator,
            ArtifactKind::Coordination,
            true,
            "root".into(),
            format!("root-home:{}", root_home.display()),
            root_home.to_string_lossy().into_owned(),
        );
        successor.private_home = true;
        successor.persistent_home = Some(successor_home.to_string_lossy().into_owned());
        fs::write(
            root_home.join("state/successor.meta"),
            write_meta("kind=daemon\n", &successor).unwrap(),
        )
        .unwrap();
        let mut task = TaskRecord::new(
            "work".into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            "successor".into(),
            format!("root-home:{}", root_home.display()),
            old_home.to_string_lossy().into_owned(),
        );
        task.parent_home = Some(root_home.to_string_lossy().into_owned());
        task.parent_state = Some(root_home.join("state").to_string_lossy().into_owned());
        task.owner_state = Some(old_state.to_string_lossy().into_owned());
        task.owning_coordinator = Some(qualified_task_id(root_home.to_str().unwrap(), "successor"));
        fs::write(
            old_state.join("work.meta"),
            write_meta("kind=delivery\n", &task).unwrap(),
        )
        .unwrap();
        assert_eq!(
            validate_routed_spawn_authority(&old_state, &successor_home, "work").unwrap(),
            fs::canonicalize(&old_home).unwrap()
        );
        assert!(
            validate_routed_spawn_authority(&old_state, &root_home, "work")
                .unwrap_err()
                .contains("owning coordinator home")
        );
    }

    #[test]
    fn routed_argument_parser_requires_one_absolute_authority_and_task() {
        let plain = args(&["send", "work", "hello"]);
        assert_eq!(routed_task_arguments(&plain, 1).unwrap(), (plain, None));
        assert!(
            routed_task_arguments(&args(&["work", "--authority-state"]), 0)
                .unwrap_err()
                .contains("requires one absolute path")
        );
        assert!(
            routed_task_arguments(&args(&["work", "--authority-state", "relative"]), 0)
                .unwrap_err()
                .contains("one unique absolute path")
        );
        assert!(
            routed_task_arguments(
                &args(&[
                    "work",
                    "--authority-state",
                    "/tmp/one",
                    "--authority-state",
                    "/tmp/two",
                ]),
                0,
            )
            .unwrap_err()
            .contains("one unique absolute path")
        );
        assert!(
            routed_task_arguments(&args(&["--authority-state", "/tmp/state"]), 0)
                .unwrap_err()
                .contains("requires a task id")
        );
    }

    #[test]
    fn routed_authority_rejects_missing_stale_and_incomplete_routes() {
        use multplx_domain::lifecycle::subagent_model::{
            ArtifactKind, AssignmentRole, TaskRecord, qualified_task_id, write_meta,
        };

        fn persist(path: &Path, record: &TaskRecord) {
            let kind = if record.private_home || record.persistent {
                "daemon"
            } else if record.artifact == ArtifactKind::Report {
                "scout"
            } else {
                "delivery"
            };
            fs::write(path, write_meta(&format!("kind={kind}\n"), record).unwrap()).unwrap();
        }

        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("root");
        let owner = temp.path().join("owner");
        let authority = temp.path().join("authority");
        let coordinator_runtime = temp.path().join("coordinator-runtime");
        for path in [&root, &owner, &authority, &coordinator_runtime] {
            fs::create_dir_all(path).unwrap();
        }
        fs::create_dir_all(root.join("state")).unwrap();
        assert!(
            validate_routed_spawn_authority(&temp.path().join("missing"), &root, "work")
                .unwrap_err()
                .contains("cannot resolve routed")
        );
        assert!(
            validate_routed_spawn_authority(&authority, &temp.path().join("missing"), "work")
                .unwrap_err()
                .contains("initiating coordinator")
        );
        assert!(
            validate_routed_spawn_authority(&authority, &root, "work")
                .unwrap_err()
                .contains("cannot read routed")
        );

        let root_id = format!("root-home:{}", root.display());
        let mut task = TaskRecord::new(
            "work".into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            root_id.clone(),
            root_id.clone(),
            owner.to_string_lossy().into_owned(),
        );
        task.owner_state = None;
        persist(&authority.join("work.meta"), &task);
        assert!(
            validate_routed_spawn_authority(&authority, &root, "work")
                .unwrap_err()
                .contains("owner state missing")
        );
        task.owner_state = Some(
            temp.path()
                .join("other-state")
                .to_string_lossy()
                .into_owned(),
        );
        persist(&authority.join("work.meta"), &task);
        assert!(
            validate_routed_spawn_authority(&authority, &root, "work")
                .unwrap_err()
                .contains("does not match")
        );
        task.owner_state = Some(authority.to_string_lossy().into_owned());
        task.owning_coordinator = None;
        persist(&authority.join("work.meta"), &task);
        assert!(
            validate_routed_spawn_authority(&authority, &root, "work")
                .unwrap_err()
                .contains("no current owning")
        );

        task.owning_coordinator = Some(root_id.clone());
        persist(&authority.join("work.meta"), &task);
        assert_eq!(
            validate_routed_spawn_authority(&authority, &root, "work").unwrap(),
            fs::canonicalize(&owner).unwrap()
        );
        assert!(
            validate_routed_spawn_authority(&authority, &coordinator_runtime, "work")
                .unwrap_err()
                .contains("owning root home")
        );

        task.owning_coordinator = Some(qualified_task_id(root.to_str().unwrap(), "coordinator"));
        task.parent_id = Some("coordinator".into());
        task.parent_state = None;
        persist(&authority.join("work.meta"), &task);
        assert!(
            validate_routed_spawn_authority(&authority, &coordinator_runtime, "work")
                .unwrap_err()
                .contains("parent state missing")
        );
        task.parent_state = Some(root.join("state").to_string_lossy().into_owned());
        persist(&authority.join("work.meta"), &task);
        assert!(
            validate_routed_spawn_authority(&authority, &coordinator_runtime, "work")
                .unwrap_err()
                .contains("cannot read owning coordinator")
        );

        let mut coordinator = TaskRecord::new(
            "coordinator".into(),
            AssignmentRole::SubOrchestrator,
            ArtifactKind::Coordination,
            false,
            root_id.clone(),
            root_id,
            root.to_string_lossy().into_owned(),
        );
        coordinator.owner_state = Some(root.join("state").to_string_lossy().into_owned());
        persist(&root.join("state/coordinator.meta"), &coordinator);
        assert!(
            validate_routed_spawn_authority(&authority, &coordinator_runtime, "work")
                .unwrap_err()
                .contains("no private runtime home")
        );

        let mut worker = TaskRecord::new(
            "coordinator".into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            coordinator.parent_id.clone().unwrap(),
            coordinator.root_id.clone().unwrap(),
            coordinator.owner_home.clone().unwrap(),
        );
        worker.owner_state = coordinator.owner_state.clone();
        worker.persistent_home = Some(coordinator_runtime.to_string_lossy().into_owned());
        persist(&root.join("state/coordinator.meta"), &worker);
        assert!(
            validate_routed_spawn_authority(&authority, &coordinator_runtime, "work")
                .unwrap_err()
                .contains("owning coordinator home")
        );
    }

    #[test]
    fn spawn_headroom_parser_rejects_malformed_requests_before_runtime_mutation() {
        use std::os::unix::ffi::OsStringExt;

        assert!(
            park_spawn_if_at_limit(&args(&["--daemon"]), None, None)
                .expect_err("daemon without identity")
                .contains("invalid spawn request")
        );
        assert!(
            park_spawn_if_at_limit(&[OsString::from_vec(vec![0xff])], None, None)
                .expect_err("utf8")
                .contains("not valid UTF-8")
        );
        assert!(
            park_spawn_if_at_limit(&args(&["--harness"]), None, None)
                .expect_err("value")
                .contains("requires a value")
        );
        assert!(
            park_spawn_if_at_limit(&args(&["--unknown"]), None, None)
                .expect_err("unknown")
                .contains("unsupported native standing-agent spawn option")
        );
        assert!(
            park_spawn_if_at_limit(&args(&[]), None, None)
                .expect_err("missing")
                .contains("invalid spawn request")
        );
        assert!(
            park_spawn_if_at_limit(&args(&["../bad", "/tmp/project"]), None, None)
                .expect_err("id")
                .contains("invalid spawn request")
        );
        assert!(
            park_spawn_if_at_limit(&args(&["task"]), None, None)
                .expect_err("project")
                .contains("invalid spawn request")
        );
        assert!(
            park_spawn_if_at_limit(&args(&["task", "/tmp/project", "pi", "extra"]), None, None)
                .expect_err("positionals")
                .contains("invalid spawn request")
        );
    }

    #[test]
    fn daemon_report_refuses_malformed_versioned_identity_before_append() {
        let temp = tempfile::tempdir().expect("temp");
        let status = temp.path().join("task.status");
        let meta = temp.path().join("task.meta");
        for malformed in [
            "schema_version=2\nkind=daemon\n",
            "schema_version=99\nkind=daemon\n",
            "kind=daemon\nkind=scout\n",
        ] {
            fs::write(&meta, malformed).expect("metadata");
            assert_eq!(
                run_daemon_report(&args(&[
                    status.to_str().unwrap(),
                    "done",
                    "0123456789abcdef",
                    "late outcome"
                ])),
                1
            );
            assert!(
                !status.exists(),
                "malformed identity bypassed validated report owner"
            );
        }
    }

    #[test]
    fn daemon_report_formats_empty_notes_and_rejects_unusable_parent() {
        let temp = tempfile::tempdir().expect("tempdir");
        let status = temp.path().join("state/task.status");
        assert_eq!(
            run_daemon_report(&args(&[
                status.to_str().unwrap(),
                "working",
                "0123456789abcdef",
                ""
            ])),
            0
        );
        assert_eq!(
            run_daemon_report(&args(&[
                "--doc",
                status.to_str().unwrap(),
                "done",
                "0123456789abcdef",
                "data/report.md"
            ])),
            0
        );
        let raw = fs::read_to_string(&status).expect("status");
        assert!(raw.contains("working [corr=0123456789abcdef]: (via-helper)"));
        assert!(raw.contains("done [corr=0123456789abcdef]: data/report.md (via-helper)"));
        let blocker = temp.path().join("not-a-directory");
        fs::write(&blocker, "x").expect("blocker");
        assert_eq!(
            run_daemon_report(&args(&[
                blocker.join("status").to_str().unwrap(),
                "done",
                "0123456789abcdef",
                "note"
            ])),
            1
        );
    }

    #[test]
    fn helper_parsers_cover_config_registry_and_runtime_path_fallbacks() {
        let temp = tempfile::tempdir().expect("tempdir");
        let registry = temp.path().join("daemons.md");
        fs::write(
            &registry,
            "- first - live (home: /tmp/first; harness: pi)\n- first - live (home: /tmp/latest; harness: codex)\n- malformed\n",
        )
        .expect("registry");
        assert_eq!(last_field("key=old\nother=x\nkey=new\n", "key"), "new");
        assert_eq!(last_field("other=x\n", "key"), "");
        assert_eq!(registry_home(&registry, "first"), "/tmp/latest");
        assert_eq!(registry_home(&registry, "missing"), "");
        assert_eq!(registry_home(&temp.path().join("missing"), "first"), "");

        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        fs::write(state.join("actor.meta"), "kind=delivery\nhome=/tmp/no\n").expect("actor");
        fs::write(
            state.join("daemon.meta"),
            "kind=daemon\nhome=/tmp/daemon\nhome=/tmp/latest\n",
        )
        .expect("daemon");
        fs::write(state.join("fallback.meta"), "kind=daemon\n").expect("fallback");
        fs::write(
            &registry,
            "- fallback - live (home: /tmp/fallback; harness: pi)\n",
        )
        .expect("registry");
        let records = live_daemons(&state, &registry);
        assert_eq!(records.len(), 2);
        assert!(
            records
                .iter()
                .any(|(id, home, _)| id == "daemon" && home == "/tmp/latest")
        );
        assert!(
            records
                .iter()
                .any(|(id, home, _)| id == "fallback" && home == "/tmp/fallback")
        );
        assert_eq!(runtime_root(temp.path()), temp.path());
    }

    #[test]
    fn run_helpers_reject_unknown_backend_shapes_without_external_execution() {
        use std::os::unix::ffi::OsStringExt;

        assert_eq!(run_launch_harness(&[]), 2);
        assert_eq!(run_launch_harness(&[OsString::from_vec(vec![0xff])]), 2);
        assert_eq!(run_cmux(&args(&["parse-target", "bad"])), 1);
        assert_eq!(run_cmux(&args(&["normalize-key", "C-c"])), 0);
        assert_eq!(run_cmux(&args(&["scoped-title"])), 1);
        assert_eq!(run_cmux(&args(&["unknown"])), 1);
        assert_eq!(run_herdr(&args(&["unknown"])), 1);
        assert_eq!(run_headroom(&args(&["--json", "extra"])), 1);
        assert_eq!(run_headroom(&args(&["--queue", "extra"])), 1);
        assert_eq!(run_headroom(&args(&["--queue-cancel"])), 1);
        assert_eq!(run_headroom(&args(&["--queue-drain", "extra"])), 1);
        assert_eq!(run_headroom(&args(&["--queue-add", "task"])), 1);
        assert_eq!(
            run_headroom(&args(&["--queue-add", "task", "/tmp", "--bad"])),
            1
        );
        assert_eq!(run_headroom(&args(&["unknown"])), 1);
    }

    #[test]
    fn spawn_batch_parser_rejects_partial_pairs_and_missing_shared_values() {
        assert_eq!(run_spawn(&args(&["task="])), 1);
        assert_eq!(run_spawn(&args(&["=project"])), 1);
        assert_eq!(run_spawn(&args(&["task=/tmp", "stray"])), 1);
        assert_eq!(run_spawn(&args(&["task=/tmp", "--model"])), 1);
        assert_eq!(run_spawn(&args(&["task=/tmp", "--backend"])), 1);
    }

    #[test]
    fn spawn_single_request_preflight_rejects_before_backend_creation() {
        assert_eq!(run_spawn(&[]), 1);
        assert_eq!(run_spawn(&args(&["--single-checkout"])), 1);
        assert_eq!(run_spawn(&args(&["task", "/missing", "--daemon"])), 1);
        assert_eq!(
            run_spawn(&args(&[
                "task",
                "/missing",
                "--daemon",
                "--backend",
                "cmux"
            ])),
            1
        );
        assert_eq!(
            run_spawn(&args(&["task", "/missing", "--backend", "bad"])),
            1
        );
    }

    #[test]
    fn session_and_system_view_dispatch_refuse_unknown_or_extra_arguments() {
        assert_eq!(run_session("not-an-entry", &[]), 2);
        assert_eq!(run_session("mx-bootstrap.sh", &args(&["extra"])), 2);
        assert_eq!(run_session("mx-doctor.sh", &args(&["extra"])), 2);
        assert_eq!(run_session("mx-status-snapshot.sh", &args(&["extra"])), 2);
        assert_eq!(run_session("mx-system-snapshot.sh", &args(&["extra"])), 2);
        assert_eq!(run_system_view(&args(&["--help"])), 0);
        assert_eq!(run_system_view(&args(&["extra"])), 2);
    }

    #[test]
    fn teardown_endpoint_metadata_errors_are_typed_and_missing_is_idempotent() {
        let temp = tempfile::tempdir().expect("tempdir");
        let missing = temp.path().join("missing.meta");
        assert!(kill_teardown_endpoint(&missing).is_ok());
        let no_endpoint = temp.path().join("no-endpoint.meta");
        fs::write(&no_endpoint, "kind=delivery\nbackend=tmux\n").expect("meta");
        assert!(kill_teardown_endpoint(&no_endpoint).is_ok());
        let invalid_backend = temp.path().join("invalid.meta");
        fs::write(
            &invalid_backend,
            "kind=delivery\nbackend=spaceship\nwindow=target\n",
        )
        .expect("meta");
        assert!(
            kill_teardown_endpoint(&invalid_backend)
                .expect_err("backend")
                .contains("unknown backend")
        );
        assert_eq!(run_teardown(&args(&["task", "--force"])), 2);
    }

    #[test]
    fn harness_detection_accepts_only_verified_bounded_output() {
        use std::os::unix::fs::PermissionsExt;

        let temp = tempfile::tempdir().expect("tempdir");
        let bin = temp.path().join("bin");
        fs::create_dir(&bin).expect("bin");
        let script = bin.join("mx-harness.sh");
        let write = |body: &str| {
            fs::write(&script, format!("#!/bin/sh\n{body}\n")).expect("script");
            fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).expect("mode");
        };
        write("printf 'codex\\n'");
        assert_eq!(detect_primary_harness(temp.path()), "codex");
        write("printf 'spaceship\\n'");
        assert_eq!(detect_primary_harness(temp.path()), "unknown");
        write("exit 1");
        assert_eq!(detect_primary_harness(temp.path()), "unknown");
        fs::remove_file(script).expect("remove");
        assert_eq!(detect_primary_harness(temp.path()), "unknown");
    }

    #[test]
    fn pending_reply_command_covers_each_primitive() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        assert_eq!(run_pending_reply(&args(&[])), 2);
        assert_eq!(run_pending_reply(&args(&["extract", "nothing"])), 0);
        assert_eq!(
            run_pending_reply(&args(&["embed", "hello", "0123456789abcdef"])),
            0
        );
        assert_eq!(
            run_pending_reply(&args(&[
                "reusable",
                state.to_str().unwrap(),
                "0123456789abcdef",
                "task"
            ])),
            1
        );
        assert_eq!(
            run_pending_reply(&args(&[
                "create",
                temp.path().to_str().unwrap(),
                state.to_str().unwrap(),
                "task",
                "request"
            ])),
            0
        );
        let record = fs::read_dir(state.join("pending-replies"))
            .expect("records")
            .filter_map(Result::ok)
            .find(|entry| !entry.file_name().to_string_lossy().starts_with('.'))
            .expect("record");
        let correlation = record.file_name().to_string_lossy().into_owned();
        assert_eq!(
            run_pending_reply(&args(&["prepare", state.to_str().unwrap(), &correlation])),
            0
        );
        assert_eq!(
            run_pending_reply(&args(&["confirm", state.to_str().unwrap(), &correlation])),
            0
        );
        assert_eq!(
            run_pending_reply(&args(&[
                "reusable",
                state.to_str().unwrap(),
                &correlation,
                "task"
            ])),
            0
        );
        assert_eq!(
            run_pending_reply(&args(&["prepare", state.to_str().unwrap(), "missing"])),
            1
        );

        let discard = multplx_domain::lifecycle::pending_reply::create(
            temp.path(),
            &state,
            "task",
            "discard",
        )
        .expect("discard record");
        assert_eq!(
            run_pending_reply(&args(&["discard", state.to_str().unwrap(), &discard])),
            0
        );
        assert_eq!(
            run_pending_reply(&args(&["discard", state.to_str().unwrap(), "missing"])),
            0
        );
    }

    #[test]
    fn send_resolution_is_strict_and_backend_dispatch_is_typed() {
        use multplx_backend::facade::{BackendName, BackendTarget};
        use std::os::unix::ffi::OsStringExt;

        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        assert!(
            send_resolve("plain", &state)
                .err()
                .expect("plain refusal")
                .contains("not resolvable")
        );
        assert!(
            send_resolve("mx-missing", &state)
                .err()
                .expect("metadata refusal")
                .contains("no metadata")
        );
        match send_resolve("definitely-missing:target", &state) {
            Ok(resolution) => assert_eq!(resolution.target.backend(), BackendName::Tmux),
            Err(error) => assert!(error.contains("not a live tmux")),
        }
        match send_resolve("definitely-missing:workspace:pane", &state) {
            Ok(resolution) => assert_eq!(resolution.target.backend(), BackendName::Herdr),
            Err(error) => assert!(error.contains("not a live herdr")),
        }

        fs::write(
            state.join("task.meta"),
            "kind=actor\nwindow=session:window\nbackend=tmux\nherdr_session=lab\nherdr_pane_id=workspace:pane\n",
        )
        .expect("meta");
        let selected = send_resolve("mx-task", &state).expect("selector");
        assert!(selected.selector);
        assert_eq!(selected.target.endpoint(), "session:window");
        assert!(
            send_resolve("workspace:pane", &state)
                .err()
                .expect("prefix refusal")
                .contains("missing its herdr session prefix")
        );
        assert_eq!(
            send_resolve("session:window", &state)
                .expect("target metadata")
                .target
                .backend(),
            BackendName::Tmux
        );

        for backend in [BackendName::Tmux, BackendName::Herdr, BackendName::Cmux] {
            let target = BackendTarget::new(backend, "definitely-missing:target:pane", None)
                .expect("target");
            let _ = send_target_ready(&target);
            let _ = send_key_to(&target, "Enter");
            let _ = send_text_to(&target, "text", 0, Duration::ZERO, Duration::ZERO);
        }
        assert_eq!(run_send(&[]), 1);

        assert_eq!(
            run_send_in_home(&[], temp.path().to_owned(), state.clone()),
            2
        );
        assert_eq!(
            run_send_in_home(
                &[OsString::from_vec(vec![0xff]), OsString::from("text")],
                temp.path().to_owned(),
                state.clone()
            ),
            1
        );
        assert_eq!(
            run_send_in_home(
                &args(&["missing", "text"]),
                temp.path().to_owned(),
                state.clone()
            ),
            1
        );
        assert_eq!(
            run_send_in_home(
                &args(&["mx-task", "--key"]),
                temp.path().to_owned(),
                state.clone()
            ),
            2
        );
        assert!(matches!(
            run_send_in_home(
                &args(&["mx-task", "--key", "Enter"]),
                temp.path().to_owned(),
                state.clone()
            ),
            0 | 1
        ));

        fs::write(
            state.join("daemon.meta"),
            "kind=daemon\nwindow=definitely-missing:daemon\nbackend=tmux\nharness=codex\n",
        )
        .expect("daemon meta");
        assert!(matches!(
            run_send_in_home(
                &args(&["mx-daemon", "$status", "now"]),
                temp.path().to_owned(),
                state
            ),
            0 | 1
        ));
    }

    #[test]
    fn top_level_lifecycle_dispatch_covers_safe_boundaries() {
        let temp = tempfile::tempdir().expect("tempdir");
        let memory = temp.path().join("memory");
        fs::create_dir(&memory).expect("memory");
        assert_eq!(
            Cli {
                command: Command::EnsureAgentsMd { directory: memory }
            }
            .run(),
            0
        );
        assert_eq!(
            Cli {
                command: Command::EnsureAgentsMd {
                    directory: temp.path().join("missing-memory")
                }
            }
            .run(),
            1
        );
        assert_eq!(
            Cli {
                command: Command::Brief {
                    args: args(&["--help"])
                }
            }
            .run(),
            0
        );
        assert_eq!(
            Cli {
                command: Command::Brief {
                    args: args(&["invalid"])
                }
            }
            .run(),
            1
        );
        assert_eq!(
            Cli {
                command: Command::SystemSync {
                    project: Some(temp.path().join("missing"))
                }
            }
            .run(),
            0
        );
        assert_eq!(
            Cli {
                command: Command::Send { args: Vec::new() }
            }
            .run(),
            1
        );
        assert_eq!(
            Cli {
                command: Command::FastForward { args: Vec::new() }
            }
            .run(),
            2
        );
        assert_eq!(
            Cli {
                command: Command::PendingReply { args: Vec::new() }
            }
            .run(),
            2
        );

        let status = temp.path().join("dispatch/status");
        assert_eq!(
            Cli {
                command: Command::DaemonReport {
                    args: args(&[status.to_str().unwrap(), "done", "0123456789abcdef", "done"])
                }
            }
            .run(),
            0
        );
    }

    #[test]
    fn wake_and_request_parsers_reject_ambiguous_or_incomplete_operations() {
        assert_eq!(run_wake(&args(&[])), 0);
        assert_eq!(run_wake(&args(&["--help"])), 0);
        assert_eq!(run_wake(&args(&["claim", "--limit", "0"])), 1);
        assert_eq!(run_wake(&args(&["claim", "--limit"])), 1);
        assert_eq!(run_wake(&args(&["list", "--unknown"])), 1);
        assert_eq!(run_wake(&args(&["disposition"])), 1);
        assert_eq!(
            run_wake(&args(&[
                "disposition",
                "wake-00000000000000000001",
                "unknown",
                "--detail",
                "done",
            ])),
            1
        );
        assert_eq!(
            run_wake(&args(&[
                "disposition",
                "wake-00000000000000000001",
                "waiting",
                "--detail",
                "blocked",
                "--recheck-at",
                "never",
            ])),
            1
        );
        assert_eq!(
            run_wake(&args(&[
                "disposition",
                "wake-00000000000000000001",
                "handled",
                "--unknown",
                "value",
            ])),
            1
        );
        assert_eq!(run_wake(&args(&["resume", "event", "--trigger"])), 1);
        assert_eq!(run_wake(&args(&["recover", "extra"])), 1);
        assert_eq!(run_wake(&args(&["unknown"])), 1);
        assert_eq!(run_wake_drain(&args(&["--help"])), 0);
        assert_eq!(run_wake_drain(&args(&["extra"])), 2);

        let values = vec!["--id".into(), "one".into(), "--id".into(), "two".into()];
        assert!(request_option(&values, "--id").is_err());
        assert!(request_required(&[], "--id").is_err());
        assert!(request_result(&["--id".into()]).is_err());
        assert!(
            request_result(&[
                "--id".into(),
                "result-1".into(),
                "--unknown".into(),
                "value".into(),
            ])
            .is_err()
        );
        let parsed = request_result(&[
            "--id".into(),
            "result-1".into(),
            "--summary".into(),
            "finished".into(),
            "--artifact".into(),
            "data/result.md".into(),
        ])
        .expect("request result");
        assert_eq!(parsed.id, "result-1");
        assert_eq!(parsed.summary, "finished");
        assert_eq!(parsed.artifact.as_deref(), Some("data/result.md"));
        assert_eq!(run_request(&args(&[])), 0);
    }

    #[test]
    fn durable_follow_up_requires_a_local_validated_receipt() {
        use multplx_domain::lifecycle::subagent_model::{Acknowledgement, MessageEnvelope};
        use multplx_domain::operational_input::persist_message_envelope;

        let temp = tempfile::tempdir().expect("tempdir");
        let home = temp.path().join("home");
        let state = home.join("custom-state");
        let foreign = temp.path().join("foreign");
        fs::create_dir_all(&state).expect("state");
        fs::create_dir(&foreign).expect("foreign");
        assert!(!durable_follow_up_exists(&home, &state, "../invalid"));
        assert!(!durable_follow_up_exists(&home, &state, "missing"));

        let envelope = |id: &str, routed_home: &Path| MessageEnvelope {
            schema_version: 2,
            message_id: id.into(),
            task_id: "task-1".into(),
            task_home: Some(routed_home.to_string_lossy().into_owned()),
            parent_home: None,
            attempt: None,
            parent_id: None,
            sender: "terminal-1".into(),
            recipient: "task-1".into(),
            brief_revision: Some(1),
            kind: "task-note".into(),
            correlation_id: id.into(),
            created_at: "2026-09-15T12:00:00Z".into(),
            summary: "continue work".into(),
            artifact: None,
            acknowledgement: Acknowledgement::Pending,
            automatic_wake: None,
        };
        persist_message_envelope(&state, &envelope("local-message", &home)).expect("local receipt");
        assert!(durable_follow_up_exists(&home, &state, "local-message"));
        persist_message_envelope(&state, &envelope("foreign-message", &foreign))
            .expect("foreign receipt");
        assert!(!durable_follow_up_exists(&home, &state, "foreign-message"));
        fs::write(
            state.join("message-outbox/corrupt-message.json"),
            b"not json",
        )
        .expect("corrupt receipt");
        assert!(!durable_follow_up_exists(&home, &state, "corrupt-message"));
    }
}
