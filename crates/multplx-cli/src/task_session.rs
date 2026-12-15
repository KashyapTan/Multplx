//! Exact managed SessionStart identity, without transcript discovery scans.
use super::workspace_message::{read_launch, read_owned};
use multplx_core::process::{ProcessProbe, SystemProcessProbe};
use multplx_domain::lifecycle::subagent_model::{Attempt, TaskRecord};
use serde::{Deserialize, Serialize};
use std::{
    ffi::OsString,
    fs,
    io::{BufRead, BufReader},
    path::{Path, PathBuf},
    time::Duration,
};

const HELP: &str = "Usage: multplx task-session inspect TASK\n       multplx task-session history TASK\nRead the current managed Codex, Claude, Pi or Cursor session receipt. Transcript availability requires an exact task-bound file or a private Cursor public-event log. This does not prove assignment acceptance or authorize resume. Old launches and disabled hooks may have no receipt. Managed workers can inspect only their own current attempt. The multplx command selects the configured operational home from any cwd. Low-level mx task-session uses MX_STATE_OVERRIDE, MX_HOME, then the current home. History lists retained identities without asserting live execution and reports invalid individual receipts with retained paths. Receipts preserve full process identity under a shared 1 MiB writer/read bound.\n";
// Full process markers can include provider argv and must remain exact.
const MAX_RECEIPT_BYTES: usize = 1024 * 1024;
#[derive(Serialize, Deserialize)]
struct Receipt {
    task_id: String,
    owner_state: PathBuf,
    attempt: Attempt,
    provider: String,
    backend: String,
    provider_owner: multplx_core::process::ProcessIdentity,
    session_id: String,
    transcript_path: Option<PathBuf>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    leaf_id: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    endpoint: Option<String>,
}
impl Receipt {
    fn matches_runtime(&self, task: &TaskRecord) -> bool {
        // Older Codex receipts predate the endpoint field.
        task.runtime.provider == self.backend
            && (self.endpoint == task.runtime.endpoint
                || self.provider == "codex" && self.endpoint.is_none())
    }
}

fn read_receipt(path: &Path) -> Result<Receipt, String> {
    serde_json::from_str(&read_owned(path, MAX_RECEIPT_BYTES)?).map_err(|e| e.to_string())
}

fn receipt_bytes(receipt: &Receipt) -> Result<Vec<u8>, String> {
    let bytes = serde_json::to_vec(receipt).map_err(|e| e.to_string())?;
    if bytes.len() > MAX_RECEIPT_BYTES {
        return Err(format!(
            "provider receipt exceeds {MAX_RECEIPT_BYTES} bytes; exact process identity retained, receipt not written"
        ));
    }
    Ok(bytes)
}
// All task fields used to select a transcript must come from one metadata read.
fn record(state: &Path, id: &str) -> Result<(TaskRecord, String), String> {
    multplx_core::identifiers::TaskId::parse(id).map_err(|e| e.to_string())?;
    let text = read_owned(
        &state.join(format!("{id}.meta")),
        multplx_domain::lifecycle::subagent_model::MAX_TASK_METADATA_BYTES,
    )?;
    let task = multplx_domain::lifecycle::subagent_model::read_meta(id, &text)?;
    Ok((task, text))
}
fn checkout(text: &str) -> Result<PathBuf, String> {
    let mut paths = text
        .lines()
        .filter_map(|line| line.strip_prefix("worktree="));
    let path = PathBuf::from(paths.next().ok_or("task checkout missing")?);
    if !path.is_absolute() || paths.next().is_some() {
        return Err("task checkout ambiguous".into());
    }
    Ok(path)
}
fn harness(text: &str) -> Result<&str, String> {
    let mut values = text
        .lines()
        .filter_map(|line| line.strip_prefix("harness="));
    let value = values.next().ok_or("task harness missing")?;
    if values.next().is_some() {
        return Err("task harness ambiguous".into());
    }
    Ok(value)
}
fn receipt_path(state: &Path, id: &str, attempt: &Attempt) -> PathBuf {
    let identity = serde_json::to_string(attempt).expect("attempt identity");
    state.join(format!(
        "{id}.provider-session-{}.json",
        multplx_domain::maintainer_override::sha256_text(&identity)
    ))
}

