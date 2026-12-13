//! Exact human-to-task input from the local workspace.

use std::collections::BTreeSet;
use std::ffi::OsString;
use std::fs;
use std::io::{self, Read};
use std::os::unix::fs::MetadataExt;
use std::path::{Path, PathBuf};
use std::time::Duration;

use multplx_backend::cmux::CmuxBackend;
use multplx_backend::command::{CommandRequest, CommandRunner, SystemCommandRunner};
use multplx_backend::facade::{BackendName, BackendTarget, SubmitGuard, SubmitRequest};
use multplx_backend::herdr::HerdrBackend;
use multplx_backend::tmux::TmuxBackend;
use multplx_core::filesystem::{atomic_replace, read_bounded_regular};
use multplx_core::identifiers::TaskId;
use multplx_core::locks::DirectoryLock;
use multplx_core::process::{ProcessIdentity, ProcessProbe, SystemProcessProbe};
use multplx_domain::lifecycle::spawn::{admission_context, task_temp_path_for_launch_revision};
use multplx_domain::lifecycle::subagent_model::{
    Attempt, MAX_TASK_METADATA_BYTES, TaskRecord, WorkState, read_meta,
};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

mod answer_input;
mod primary;

const MAX_REQUEST: usize = 2 * 1024 * 1024;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Request {
    route: Route,
    text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Route {
    task: String,
    owner_home: PathBuf,
    owner_state: PathBuf,
    attempt: String,
    generation: u64,
    revision: u64,
    backend: String,
    endpoint: String,
}

#[derive(Serialize, Deserialize)]
struct LaunchProcess {
    launch: String,
    process: ProcessIdentity,
}

pub(super) fn record_launch_process(
    directory: &Path,
    expected: &str,
    harness: &str,
) -> Result<(), String> {
    let (launch, pid) = read_launch(directory)?;
    if launch != expected {
        return Err("the launch receipt changed".into());
    }
    let probe = SystemProcessProbe::default();
    let process = probe.launch_identity(pid).map_err(|e| e.to_string())?;
    if !is_current_harness(&process, harness, &probe) {
        return Err("the verified harness process changed before recording its launch".into());
    }
    let receipt =
        serde_json::to_vec(&LaunchProcess { launch, process }).map_err(|e| e.to_string())?;
    atomic_replace(directory.join("launch-process.json"), &receipt, 0o600)
        .map_err(|e| e.to_string())
}

pub(super) fn read_launch(directory: &Path) -> Result<(String, u32), String> {
    let text = read_owned(&directory.join("launch-started"), 16 * 1024)?;
    let mut lines = text.lines();
    let launch = lines.next().ok_or("task launch identity missing")?;
    let pid = lines
        .next()
        .and_then(|line| line.parse().ok())
        .filter(|pid| *pid > 1)
        .ok_or("task launcher PID missing")?;
    if lines.next().is_some() {
        return Err("task launch receipt is ambiguous".into());
    }
    Ok((launch.into(), pid))
}

pub(super) fn read_owned(path: &Path, limit: usize) -> Result<String, String> {
    if !fs::symlink_metadata(path).is_ok_and(|metadata| {
        metadata.is_file() && metadata.uid() == rustix::process::geteuid().as_raw()
    }) {
        return Err(format!("no owned regular record at {}", path.display()));
    }
    String::from_utf8(read_bounded_regular(path, limit).map_err(|e| e.to_string())?)
        .map_err(|e| e.to_string())
}

fn read_task(state: &Path, id: &str) -> Result<(TaskRecord, String), String> {
    TaskId::parse(id).map_err(|e| e.to_string())?;
    let raw = read_owned(&state.join(format!("{id}.meta")), MAX_TASK_METADATA_BYTES)?;
    let task = read_meta(id, &raw)?;
    if task.legacy_unknown || task.owner_state.as_deref().map(Path::new) != Some(state) {
        return Err("task record has no matching canonical owner state".into());
    }
    Ok((task, raw))
}

fn same_directory(path: &Path) -> bool {
    path.is_absolute() && path.is_dir() && fs::canonicalize(path).is_ok_and(|actual| actual == path)
}

fn ancestry_contains(mut pid: u32, ancestor: u32, probe: &impl ProcessProbe) -> bool {
    for _ in 0..32 {
        if pid == ancestor {
            return true;
        }
        let Ok(row) = probe.ancestry_row(pid) else {
            return false;
        };
        if row.parent_pid <= 1 || row.parent_pid == pid {
            return false;
        }
        pid = row.parent_pid;
    }
    false
}

fn owns_foreground(process: &ProcessIdentity, harness: &str, probe: &SystemProcessProbe) -> bool {
    let request = CommandRequest::new(
        "/bin/ps",
        ["-p", &process.pid.to_string(), "-o", "pgid=,tpgid="],
    );
    let Ok(output) = SystemCommandRunner.run(&request) else {
        return false;
    };
    let groups = String::from_utf8_lossy(&output.stdout);
    let mut groups = groups.split_whitespace();
    let own = groups
        .next()
        .and_then(|group| group.parse::<u32>().ok())
        .filter(|group| *group > 1);
    let foreground = groups.next().and_then(|group| group.parse::<u32>().ok());
    output.status.success()
        && own.is_some()
        && own == foreground
        && groups.next().is_none()
        && is_current_harness(process, harness, probe)
}

pub(super) fn workspace_ancestry(
    root: &Path,
    task: &TaskRecord,
) -> Result<BTreeSet<PathBuf>, String> {
    let mut parents = BTreeSet::new();
    let mut homes = BTreeSet::from([root.to_owned()]);
    let mut current = task.clone();
    loop {
        let context = admission_context(&current)?;
        if context.root_home != root
            || !same_directory(&context.owner_home)
            || !same_directory(&context.owner_state)
            || !same_directory(&context.parent_state)
        {
            return Err("task ownership is outside the selected workspace".into());
        }
        homes.insert(context.owner_home.clone());
        if context.parent_task_id == format!("root-home:{}", root.display()) {
            if context.parent_home != root || context.parent_state != root.join("state") {
                return Err("task does not bind to the selected root's state".into());
            }
            return Ok(homes);
        }
        if !parents.insert((context.parent_state.clone(), context.parent_task_id.clone()))
            || parents.len() > 32
        {
            return Err("task ancestry is ambiguous".into());
        }
        let (parent, _) = read_task(&context.parent_state, &context.parent_task_id)?;
        let parent_runtime = parent
            .persistent_home
            .as_deref()
            .or(parent.owner_home.as_deref());
        let parent_home = parent.owner_home.as_deref().map(Path::new);
        if parent_home != Some(&context.parent_home) {
            return Err("task parent belongs to a different home".into());
        }
        if parent_runtime.map(Path::new) != Some(&context.owner_home) {
            let runtime = parent_runtime
                .map(Path::new)
                .ok_or("parent runtime home missing")?;
            super::validate_routed_spawn_authority(
                &context.owner_state,
                runtime,
                &current.task_id,
            )?;
        }
        current = parent;
    }
}

#[derive(Clone, Copy)]
enum InputAuthority {
    Workspace,
    Decision,
}

fn launch_owner(
    state: &Path,
    task: &TaskRecord,
    harness: &str,
    directory: &Path,
    authority: InputAuthority,
    probe: &SystemProcessProbe,
) -> Result<ProcessIdentity, String> {
    if !directory.is_absolute()
        || !fs::symlink_metadata(directory).is_ok_and(|metadata| {
            metadata.is_dir() && metadata.uid() == rustix::process::geteuid().as_raw()
        })
    {
        return Err("the selected agent has no matching launch directory".into());
    }
    let (launch, pid) = read_launch(directory)?;
    let details: Value = serde_json::from_str(&launch).map_err(|e| e.to_string())?;
    const WRONG_LAUNCH: &str =
        "launcher receipt belongs to a different task attempt, brief or endpoint";
    let launched: Attempt =
        serde_json::from_value(details["attempt"].clone()).map_err(|_| WRONG_LAUNCH)?;
    let current = task.attempt.as_ref().ok_or(WRONG_LAUNCH)?;
    if details["task"].as_str() != Some(&task.task_id)
        || launched.id != current.id
        || launched.generation != current.generation
        || details["brief_revision"].as_u64() != Some(launched.brief_revision)
        || (matches!(authority, InputAuthority::Workspace) && launched != *current)
        || details["endpoint"].as_str() != task.runtime.endpoint.as_deref()
    {
        return Err(WRONG_LAUNCH.into());
    }
    let expected = task_temp_path_for_launch_revision(task, launched.brief_revision)?;
    if directory.file_name() != expected.file_name() {
        return Err("the selected agent has no matching launch directory".into());
    }
    let path = directory.join("launch-process.json");
    let recorded = match fs::symlink_metadata(&path) {
        Ok(_) => {
            let receipt: LaunchProcess = serde_json::from_str(&read_owned(&path, 1024 * 1024)?)
                .map_err(|e| e.to_string())?;
            if receipt.launch != launch {
                return Err("launch process receipt is stale".into());
            }
            Some(receipt.process)
        }
        Err(error) if error.kind() == io::ErrorKind::NotFound && harness == "codex" => {
            super::task_session::current_provider_owner(state, task)
        }
        Err(error) => return Err(format!("launch process identity is unavailable: {error}")),
    }
    .filter(|owner| owner.pid == pid)
    .ok_or("This agent has no exact process lifetime receipt. Use its console or reopen the conversation after its next managed launch.")?;
    if !is_current_harness(&recorded, harness, probe) {
        return Err("the selected agent process was replaced or has exited".into());
    }
    Ok(recorded)
}

fn is_current_harness(
    process: &ProcessIdentity,
    harness: &str,
    probe: &SystemProcessProbe,
) -> bool {
    probe.ancestry_row(process.pid).is_ok_and(|row| {
        super::harness_process_row_matches(
            &row,
            harness,
            super::worker_harness_executable(harness).as_deref(),
        )
    }) && probe.matches_launch_identity(process)
}

fn tmux_socket(home: &Path) -> Option<PathBuf> {
    let path = home.join("state/workspace-connection.json");
    let record: Value = serde_json::from_str(&read_owned(&path, 16 * 1024).ok()?).ok()?;
    let socket = PathBuf::from(record["tmux_socket"].as_str()?);
    (record["schema"] == "mx-workspace-connection.v1"
        && record["backend"] == "tmux"
        && record["home"].as_str().map(Path::new) == Some(home)
        && socket.is_absolute())
    .then_some(socket)
}

fn tmux_pane(
    homes: &BTreeSet<PathBuf>,
    target: &BackendTarget,
    owner: &ProcessIdentity,
    probe: &impl ProcessProbe,
) -> Result<(PathBuf, BackendTarget, u32), String> {
    let mut matches = BTreeSet::new();
    let sockets = homes
        .iter()
        .filter_map(|home| tmux_socket(home))
        .collect::<BTreeSet<_>>();
    for socket in std::iter::once(None).chain(sockets.iter().map(Some)) {
        let mut backend = TmuxBackend::system();
        if let Some(socket) = socket {
            backend = backend.on_socket(socket);
        }
        if let Ok(panes) = backend.named_panes(target) {
            matches.extend(panes.into_iter().filter_map(|(socket, pane, pane_pid)| {
                ancestry_contains(owner.pid, pane_pid, probe).then_some((socket, pane, pane_pid))
            }));
        }
    }
    if matches.len() != 1 {
        return Err("the selected task's live tmux pane could not be verified uniquely".into());
    }
    let (socket, pane, pane_pid) = matches.into_iter().next().expect("one verified pane");
    Ok((
        socket,
        BackendTarget::new(BackendName::Tmux, pane, None).map_err(|e| e.to_string())?,
        pane_pid,
    ))
}

struct WorkspaceTask {
    _lock: DirectoryLock,
    harness: String,
    owner: ProcessIdentity,
    target: BackendTarget,
    homes: BTreeSet<PathBuf>,
}

fn resolve_task(
    root: &Path,
    route: &Route,
    probe: &SystemProcessProbe,
) -> Result<WorkspaceTask, String> {
    let Route {
        task: id,
        owner_home,
        owner_state,
        attempt,
        generation,
        revision,
        backend,
        endpoint,
    } = route;
    if !same_directory(root) || !same_directory(owner_home) || !same_directory(owner_state) {
        return Err("workspace task is missing a canonical home or state directory".into());
    }
    TaskId::parse(id).map_err(|e| e.to_string())?;
    let lock = DirectoryLock::acquire_wait(
        owner_state.join(format!(".{id}.identity.lock")),
        probe,
        Duration::from_secs(2),
    )
    .map_err(|e| e.to_string())?;
    let (task, raw) = read_task(owner_state, id)?;
    if task.owner_home.as_deref().map(Path::new) != Some(owner_home)
        || task.schedule.state == WorkState::Completed
        || task
            .attempt
            .as_ref()
            .is_none_or(|value| value.id != *attempt || value.generation != *generation)
        || task.accepted_brief_revision != Some(*revision)
        || task.runtime.provider != *backend
        || task.runtime.endpoint.as_deref() != Some(endpoint)
    {
        return Err(
            "the selected agent's owner, assignment or endpoint changed; reopen its conversation"
                .into(),
        );
    }
    let homes = workspace_ancestry(root, &task)?;
    let (harness, owner, target) =
        recorded_input_owner(owner_state, &task, &raw, InputAuthority::Workspace, probe)?;
    Ok(WorkspaceTask {
        _lock: lock,
        harness,
        owner,
        target,
        homes,
    })
}

fn recorded_input_owner(
    state: &Path,
    task: &TaskRecord,
    raw: &str,
    authority: InputAuthority,
    probe: &SystemProcessProbe,
) -> Result<(String, ProcessIdentity, BackendTarget), String> {
    let endpoint = task
        .runtime
        .endpoint
        .as_deref()
        .ok_or("task has no recorded terminal endpoint")?;
    let backend = &task.runtime.provider;
    let field = |key: &str| -> Result<Option<&str>, String> {
        let mut values = raw
            .lines()
            .filter_map(|line| line.split_once('='))
            .filter(|(name, _)| *name == key);
        let value = values.next().map(|(_, value)| value);
        if values.next().is_some() {
            Err(format!("runtime metadata contains multiple {key} fields"))
        } else {
            Ok(value)
        }
    };
    if field("window")? != Some(endpoint) || field("backend")?.unwrap_or("tmux") != backend {
        return Err(
            "runtime endpoint metadata is ambiguous or conflicts with the selected agent".into(),
        );
    }
    let harness = field("harness")?
        .filter(|name| matches!(*name, "codex" | "claude" | "cursor" | "pi"))
        .ok_or("task has no unambiguous supported provider")?;
    let launch_dir = field("tasktmp")?
        .map(Path::new)
        .ok_or("task has no recorded launch directory")?;
    let owner = launch_owner(state, task, harness, launch_dir, authority, probe)?;
    let backend = BackendName::parse(backend).map_err(|e| e.to_string())?;
    let target = BackendTarget::new(backend, endpoint, None).map_err(|e| e.to_string())?;
    if !owns_foreground(&owner, harness, probe) {
        return Err("the selected agent no longer owns its terminal's foreground input".into());
    }
    Ok((harness.into(), owner, target))
}

enum AnswerEndpoint {
    Tmux {
        socket: PathBuf,
        window: BackendTarget,
        pane: BackendTarget,
    },
    Herdr(BackendTarget),
}

pub(super) struct AnswerTarget {
    endpoint: AnswerEndpoint,
    harness: String,
    owner: ProcessIdentity,
    pane_process: ProcessIdentity,
}

impl AnswerTarget {
    fn composer_matches(&self, message: &str, staged: bool) -> bool {
        let screen = match &self.endpoint {
            AnswerEndpoint::Tmux { socket, pane, .. } => TmuxBackend::system()
                .on_socket(socket)
                .input_screen(pane)
                .map(answer_input::Screen::from),
            AnswerEndpoint::Herdr(pane) => HerdrBackend::system()
                .input_screen(pane)
                .map(answer_input::Screen::herdr),
        };
        screen.is_ok_and(|screen| screen.verifies(&self.harness, message, staged))
    }
}

/// Answer reconciliation already owns the exact task identity lock. Verify
/// the recorded launcher and terminal without reacquiring that lock.
pub(super) fn answer_target(
    state: &Path,
    task: &TaskRecord,
    message: &str,
) -> Option<AnswerTarget> {
    let route = admission_context(task).ok()?;
    let raw = read_owned(
        &state.join(format!("{}.meta", task.task_id)),
        MAX_TASK_METADATA_BYTES,
    )
    .ok()?;
    let probe = SystemProcessProbe::default();
    let (harness, owner, target) =
        recorded_input_owner(state, task, &raw, InputAuthority::Decision, &probe).ok()?;
    let (endpoint, pane_pid) = match target.backend() {
        BackendName::Tmux => {
            let homes = BTreeSet::from([route.root_home, route.parent_home, route.owner_home]);
            let (socket, pane, pid) = tmux_pane(&homes, &target, &owner, &probe).ok()?;
            (
                AnswerEndpoint::Tmux {
                    socket,
                    window: target,
                    pane,
                },
                pid,
            )
        }
        BackendName::Herdr => {
            let pid = HerdrBackend::system().pane_shell_pid(&target).ok()?;
            (AnswerEndpoint::Herdr(target), pid)
        }
        // A surface identifier alone cannot prove the launched foreground process.
        BackendName::Cmux => return None,
    };
    if !ancestry_contains(owner.pid, pane_pid, &probe) {
        return None;
    }
    let pane_process = probe.identity(pane_pid).ok()?;
    let target = AnswerTarget {
        endpoint,
        harness,
        owner,
        pane_process,
    };
    target.composer_matches(message, false).then_some(target)
}

pub(super) fn submit_answer(target: AnswerTarget, message: &str) -> Result<(), String> {
    use multplx_core::composer::ComposerState;

    let probe = SystemProcessProbe::default();
    let verify_foreground = || {
        probe.identity(target.pane_process.pid).ok().as_ref() == Some(&target.pane_process)
            && ancestry_contains(target.owner.pid, target.pane_process.pid, &probe)
            && owns_foreground(&target.owner, &target.harness, &probe)
    };
    let request = SubmitRequest {
        text: message,
        retries: 1,
        settle: Duration::from_millis(300),
        enter_delay: Duration::from_millis(100),
    };
    let staged_in = |verify: &dyn Fn() -> bool| {
        for attempt in 0..4 {
            if target.composer_matches(message, true) {
                return verify();
            }
            if attempt < 3 {
                std::thread::sleep(Duration::from_millis(100));
            }
        }
        false
    };
    let verdict = match &target.endpoint {
        AnswerEndpoint::Tmux {
            socket,
            window,
            pane,
        } => {
            let verify_pane = || {
                TmuxBackend::system()
                    .on_socket(socket)
                    .named_panes(window)
                    .is_ok_and(|panes| {
                        panes.iter().any(|(observed_socket, observed_pane, pid)| {
                            observed_socket == socket
                                && observed_pane == pane.endpoint()
                                && *pid == target.pane_process.pid
                        })
                    })
                    && verify_foreground()
            };
            TmuxBackend::system()
                .on_socket(socket)
                .submit_guarded_paste(
                    pane,
                    request,
                    SubmitGuard {
                        before_paste: &|| target.composer_matches(message, false) && verify_pane(),
                        before_enter: &|| staged_in(&verify_pane),
                    },
                )
        }
        AnswerEndpoint::Herdr(pane) => HerdrBackend::system().submit_guarded(
            pane,
            request,
            target.pane_process.pid,
            SubmitGuard {
                before_paste: &|| target.composer_matches(message, false) && verify_foreground(),
                before_enter: &|| staged_in(&verify_foreground),
            },
        ),
    }
    .map_err(|error| error.to_string())?;
    if verdict == ComposerState::Pending {
        return Err("decision input remains staged in the worker composer after Enter".into());
    }
    Ok(())
}

fn send(root: &Path, request: &Request) -> Result<Value, String> {
    if request.text.trim().is_empty()
        || request.text.len() > 256_000
        || request
            .text
            .chars()
            .any(|character| character.is_control() && !matches!(character, '\t' | '\n'))
    {
        return Err(
            "workspace message is empty, oversized or contains unsupported control characters"
                .into(),
        );
    }
    let probe = SystemProcessProbe::default();
    let resolved = resolve_task(root, &request.route, &probe)?;
    let WorkspaceTask {
        harness,
        owner,
        target,
        homes,
        ..
    } = &resolved;
    let verify_foreground = || owns_foreground(owner, harness, &probe);
    let submission = SubmitRequest {
        text: &request.text,
        retries: 3,
        settle: Duration::from_millis(300),
        enter_delay: Duration::from_millis(400),
    };
    let verdict = match target.backend() {
        BackendName::Tmux => {
            let (socket, pane, _) = tmux_pane(homes, target, owner, &probe)?;
            TmuxBackend::system().on_socket(&socket)
                .submit_exact_paste(&pane, submission, &verify_foreground).map_err(|e| e.to_string())
        }
        BackendName::Herdr => {
            let mut herdr = HerdrBackend::system();
            let pane_pid = herdr.pane_shell_pid(target).map_err(|e| format!("the selected Herdr pane could not be verified: {e}"))?;
            if !ancestry_contains(owner.pid, pane_pid, &probe) {
                return Err("the selected Herdr pane no longer contains the launched agent process".into());
            }
            herdr.submit_exact(target, submission, pane_pid, &verify_foreground).map_err(|e| e.to_string())
        }
        BackendName::Cmux => {
            if !super::send_target_ready(target) {
                return Err("the selected agent's live cmux surface is unavailable".into());
            }
            super::send_text_to(target, submission.text, submission.retries, submission.enter_delay, submission.settle)
        }
    }.map_err(|error| format!("delivery to the selected endpoint could not be confirmed; check its conversation before retrying ({error})"))?;
    if verdict == multplx_core::composer::ComposerState::Pending {
        return Err("message may still be in the selected agent's terminal composer; check it before retrying".into());
    }
    Ok(
        json!({"schema":"mx-workspace-send.v1", "task":request.route.task, "attempt":request.route.attempt}),
    )
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct ConsoleRequest {
    route: Route,
    harness: String,
    focus_owner: Option<ProcessIdentity>,
}

fn console(root: &Path, request: &ConsoleRequest) -> Result<Value, String> {
    let probe = SystemProcessProbe::default();
    let task = resolve_task(root, &request.route, &probe)?;
    if task.harness != request.harness {
        return Err("the selected agent's provider changed; reopen its conversation".into());
    }
    if request
        .focus_owner
        .as_ref()
        .is_some_and(|owner| owner != &task.owner)
    {
        return Err("the selected agent's terminal owner changed; reopen its conversation".into());
    }
    let target = &task.target;
    let focus = request.focus_owner.is_some();
    let binding = match target.backend() {
        BackendName::Tmux if !focus => {
            let (socket, pane, _) = tmux_pane(&task.homes, target, &task.owner, &probe)?;
            json!({"socket":socket,"pane":pane.endpoint()})
        }
        BackendName::Herdr if !focus => {
            let mut backend = HerdrBackend::system();
            let (session, pane) = multplx_backend::herdr::parse_target(target.endpoint())
                .ok_or("the selected Herdr endpoint is malformed")?;
            let shell_pid = backend
                .pane_shell_pid(target)
                .map_err(|error| error.to_string())?;
            if !ancestry_contains(task.owner.pid, shell_pid, &probe) {
                return Err(
                    "the selected Herdr pane no longer contains the launched agent process".into(),
                );
            }
            let terminal = backend
                .pane_terminal_id(target)
                .map_err(|error| error.to_string())?;
            json!({"session":session,"pane":pane,"terminal":terminal})
        }
        BackendName::Cmux => {
            let mut backend =
                CmuxBackend::system_for_home(root.to_owned(), root.to_owned(), root.join("config"));
            backend
                .verify_or_focus_surface(target, focus)
                .map_err(|error| error.to_string())?;
            json!({"surface":target.endpoint()})
        }
        _ => return Err("focus is only available for external terminal surfaces".into()),
    };
    if !owns_foreground(&task.owner, &task.harness, &probe) {
        return Err("the selected agent no longer owns its terminal's foreground input".into());
    }
    Ok(json!({
        "schema":"mx-workspace-console.v1", "task":request.route.task,
        "attempt":request.route.attempt, "harness":request.harness,
        "backend":request.route.backend, "owner":task.owner, "binding":binding
    }))
}

pub(super) fn run(args: &[OsString], mode: &std::ffi::OsStr) -> i32 {
    let outcome = (|| {
        let [root] = args else {
            return Err("usage: mx send --workspace-task|--workspace-console|--workspace-primary <absolute-root-home> < request.json".into());
        };
        let root = Path::new(root);
        if multplx_core::gate_refuse::is_gate_agent(
            std::env::var_os("DEEP_REVIEW_GATE").is_some(),
            false,
        ) {
            return Err(multplx_core::gate_refuse::REFUSAL_MESSAGE.into());
        }
        let mut input = Vec::new();
        io::stdin()
            .take(MAX_REQUEST as u64 + 1)
            .read_to_end(&mut input)
            .map_err(|e| e.to_string())?;
        if input.len() > MAX_REQUEST {
            return Err("workspace message request is too large".into());
        }
        if mode == "--workspace-primary" {
            primary::send(
                root,
                &serde_json::from_slice(&input).map_err(|e| e.to_string())?,
            )
        } else if mode == "--workspace-console" {
            console(
                root,
                &serde_json::from_slice(&input).map_err(|e| e.to_string())?,
            )
        } else {
            send(
                root,
                &serde_json::from_slice(&input).map_err(|e| e.to_string())?,
            )
        }
    })();
    match outcome {
        Ok(receipt) => {
            println!("{receipt}");
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}
