//! Codex turn-ended supervision: an owned watcher queues exact-thread input.
use super::*;
use multplx_core::process::ProcessIdentity;
use multplx_core::wake::{WakeQueue, WakeRecord};
use serde::{Deserialize, Serialize};
use std::collections::BTreeSet;
mod queue;
mod retirement;
mod rollout;

const TARGET: &str = ".codex-idle-target.json";
const READY: &str = ".codex-idle-hook-ready.json";
const FAILURE: &str = ".codex-idle-failure";
const RECEIPTS: &str = ".codex-idle-receipts.json";
const UNCERTAIN: &str = ".codex-idle-uncertain.json";
const SUBMITTED: &str = ".codex-idle-submission.json";
const BRIDGE_PROCESS: &str = ".codex-idle-process.json";
const BRIDGE_LOCK: &str = ".codex-idle.lock";
const MAX_GROUP_WAKES: usize = 512;

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct Submitted {
    thread: String,
    codex_home: PathBuf,
    submission_id: String,
    wakes: BTreeSet<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    evidence: Option<rollout::Evidence>,
}
struct Watcher(std::process::Child);
impl Drop for Watcher {
    fn drop(&mut self) {
        terminate_group(&mut self.0);
    }
}
const REPAIR: &str = "Codex idle supervision failed; durable wakes remain unfinished. Inspect state/.codex-idle-failure, then run bin/mx-codex-idle.sh --retry from this same Codex session. Unavailable native delivery uses one explicit bounded foreground checkpoint: bin/mx-watch-checkpoint.sh --seconds 180.";

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
struct Target {
    thread: String,
    codex_home: PathBuf,
    executable: PathBuf,
    owner: ProcessIdentity,
    #[serde(skip_serializing_if = "Option::is_none")]
    socket: Option<PathBuf>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cwd: Option<PathBuf>,
}

impl Target {
    fn matches_route(&self, route: &multplx_backend::codex_managed::Route) -> bool {
        self.socket.as_ref() == Some(&route.socket)
            && self.thread == route.thread
            && self.codex_home == route.codex_home
            && self.executable == route.executable
            && self.owner == route.owner
            && self.cwd.as_ref() == Some(&route.cwd)
    }

    fn verify_managed(&self, state: &Path) -> Result<(), String> {
        if self.socket.is_some() {
            let route = multplx_backend::codex_managed::read_route(state)?;
            if !self.matches_route(&route) {
                return Err("the managed Codex wake route no longer matches".into());
            }
            route.verify(state)?;
        }
        Ok(())
    }
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T, String> {
    serde_json::from_slice(&fs::read(path).map_err(|error| error.to_string())?)
        .map_err(|error| error.to_string())
}

fn write_json(path: &Path, value: &impl Serialize) -> Result<(), String> {
    multplx_core::filesystem::atomic_replace(
        path,
        &serde_json::to_vec(value).map_err(|error| error.to_string())?,
        0o600,
    )
    .map_err(|error| error.to_string())
}

fn owner_matches(state: &Path, target: &Target, probe: &impl ProcessProbe) -> bool {
    fs::read_to_string(state.join(".lock"))
        .is_ok_and(|text| text.trim() == target.owner.pid.to_string())
        && probe
            .identity(target.owner.pid)
            .is_ok_and(|owner| owner == target.owner)
        && (target.socket.is_none()
            || multplx_backend::codex_managed::read_route(state)
                .is_ok_and(|route| target.matches_route(&route)))
}

fn hook_owner(probe: &impl ProcessProbe) -> Result<u32, String> {
    hook_owner_from(std::process::id(), probe)
}

fn hook_owner_from(mut pid: u32, probe: &impl ProcessProbe) -> Result<u32, String> {
    let matcher =
        regex::Regex::new(r"^(codex|codex-cli|codex\.js|codex\.py)$").expect("Codex owner matcher");
    for _ in 0..12 {
        let row = probe.ancestry_row(pid).map_err(|error| error.to_string())?;
        if multplx_core::session_lock::harness_command_matches(
            &row.command,
            &row.arguments,
            &matcher,
        ) {
            return Ok(pid);
        }
        if row.parent_pid <= 1 {
            break;
        }
        pid = row.parent_pid;
    }
    Err("SessionStart could not identify its owning CLI harness".into())
}

fn payload_thread(payload: &serde_json::Value) -> Result<String, String> {
    let thread = payload
        .get("session_id")
        .and_then(serde_json::Value::as_str)
        .ok_or("Stop hook did not supply session_id")?;
    let valid = thread.len() == 36
        && thread.bytes().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        });
    valid
        .then(|| thread.to_owned())
        .ok_or_else(|| "Stop hook session_id is not an exact UUID".to_owned())
}

fn bind(state: &Path, target: &Target, probe: &impl ProcessProbe) -> Result<(), String> {
    bind_with_cancel(state, target, probe, |old, submitted| {
        if retire(state, old, submitted)
            .map_err(|error| retirement::retry_replacement_guidance(&error))?
        {
            Ok(())
        } else {
            Err(retirement::retry_replacement_guidance(
                "prior native submission still lacks exact consumption evidence",
            ))
        }
    })
}

fn bind_with_cancel(
    state: &Path,
    target: &Target,
    probe: &impl ProcessProbe,
    reconcile: impl FnOnce(&Target, &Submitted) -> Result<(), String>,
) -> Result<(), String> {
    let path = state.join(TARGET);
    if path.exists() {
        let old: Target = read_json(&path)?;
        if old == *target {
            return Ok(());
        }
        verify_prior_owner_exited(&old.owner, probe)?;
        if retirement::marker_exists(state, UNCERTAIN)? {
            return Err(retirement::retry_replacement_guidance(
                "prior queue acceptance remains uncertain",
            ));
        }
        // The prior bridge can outlive a recently exited Codex for one
        // ownership observation. Let it give up its own lock before rebinding.
        let _bridge =
            DirectoryLock::acquire_wait(state.join(BRIDGE_LOCK), probe, Duration::from_secs(2))
                .map_err(|error| error.to_string())?;
        if let Some(submitted) = read_submitted(state, &old)? {
            // Deletion or provider observation never settles canonical wakes.
            reconcile(&old, &submitted)?;
            fs::remove_file(state.join(SUBMITTED)).map_err(|error| error.to_string())?;
        }
        // A failure belonging to the departed owner must not disable a
        // new, verified route. Its unfinished canonical wakes remain.
        match fs::remove_file(state.join(FAILURE)) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.to_string()),
        }
        match fs::remove_file(state.join(BRIDGE_PROCESS)) {
            Ok(()) => {}
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
            Err(error) => return Err(error.to_string()),
        }
        return write_json(&path, target);
    }
    if retirement::marker_exists(state, SUBMITTED)? || retirement::marker_exists(state, UNCERTAIN)?
    {
        return Err("retained native submission has no exact owner binding".into());
    }
    write_json(&path, target)
}

fn pid_is_absent(pid: u32) -> bool {
    i32::try_from(pid)
        .ok()
        .filter(|pid| *pid > 1)
        .and_then(rustix::process::Pid::from_raw)
        .is_some_and(|pid| rustix::process::test_kill_process(pid) == Err(rustix::io::Errno::SRCH))
}

fn verify_prior_owner_exited(
    owner: &ProcessIdentity,
    probe: &impl ProcessProbe,
) -> Result<(), String> {
    match probe.identity(owner.pid) {
        Ok(current) if &current == owner => {
            Err("this home is already bound to a live Codex owner; close that session first".into())
        }
        Ok(_) => Ok(()),
        Err(_) if pid_is_absent(owner.pid) => Ok(()),
        Err(error) => Err(format!("prior native owner lifetime is uncertain: {error}")),
    }
}

fn valid_wake_key(key: &str) -> bool {
    key.split_once(':').is_some_and(|(sequence, revision)| {
        sequence.parse::<u64>().is_ok() && revision.parse::<usize>().is_ok()
    })
}

fn eligible_for_delivery(state: &Path, queue_pending: bool) -> Result<BTreeSet<String>, String> {
    let keys = if queue_pending {
        pending(state)?
    } else {
        BTreeSet::new()
    };
    retirement::partition(state, keys).map(|(eligible, _)| eligible)
}