pub(super) fn current_provider_owner(
    state: &Path,
    task: &TaskRecord,
) -> Option<multplx_core::process::ProcessIdentity> {
    multplx_backend::facade::BackendName::parse(&task.runtime.provider).ok()?;
    let attempt = task.attempt.as_ref()?;
    let path = receipt_path(state, &task.task_id, attempt);
    let receipt = read_receipt(&path).ok()?;
    (receipt.task_id == task.task_id
        && receipt.attempt == *attempt
        && receipt.owner_state == state
        && receipt.matches_runtime(task)
        && receipt.provider == "codex")
        .then_some(receipt.provider_owner)
}
fn uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(i, b)| {
            if [8, 13, 18, 23].contains(&i) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        })
}
fn owned_file(path: &Path) -> Result<fs::File, String> {
    use std::os::unix::fs::{MetadataExt, OpenOptionsExt};
    if !path.is_absolute() {
        return Err("transcript_path must be absolute".into());
    }
    let file = fs::OpenOptions::new()
        .read(true)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)
        .map_err(|e| e.to_string())?;
    let meta = file.metadata().map_err(|e| e.to_string())?;
    if !meta.is_file() || meta.uid() != rustix::process::geteuid().as_raw() {
        return Err("transcript_path must be an owned regular file".into());
    }
    Ok(file)
}

fn transcript(path: &Path, session: &str, cwd: &Path) -> Result<PathBuf, String> {
    let file = owned_file(path)?;
    let mut first = Vec::new();
    use std::io::Read;
    BufReader::new(file)
        .take(64 * 1024)
        .read_until(b'\n', &mut first)
        .map_err(|e| e.to_string())?;
    if first.len() >= 64 * 1024 || first.last() != Some(&b'\n') {
        return Err("transcript header missing or too large".into());
    }
    let header: serde_json::Value = serde_json::from_slice(&first).map_err(|e| e.to_string())?;
    if header["type"] != "session_meta" || header["payload"]["id"].as_str() != Some(session) {
        return Err("transcript session UUID differs from native hook".into());
    }
    let actual = header["payload"]["cwd"]
        .as_str()
        .ok_or("transcript header cwd missing")?;
    if fs::canonicalize(actual).map_err(|e| e.to_string())?
        != fs::canonicalize(cwd).map_err(|e| e.to_string())?
    {
        return Err("transcript cwd differs from task checkout".into());
    }
    Ok(path.to_owned())
}
// SessionStart may run before Claude or Pi creates its JSONL. Never scan
// provider storage. Recheck the exact native file on each read.
fn available(receipt: &Receipt, cwd: &Path, destination: &Path) -> Option<()> {
    use std::io::Read;
    use std::os::unix::fs::MetadataExt;
    let path = receipt.transcript_path.as_deref()?;
    let session = &receipt.session_id;
    if receipt.provider == "codex" {
        return transcript(path, session, cwd).ok().map(|_| ());
    }
    let file = owned_file(path).ok()?;
    let meta = file.metadata().ok()?;
    let mut lines = BufReader::new(file.take(1024 * 1024)).split(b'\n');
    let mut first =
        || -> Option<serde_json::Value> { serde_json::from_slice(&lines.next()?.ok()?).ok() };
    match receipt.provider.as_str() {
        "cursor" => (path == destination.with_extension("cursor.jsonl")
            && meta.nlink() == 1
            && meta.mode() & 0o077 == 0
            && first()?["sessionID"] == *session)
            .then_some(()),
        "pi" => {
            let header = first()?;
            receipt.leaf_id.as_deref().filter(|id| valid_leaf(id))?;
            (header["type"] == "session"
                && header["id"] == *session
                && same_checkout(&header["cwd"], cwd))
            .then_some(())
        }
        "claude" if path.file_name()? == format!("{session}.jsonl").as_str() => {
            // Queue and file-history records can precede the first cwd.
            for line in lines.take(64) {
                let row: serde_json::Value = serde_json::from_slice(&line.ok()?).ok()?;
                if !row["sessionId"].is_null() && row["sessionId"] != *session {
                    return None;
                }
                if row["sessionId"] == *session && !row["cwd"].is_null() {
                    return same_checkout(&row["cwd"], cwd).then_some(());
                }
            }
            None
        }
        _ => None,
    }
}

fn valid_leaf(value: &str) -> bool {
    !value.is_empty()
        && value.len() <= 128
        && value
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
}

fn same_checkout(value: &serde_json::Value, cwd: &Path) -> bool {
    value.as_str().map(Path::new).is_some_and(|path| {
        path.is_absolute()
            && fs::canonicalize(path)
                .is_ok_and(|actual| fs::canonicalize(cwd).is_ok_and(|expected| actual == expected))
    })
}