/// A transport receipt is not a wake disposition. Read without claiming/draining.
fn pending(state: &Path) -> Result<BTreeSet<String>, String> {
    // Claim publishes the inbox item before removing its raw record.
    // Read the raw queue first so a concurrent claim cannot hide both copies.
    let raw = match fs::read_to_string(state.join(".wake-queue")) {
        Ok(raw) => raw,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => String::new(),
        Err(error) => return Err(error.to_string()),
    };
    let items = WakeQueue::new(state)
        .observe_inbox_items()
        .map_err(|error| error.to_string())?;
    let known = items
        .iter()
        .map(|item| item.record.sequence)
        .collect::<BTreeSet<_>>();
    let mut keys = items
        .iter()
        .filter(|item| item.acknowledged_at.is_none())
        .map(|item| {
            format!(
                "{}:{}",
                item.record.sequence,
                item.disposition_history.len()
            )
        })
        .collect::<BTreeSet<_>>();
    for line in raw.lines().filter(|line| !line.is_empty()) {
        let record = WakeRecord::parse(line).map_err(|error| error.to_string())?;
        if !known.contains(&record.sequence) {
            keys.insert(format!("{}:0", record.sequence));
        }
    }
    Ok(keys)
}

// Disposition updates do not acknowledge an event. Keep the submitted group
// until the canonical sequence is settled, across its disposition revisions.
fn receipt_outstanding(receipt: &str, thread: &str, outstanding: &BTreeSet<String>) -> bool {
    let Some((sequence, revision)) = receipt
        .strip_prefix(&format!("{thread}:"))
        .and_then(|key| key.split_once(':'))
    else {
        return false;
    };
    if sequence.parse::<u64>().is_err() || revision.parse::<usize>().is_err() {
        return false;
    }
    outstanding.iter().any(|key| {
        key.split_once(':')
            .is_some_and(|(current, _)| current == sequence)
    })
}

fn queue_supported(target: &Target) -> bool {
    let mut command = Command::new(&target.executable);
    command.args(["queue", "--help"]);
    matches!(run_bounded_command_result(&mut command, Duration::from_secs(3), None, None, true), BoundedCommandResult::Completed { success: true, output } if output.contains("--thread") && output.contains("--message") && (target.socket.is_none() || output.contains("--remote")))
}

fn fail(state: &Path, error: &str) -> Result<(), String> {
    multplx_core::filesystem::atomic_replace(state.join(FAILURE), error.as_bytes(), 0o600)
        .map_err(|error| error.to_string())
}

fn retire(state: &Path, target: &Target, submitted: &Submitted) -> Result<bool, String> {
    if target.socket.is_some() {
        queue::cancel(target, &submitted.submission_id)?;
        return Ok(true);
    }
    let evidence = submitted.evidence.as_ref().ok_or(
        "native submission predates exact transcript evidence; retain the receipt for reconciliation",
    )?;
    rollout::read(state, target)?.consumed(target, evidence)
}

fn notify(state: &Path, target: &Target, queue_pending: bool) -> Result<(), String> {
    if !state.join(SUBMITTED).exists()
        && eligible_for_delivery(state, queue_pending)?.is_empty()
        && (!state.join(RECEIPTS).exists()
            || read_json::<BTreeSet<String>>(&state.join(RECEIPTS))?.is_empty())
    {
        return Ok(());
    }
    let probe = SystemProcessProbe::default();
    let _arm = match DirectoryLock::try_acquire(
        state.join(multplx_backend::codex_managed::ARM_LOCK),
        &probe,
    ) {
        Ok(lock) => lock,
        Err(multplx_core::error::CoreError::LockHeld { .. }) => return Ok(()),
        Err(error) => return Err(error.to_string()),
    };
    if !owner_matches(state, target, &probe) {
        return Ok(());
    }
    let transcript = target
        .socket
        .is_none()
        .then(|| rollout::read(state, target))
        .transpose()?;
    notify_group(
        state,
        target,
        transcript.as_ref(),
        |target, message| {
            let mut command = Command::new(&target.executable);
            command.env("CODEX_HOME", &target.codex_home).args([
                "queue",
                "--thread",
                &target.thread,
                "--message",
                message,
            ]);
            if let Some(socket) = &target.socket {
                let Ok(url) = multplx_backend::codex_managed::unix_url(socket) else {
                    return BoundedCommandResult::SpawnFailed(
                        "invalid managed Codex queue socket".into(),
                    );
                };
                command.arg("--remote").arg(url);
            }
            let result =
                run_bounded_command_result(&mut command, Duration::from_secs(15), None, None, true);
            match result {
                BoundedCommandResult::Completed {
                    success: true,
                    ref output,
                } if queue::submission_id(output, &target.thread).is_none() => {
                    BoundedCommandResult::Completed {
                        success: false,
                        output: "Codex queue returned no exact native submission ID".into(),
                    }
                }
                result => result,
            }
        },
        |target, submitted| retire(state, target, submitted),
    )
}

#[cfg(test)]
fn notify_with(
    state: &Path,
    target: &Target,
    send: impl FnOnce(&Target, &str) -> BoundedCommandResult,
) -> Result<(), String> {
    notify_with_transport(state, target, send, |_, _| {
        Err("fixture has no native cancellation".into())
    })
}

fn read_submitted(state: &Path, target: &Target) -> Result<Option<Submitted>, String> {
    let submission_path = state.join(SUBMITTED);
    let submission_present = match fs::symlink_metadata(&submission_path) {
        Ok(_) => true,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => false,
        Err(error) => return Err(format!("cannot inspect native submission receipt: {error}")),
    };
    if !submission_present {
        return Ok(None);
    }
    let submitted: Submitted = serde_json::from_slice(
        &multplx_core::filesystem::read_bounded_regular(&submission_path, 64 * 1024)
            .map_err(|error| error.to_string())?,
    )
    .map_err(|error| error.to_string())?;
    if !submitted_matches(target, &submitted) {
        return Err("native submission receipt conflicts with exact-session binding".into());
    }
    Ok(Some(submitted))
}

fn submitted_matches(target: &Target, submitted: &Submitted) -> bool {
    submitted.thread == target.thread
        && submitted.codex_home == target.codex_home
        && !submitted.wakes.is_empty()
        && queue::submission_id(
            &format!(
                "Queued message {} for thread {}.",
                submitted.submission_id, submitted.thread
            ),
            &target.thread,
        )
        .is_some()
        && submitted.wakes.iter().all(|key| {
            key.strip_prefix(&format!("{}:", target.thread))
                .is_some_and(valid_wake_key)
        })
}

#[cfg(test)]
fn notify_with_transport(
    state: &Path,
    target: &Target,
    send: impl FnOnce(&Target, &str) -> BoundedCommandResult,
    cancel: impl FnOnce(&Target, &str) -> Result<(), String>,
) -> Result<(), String> {
    notify_group(state, target, None, send, |target, submitted| {
        cancel(target, &submitted.submission_id).map(|()| true)
    })
}