fn register(
    state: &Path,
    id: &str,
    payload: &serde_json::Value,
    expected: (&str, u64, u64),
    provider_pid: u32,
    (provider, event): (&str, &str),
) -> Result<(), String> {
    let _lock = multplx_core::locks::DirectoryLock::acquire_wait(
        state.join(format!(".{id}.identity.lock")),
        &SystemProcessProbe::default(),
        Duration::from_secs(2),
    )
    .map_err(|e| e.to_string())?;
    let (current, meta) = record(state, id)?;
    multplx_backend::facade::BackendName::parse(&current.runtime.provider)
        .map_err(|e| e.to_string())?;
    if harness(&meta)? != provider
        || provider != "codex"
            && (!payload["parent_tool_call_id"].is_null()
                || payload["is_background_agent"] == true
                || !payload["agent_id"].is_null())
    {
        return Err("native session is not the task provider".into());
    }
    let attempt = current.attempt.as_ref().ok_or("task attempt missing")?;
    if attempt.id != expected.0
        || attempt.generation != expected.1
        || attempt.brief_revision != expected.2
        || current.accepted_brief_revision != Some(attempt.brief_revision)
    {
        return Err("SessionStart task attempt or brief was superseded".into());
    }
    if fs::canonicalize(current.owner_state.as_deref().ok_or("task owner missing")?)
        .map_err(|e| e.to_string())?
        != fs::canonicalize(state).map_err(|e| e.to_string())?
    {
        return Err("SessionStart owner state differs".into());
    }
    let cursor = provider == "cursor";
    let session = payload[if cursor {
        "conversation_id"
    } else {
        "session_id"
    }]
    .as_str()
    .filter(|s| uuid(s))
    .ok_or("native SessionStart session ID must be an exact UUID")?;
    let checkout = checkout(&meta)?;
    let cwd = if cursor {
        &payload["workspace_roots"][0]
    } else {
        &payload["cwd"]
    };
    if !same_checkout(cwd, &checkout) {
        return Err("native SessionStart cwd differs from task checkout".into());
    }
    let destination = receipt_path(state, id, attempt);
    let mut leaf_id = None;
    let path = if cursor {
        Some(destination.with_extension("cursor.jsonl"))
    } else if payload["transcript_path"].is_null() {
        None
    } else {
        let path = Path::new(
            payload["transcript_path"]
                .as_str()
                .ok_or("native SessionStart transcript_path must be a string or null")?,
        );
        if !path.is_absolute() {
            return Err("relative native transcript path".into());
        }
        Some(match provider {
            "codex" => transcript(path, session, &checkout)?,
            "claude"
                if path
                    .file_name()
                    .is_some_and(|name| name == format!("{session}.jsonl").as_str()) =>
            {
                path.to_owned()
            }
            "pi" => {
                leaf_id = payload["leaf_id"]
                    .as_str()
                    .filter(|v| valid_leaf(v))
                    .map(str::to_owned);
                path.to_owned()
            }
            _ => return Err("invalid native transcript name".into()),
        })
    };
    let probe = SystemProcessProbe::default();
    let mut receipt = Receipt {
        task_id: id.into(),
        owner_state: fs::canonicalize(state).map_err(|e| e.to_string())?,
        attempt: attempt.clone(),
        provider: provider.into(),
        backend: current.runtime.provider.clone(),
        provider_owner: if provider == "codex" {
            probe.identity(provider_pid)
        } else {
            probe.launch_identity(provider_pid)
        }
        .map_err(|e| e.to_string())?,
        leaf_id,
        endpoint: current.runtime.endpoint.clone(),
        session_id: session.into(),
        transcript_path: path,
    };
    if destination.exists() {
        let old = read_receipt(&destination)?;
        if old.task_id != receipt.task_id
            || old.owner_state != receipt.owner_state
            || old.provider != receipt.provider
            || old.backend != receipt.backend
            || old.attempt != receipt.attempt
            || old.provider_owner != receipt.provider_owner
            || old.endpoint.is_some() && old.endpoint != receipt.endpoint
            || old.session_id != receipt.session_id
        {
            return Err("conflicting provider receipt already binds this exact task attempt; reconcile before replacing".into());
        }
        if let Some(previous) = old.transcript_path {
            if receipt
                .transcript_path
                .as_ref()
                .is_some_and(|path| path != &previous)
            {
                return Err("conflicting transcript path already binds this exact session".into());
            }
            receipt.transcript_path = Some(previous);
        }
        if cursor && event == "activity" {
            // Only the task-local plugin supplies activity. Ignore the raw
            // transcript path and exclude every non-public event by default.
            let event = match payload["hook_event_name"].as_str() {
                Some("beforeSubmitPrompt") => "prompt",
                Some("afterAgentResponse") => "response",
                Some("preToolUse") => "pre-tool",
                Some("postToolUse") => "result",
                Some("postToolUseFailure") => "failure",
                Some("stop") => "stop",
                _ => return Ok(()),
            };
            let _ = super::chat_activity::append_cursor(
                &destination.with_extension("cursor.jsonl"),
                session,
                event,
                payload,
            );
            return Ok(());
        }
    } else if event != "reconcile" {
        return Err("no matching native SessionStart receipt".into());
    }
    multplx_core::filesystem::atomic_replace(destination, &receipt_bytes(&receipt)?, 0o600)
        .map_err(|e| e.to_string())
}
/// Bind a managed provider hook to the exact process that received the task.
pub(super) fn observe(args: &[String], payload: &str) -> Result<(), String> {
    let [flag, provider, mode, event] = args else {
        return Ok(());
    };
    if flag != "--provider"
        || mode != "--event"
        || !matches!(
            (provider.as_str(), event.as_str()),
            ("codex" | "claude" | "pi" | "cursor", "reconcile") | ("pi" | "cursor", "activity")
        )
    {
        return Ok(());
    }
    let Ok(id) = std::env::var("MX_TASK_ID") else {
        return Ok(());
    };
    let Ok(attempt) = std::env::var("MX_ATTEMPT_ID") else {
        return Ok(());
    };
    let generation = std::env::var("MX_ATTEMPT_GENERATION")
        .map_err(|e| e.to_string())?
        .parse()
        .map_err(|_| "invalid attempt generation")?;
    let revision = std::env::var("MX_BRIEF_REVISION")
        .map_err(|e| e.to_string())?
        .parse()
        .map_err(|_| "invalid brief revision")?;
    let state = std::env::var_os("MX_REPORT_STATE_OVERRIDE")
        .map(PathBuf::from)
        .ok_or("SessionStart owner state missing")?;
    let probe = SystemProcessProbe::default();
    let mut pid = std::process::id();
    let mut owned = false;
    for _ in 0..12 {
        let row = probe.ancestry_row(pid).map_err(|e| e.to_string())?;
        if super::harness_process_row_matches(
            &row,
            provider,
            super::harness_executable(provider).as_deref(),
        ) {
            owned = true;
            break;
        }
        if row.parent_pid <= 1 {
            break;
        }
        pid = row.parent_pid;
    }
    if !owned {
        return Err(format!(
            "SessionStart has no owning native {provider} process"
        ));
    }
    let (current, _) = record(&state, &id)?;
    let tmp = multplx_domain::lifecycle::spawn::task_temp_path_for_record(&current)?;
    let (identity, launched_pid) = read_launch(&tmp)?;
    let launch: serde_json::Value = serde_json::from_str(&identity).map_err(|e| e.to_string())?;
    if launched_pid != pid
        || current.runtime.endpoint.is_none()
        || launch["task"].as_str() != Some(&id)
        || launch["attempt"] != serde_json::to_value(&current.attempt).map_err(|e| e.to_string())?
        || launch["endpoint"].as_str() != current.runtime.endpoint.as_deref()
        || launch["brief_revision"].as_u64() != current.accepted_brief_revision
    {
        return Err(
            "native SessionStart does not belong to this task's exact launched provider process"
                .into(),
        );
    }
    register(
        &state,
        &id,
        &serde_json::from_str(payload).map_err(|e| e.to_string())?,
        (&attempt, generation, revision),
        pid,
        (provider, event),
    )
}
fn history(state: &Path, id: &str) -> Result<serde_json::Value, String> {
    let current = record(state, id).ok();
    let owner = fs::canonicalize(state).map_err(|e| e.to_string())?;
    let mut receipts = Vec::new();
    let mut errors = Vec::new();
    for entry in fs::read_dir(state).map_err(|e| e.to_string())? {
        let path = entry.map_err(|e| e.to_string())?.path();
        let Some(name) = path.file_name().and_then(|n| n.to_str()) else {
            continue;
        };
        if !name.starts_with(&format!("{id}.provider-session-")) || !name.ends_with(".json") {
            continue;
        }
        let loaded = (|| -> Result<Receipt, String> {
            let receipt = read_receipt(&path)?;
            if receipt.task_id != id
                || receipt.owner_state != owner
                || receipt_path(state, id, &receipt.attempt) != path
            {
                return Err("historical provider receipt has conflicting identity".into());
            }
            Ok(receipt)
        })();
        let receipt = match loaded {
            Ok(receipt) => receipt,
            Err(reason) => {
                errors.push(serde_json::json!({"retained_path":path,"reason":reason}));
                continue;
            }
        };
        let bound = current.as_ref().is_some_and(|(task, meta)| {
            task.attempt.as_ref() == Some(&receipt.attempt)
                && task.runtime.endpoint.is_some()
                && multplx_backend::facade::BackendName::parse(&receipt.backend).is_ok()
                && harness(meta).ok() == Some(receipt.provider.as_str())
                && receipt.matches_runtime(task)
        });
        receipts.push(serde_json::json!({"provider_session":receipt,"current_attempt_bound":bound,"binding":if bound {"current-task-attempt"} else {"retained-historical-or-retired"},"live_execution_proven":false,"resumability_proven":false}));
    }
    receipts.sort_by_key(|value| value["provider_session"]["attempt"]["generation"].as_u64());
    Ok(
        serde_json::json!({"task_id":id,"retained_sessions":receipts,"complete":errors.is_empty(),"invalid_retained_sessions":errors}),
    )
}
pub(super) fn run(args: &[OsString], state: &Path) -> i32 {
    if (args.len() == 1 && matches!(args[0].to_str(), Some("--help" | "-h" | "help")))
        || (args.len() == 2
            && matches!(args[0].to_str(), Some("inspect" | "history"))
            && matches!(args[1].to_str(), Some("--help" | "-h")))
    {
        print!("{HELP}");
        return 0;
    }
    let outcome = (|| -> Result<serde_json::Value, String> {
        let worker = std::env::var_os("MX_TASK_ID");
        if let Some(worker) = worker.as_ref() {
            let owner = std::env::var_os("MX_REPORT_STATE_OVERRIDE")
                .ok_or("worker report state missing")?;
            if args.len() != 2
                || args[0] != "inspect"
                || &args[1] != worker
                || fs::canonicalize(owner).map_err(|e| e.to_string())?
                    != fs::canonicalize(state).map_err(|e| e.to_string())?
            {
                return Err("managed workers may inspect only their own current task".into());
            }
        }
        if args.len() == 2 && args[0] == "history" {
            let id = args[1].to_str().ok_or("task id is not UTF-8")?;
            multplx_core::identifiers::TaskId::parse(id).map_err(|e| e.to_string())?;
            return history(state, id);
        }
        if args.len() != 2 || args[0] != "inspect" {
            return Err(HELP.into());
        }
        let id = args[1].to_str().ok_or("task id is not UTF-8")?;
        let (current, meta) = record(state, id)?;
        let Some(attempt) = current.attempt.as_ref() else {
            return Err("task attempt missing".into());
        };
        if worker.is_some() {
            if std::env::var("MX_ATTEMPT_ID").as_deref() != Ok(attempt.id.as_str())
                || std::env::var("MX_ATTEMPT_GENERATION").ok()
                    != Some(attempt.generation.to_string())
                || std::env::var("MX_BRIEF_REVISION").ok()
                    != Some(attempt.brief_revision.to_string())
            {
                return Err("worker attempt was superseded".into());
            }
        } else if let Some(home) = std::env::var_os("MX_HOME") {
            let root = fs::canonicalize(home).map_err(|e| e.to_string())?;
            if root.join("state") != fs::canonicalize(state).map_err(|e| e.to_string())? {
                super::workspace_message::workspace_ancestry(&root, &current)?;
            }
        }
        let path = receipt_path(state, id, attempt);
        if !path.exists() {
            return Ok(
                serde_json::json!({"task_id":id,"provider_session":null,"reason":"no exact managed SessionStart receipt"}),
            );
        }
        let receipt = read_receipt(&path)?;
        if receipt.task_id != id
            || current.attempt.as_ref() != Some(&receipt.attempt)
            || receipt.owner_state != fs::canonicalize(state).map_err(|e| e.to_string())?
        {
            return Err(
                "provider session receipt belongs to a superseded task attempt or owner".into(),
            );
        }
        if !uuid(&receipt.session_id)
            || harness(&meta)? != receipt.provider
            || current.accepted_brief_revision != Some(attempt.brief_revision)
            || fs::canonicalize(current.owner_state.as_deref().ok_or("task owner missing")?)
                .map_err(|e| e.to_string())?
                != receipt.owner_state
            || current.runtime.endpoint.is_some() && !receipt.matches_runtime(&current)
        {
            return Err("provider session no longer matches the selected task".into());
        }
        let available = checkout(&meta).is_ok_and(|cwd| available(&receipt, &cwd, &path).is_some());
        Ok(
            serde_json::json!({"task_id":id,"provider_session":receipt,"transcript_available":available,"model_acceptance_proven":false,"resumability_proven":false,"binding":if current.runtime.endpoint.is_some() && multplx_backend::facade::BackendName::parse(&receipt.backend).is_ok() && current.runtime.provider == receipt.backend {"current-task-attempt"} else {"retained-after-retirement"},"retained_receipt":path}),
        )
    })();
    match outcome {
        Ok(value) => {
            println!("{}", serde_json::to_string_pretty(&value).unwrap());
            0
        }
        Err(error) => {
            eprintln!("error: {error}");
            1
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use multplx_domain::lifecycle::subagent_model::{ArtifactKind, AssignmentRole, write_meta};
    #[test]
    fn subcommand_help_requires_no_task_or_session_receipt() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("absent-state");
        for operation in ["inspect", "history"] {
            for flag in ["--help", "-h"] {
                assert_eq!(run(&[operation.into(), flag.into()], &state), 0);
                assert!(!state.exists());
            }
        }
        assert_eq!(run(&["unknown".into(), "--help".into()], &state), 1);
    }

    const SESSION: &str = "12345678-1234-1234-1234-123456789abc";
    fn fixture() -> (tempfile::TempDir, PathBuf, TaskRecord) {
        let root = tempfile::tempdir().unwrap();
        let state = root.path().join("state");
        fs::create_dir(&state).unwrap();
        let mut task = TaskRecord::new(
            "worker".into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            "primary".into(),
            "primary".into(),
            root.path().to_str().unwrap().into(),
        );
        task.briefs[0].scope = "fixture".into();
        task.runtime.provider = "tmux".into();
        let meta = write_meta(
            &format!("harness=codex\nworktree={}\n", root.path().display()),
            &task,
        )
        .unwrap();
        fs::write(state.join("worker.meta"), meta).unwrap();
        (root, state, task)
    }
    #[test]
    fn task_session_registers_actual_large_process_command_identity() {
        let (root, state, task) = fixture();
        let ready = root.path().join("process-ready");
        let mut command = std::process::Command::new("python3");
        command.args([
            "-c",
            "import pathlib, sys, time; pathlib.Path(sys.argv[2]).touch(); time.sleep(60)",
            &"provider-argv".repeat(2000),
            ready.to_str().unwrap(),
        ]);
        let child = multplx_core::process::OwnedChild::spawn(&mut command).unwrap();
        let deadline = std::time::Instant::now() + Duration::from_secs(3);
        while !ready.exists() && std::time::Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(10));
        }
        assert!(ready.exists());
        let identity = SystemProcessProbe::default().identity(child.id()).unwrap();
        assert!(identity.marker.len() > 16 * 1024);
        let attempt = task.attempt.as_ref().unwrap();
        register(
            &state,
            "worker",
            &serde_json::json!({"cwd":root.path(),"session_id":SESSION}),
            (&attempt.id, attempt.generation, attempt.brief_revision),
            child.id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        let path = receipt_path(&state, "worker", attempt);
        let bytes =
            multplx_core::filesystem::read_bounded_regular(&path, MAX_RECEIPT_BYTES).unwrap();
        assert!(bytes.len() > 16 * 1024);
        let receipt: Receipt = serde_json::from_slice(&bytes).unwrap();
        assert_eq!(receipt.provider_owner, identity);
        assert_eq!(
            current_provider_owner(&fs::canonicalize(&state).unwrap(), &task),
            Some(identity)
        );
        assert_eq!(history(&state, "worker").unwrap()["complete"], true);
        // OwnedChild reaps only this synthetic process, including on failures.
    }

    #[test]
    fn task_session_large_markers_share_write_read_bound_and_history_retains_invalid_paths() {
        let (root, state, task) = fixture();
        let attempt = task.attempt.as_ref().unwrap();
        register(
            &state,
            "worker",
            &serde_json::json!({"cwd":root.path(),"session_id":SESSION}),
            (&attempt.id, attempt.generation, attempt.brief_revision),
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        let path = receipt_path(&state, "worker", attempt);
        let mut receipt: Receipt = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
        receipt.provider_owner.marker =
            format!("exact-start-time: codex {}", "a".repeat(32 * 1024));
        let bytes = receipt_bytes(&receipt).unwrap();
        assert!(bytes.len() > 16 * 1024);
        fs::write(&path, &bytes).unwrap();
        let read =
            multplx_core::filesystem::read_bounded_regular(&path, MAX_RECEIPT_BYTES).unwrap();
        assert_eq!(
            serde_json::from_slice::<Receipt>(&read)
                .unwrap()
                .provider_owner,
            receipt.provider_owner
        );
        let valid = history(&state, "worker").unwrap();
        assert_eq!(valid["complete"], true);
        assert_eq!(valid["retained_sessions"].as_array().unwrap().len(), 1);
        let malformed = state.join("worker.provider-session-malformed.json");
        fs::write(&malformed, b"broken").unwrap();
        let partial = history(&state, "worker").unwrap();
        assert_eq!(partial["complete"], false);
        assert_eq!(partial["retained_sessions"].as_array().unwrap().len(), 1);
        assert_eq!(
            partial["invalid_retained_sessions"][0]["retained_path"],
            serde_json::to_value(&malformed).unwrap()
        );
        receipt.provider_owner.marker.clear();
        let overhead = receipt_bytes(&receipt).unwrap().len();
        receipt.provider_owner.marker = "x".repeat(MAX_RECEIPT_BYTES - overhead);
        let boundary = receipt_bytes(&receipt).unwrap();
        assert_eq!(boundary.len(), MAX_RECEIPT_BYTES);
        let boundary_path = state.join("boundary.json");
        fs::write(&boundary_path, &boundary).unwrap();
        assert_eq!(
            multplx_core::filesystem::read_bounded_regular(&boundary_path, MAX_RECEIPT_BYTES)
                .unwrap()
                .len(),
            MAX_RECEIPT_BYTES
        );
        receipt.provider_owner.marker.push('x');
        assert!(receipt_bytes(&receipt).is_err());
        receipt.provider_owner.marker = "x".repeat(MAX_RECEIPT_BYTES);
        assert!(receipt_bytes(&receipt).unwrap_err().contains("exceeds"));
        assert_eq!(fs::read(&path).unwrap(), bytes);
        receipt.provider_owner.marker = "owner-marker".into();
        receipt.owner_state = root.path().join("foreign");
        fs::write(&path, receipt_bytes(&receipt).unwrap()).unwrap();
        assert_eq!(
            history(&state, "worker").unwrap()["retained_sessions"]
                .as_array()
                .unwrap()
                .len(),
            0
        );
    }

    #[test]
    fn task_session_registration_rejects_retired_execution_and_preserves_history() {
        let (root, state, mut task) = fixture();
        let attempt = task.attempt.clone().unwrap();
        let expected = (
            attempt.id.as_str(),
            attempt.generation,
            attempt.brief_revision,
        );
        let payload = serde_json::json!({"cwd":root.path(),"session_id":SESSION});
        register(
            &state,
            "worker",
            &payload,
            expected,
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        let path = receipt_path(&state, "worker", &attempt);
        let mut receipt = read_receipt(&path).unwrap();
        task.runtime.provider = "herdr".into();
        task.runtime.endpoint = Some("lab:old:pane".into());
        receipt.backend = task.runtime.provider.clone();
        receipt.endpoint = task.runtime.endpoint.clone();
        let prior = receipt_bytes(&receipt).unwrap();
        fs::write(&path, &prior).unwrap();
        let text = write_meta(
            &format!(
                "harness=codex\nworktree={}\nbackend=herdr\nwindow=lab:old:pane\n",
                root.path().display()
            ),
            &task,
        )
        .unwrap();
        fs::write(state.join("worker.meta"), &text).unwrap();
        assert!(
            register(
                &state,
                "worker",
                &payload,
                expected,
                std::process::id(),
                ("codex", "reconcile")
            )
            .unwrap_err()
            .contains("unsupported")
        );
        assert!(current_provider_owner(&state, &task).is_none());
        let historical = history(&state, "worker").unwrap();
        assert_eq!(
            historical["retained_sessions"][0]["current_attempt_bound"],
            false
        );
        assert_eq!(
            historical["retained_sessions"][0]["provider_session"]["session_id"],
            SESSION
        );
        assert_eq!(fs::read(path).unwrap(), prior);
        assert_eq!(fs::read_to_string(state.join("worker.meta")).unwrap(), text);
    }
    #[test]
    fn task_session_registration_rejects_stale_attempt_and_preserves_historical_uuid() {
        let (root, state, mut task) = fixture();
        let attempt = task.attempt.clone().unwrap();
        let expected = (
            attempt.id.as_str(),
            attempt.generation,
            attempt.brief_revision,
        );
        let payload = serde_json::json!({"cwd":root.path(),"session_id":SESSION});
        register(
            &state,
            "worker",
            &payload,
            expected,
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        let original = receipt_path(&state, "worker", &attempt);
        assert!(original.exists());
        assert!(
            register(
                &state,
                "worker",
                &payload,
                ("old-attempt", 1, 1),
                std::process::id(),
                ("codex", "reconcile")
            )
            .is_err()
        );
        assert!(
            register(
                &state,
                "worker",
                &serde_json::json!({"cwd":root.path(),"session_id":"22345678-1234-1234-1234-123456789abc"}),
                expected, std::process::id(), ("codex","reconcile")
            )
            .is_err()
        );
        assert!(
            register(
                &state,
                "worker",
                &serde_json::json!({"cwd":state,"session_id":SESSION}),
                expected,
                std::process::id(),
                ("codex", "reconcile")
            )
            .is_err()
        );
        let before = fs::read(&original).unwrap();
        task.replace_attempt(&attempt.id, true).unwrap();
        let meta = write_meta(
            &format!("harness=codex\nworktree={}\n", root.path().display()),
            &task,
        )
        .unwrap();
        fs::write(state.join("worker.meta"), meta).unwrap();
        assert!(
            register(
                &state,
                "worker",
                &payload,
                expected,
                std::process::id(),
                ("codex", "reconcile")
            )
            .is_err()
        );
        let next = task.attempt.as_ref().unwrap();
        register(
            &state,
            "worker",
            &payload,
            (&next.id, next.generation, next.brief_revision),
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        assert_eq!(fs::read(original).unwrap(), before);
        assert!(receipt_path(&state, "worker", next).exists());
    }
    #[test]
    fn task_session_transcript_header_is_exact_and_never_follows_symlinks() {
        let (root, state, task) = fixture();
        let path = root.path().join("rollout.jsonl");
        let header = |session: &str, cwd: &Path| {
            format!(
                "{}\n",
                serde_json::json!({"type":"session_meta","payload":{"id":session,"cwd":cwd}})
            )
        };
        fs::write(&path, header(SESSION, root.path())).unwrap();
        assert_eq!(transcript(&path, SESSION, root.path()).unwrap(), path);
        assert!(transcript(&path, "22345678-1234-1234-1234-123456789abc", root.path()).is_err());
        assert!(transcript(&path, SESSION, &state).is_err());
        let alias = root.path().join("alias.jsonl");
        std::os::unix::fs::symlink(&path, &alias).unwrap();
        assert!(transcript(&alias, SESSION, root.path()).is_err());
        let attempt = task.attempt.unwrap();
        register(
            &state,
            "worker",
            &serde_json::json!({"cwd":root.path(),"session_id":SESSION,"transcript_path":path}),
            (&attempt.id, attempt.generation, attempt.brief_revision),
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        register(
            &state,
            "worker",
            &serde_json::json!({"cwd":root.path(),"session_id":SESSION}),
            (&attempt.id, attempt.generation, attempt.brief_revision),
            std::process::id(),
            ("codex", "reconcile"),
        )
        .unwrap();
        let retained: Receipt =
            serde_json::from_slice(&fs::read(receipt_path(&state, "worker", &attempt)).unwrap())
                .unwrap();
        assert_eq!(retained.transcript_path, Some(path.clone()));
        assert!(
            register(
                &state,
                "worker",
                &serde_json::json!({"cwd":root.path(),"session_id":SESSION,"transcript_path":7}),
                (&attempt.id, attempt.generation, attempt.brief_revision),
                std::process::id(),
                ("codex", "reconcile")
            )
            .is_err()
        );
        fs::write(&path, header("different", root.path())).unwrap();
        assert!(transcript(&path, SESSION, root.path()).is_err());
    }
}