fn notify_group(
    state: &Path,
    target: &Target,
    transcript: Option<&rollout::Transcript>,
    send: impl FnOnce(&Target, &str) -> BoundedCommandResult,
    retire: impl FnOnce(&Target, &Submitted) -> Result<bool, String>,
) -> Result<(), String> {
    let receipts_path = state.join(RECEIPTS);
    let existed = receipts_path.exists();
    let mut receipts: BTreeSet<String> = if existed {
        read_json(&receipts_path)?
    } else {
        BTreeSet::new()
    };
    // Re-read under the arm lock before any delivery or receipt mutation.
    let mut outstanding = eligible_for_delivery(state, true)?;
    let before = receipts.clone();
    receipts.retain(|receipt| receipt_outstanding(receipt, &target.thread, &outstanding));
    if !existed || before != receipts {
        write_json(&receipts_path, &receipts)?;
    }
    let submission_path = state.join(SUBMITTED);
    if let Some(submitted) = read_submitted(state, target)? {
        if submitted
            .wakes
            .iter()
            .any(|receipt| receipt_outstanding(receipt, &target.thread, &outstanding))
        {
            return Ok(());
        }
        target.verify_managed(state)?;
        // A human turn can handle this group while its native input is staged.
        // Keep the exact receipt until native deletion or consumption is proven.
        if !retire(target, &submitted)? {
            return Ok(());
        }
        fs::remove_file(&submission_path).map_err(|error| error.to_string())?;
        outstanding = eligible_for_delivery(state, true)?;
    }
    // One accepted native input can cover everything the receiver drains.
    // New arrivals remain durable and unmarked until this receipt group is
    // acknowledged. Never enqueue one stale future model turn per report.
    if !receipts.is_empty() {
        return Ok(());
    }
    let unseen = outstanding
        .into_iter()
        .filter(|key| !receipts.contains(&format!("{}:{key}", target.thread)))
        .take(MAX_GROUP_WAKES)
        .collect::<Vec<_>>();
    if unseen.is_empty() {
        return Ok(());
    }
    target.verify_managed(state)?;
    let mut body = format!(
        "Durable wake for home {}. Internal sequence:revision keys {} require reconciliation. Run bin/mx-wake-drain.sh and `mx wake list --unfinished` to obtain stable event_id values for `mx wake disposition` and `mx wake ack`; the internal keys are not CLI event IDs. Inspect canonical tasks, then record each durable disposition and acknowledgement. Transport enqueue does not acknowledge handling. When all inputs for unfinished accepted work are available, handling includes its already-authorized follow-up and delivery; continue those steps in this turn, delegating as required by your assignment. End this turn when handling is complete; the Stop hook owns subsequent watcher cycles.",
        state.display(),
        unseen.join(", ")
    );
    if transcript.is_some() {
        body.push_str(&format!(" Native submission proof {}.", rollout::nonce()?));
    }
    let message = multplx_domain::operational_input::construct(
        multplx_domain::operational_input::Kind::Watcher,
        &body,
    )
    .ok_or("cannot construct watcher input")?;
    let evidence = transcript
        .map(|transcript| transcript.start(&message))
        .transpose()?;
    // Write before external enqueue: an interrupted external result is unknown.
    // Never blindly enqueue a duplicate; --retry is an explicit recovery.
    for key in &unseen {
        receipts.insert(format!("{}:{key}", target.thread));
    }
    write_json(&state.join(UNCERTAIN), &unseen)?;
    write_json(&receipts_path, &receipts)?;
    fail(
        state,
        "queue delivery is pending or uncertain; reconcile before explicit retry",
    )?;
    match send(target, &message) {
        BoundedCommandResult::Completed {
            success: true,
            output,
        } => {
            if let Some(submission_id) = queue::submission_id(&output, &target.thread) {
                write_json(
                    &submission_path,
                    &Submitted {
                        thread: target.thread.clone(),
                        codex_home: target.codex_home.clone(),
                        submission_id,
                        wakes: receipts,
                        evidence,
                    },
                )?;
            }
            fs::remove_file(state.join(UNCERTAIN)).map_err(|error| error.to_string())?;
            fs::remove_file(state.join(FAILURE)).map_err(|error| error.to_string())
        }
        result => {
            let error = format!("Codex queue failed or delivery is uncertain: {result:?}");
            fail(state, &error)?;
            Err(error)
        }
    }
}

fn run_bridge(root: &Path, home: &Path, source_root: &Path, state: &Path) -> Result<(), String> {
    let probe = SystemProcessProbe::default();
    let _lock = DirectoryLock::try_acquire(state.join(BRIDGE_LOCK), &probe)
        .map_err(|error| error.to_string())?;
    let target: Target = read_json(&state.join(TARGET))?;
    let identity = probe
        .identity(std::process::id())
        .map_err(|error| error.to_string())?;
    write_json(&state.join(BRIDGE_PROCESS), &identity)?;
    let shutdown = std::sync::Arc::new(std::sync::atomic::AtomicBool::new(false));
    let handlers = [signal_hook::consts::SIGTERM, signal_hook::consts::SIGINT]
        .into_iter()
        .map(|signal| signal_hook::flag::register(signal, shutdown.clone()))
        .collect::<Result<Vec<_>, _>>()
        .map_err(|error| error.to_string())?;
    let mut poll = multplx_core::supervision::SupervisionPoll::new(state);
    let result = (|| {
        while !shutdown.load(std::sync::atomic::Ordering::SeqCst)
            && owner_matches(state, &target, &probe)
            && !state.join(".afk").exists()
        {
            if state.join(FAILURE).exists() || state.join(UNCERTAIN).exists() {
                return Err(REPAIR.into());
            }
            let status = poll.inspect(grace(), SystemTime::now());
            notify(state, &target, status.queue_pending)?;
            // Task completion is committed before its report wake is appended.
            // Keep the exact-session bridge through that no-work window; another
            // Stop callback cannot occur until the later wake reaches the model.
            // An idle home needs no watcher child or model input.
            // Enqueue can block while the receiver settles the final wake.
            // Recheck before spawning a watcher for potentially stale work.
            if !status.needed || !poll.inspect(grace(), SystemTime::now()).needed {
                std::thread::sleep(Duration::from_millis(100));
                continue;
            }
            let child = Command::new(source_root.join("bin/mx-watch.sh"))
                .env("MX_ROOT_OVERRIDE", root)
                .env("MX_HOME", home)
                .env("MX_STATE_OVERRIDE", state)
                .env("MX_WATCH_RELAYED_QUEUE_CONSUMER", "1")
                .stdin(Stdio::null())
                .stdout(Stdio::null())
                .stderr(Stdio::null())
                .process_group(0)
                .spawn()
                .map_err(|error| error.to_string())?;
            let mut child = Watcher(child);
            loop {
                if shutdown.load(std::sync::atomic::Ordering::SeqCst)
                    || !owner_matches(state, &target, &probe)
                    || state.join(".afk").exists()
                {
                    return Ok(());
                }
                let status = poll.inspect(grace(), SystemTime::now());
                if !status.needed {
                    break;
                }
                match child.0.try_wait().map_err(|error| error.to_string())? {
                    Some(status) if status.success() => break,
                    Some(status) => return Err(format!("owned watcher exited {status}")),
                    None => {
                        // Report publication can happen independently of status
                        // scans, including after a watcher already marked the
                        // status endpoint. Queue receipts deduplicate delivery;
                        // observing does not claim or settle the model's wake.
                        notify(state, &target, status.queue_pending)?;
                        std::thread::sleep(Duration::from_millis(100));
                    }
                }
            }
            notify(state, &target, true)?;
            std::thread::sleep(Duration::from_millis(100));
        }
        Ok(())
    })();
    for handler in handlers {
        signal_hook::low_level::unregister(handler);
    }
    if let Err(error) = &result
        && owner_matches(state, &target, &probe)
    {
        if !state.join(UNCERTAIN).exists() {
            // A watcher failure is actionable even after the model ended its
            // turn. Publish once and use the working queue transport to wake it.
            let key = format!("codex-idle-failure-{}-{}", target.thread, identity.pid);
            let message = format!(
                "Codex owned watcher failed; inspect {} and repair before retrying.",
                state.join(FAILURE).display()
            );
            if WakeQueue::new(state)
                .append_once(
                    multplx_core::wake::WakeKind::Check,
                    &key,
                    &message,
                    SystemTime::now(),
                    &probe,
                )
                .is_ok()
            {
                let _ = notify(state, &target, true);
            }
        }
        let _ = fail(state, error);
    }
    result
}

pub(crate) fn entry(
    args: &[std::ffi::OsString],
    payload: &str,
    root: &Path,
    home: &Path,
    source_root: &Path,
) -> i32 {
    if args.iter().any(|value| value == "--help" || value == "-h") {
        println!(
            "Usage: mx-codex-idle.sh [--status|--register|--retry|--retire-submission TOKEN|--end|--run]\n--status is read-only and reports exact-session readiness, queue capability and degraded reasons. Stop hook owns detached exact-thread Codex queue supervision. Manual --retry and --end require CODEX_THREAD_ID matching this live owned session. --retry explicitly permits possible duplicate input after uncertain queue acceptance; durable wakes remain unacknowledged. --retire-submission archives the exact prior receipt after the owner exits and preserves unfinished wakes for explicit reconciliation. The token is reported by --status. --end stops only this thread's owned bridge. --register captures native SessionStart readiness; --register and --run are internal lifecycle handlers, not model supervision commands. Unsupported queue support requires an explicit foreground checkpoint fallback."
        );
        return 0;
    }
    let state = std::env::var_os("MX_STATE_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("state"));
    if args.first().is_some_and(|arg| arg == "--retire-submission") {
        let [_, token] = args else {
            eprintln!("usage: mx-codex-idle.sh --retire-submission TOKEN");
            return 2;
        };
        let Some(token) = token.to_str() else {
            eprintln!("retirement token is not valid text");
            return 2;
        };
        if !multplx_core::primary_scope::matches_offline_codex_recovery(root, &state) {
            eprintln!("Codex retirement requires this home's primary runtime scope");
            return 1;
        }
        return match retirement::retire_offline(&state, token, &SystemProcessProbe::default()) {
            Ok(()) => {
                println!(
                    "Retired the local Codex receipt. Its unfinished wakes remain available for explicit reconciliation."
                );
                0
            }
            Err(error) => {
                eprintln!("{error}");
                1
            }
        };
    }
    if args == [std::ffi::OsString::from("--status")] {
        let active = std::env::var("MX_CODEX_IDLE_CLI").as_deref() == Ok("1");
        let readiness = multplx_domain::session::codex_hook_readiness(&state);
        let ready = readiness.is_ok();
        let probe = SystemProcessProbe::default();
        let target = read_json::<Target>(&state.join(READY)).ok();
        let primary_scope = multplx_core::primary_scope::matches(root, &state);
        let reason = if !active {
            Some(
                "CLI activation absent; direct launches require explicit MX_CODEX_IDLE_CLI=1 opt-in",
            )
        } else if !primary_scope {
            Some(
                "primary scope refused; verify the installed runtime binding and this home's exact live launcher connection before native hook recovery",
            )
        } else if let Err(reason) = readiness {
            Some(reason)
        } else if state.join(UNCERTAIN).exists() {
            Some("queue delivery is uncertain; reconcile before explicit retry")
        } else if state.join(FAILURE).exists() {
            Some(
                "retained delivery or watcher failure; inspect state/.codex-idle-failure before recovery",
            )
        } else if let Some(target) = &target
            && target.socket.is_none()
            && rollout::read(&state, target).is_err()
        {
            Some(
                "native Stop has not verified a same-thread transcript or control socket; use a bounded foreground checkpoint if recovery is needed",
            )
        } else if !target.as_ref().is_some_and(queue_supported) {
            Some(
                "installed queue command lacks --thread and --message support; bounded checkpoint recovery required",
            )
        } else {
            None
        };
        let bridge_live =
            read_json::<ProcessIdentity>(&state.join(BRIDGE_PROCESS)).is_ok_and(|identity| {
                probe
                    .identity(identity.pid)
                    .is_ok_and(|current| current == identity)
            });
        let bound_target = read_json::<Target>(&state.join(TARGET)).ok();
        let bridge_live = bridge_live && target.is_some() && bound_target == target;
        let retirement_candidate = retirement::candidate_status(&state, bound_target.as_ref());
        let delivery_partition =
            pending(&state).and_then(|keys| retirement::partition(&state, keys));
        let retired_unfinished = delivery_partition.as_ref().ok().map(|(_, retired)| retired);
        let outstanding_delivery = target.as_ref().map_or_else(
            || Ok(BTreeSet::new()),
            |target| {
                let receipts = if state.join(RECEIPTS).exists() {
                    read_json::<BTreeSet<String>>(&state.join(RECEIPTS))?
                } else {
                    BTreeSet::new()
                };
                let (outstanding, _) = delivery_partition.as_ref().map_err(Clone::clone)?;
                Ok::<_, String>(
                    receipts
                        .into_iter()
                        .filter(|receipt| receipt_outstanding(receipt, &target.thread, outstanding))
                        .collect::<BTreeSet<_>>(),
                )
            },
        );
        let awaiting_reconciliation = outstanding_delivery
            .as_ref()
            .is_ok_and(|keys| !keys.is_empty());
        let reason = reason.or_else(|| {
            (retirement_candidate.is_err() || outstanding_delivery.is_err())
                .then_some("delivery receipts or durable wakes cannot be read; inspect retained state before recovery")
        });
        let status = multplx_core::supervision::inspect(&state, grace(), SystemTime::now());
        let watcher_fresh = status.watcher_fresh;
        let needed = status.needed;
        let away = state.join(".afk").exists();
        let awaiting_consumption = !awaiting_reconciliation
            && target
                .as_ref()
                .is_some_and(|target| target.socket.is_none() && state.join(SUBMITTED).exists());
        let mode = if away {
            "away"
        } else if reason.is_some() {
            "degraded-checkpoint"
        } else if awaiting_reconciliation {
            "awaiting-wake-reconciliation"
        } else if awaiting_consumption {
            "awaiting-native-consumption"
        } else if !needed && bridge_live {
            "idle-no-work"
        } else if bridge_live && watcher_fresh {
            "healthy-idle"
        } else if bridge_live {
            "starting-or-degraded-watcher"
        } else {
            "ready-for-turn-end"
        };
        let reason = reason
            .or_else(|| awaiting_reconciliation.then_some("one exact-thread native wake was submitted but remains unacknowledged; reconcile its durable wake before another input is submitted; new arrivals remain durable and unmarked"))
            .or_else(|| awaiting_consumption.then_some("canonical wakes were acknowledged; the prior native input still needs exact consumption evidence before another group can be submitted; use a bounded foreground checkpoint if recovery is needed"));
        let retirement = target.as_ref().and_then(|target| {
            if target.socket.is_some() {
                Some("exact-socket-deletion")
            } else if rollout::read(&state, target).is_ok() {
                Some("exact-transcript-consumption")
            } else {
                None
            }
        });
        println!(
            "{}",
            serde_json::json!({"mode":mode,"reason":reason,"needed":needed,"bridge_live":bridge_live,"watcher_fresh":watcher_fresh,"native_hook_ready":ready,"primary_scope":primary_scope,"outstanding_delivery":outstanding_delivery.ok(),"receipt_retirement":retirement,"operator_retirement":retirement_candidate.ok().flatten(),"retired_unfinished":retired_unfinished,"activation":active,"away":away})
        );
        return 0;
    }
    if args == [std::ffi::OsString::from("--run")] {
        return match run_bridge(root, home, source_root, &state) {
            Ok(()) => 0,
            Err(error) => {
                eprintln!("{error}");
                1
            }
        };
    }
    if args.len() > 1
        || args
            .first()
            .is_some_and(|arg| arg != "--retry" && arg != "--end" && arg != "--register")
    {
        eprintln!("invalid Codex idle arguments");
        return 2;
    }
    if std::env::var("MX_CODEX_IDLE_CLI").as_deref() != Ok("1") {
        if !args.is_empty() {
            println!(
                "{}",
                serde_json::json!({"systemMessage":"Codex idle supervision is enabled only for a managed CLI launch or explicit MX_CODEX_IDLE_CLI=1 CLI opt-in; Desktop is unverified."})
            );
        }
        return 0;
    }
    let registering = args.first().is_some_and(|arg| arg == "--register");
    let managed_socket = std::env::var_os(multplx_backend::codex_managed::SOCKET_ENV);
    let stale_lock = fs::read_to_string(state.join(".lock"))
        .ok()
        .and_then(|text| text.trim().parse::<u32>().ok())
        .is_some_and(|pid| pid > 1 && !SystemProcessProbe::default().is_alive(pid));
    if !multplx_core::primary_scope::matches(root, &state)
        || (!registering || state.join(".lock").exists() && !stale_lock)
            && !(registering && managed_socket.is_some())
            && !autoarm_session_owned(&state)
    {
        return 0;
    }
    let mut bound = false;
    let outcome = (|| -> Result<(), String> {
        let document: serde_json::Value = if payload.is_empty() && !args.is_empty() {
            let thread = std::env::var("CODEX_THREAD_ID").map_err(
                |_| "manual recovery requires CODEX_THREAD_ID identifying this Codex session",
            )?;
            serde_json::json!({"session_id": thread})
        } else {
            serde_json::from_str(payload).map_err(|error| error.to_string())?
        };
        let thread = payload_thread(&document)?;
        let probe = SystemProcessProbe::default();
        let pid = if registering {
            hook_owner(&probe)?
        } else {
            fs::read_to_string(state.join(".lock"))
                .map_err(|error| error.to_string())?
                .trim()
                .parse()
                .map_err(|_| "invalid system lock")?
        };
        let codex_home = std::env::var_os("CODEX_HOME")
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")))
            .ok_or("CODEX_HOME is unavailable")?;
        let mut target = Target {
            thread,
            codex_home: fs::canonicalize(codex_home).map_err(|error| error.to_string())?,
            executable: if let Some(path) = std::env::var_os("MX_REAL_CODEX").map(PathBuf::from) {
                if !path.is_absolute() {
                    return Err("MX_REAL_CODEX is not an absolute executable path".into());
                }
                fs::canonicalize(path).map_err(|error| error.to_string())?
            } else {
                if std::env::var_os("MX_SHIM_DIR").is_some() {
                    return Err(
                        "MX_REAL_CODEX is missing while primary harness shims are active".into(),
                    );
                }
                program_path("codex")
                    .and_then(|path| fs::canonicalize(path).ok())
                    .ok_or("Codex executable is unavailable")?
            },
            owner: probe.identity(pid).map_err(|error| error.to_string())?,
            socket: None,
            cwd: None,
        };
        if let Some(socket) = &managed_socket {
            let route = multplx_backend::codex_managed::read_route(&state)?;
            target.socket = Some(PathBuf::from(socket));
            target.cwd = Some(route.cwd);
            target.verify_managed(&state)?;
        }
        let _arm = DirectoryLock::acquire_wait(
            state.join(multplx_backend::codex_managed::ARM_LOCK),
            &probe,
            Duration::from_secs(2),
        )
        .map_err(|error| error.to_string())?;
        if registering {
            if let Ok(old) = read_json::<Target>(&state.join(READY))
                && old != target
                && probe
                    .identity(old.owner.pid)
                    .is_ok_and(|owner| owner == old.owner)
            {
                return Err("this home already registered another live Codex thread".into());
            }
            write_json(&state.join(READY), &target)?;
            return Ok(());
        }
        bind(&state, &target, &probe)?;
        bound = true;
        if !args.first().is_some_and(|arg| arg == "--end")
            && (!multplx_domain::session::codex_hook_ready_for_thread(&state, &target.thread)
                || !read_json::<Target>(&state.join(READY)).is_ok_and(|ready| ready == target))
        {
            return Err("Codex SessionStart hook readiness is missing for this exact thread and owner. Enable hooks and review native trust for the owned Multplx hooks, then restart this CLI session. Until ready, use bin/mx-watch-checkpoint.sh --seconds 180.".into());
        }
        if args.is_empty()
            && let Ok(identity) = read_json::<ProcessIdentity>(&state.join(BRIDGE_PROCESS))
            && probe
                .identity(identity.pid)
                .is_ok_and(|current| current == identity)
        {
            return Ok(());
        }
        if args.first().is_some_and(|arg| arg == "--end") {
            if let Ok(identity) = read_json::<ProcessIdentity>(&state.join(BRIDGE_PROCESS)) {
                let mut terminator = SystemProcessTerminator::default();
                if !probe
                    .identity(identity.pid)
                    .is_ok_and(|current| current == identity)
                {
                    return Ok(());
                }
                terminator
                    .terminate(&identity)
                    .map_err(|error| error.to_string())?;
                if !terminator.wait_gone(&identity, Duration::from_secs(2)) {
                    return Err("bridge did not stop within two seconds".into());
                }
            }
            return Ok(());
        }
        if target.socket.is_none()
            && let Err(reason) = rollout::establish(&state, &target, &document)
        {
            // A later verified native Stop can establish the route.
            bound = false;
            return Err(reason);
        }
        if args.first().is_some_and(|arg| arg == "--retry") {
            let _ = fs::remove_file(state.join(FAILURE));
            if state.join(UNCERTAIN).exists() {
                let uncertain: Vec<String> = read_json(&state.join(UNCERTAIN))?;
                let mut receipts: BTreeSet<String> = read_json(&state.join(RECEIPTS))?;
                for key in uncertain {
                    receipts.remove(&format!("{}:{key}", target.thread));
                }
                write_json(&state.join(RECEIPTS), &receipts)?;
                fs::remove_file(state.join(UNCERTAIN)).map_err(|error| error.to_string())?;
            }
        }
        if state.join(FAILURE).exists() || state.join(UNCERTAIN).exists() {
            return Err(format!(
                "{}: {REPAIR}",
                fs::read_to_string(state.join(FAILURE)).unwrap_or_default()
            ));
        }
        if state.join(".afk").exists() {
            return Ok(());
        }
        if !queue_supported(&target) {
            return Err(format!(
                "installed Codex CLI does not support queue --thread --message. {REPAIR}"
            ));
        }
        if let Ok(identity) = read_json::<ProcessIdentity>(&state.join(BRIDGE_PROCESS))
            && probe
                .identity(identity.pid)
                .is_ok_and(|current| current == identity)
        {
            return Ok(());
        }
        let mut child = Command::new(std::env::current_exe().map_err(|error| error.to_string())?)
            .args(["supervision", "mx-codex-idle.sh", "--run"])
            .env("MX_ROOT_OVERRIDE", root)
            .env("MX_HOME", home)
            .env("MX_STATE_OVERRIDE", &state)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .process_group(0)
            .spawn()
            .map_err(|error| error.to_string())?;
        let deadline = std::time::Instant::now() + Duration::from_secs(2);
        while std::time::Instant::now() < deadline {
            if let Ok(identity) = read_json::<ProcessIdentity>(&state.join(BRIDGE_PROCESS))
                && identity.pid == child.id()
                && probe
                    .identity(identity.pid)
                    .is_ok_and(|current| current == identity)
            {
                return Ok(());
            }
            if let Some(status) = child.try_wait().map_err(|error| error.to_string())? {
                return if status.success() {
                    Ok(())
                } else {
                    Err(format!("Codex idle bridge failed to start: {status}"))
                };
            }
            std::thread::sleep(Duration::from_millis(20));
        }
        terminate_group(&mut child);
        Err("Codex idle bridge did not publish readiness within two seconds".into())
    })();
    match outcome {
        Ok(()) => {
            println!("{{}}");
            0
        }
        Err(error) => {
            if bound || registering && managed_socket.is_some() {
                let _ = fail(&state, &error);
            }
            println!("{}", serde_json::json!({"systemMessage":error}));
            0
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use multplx_core::wake::{WakeDisposition, WakeDispositionKind, WakeKind};

    const THREAD: &str = "123e4567-e89b-12d3-a456-426614174000";

    pub(super) fn target(path: &Path) -> Target {
        Target {
            thread: THREAD.into(),
            codex_home: path.into(),
            executable: "/bin/false".into(),
            owner: SystemProcessProbe::default()
                .identity(std::process::id())
                .unwrap(),
            socket: None,
            cwd: None,
        }
    }

    #[test]
    fn hook_owner_skips_interpreter_payloads_and_other_providers() {
        use multplx_core::process::AncestryRow;
        struct Probe {
            args: &'static str,
        }
        impl ProcessProbe for Probe {
            fn is_alive(&self, _: u32) -> bool {
                true
            }
            fn identity(&self, pid: u32) -> multplx_core::error::Result<ProcessIdentity> {
                Ok(ProcessIdentity {
                    pid,
                    marker: "fixture".into(),
                })
            }
            fn ancestry_row(&self, pid: u32) -> multplx_core::error::Result<AncestryRow> {
                Ok(if pid == 2 {
                    AncestryRow {
                        parent_pid: 3,
                        command: "python3".into(),
                        arguments: self.args.into(),
                    }
                } else {
                    AncestryRow {
                        parent_pid: 1,
                        command: "codex".into(),
                        arguments: "codex app-server".into(),
                    }
                })
            }
        }
        for args in [
            "python3 /tmp/mx-codex-fixture/handle.py",
            "python3 handle.py /tmp/codex",
            "python3 -X codex handle.py",
            "python3 /tmp/claude.py",
        ] {
            assert_eq!(hook_owner_from(2, &Probe { args }).unwrap(), 3, "{args}");
        }
        assert_eq!(
            hook_owner_from(
                2,
                &Probe {
                    args: "python3 /tmp/codex.py"
                }
            )
            .unwrap(),
            2
        );
    }

    fn queued() -> BoundedCommandResult {
        BoundedCommandResult::Completed {
            success: true,
            output: "queued".into(),
        }
    }

    fn accepted(target: &Target, id: &str) -> BoundedCommandResult {
        BoundedCommandResult::Completed {
            success: true,
            output: format!("Queued message {id} for thread {}.\n", target.thread),
        }
    }

    #[test]
    fn exact_native_submission_is_cancelled_after_ack_and_before_next_group() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let target = target(state);
        let probe = SystemProcessProbe::default();
        let queue = WakeQueue::new(state);
        let id = "123e4567-e89b-12d3-a456-426614174001";
        for key in ["first", "second"] {
            queue
                .append(WakeKind::Signal, key, key, SystemTime::now(), &probe)
                .unwrap();
        }
        notify_with_transport(
            state,
            &target,
            |target, text| {
                assert!(text.contains("Internal sequence:revision keys 1:0, 2:0"));
                assert!(text.contains("`mx wake list --unfinished`"));
                assert!(text.contains("stable event_id"));
                accepted(target, id)
            },
            |_, _| panic!("no previous group"),
        )
        .unwrap();
        let recovered: Submitted = read_json(&state.join(SUBMITTED)).unwrap();
        assert_eq!(recovered.submission_id, id);
        let claims = queue
            .claim_available(&target.owner, SystemTime::now(), 64, &probe)
            .unwrap();
        acknowledge(&queue, &target, &claims[0]);
        queue
            .append(WakeKind::Signal, "new", "new", SystemTime::now(), &probe)
            .unwrap();
        notify_with_transport(
            state,
            &target,
            |_, _| panic!("partial acknowledgement"),
            |_, _| panic!("partial acknowledgement cannot cancel"),
        )
        .unwrap();
        acknowledge(&queue, &target, &claims[1]);
        let error = notify_with_transport(
            state,
            &target,
            |_, _| panic!("failed cancellation gates next input"),
            |_, actual| {
                assert_eq!(actual, id);
                Err("disconnected native proxy".into())
            },
        )
        .unwrap_err();
        assert!(error.contains("disconnected"));
        assert!(state.join(SUBMITTED).exists());
        assert_eq!(pending(state).unwrap(), BTreeSet::from(["3:0".into()]));
        let cancelled = std::cell::Cell::new(false);
        notify_with_transport(
            state,
            &target,
            |_, text| {
                assert!(cancelled.get(), "new group preceded cancellation receipt");
                assert!(text.contains("keys 3:0 require"));
                queued()
            },
            |actual_target, actual| {
                assert_eq!(actual_target.thread, target.thread);
                assert_eq!(actual, id);
                cancelled.set(true);
                Ok(())
            },
        )
        .unwrap();
        assert!(!state.join(SUBMITTED).exists());
        assert_eq!(queue.observe_unfinished_count().unwrap(), 1);
    }

    #[test]
    fn acknowledgement_during_enqueue_retains_id_for_cancellation_without_fabricating_ack() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let target = target(state);
        let probe = SystemProcessProbe::default();
        let queue = WakeQueue::new(state);
        queue
            .append(
                WakeKind::Signal,
                "first",
                "report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with_transport(
            state,
            &target,
            |actual, _| {
                let items = queue
                    .claim_available(&target.owner, SystemTime::now(), 64, &probe)
                    .unwrap();
                acknowledge(&queue, &target, &items[0]);
                accepted(actual, "123e4567-e89b-12d3-a456-426614174001")
            },
            |_, _| panic!("no previous input"),
        )
        .unwrap();
        let recovered: Target =
            serde_json::from_value(serde_json::to_value(&target).unwrap()).unwrap();
        notify_with_transport(
            state,
            &recovered,
            |_, _| panic!("no unfinished input"),
            |_, _| Ok(()),
        )
        .unwrap();
        assert_eq!(queue.observe_unfinished_count().unwrap(), 0);
        assert!(!state.join(SUBMITTED).exists());
        // A successful external send followed by a local persistence failure
        // stays ambiguous, rather than clearing the pre-send journal.
        queue
            .append(
                WakeKind::Signal,
                "second",
                "report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        assert!(
            notify_with_transport(
                state,
                &target,
                |actual, _| {
                    fs::create_dir(state.join(SUBMITTED)).unwrap();
                    accepted(actual, "123e4567-e89b-12d3-a456-426614174001")
                },
                |_, _| Ok(())
            )
            .is_err()
        );
        assert!(state.join(UNCERTAIN).exists());
        assert!(state.join(FAILURE).exists());
        assert_eq!(pending(state).unwrap().len(), 1);
    }

    #[test]
    fn malformed_or_foreign_native_receipts_cannot_authorize_cancellation_or_submission() {
        for mode in [
            "thread",
            "home",
            "uuid",
            "key",
            "empty",
            "malformed",
            "oversized",
            "symlink",
            "dangling",
        ] {
            let temp = tempfile::tempdir().unwrap();
            let state = temp.path();
            let target = target(state);
            let path = state.join(SUBMITTED);
            let mut receipt = serde_json::json!({"thread":target.thread,"codex_home":target.codex_home,"submission_id":"123e4567-e89b-12d3-a456-426614174001","wakes":[format!("{}:1:0",target.thread)]});
            match mode {
                "thread" => receipt["thread"] = serde_json::json!("other"),
                "home" => receipt["codex_home"] = serde_json::json!("/foreign"),
                "uuid" => receipt["submission_id"] = serde_json::json!("invalid"),
                "key" => receipt["wakes"] = serde_json::json!(["foreign:1:0"]),
                "empty" => receipt["wakes"] = serde_json::json!([]),
                _ => {}
            }
            let bytes = match mode {
                "malformed" => b"broken".to_vec(),
                "oversized" => vec![b'x'; 64 * 1024 + 1],
                _ => serde_json::to_vec(&receipt).unwrap(),
            };
            if matches!(mode, "symlink" | "dangling") {
                let foreign = state.join("foreign.json");
                if mode == "symlink" {
                    fs::write(&foreign, &bytes).unwrap();
                }
                std::os::unix::fs::symlink(foreign, &path).unwrap();
            } else {
                fs::write(&path, &bytes).unwrap();
            }
            assert!(
                notify_with_transport(
                    state,
                    &target,
                    |_, _| panic!("foreign receipt cannot send"),
                    |_, _| panic!("foreign receipt cannot cancel")
                )
                .is_err(),
                "{mode}"
            );
            assert!(
                fs::symlink_metadata(&path).is_ok(),
                "receipt lost for {mode}"
            );
        }
    }

    fn acknowledge(queue: &WakeQueue, target: &Target, item: &multplx_core::wake::WakeInboxItem) {
        let probe = SystemProcessProbe::default();
        queue
            .record_disposition(
                &item.event_id,
                &target.owner,
                WakeDisposition {
                    kind: WakeDispositionKind::Handled,
                    detail: "handled canonical event".into(),
                    recorded_at: 1,
                    condition: None,
                    resume_trigger: None,
                    recheck_after_epoch: None,
                    follow_up_id: None,
                },
                &probe,
            )
            .unwrap();
        queue
            .acknowledge(&item.event_id, &target.owner, SystemTime::now(), &probe)
            .unwrap();
    }

    #[test]
    fn burst_coalescing_waits_for_full_group_and_preserves_new_arrivals_across_restart() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let probe = SystemProcessProbe::default();
        let target = target(state);
        let queue = WakeQueue::new(state);
        for key in ["first", "second"] {
            queue
                .append(WakeKind::Signal, key, "report", SystemTime::now(), &probe)
                .unwrap();
        }
        notify_with(state, &target, |_, input| {
            assert!(input.contains("1:0, 2:0"));
            queued()
        })
        .unwrap();
        queue
            .append(
                WakeKind::Signal,
                "new",
                "later report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with(state, &target, |_, _| {
            panic!("one input already covers receiver reconciliation")
        })
        .unwrap();
        let mut items = queue
            .claim_available(&target.owner, SystemTime::now(), 10, &probe)
            .unwrap();
        acknowledge(&queue, &target, &items.remove(0));
        notify_with(state, &target, |_, _| {
            panic!("partial acknowledgement cannot release group")
        })
        .unwrap();
        write_json(&state.join(TARGET), &target).unwrap();
        let recovered: Target = read_json(&state.join(TARGET)).unwrap();
        notify_with(state, &recovered, |_, _| {
            panic!("restart cannot submit a duplicate")
        })
        .unwrap();
        assert_eq!(
            read_json::<BTreeSet<String>>(&state.join(RECEIPTS)).unwrap(),
            BTreeSet::from([format!("{}:2:0", target.thread)])
        );
        let last_group_item = items.remove(0);
        queue
            .record_disposition(
                &last_group_item.event_id,
                &target.owner,
                WakeDisposition {
                    kind: WakeDispositionKind::Handled,
                    detail: "handled but not yet acknowledged".into(),
                    recorded_at: 1,
                    condition: None,
                    resume_trigger: None,
                    recheck_after_epoch: None,
                    follow_up_id: None,
                },
                &probe,
            )
            .unwrap();
        notify_with(state, &recovered, |_, _| {
            panic!("a disposition revision is not acknowledgement")
        })
        .unwrap();
        assert_eq!(
            read_json::<BTreeSet<String>>(&state.join(RECEIPTS)).unwrap(),
            BTreeSet::from([format!("{}:2:0", target.thread)])
        );
        queue
            .acknowledge(
                &last_group_item.event_id,
                &target.owner,
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with(state, &recovered, |_, input| {
            assert!(input.contains("Internal sequence:revision keys 3:0 require"));
            queued()
        })
        .unwrap();
        assert_eq!(pending(state).unwrap(), BTreeSet::from(["3:0".into()]));
        // Later work handled in the same turn needs no already-stale input.
        queue
            .append(
                WakeKind::Signal,
                "fourth",
                "same turn",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        acknowledge(&queue, &target, &items.remove(0));
        let later = queue
            .claim_available(&target.owner, SystemTime::now(), 10, &probe)
            .unwrap();
        for item in later {
            acknowledge(&queue, &target, &item);
        }
        notify_with(state, &recovered, |_, _| {
            panic!("all canonical work already handled")
        })
        .unwrap();
        assert!(pending(state).unwrap().is_empty());
    }

    #[test]
    fn acknowledgement_during_enqueue_does_not_starve_arrivals_while_receiver_is_busy() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let probe = SystemProcessProbe::default();
        let target = target(state);
        let queue = WakeQueue::new(state);
        queue
            .append(
                WakeKind::Signal,
                "first",
                "report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        for sequence in 1..=3 {
            notify_with(state, &target, |_, input| {
                assert!(input.contains(&format!(
                    "Internal sequence:revision keys {sequence}:0 require"
                )));
                let items = queue
                    .claim_available(&target.owner, SystemTime::now(), 10, &probe)
                    .unwrap();
                assert_eq!(items.len(), 1);
                acknowledge(&queue, &target, &items[0]);
                if sequence < 3 {
                    queue
                        .append(
                            WakeKind::Signal,
                            &format!("arrival-{sequence}"),
                            "new report",
                            SystemTime::now(),
                            &probe,
                        )
                        .unwrap();
                }
                queued()
            })
            .unwrap();
        }
        notify_with(state, &target, |_, _| panic!("no future work")).unwrap();
        assert!(pending(state).unwrap().is_empty());
        assert!(!state.join(UNCERTAIN).exists());
    }

    #[test]
    fn independent_threads_and_uncertain_groups_keep_unsubmitted_arrivals_durable() {
        let left = tempfile::tempdir().unwrap();
        let right = tempfile::tempdir().unwrap();
        let probe = SystemProcessProbe::default();
        let left_target = target(left.path());
        let mut right_target = target(right.path());
        right_target.thread = "123e4567-e89b-12d3-a456-426614174001".into();
        let left_queue = WakeQueue::new(left.path());
        let right_queue = WakeQueue::new(right.path());
        left_queue
            .append(
                WakeKind::Signal,
                "left",
                "report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with(left.path(), &left_target, |_, _| {
            BoundedCommandResult::TimedOut
        })
        .unwrap_err();
        left_queue
            .append(
                WakeKind::Signal,
                "left-new",
                "new report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with(left.path(), &left_target, |_, _| {
            panic!("uncertain transport must never retry blindly")
        })
        .unwrap();
        assert_eq!(pending(left.path()).unwrap().len(), 2);
        assert_eq!(
            read_json::<Vec<String>>(&left.path().join(UNCERTAIN)).unwrap(),
            vec!["1:0"]
        );
        assert_eq!(
            read_json::<BTreeSet<String>>(&left.path().join(RECEIPTS)).unwrap(),
            BTreeSet::from([format!("{}:1:0", left_target.thread)])
        );
        right_queue
            .append(
                WakeKind::Signal,
                "right",
                "report",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        notify_with(right.path(), &right_target, |actual, _| {
            assert_eq!(actual.thread, right_target.thread);
            queued()
        })
        .unwrap();
        assert!(left.path().join(FAILURE).exists());
        assert!(!right.path().join(FAILURE).exists());
    }

    #[test]
    fn quiet_notification_observation_does_not_rewrite_receipts() {
        use std::os::unix::fs::MetadataExt;
        let temp = tempfile::tempdir().unwrap();
        let target = target(temp.path());
        let call = || notify_with(temp.path(), &target, |_, _| panic!("quiet transport send"));
        call().unwrap();
        let path = temp.path().join(RECEIPTS);
        let before = fs::metadata(&path).unwrap();
        for _ in 0..4 {
            call().unwrap();
        }
        let after = fs::metadata(path).unwrap();
        assert_eq!(before.ino(), after.ino());
        assert_eq!(before.modified().unwrap(), after.modified().unwrap());
    }

    #[test]
    fn exact_thread_binding_refuses_retarget_and_pid_reuse() {
        let temp = tempfile::tempdir().unwrap();
        let probe = SystemProcessProbe::default();
        let original = target(temp.path());
        fs::write(temp.path().join(".lock"), original.owner.pid.to_string()).unwrap();
        assert!(owner_matches(temp.path(), &original, &probe));
        bind(temp.path(), &original, &probe).unwrap();
        bind(temp.path(), &original, &probe).unwrap();
        let mut other = original.clone();
        other.thread = "123e4567-e89b-12d3-a456-426614174001".into();
        assert!(bind(temp.path(), &other, &probe).is_err());
        other = original.clone();
        other.codex_home = temp.path().join("other");
        assert!(bind(temp.path(), &other, &probe).is_err());
        other = original.clone();
        other.owner.marker = "old lifetime".into();
        assert!(!owner_matches(temp.path(), &other, &probe));
        write_json(&temp.path().join(TARGET), &other).unwrap();
        bind(temp.path(), &original, &probe).unwrap();
        fs::write(temp.path().join(".lock"), "wrong").unwrap();
        assert!(!owner_matches(temp.path(), &original, &probe));
        fs::remove_file(temp.path().join(".lock")).unwrap();
        assert!(!owner_matches(temp.path(), &original, &probe));
        fs::write(temp.path().join(TARGET), "broken").unwrap();
        assert!(bind(temp.path(), &original, &probe).is_err());
        assert!(read_json::<Target>(&temp.path().join("absent")).is_err());
        assert!(write_json(&temp.path().join("missing/record"), &original).is_err());
    }

    #[test]
    fn dead_owner_replacement_reconciles_only_prior_submission_before_binding() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let probe = SystemProcessProbe::default();
        let current = target(state);
        let mut old = current.clone();
        old.thread = "123e4567-e89b-12d3-a456-426614174001".into();
        old.owner.marker = "confirmed prior lifetime".into();
        write_json(&state.join(TARGET), &old).unwrap();
        let receipt = Submitted {
            thread: old.thread.clone(),
            codex_home: old.codex_home.clone(),
            submission_id: "123e4567-e89b-12d3-a456-426614174002".into(),
            wakes: BTreeSet::from([format!("{}:1:0", old.thread)]),
            evidence: None,
        };
        write_json(&state.join(SUBMITTED), &receipt).unwrap();
        write_json(&state.join(RECEIPTS), &receipt.wakes).unwrap();
        let mut live = old.clone();
        live.owner = current.owner.clone();
        write_json(&state.join(TARGET), &live).unwrap();
        assert!(
            bind_with_cancel(state, &current, &probe, |_, _| panic!(
                "live prior owner cannot be cancelled"
            ))
            .is_err()
        );
        assert_eq!(read_json::<Target>(&state.join(TARGET)).unwrap(), live);
        write_json(&state.join(TARGET), &old).unwrap();
        let queue = WakeQueue::new(state);
        queue
            .append(
                WakeKind::Signal,
                "unfinished",
                "still needs a receiver",
                SystemTime::now(),
                &probe,
            )
            .unwrap();
        queue
            .claim_available(&current.owner, SystemTime::now(), 64, &probe)
            .unwrap();
        let cancelled = std::cell::Cell::new(false);
        bind_with_cancel(state, &current, &probe, |prior, id| {
            assert_eq!(prior, &old);
            assert_eq!(id.submission_id, receipt.submission_id);
            assert_eq!(
                read_json::<Target>(&state.join(TARGET)).unwrap(),
                old,
                "binding changed before external reconciliation"
            );
            cancelled.set(true);
            Err("native cancellation not yet confirmed".into())
        })
        .unwrap_err();
        assert!(cancelled.get());
        assert_eq!(read_json::<Target>(&state.join(TARGET)).unwrap(), old);
        assert!(state.join(SUBMITTED).exists());
        // Retry is idempotent even if the old native item was already started
        // or deletion committed before a crash. The canonical wake stays live.
        bind_with_cancel(state, &current, &probe, |prior, id| {
            assert_eq!(prior, &old);
            assert_eq!(id.submission_id, receipt.submission_id);
            Ok(())
        })
        .unwrap();
        assert_eq!(read_json::<Target>(&state.join(TARGET)).unwrap(), current);
        assert!(!state.join(SUBMITTED).exists());
        assert_eq!(pending(state).unwrap(), BTreeSet::from(["1:0".into()]));
        notify_with(state, &current, |actual, _| {
            assert_eq!(actual, &current);
            queued()
        })
        .unwrap();
        assert_eq!(queue.observe_unfinished_count().unwrap(), 1);
        assert_eq!(pending(state).unwrap(), BTreeSet::from(["1:0".into()]));
        assert_eq!(
            read_json::<BTreeSet<String>>(&state.join(RECEIPTS)).unwrap(),
            BTreeSet::from([format!("{}:1:0", current.thread)])
        );
    }

    #[test]
    fn replacement_does_not_treat_failed_identity_observation_as_process_death() {
        struct Uncertain;
        impl ProcessProbe for Uncertain {
            fn is_alive(&self, _: u32) -> bool {
                true
            }
            fn identity(&self, _: u32) -> multplx_core::error::Result<ProcessIdentity> {
                Err(multplx_core::error::CoreError::Command {
                    command: "ps".into(),
                    reason: "fixture observation denied".into(),
                })
            }
            fn ancestry_row(
                &self,
                _: u32,
            ) -> multplx_core::error::Result<multplx_core::process::AncestryRow> {
                unreachable!()
            }
        }
        for uncertain in [true, false] {
            let temp = tempfile::tempdir().unwrap();
            let state = temp.path();
            let current = target(state);
            let mut old = current.clone();
            old.thread = "123e4567-e89b-12d3-a456-426614174001".into();
            if !uncertain {
                // A spawned PID can precede exec's stable /proc command line.
                // Keep the shell alive after its readiness handshake so this
                // fixture observes a known process before testing its death.
                let mut process = Command::new("/bin/sh")
                    .args(["-c", "printf ready; read ignored"])
                    .stdin(std::process::Stdio::piped())
                    .stdout(std::process::Stdio::piped())
                    .spawn()
                    .unwrap();
                let mut ready = [0; 5];
                std::io::Read::read_exact(process.stdout.as_mut().unwrap(), &mut ready).unwrap();
                assert_eq!(&ready, b"ready");
                old.owner = SystemProcessProbe::default()
                    .identity(process.id())
                    .unwrap();
                process.kill().unwrap();
                process.wait().unwrap();
            }
            write_json(&state.join(TARGET), &old).unwrap();
            let receipt = Submitted {
                thread: old.thread.clone(),
                codex_home: old.codex_home.clone(),
                submission_id: "123e4567-e89b-12d3-a456-426614174002".into(),
                wakes: BTreeSet::from([format!("{}:1:0", old.thread)]),
                evidence: None,
            };
            write_json(&state.join(SUBMITTED), &receipt).unwrap();
            if uncertain {
                assert!(
                    bind_with_cancel(state, &current, &Uncertain, |_, _| panic!(
                        "uncertain live owner cannot authorize native deletion"
                    ))
                    .is_err()
                );
                assert_eq!(read_json::<Target>(&state.join(TARGET)).unwrap(), old);
                assert!(state.join(SUBMITTED).exists());
            } else {
                bind_with_cancel(
                    state,
                    &current,
                    &SystemProcessProbe::default(),
                    |prior, _| {
                        assert_eq!(prior, &old);
                        Ok(())
                    },
                )
                .unwrap();
                assert_eq!(read_json::<Target>(&state.join(TARGET)).unwrap(), current);
                assert!(!state.join(SUBMITTED).exists());
            }
        }
    }

    #[test]
    fn stop_payload_requires_uuid_without_alias_or_shell_text() {
        assert_eq!(
            payload_thread(&serde_json::json!({"session_id": THREAD})).unwrap(),
            THREAD
        );
        for value in [
            serde_json::json!({}),
            serde_json::json!({"session_id": "name"}),
            serde_json::json!({"session_id": "123e4567-e89b-12d3-a456-42661417400z"}),
            serde_json::json!({"session_id": "123e4567_e89b-12d3-a456-426614174000"}),
        ] {
            assert!(payload_thread(&value).is_err());
        }
    }

    #[test]
    fn receipts_preserve_durable_wakes_dedupe_and_prune_only_handled() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let probe = SystemProcessProbe::default();
        let target = target(state);
        let queue = WakeQueue::new(state);
        assert!(pending(state).unwrap().is_empty());
        let record = queue
            .append(WakeKind::Signal, "child", "done", SystemTime::now(), &probe)
            .unwrap();
        notify_with(state, &target, |_, input| {
            assert!(input.starts_with(multplx_domain::operational_input::PREFIX));
            assert!(input.contains(&format!("{}:0", record.sequence)));
            BoundedCommandResult::Completed {
                success: true,
                output: "queued".into(),
            }
        })
        .unwrap();
        assert!(state.join(".wake-queue").exists());
        assert!(!state.join(FAILURE).exists());
        assert!(!state.join(UNCERTAIN).exists());
        notify_with(state, &target, |_, _| panic!("duplicate transport enqueue")).unwrap();
        let item = queue
            .claim_available(&target.owner, SystemTime::now(), 10, &probe)
            .unwrap()
            .remove(0);
        notify_with(state, &target, |_, _| panic!("claim is not a new wake")).unwrap();
        queue
            .record_disposition(
                &item.event_id,
                &target.owner,
                WakeDisposition {
                    kind: WakeDispositionKind::Handled,
                    detail: "checked canonical task".into(),
                    recorded_at: 1,
                    condition: None,
                    resume_trigger: None,
                    recheck_after_epoch: None,
                    follow_up_id: None,
                },
                &probe,
            )
            .unwrap();
        assert!(!pending(state).unwrap().is_empty());
        queue
            .acknowledge(&item.event_id, &target.owner, SystemTime::now(), &probe)
            .unwrap();
        notify_with(state, &target, |_, _| panic!("acknowledged wake")).unwrap();
        assert!(
            read_json::<BTreeSet<String>>(&state.join(RECEIPTS))
                .unwrap()
                .is_empty()
        );
        for kind in [WakeKind::Check, WakeKind::Heartbeat] {
            queue
                .append(kind, "poller", "actionable", SystemTime::now(), &probe)
                .unwrap();
        }
        assert_eq!(pending(state).unwrap().len(), 2);
        notify_with(state, &target, |_, _| BoundedCommandResult::TimedOut).unwrap_err();
        assert!(state.join(FAILURE).exists());
        assert_eq!(pending(state).unwrap().len(), 2);
        assert_eq!(
            read_json::<Vec<String>>(&state.join(UNCERTAIN))
                .unwrap()
                .len(),
            2
        );
        notify_with(state, &target, |_, _| {
            panic!("ambiguous send must not blindly retry")
        })
        .unwrap();
        fs::write(state.join(".wake-queue"), "invalid").unwrap();
        assert!(pending(state).is_err());
        fs::remove_file(state.join(".wake-queue")).unwrap();
        fs::create_dir(state.join(".wake-queue")).unwrap();
        assert!(pending(state).is_err());
        fs::write(state.join(RECEIPTS), "broken").unwrap();
        assert!(notify_with(state, &target, |_, _| panic!()).is_err());
    }

    #[test]
    fn bridge_releases_owned_lock_on_bad_binding_or_away_home() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        assert!(run_bridge(state, state, state, state).is_err());
        let original = target(state);
        write_json(&state.join(TARGET), &original).unwrap();
        fs::write(state.join(".lock"), original.owner.pid.to_string()).unwrap();
        fs::write(state.join(".afk"), "away").unwrap();
        run_bridge(state, state, state, state).unwrap();
        fs::remove_file(state.join(".afk")).unwrap();
        assert!(state.join(BRIDGE_PROCESS).exists());
        assert!(!state.join(BRIDGE_LOCK).exists());
        fs::write(
            state.join(".wake-queue"),
            WakeRecord::new(1, 1, WakeKind::Check, "test", "check").render(),
        )
        .unwrap();
        fail(state, "retained failure").unwrap();
        assert!(run_bridge(state, state, state, state).is_err());
        assert!(!state.join(BRIDGE_LOCK).exists());
        assert_eq!(entry(&["--help".into()], "", state, state, state), 0);
        assert_eq!(entry(&["--bad".into()], "", state, state, state), 2);
        assert_eq!(entry(&[], "", state, state, state), 0);
    }
}
