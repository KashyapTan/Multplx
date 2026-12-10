//! Parent-owned daemon reply expectations.

use std::env;
use std::fs;
use std::io::Read;
use std::os::unix::fs::{MetadataExt, PermissionsExt};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use regex::Regex;
use sha2::{Digest, Sha256};

use crate::operational_input::FROM_PARENT_MARK;

pub const SCHEMA: &str = "mx-pending-reply.v2";

/// Optional current identity binding for a reply expectation.
#[derive(Clone, Debug, Default)]
pub struct ReplyBinding<'a> {
    pub message_id: Option<&'a str>,
    pub parent_task_id: Option<&'a str>,
    pub recipient_task_id: Option<&'a str>,
    pub recipient_home: Option<&'a Path>,
    pub attempt_id: Option<&'a str>,
    pub attempt_generation: Option<u64>,
    pub brief_revision: Option<u64>,
}

fn now() -> u64 {
    env::var("MX_PENDING_REPLY_NOW")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or_else(|| {
            SystemTime::now()
                .duration_since(UNIX_EPOCH)
                .unwrap_or_default()
                .as_secs()
        })
}

fn grace() -> u64 {
    env::var("MX_PENDING_REPLY_GRACE_SECS")
        .ok()
        .and_then(|value| value.parse().ok())
        .unwrap_or(120)
}

#[must_use]
pub fn directory(state: &Path) -> PathBuf {
    env::var_os("MX_PENDING_REPLY_DIR_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| state.join("pending-replies"))
}

#[must_use]
pub fn path(state: &Path, correlation: &str) -> PathBuf {
    directory(state).join(correlation)
}

pub(super) fn new_id() -> String {
    let mut random = [0_u8; 8];
    if fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut random))
        .is_ok()
    {
        return random.iter().map(|byte| format!("{byte:02x}")).collect();
    }
    fallback_id()
}

fn fallback_id() -> String {
    let mut hash = Sha256::new();
    hash.update(std::process::id().to_le_bytes());
    hash.update(now().to_le_bytes());
    hash.update(format!("{:?}", std::thread::current().id()).as_bytes());
    format!("{:x}", hash.finalize())[..16].to_owned()
}

#[must_use]
pub fn extract_correlation(text: &str) -> Option<String> {
    Regex::new(r"corr=([A-Fa-f0-9]{16})")
        .expect("static correlation regex")
        .captures(text)
        .and_then(|captures| captures.get(1))
        .map(|value| value.as_str().to_ascii_lowercase())
}

/// Only a structural marked request prefix can select a retry chain.
/// Tokens quoted in ordinary message prose never retarget a new send.
#[must_use]
pub fn routing_correlation(message: &str) -> Option<String> {
    if crate::operational_input::current_kind(message)
        != Some(crate::operational_input::Kind::FromParent)
    {
        return None;
    }
    let body = crate::operational_input::body(message)?;
    Regex::new(r"^corr=([A-Fa-f0-9]{16})(?:[ \t]|$)")
        .expect("static routing regex")
        .captures(body)
        .and_then(|captures| captures.get(1))
        .map(|token| token.as_str().to_ascii_lowercase())
}

fn summarize(text: &str) -> String {
    let text = crate::operational_input::body(text).unwrap_or(text);
    let mut cleaned: String = text
        .chars()
        .map(|ch| {
            if matches!(ch, '\t' | '\r' | '\n') {
                ' '
            } else {
                ch
            }
        })
        .filter(|ch| ch.is_ascii() && (!ch.is_ascii_control() || *ch == '\t'))
        .collect();
    cleaned = cleaned.trim().to_owned();
    cleaned = Regex::new(r"^corr=[A-Fa-f0-9]{16}[ \t]*")
        .expect("static prefix regex")
        .replace(&cleaned, "")
        .into_owned();
    if cleaned.len() > 120 {
        cleaned.truncate(117);
        cleaned.push_str("...");
    }
    cleaned
}

fn record_get(record: &Path, key: &str) -> String {
    fs::read_to_string(record)
        .unwrap_or_default()
        .lines()
        .filter_map(|line| line.strip_prefix(&format!("{key}=")))
        .next_back()
        .unwrap_or_default()
        .to_owned()
}

fn record_set(record: &Path, key: &str, value: &str) -> Result<(), String> {
    let text = fs::read_to_string(record).map_err(|error| error.to_string())?;
    let mut output = String::new();
    for line in text.lines() {
        if !line.starts_with(&format!("{key}=")) {
            output.push_str(line);
            output.push('\n');
        }
    }
    output.push_str(key);
    output.push('=');
    output.push_str(value);
    output.push('\n');
    multplx_core::filesystem::atomic_replace(record, output.as_bytes(), 0o600)
        .map_err(|error| error.to_string())
}

#[must_use]
pub fn reusable(state: &Path, correlation: &str, task_id: &str) -> bool {
    if !Regex::new(r"^[A-Fa-f0-9]{16}$")
        .expect("static id regex")
        .is_match(correlation)
    {
        return false;
    }
    let record = path(state, correlation);
    record_get(&record, "task_id") == task_id
        && matches!(
            record_get(&record, "phase").as_str(),
            "awaiting_report" | "recovery_sending" | "recovery_sent"
        )
        && binding_is_current(state, &record)
        && (!is_answer(&record)
            || !record_get(&record, "delivered_epoch").is_empty()
            || confirmation(state, correlation).is_file())
}

/// Read-only rejection context for one task's supplied correlation.
/// Missing, foreign and superseded records never become reply authority.
#[must_use]
pub fn rejected_correlation(state: &Path, task_id: &str, correlation: &str) -> &'static str {
    if !Regex::new(r"^[A-Fa-f0-9]{16}$")
        .expect("static id regex")
        .is_match(correlation)
    {
        return "invalid correlation";
    }
    let record = path(state, correlation);
    let Ok(bytes) = multplx_core::filesystem::read_bounded_regular(&record, 64 * 1024) else {
        return "no readable matching task request";
    };
    let Ok(text) = std::str::from_utf8(&bytes) else {
        return "no readable matching task request";
    };
    let mut fields = std::collections::BTreeMap::new();
    for line in text.lines() {
        let Some((key, value)) = line.split_once('=') else {
            return "no readable matching task request";
        };
        if fields.insert(key, value).is_some() {
            return "no readable matching task request";
        }
    }
    let get = |key: &str| fields.get(key).copied().unwrap_or("");
    if get("schema") != SCHEMA || get("task_id") != task_id || get("corr_id") != correlation {
        return "no matching task request";
    }
    if !binding_is_current(state, &record) {
        return "stale task/attempt/brief binding";
    }
    if get("phase") == "resolved"
        && get("resolved_epoch")
            .parse::<u64>()
            .is_ok_and(|epoch| epoch > 0)
    {
        return "already settled";
    }
    "request phase requires reconciliation"
}

/// Current, delivered requests still requiring an answer or terminal response from this task.
/// Resolves only exact validated envelopes; never infers authority from prose.
pub fn outstanding(state: &Path, task_id: &str) -> Result<Vec<String>, String> {
    let entries = match fs::read_dir(directory(state)) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.to_string()),
    };
    let mut correlations = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|error| error.to_string())?;
        if !entry
            .file_type()
            .map_err(|error| error.to_string())?
            .is_file()
        {
            continue;
        }
        let correlation = entry.file_name().to_string_lossy().into_owned();
        if reusable(state, &correlation, task_id) && !try_resolve(&entry.path(), &correlation)? {
            correlations.push(correlation);
        }
    }
    correlations.sort();
    Ok(correlations)
}

/// Read the recorded current pending correlations without resolving replies or writing cursors.
pub fn pending_correlations_readonly(state: &Path, task_id: &str) -> Result<Vec<String>, String> {
    let entries = match fs::read_dir(directory(state)) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.to_string()),
    };
    let mut ids = Vec::new();
    for entry in entries {
        let entry = entry.map_err(|error| error.to_string())?;
        if !entry
            .file_type()
            .map_err(|error| error.to_string())?
            .is_file()
        {
            continue;
        }
        let id = entry.file_name().to_string_lossy().into_owned();
        if reusable(state, &id, task_id) {
            ids.push(id);
        }
    }
    ids.sort();
    Ok(ids)
}

/// Installer-only, bounded read-only proof. Unknown files or phases are never
/// interpreted as an empty queue. None requires every private-home request to
/// be settled; Some retains only that task's identified pending obligations.
pub fn maintenance_retirement_clear(state: &Path, task_id: Option<&str>) -> Result<(), String> {
    super::answer_delivery::maintenance_retirement_clear(state, task_id)?;
    let directory = directory(state);
    if !directory.starts_with(state) {
        return Err("foreign pending-reply directory retained".into());
    }
    match fs::symlink_metadata(&directory) {
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.to_string()),
        Ok(metadata) if !metadata.is_dir() || metadata.file_type().is_symlink() => {
            return Err("ambiguous pending-reply directory retained".into());
        }
        Ok(_) => {}
    }
    let correlation = Regex::new(r"^[A-Fa-f0-9]{16}$").expect("static id regex");
    for (index, entry) in fs::read_dir(&directory)
        .map_err(|e| e.to_string())?
        .enumerate()
    {
        if index >= 4096 {
            return Err("pending replies exceed bounded maintenance preview; retained".into());
        }
        let path = entry.map_err(|e| e.to_string())?.path();
        let name = path
            .file_name()
            .and_then(|name| name.to_str())
            .ok_or("ambiguous pending-reply filename retained")?;
        let metadata = fs::symlink_metadata(&path).map_err(|e| e.to_string())?;
        if !correlation.is_match(name)
            || !metadata.is_file()
            || metadata.file_type().is_symlink()
            || metadata.nlink() != 1
            || metadata.uid() != rustix::process::geteuid().as_raw()
            || metadata.mode() & 0o400 == 0
        {
            return Err(format!(
                "ambiguous or unreadable pending-reply artifact {}; retained",
                path.display()
            ));
        }
        let bytes = multplx_core::filesystem::read_bounded_regular(&path, 64 * 1024)
            .map_err(|e| e.to_string())?;
        let text = std::str::from_utf8(&bytes).map_err(|e| e.to_string())?;
        let mut fields = std::collections::BTreeMap::new();
        for line in text.lines() {
            let (key, value) = line
                .split_once('=')
                .ok_or("malformed pending-reply record retained")?;
            if fields.insert(key, value).is_some() {
                return Err("duplicate pending-reply fields retained".into());
            }
        }
        let get = |key: &str| fields.get(key).copied().unwrap_or("");
        let phase = get("phase");
        if get("schema") != SCHEMA
            || get("corr_id") != name
            || multplx_core::identifiers::TaskId::parse(get("task_id")).is_err()
            || !matches!(
                phase,
                "awaiting_report"
                    | "delivery_unknown"
                    | "recovery_sending"
                    | "recovery_sent"
                    | "recovery_failed"
                    | "recovery_unknown"
                    | "escalated"
                    | "resolved"
                    | "stale_binding"
                    | "answer_abandoned"
            )
        {
            return Err(format!(
                "unknown pending-reply identity or phase {}; retained",
                path.display()
            ));
        }
        if get("request_id") != name
            || get("created_epoch").parse::<u64>().is_err()
            || (!get("message_id").is_empty()
                && multplx_core::identifiers::TaskId::parse(get("message_id")).is_err())
            || (!get("attempt_id").is_empty()
                && (!get("attempt_generation")
                    .parse::<u64>()
                    .is_ok_and(|value| value > 0)
                    || !get("brief_revision")
                        .parse::<u64>()
                        .is_ok_and(|value| value > 0)
                    || multplx_core::identifiers::TaskId::parse(get("parent_task_id")).is_err()
                    || multplx_core::identifiers::TaskId::parse(get("recipient_task_id")).is_err()
                    || !Path::new(get("recipient_home")).is_absolute()))
        {
            return Err("malformed pending-reply binding retained".into());
        }
        if phase == "resolved"
            && get("resolved_epoch")
                .parse::<u64>()
                .is_ok_and(|epoch| epoch > 0)
        {
            continue;
        }
        if phase == "answer_abandoned" && get("request_kind") == "human-answer" {
            continue;
        }
        if phase == "stale_binding"
            && !get("attempt_id").is_empty()
            && !binding_is_current(state, &path)
        {
            continue;
        }
        if task_id.is_none_or(|task| get("task_id") == task || get("recipient_task_id") == task) {
            return Err(format!("pending request {name} in phase {phase}; retained"));
        }
    }
    Ok(())
}

pub fn embed(message: &str, correlation: &str) -> String {
    let marked = crate::operational_input::mark_from_parent(message);
    let body = marked.strip_prefix(FROM_PARENT_MARK).unwrap_or(&marked);
    let prefix = Regex::new(r"^corr=[A-Fa-f0-9]{16}[ \t]*").expect("static prefix regex");
    let body = prefix.replace(body, "");
    let instruction = format!(
        "Reply binding: use --correlation-id {correlation} with mx-report, or correlation_id={correlation} with report_status; corr= in message prose is not a binding. For an information answer while continuing work, add --reply-disposition answered (MCP reply_disposition=answered); acknowledged only confirms receipt."
    );
    if body.starts_with(&instruction) {
        format!("{FROM_PARENT_MARK}corr={correlation} {body}")
    } else {
        format!("{FROM_PARENT_MARK}corr={correlation} {instruction} Request: {body}")
    }
}

pub(super) fn embed_answer(message: &str, correlation: &str) -> String {
    format!(
        "{FROM_PARENT_MARK}corr={correlation} Report with this correlation_id and reply_disposition=acknowledged (CLI: --correlation-id and --reply-disposition). {message}"
    )
}

pub fn create(
    parent_home: &Path,
    state: &Path,
    task_id: &str,
    request: &str,
) -> Result<String, String> {
    create_bound(
        parent_home,
        state,
        task_id,
        request,
        &ReplyBinding::default(),
    )
}

pub fn create_bound(
    parent_home: &Path,
    state: &Path,
    task_id: &str,
    request: &str,
    binding: &ReplyBinding<'_>,
) -> Result<String, String> {
    create_request(parent_home, state, task_id, request, binding, None)
}

fn create_request(
    parent_home: &Path,
    state: &Path,
    task_id: &str,
    request: &str,
    binding: &ReplyBinding<'_>,
    answer_correlation: Option<&str>,
) -> Result<String, String> {
    multplx_core::identifiers::TaskId::parse(task_id.to_owned())
        .map_err(|error| error.to_string())?;
    for id in [
        binding.message_id,
        binding.recipient_task_id,
        binding.attempt_id,
    ]
    .into_iter()
    .flatten()
    {
        multplx_core::identifiers::TaskId::parse(id.to_owned())
            .map_err(|error| error.to_string())?;
    }
    if let Some(parent) = binding.parent_task_id {
        let root_home = parent.strip_prefix("root-home:").map(Path::new);
        if multplx_core::identifiers::TaskId::parse(parent.to_owned()).is_err()
            && root_home.is_none_or(|path| !path.is_absolute())
        {
            return Err("invalid pending reply parent identity".into());
        }
    }
    if binding.attempt_id.is_some() != binding.attempt_generation.is_some()
        || binding.attempt_generation == Some(0)
        || binding.brief_revision == Some(0)
        || binding
            .recipient_home
            .is_some_and(|home| !home.is_absolute())
    {
        return Err("invalid pending reply identity binding".into());
    }
    if binding.attempt_id.is_some()
        && (binding.parent_task_id.is_none()
            || binding.recipient_task_id.is_none()
            || binding.recipient_home.is_none())
    {
        return Err("canonical pending reply requires exact parent and recipient identity".into());
    }
    let dir = directory(state);
    fs::create_dir_all(&dir).map_err(|error| error.to_string())?;
    fs::set_permissions(&dir, fs::Permissions::from_mode(0o700))
        .map_err(|error| error.to_string())?;
    let mut correlation = answer_correlation.map_or_else(new_id, str::to_owned);
    if answer_correlation.is_none() && path(state, &correlation).exists() {
        correlation = new_id();
    }
    let record = path(state, &correlation);
    if record.exists() {
        if answer_correlation.is_some()
            && is_answer(&record)
            && record_get(&record, "task_id") == task_id
            && record_get(&record, "message_id") == binding.message_id.unwrap_or_default()
            && binding_is_current(state, &record)
        {
            return Ok(correlation);
        }
        return Err("correlation collision".to_owned());
    }
    let parent_home = fs::canonicalize(parent_home).unwrap_or_else(|_| parent_home.to_owned());
    let recipient_home = binding
        .recipient_home
        .map(|home| fs::canonicalize(home).unwrap_or_else(|_| home.to_owned()))
        .map(|home| home.to_string_lossy().into_owned())
        .unwrap_or_default();
    let status = if state.is_absolute() {
        state.join(format!("{task_id}.status"))
    } else {
        fs::canonicalize(state)
            .unwrap_or_else(|_| state.to_owned())
            .join(format!("{task_id}.status"))
    };
    let mut text = format!(
        "schema={SCHEMA}\ncorr_id={correlation}\nmessage_id={}\nrequest_id={correlation}\ntask_id={task_id}\nparent_task_id={}\nrecipient_task_id={}\nparent_home={}\nrecipient_home={recipient_home}\nattempt_id={}\nattempt_generation={}\nbrief_revision={}\nparent_status={}\nparent_status_scan_signature=\nrequest_summary={}\ncreated_epoch={}\ndelivered_epoch=\nacknowledged_epoch=\nresponded_epoch=\ncompleted_epoch=\nphase=awaiting_report\nturn_seen_busy=0\nrequest_turn_completed_epoch=\nrecovery_attempted_epoch=\nrecovery_sender_pid=\nrecovery_sender_identity=\nrecovery_sent_epoch=\nrecovery_delivery_outcome=\nrecovery_turn_seen_busy=0\nrecovery_turn_completed_epoch=\nescalated_epoch=\nresolved_epoch=\nresolved_via=\nwrong_home_hits=0\nwrong_home_sightings=\nwrong_home_scan_signature=\nresponse_scan_cursor=\ngrace_secs={}\n",
        binding
            .message_id
            .map(str::to_owned)
            .unwrap_or_else(|| format!("reply-{correlation}")),
        binding.parent_task_id.unwrap_or_default(),
        binding.recipient_task_id.unwrap_or(task_id),
        parent_home.display(),
        binding.attempt_id.unwrap_or_default(),
        binding
            .attempt_generation
            .map(|value| value.to_string())
            .unwrap_or_default(),
        binding
            .brief_revision
            .map(|value| value.to_string())
            .unwrap_or_default(),
        status.display(),
        summarize(request),
        now(),
        grace()
    );
    if answer_correlation.is_some() {
        text.push_str("request_kind=human-answer\n");
    }
    multplx_core::filesystem::atomic_replace(&record, text.as_bytes(), 0o600)
        .map_err(|error| error.to_string())?;
    Ok(correlation)
}

fn is_answer(record: &Path) -> bool {
    record_get(record, "request_kind") == "human-answer"
}

pub fn is_answer_correlation(state: &Path, correlation: &str) -> bool {
    correlation.len() == 16
        && correlation.bytes().all(|byte| byte.is_ascii_hexdigit())
        && is_answer(&path(state, correlation))
}

pub(super) fn ensure_answer_reply(
    state: &Path,
    envelope: &super::subagent_model::MessageEnvelope,
) -> Result<(), String> {
    let attempt = envelope
        .attempt
        .as_ref()
        .ok_or("answer has no worker attempt")?;
    let parent_home = envelope
        .parent_home
        .as_deref()
        .ok_or("answer has no parent home")?;
    let binding = ReplyBinding {
        message_id: Some(&envelope.message_id),
        parent_task_id: envelope.parent_id.as_deref(),
        recipient_task_id: Some(&envelope.task_id),
        recipient_home: envelope.task_home.as_deref().map(Path::new),
        attempt_id: Some(&attempt.id),
        attempt_generation: Some(attempt.generation),
        brief_revision: envelope.brief_revision,
    };
    create_request(
        Path::new(parent_home),
        state,
        &envelope.task_id,
        &envelope.summary,
        &binding,
        Some(&envelope.correlation_id),
    )
    .map(|_| ())
}

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize)]
#[serde(tag = "state", rename_all = "kebab-case")]
pub enum AnswerReplyStatus {
    Pending,
    Uncertain { submission_token: String },
    Submitted,
    Acknowledged,
    Abandoned,
    Superseded,
    Recorded,
}

pub(super) fn answer_status(state: &Path, correlation: &str) -> AnswerReplyStatus {
    use AnswerReplyStatus::*;
    let record = path(state, correlation);
    match record_get(&record, "phase").as_str() {
        "resolved" => return Acknowledged,
        "answer_abandoned" => return Abandoned,
        "stale_binding" => return Superseded,
        _ => {}
    }
    let marker = confirmation(state, correlation);
    if !record_get(&record, "delivered_epoch").is_empty()
        || !record_get(&marker, "confirmed").is_empty()
    {
        return Submitted;
    }
    if marker.exists() {
        return Uncertain {
            submission_token: record_get(&marker, "attempted"),
        };
    }
    Pending
}

pub(super) fn begin_answer_submission(state: &Path, correlation: &str) -> Result<(), String> {
    if !is_answer_correlation(state, correlation)
        || answer_status(state, correlation) != AnswerReplyStatus::Pending
    {
        return Err("answer submission already exists or has no bound reply".into());
    }
    multplx_core::filesystem::atomic_replace(
        confirmation(state, correlation),
        format!("attempted={}\n", new_id()).as_bytes(),
        0o600,
    )
    .map_err(|error| error.to_string())
}

pub(super) fn reconcile_answer_reply(
    state: &Path,
    correlation: &str,
) -> Result<AnswerReplyStatus, String> {
    let record = path(state, correlation);
    let status = if try_resolve(&record, correlation)? {
        AnswerReplyStatus::Acknowledged
    } else {
        answer_status(state, correlation)
    };
    if status == AnswerReplyStatus::Submitted {
        if record_get(&record, "delivered_epoch").is_empty() {
            confirm_delivery(state, correlation)?;
        }
        crate::operational_input::advance_message_envelope(
            state,
            &record_get(&record, "message_id"),
            super::subagent_model::Acknowledgement::Delivered,
        )?;
    }
    if matches!(
        status,
        AnswerReplyStatus::Submitted
            | AnswerReplyStatus::Acknowledged
            | AnswerReplyStatus::Abandoned
    ) {
        // A crash may leave the marker after the exact terminal fact commits.
        multplx_core::filesystem::cleanup_regular(confirmation(state, correlation))
            .map_err(|error| error.to_string())?;
    }
    Ok(status)
}

pub(super) fn recover_answer_submission(
    state: &Path,
    correlation: &str,
    token: &str,
    retry: bool,
) -> Result<(), String> {
    match reconcile_answer_reply(state, correlation)? {
        AnswerReplyStatus::Pending if !retry && token == correlation => {}
        AnswerReplyStatus::Uncertain { submission_token }
            if !token.is_empty() && submission_token == token => {}
        _ => return Err("answer submission is no longer uncertain with this token or pending with this correlation".into()),
    }
    if !retry {
        record_set(&path(state, correlation), "phase", "answer_abandoned")?;
    }
    multplx_core::filesystem::cleanup_regular(confirmation(state, correlation))
        .map_err(|error| error.to_string())
}

pub(super) fn mark_answer_superseded(state: &Path, correlation: &str) -> Result<(), String> {
    let record = path(state, correlation);
    if is_answer(&record) && record_get(&record, "phase") != "resolved" {
        record_set(&record, "phase", "stale_binding")?;
    }
    Ok(())
}

/// Record transport acknowledgement separately from delivery and response.
pub fn acknowledge(state: &Path, correlation: &str) -> Result<(), String> {
    let record = path(state, correlation);
    if !record.is_file() {
        return Err("missing pending reply".into());
    }
    if record_get(&record, "delivered_epoch").is_empty() {
        return Err("pending reply is not delivered".into());
    }
    if record_get(&record, "acknowledged_epoch").is_empty() {
        record_set(&record, "acknowledged_epoch", &now().to_string())?;
    }
    Ok(())
}

/// Record task completion only after a correlated response exists.
pub fn complete(state: &Path, correlation: &str) -> Result<(), String> {
    let record = path(state, correlation);
    if !record.is_file() {
        return Err("missing pending reply".into());
    }
    if record_get(&record, "responded_epoch").is_empty() {
        return Err("pending reply has no correlated response".into());
    }
    if record_get(&record, "completed_epoch").is_empty() {
        record_set(&record, "completed_epoch", &now().to_string())?;
    }
    Ok(())
}

fn confirmation(state: &Path, correlation: &str) -> PathBuf {
    directory(state).join(format!(".delivery-confirmed-{correlation}"))
}

pub fn prepare_delivery(state: &Path, correlation: &str) -> Result<(), String> {
    let record = path(state, correlation);
    if !record.is_file() {
        return Err("missing pending reply".to_owned());
    }
    if !record_get(&record, "delivered_epoch").is_empty()
        || confirmation(state, correlation).is_file()
    {
        return Ok(());
    }
    multplx_core::filesystem::atomic_replace(
        confirmation(state, correlation),
        format!("attempted={}\n", now()).as_bytes(),
        0o600,
    )
    .map_err(|error| error.to_string())
}

pub fn confirm_delivery(state: &Path, correlation: &str) -> Result<(), String> {
    prepare_delivery(state, correlation)?;
    let epoch = now().to_string();
    multplx_core::filesystem::atomic_replace(
        confirmation(state, correlation),
        format!("confirmed={epoch}\n").as_bytes(),
        0o600,
    )
    .map_err(|error| error.to_string())?;
    let record = path(state, correlation);
    if record_get(&record, "delivered_epoch").is_empty() {
        record_set(&record, "delivered_epoch", &epoch)?;
    }
    if record_get(&record, "phase") == "delivery_unknown" {
        record_set(&record, "phase", "awaiting_report")?;
    }
    let _ = fs::remove_file(confirmation(state, correlation));
    Ok(())
}

pub fn discard_undelivered(state: &Path, correlation: &str) -> Result<(), String> {
    let record = path(state, correlation);
    if !record.is_file() {
        return Ok(());
    }
    if !record_get(&record, "delivered_epoch").is_empty() {
        return Err("pending reply is already delivered".to_owned());
    }
    let _ = fs::remove_file(confirmation(state, correlation));
    fs::remove_file(record).map_err(|error| error.to_string())
}

fn line_resolves(line: &str, correlation: &str) -> bool {
    !line.contains("pending-reply-missed")
        && !line.contains("pending-reply-delivery-unknown")
        && !line.contains("pending-reply-recovery-delivery-")
        && extract_correlation(line).as_deref() == Some(correlation)
}

fn resolving_line(path: &Path, correlation: &str) -> Option<String> {
    fs::read_to_string(path)
        .ok()?
        .lines()
        .find(|line| line_resolves(line, correlation))
        .map(str::to_owned)
}

fn canonical_response(
    state: &Path,
    record: &Path,
    correlation: &str,
) -> Option<(super::subagent_model::MessageEnvelope, bool)> {
    let same_home = |actual: Option<&str>, expected: &str| {
        let actual = actual.and_then(|path| fs::canonicalize(path).ok());
        let expected = fs::canonicalize(expected).ok();
        actual.is_some() && actual == expected
    };
    let answer_delivery = is_answer(record);
    let expected_task = record_get(record, "recipient_task_id");
    let expected_parent = record_get(record, "parent_task_id");
    let expected_task_home = record_get(record, "recipient_home");
    let expected_parent_home = record_get(record, "parent_home");
    let expected_attempt = record_get(record, "attempt_id");
    let expected_generation = record_get(record, "attempt_generation")
        .parse::<u64>()
        .ok()?;
    let expected_revision = record_get(record, "brief_revision").parse::<u64>().ok()?;
    let mut paths = fs::read_dir(state.join("message-outbox"))
        .ok()?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().and_then(|value| value.to_str()) == Some("json"))
        .collect::<Vec<_>>();
    paths.sort();
    let cursor = record_get(record, "response_scan_cursor");
    let split = paths.partition_point(|path| {
        path.file_name()
            .and_then(|value| value.to_str())
            .is_some_and(|name| name <= cursor.as_str())
    });
    paths.rotate_left(split);
    let mut last_name = None;
    for path in paths.into_iter().take(4096) {
        last_name = path
            .file_name()
            .and_then(|value| value.to_str())
            .map(str::to_owned);
        let Some(message_id) = path.file_stem().and_then(|value| value.to_str()) else {
            continue;
        };
        let Ok(envelope) = crate::operational_input::read_message_envelope(state, message_id)
        else {
            continue;
        };
        let attempt = envelope.attempt.as_ref();
        if envelope.schema_version != super::subagent_model::SCHEMA_VERSION
            || envelope.correlation_id != correlation
            || envelope.task_id != expected_task
            || !same_home(envelope.task_home.as_deref(), &expected_task_home)
            || !same_home(envelope.parent_home.as_deref(), &expected_parent_home)
            || envelope.parent_id.as_deref() != Some(expected_parent.as_str())
            || envelope.sender != expected_task
            || envelope.recipient != expected_parent
            || attempt.map(|attempt| attempt.id.as_str()) != Some(expected_attempt.as_str())
            || attempt.map(|attempt| attempt.generation) != Some(expected_generation)
            || attempt.map(|attempt| attempt.brief_revision) != Some(expected_revision)
            || envelope.brief_revision != Some(expected_revision)
        {
            continue;
        }
        let response_kind = matches!(
            envelope.kind.as_str(),
            "blocked"
                | "needs-decision"
                | "done"
                | "failed"
                | "resolved"
                | "result"
                | "completion"
                | "evidence"
                | "research-available"
                | "implementation-ready"
                | "pr-ready"
                | "publication-failed"
                | "evidence-changed"
                | "human-decision"
                | "human-merge"
                | "final-disposition"
        );
        if response_kind {
            return Some((envelope, false));
        }
        if envelope.kind != "working" {
            continue;
        }
        // A working reply can settle delivery only through its accepted
        // disposition. Decision handoffs need receipt evidence, while an
        // informational request remains open until answered.
        if let Some(receipt_only) = working_reply_receipt(state, &envelope, answer_delivery) {
            return Some((envelope, receipt_only));
        }
    }
    if let Some(last_name) = last_name {
        let _ = record_set(record, "response_scan_cursor", &last_name);
    }
    None
}

fn working_reply_receipt(
    state: &Path,
    envelope: &super::subagent_model::MessageEnvelope,
    answer_delivery: bool,
) -> Option<bool> {
    use super::subagent_model::{Acknowledgement, MessageEnvelope};

    let bytes = multplx_core::filesystem::read_bounded_regular(
        state
            .join("evidence")
            .join(format!("{}-{}.json", envelope.task_id, envelope.message_id)),
        1024 * 1024,
    )
    .ok()?;
    let evidence: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let mut original: MessageEnvelope =
        serde_json::from_value(evidence["envelope"].clone()).ok()?;
    let mut actual = envelope.clone();
    original.acknowledgement = Acknowledgement::Pending;
    actual.acknowledgement = Acknowledgement::Pending;
    if evidence["accepted"] != true || original != actual {
        return None;
    }
    match evidence["reply_disposition"].as_str() {
        Some("answered") => Some(false),
        Some("acknowledged") if answer_delivery => Some(true),
        _ => None,
    }
}

fn binding_is_current(state: &Path, pending: &Path) -> bool {
    let attempt_id = record_get(pending, "attempt_id");
    if attempt_id.is_empty() {
        return true;
    }
    let task_id = record_get(pending, "recipient_task_id");
    let Ok(text) = fs::read_to_string(state.join(format!("{task_id}.meta"))) else {
        return false;
    };
    let Ok(task) = crate::lifecycle::subagent_model::read_meta(&task_id, &text) else {
        return false;
    };
    let expected_home = record_get(pending, "recipient_home");
    task.owner_home
        .as_deref()
        .and_then(|home| fs::canonicalize(home).ok())
        .zip(fs::canonicalize(&expected_home).ok())
        .is_some_and(|(actual, expected)| actual == expected)
        && task.parent_id.as_deref() == Some(record_get(pending, "parent_task_id").as_str())
        && task.attempt.as_ref().map(|attempt| attempt.id.as_str()) == Some(attempt_id.as_str())
        && task.attempt.as_ref().map(|attempt| attempt.generation)
            == record_get(pending, "attempt_generation")
                .parse::<u64>()
                .ok()
        && task.accepted_brief_revision == record_get(pending, "brief_revision").parse::<u64>().ok()
}

fn resolve_via(line: &str) -> &'static str {
    if ["data/", "report.md", "document", "pointer"]
        .iter()
        .any(|needle| line.contains(needle))
    {
        "document"
    } else if line.contains("via-helper")
        || line.contains("mx-agent-report")
        || line.contains("mx-daemon-report")
    {
        "helper"
    } else {
        "status"
    }
}

fn line_completes(line: &str) -> bool {
    let line = line.trim_start();
    ["done", "complete", "completed"].iter().any(|verb| {
        line.strip_prefix(verb).is_some_and(|tail| {
            tail.starts_with(':') || tail.starts_with(' ') || tail.starts_with(" [")
        })
    })
}

fn try_resolve(record: &Path, correlation: &str) -> Result<bool, String> {
    if record_get(record, "phase") == "resolved" {
        return Ok(true);
    }
    let delivered = record_get(record, "delivered_epoch");
    let state = record
        .parent()
        .and_then(Path::parent)
        .ok_or("invalid pending reply path")?;
    let marker = confirmation(state, correlation);
    if delivered.is_empty() && !marker.is_file() {
        return Ok(false);
    }
    let canonical = !record_get(record, "attempt_id").is_empty();
    let response = canonical
        .then(|| canonical_response(state, record, correlation))
        .flatten();
    let receipt_only = response
        .as_ref()
        .is_some_and(|(_, receipt_only)| *receipt_only);
    let line = if let Some((response, _)) = response.as_ref() {
        format!("{}: {}", response.kind, response.summary)
    } else if canonical {
        return Ok(false);
    } else {
        let status = PathBuf::from(record_get(record, "parent_status"));
        let Some(line) = resolving_line(&status, correlation) else {
            return Ok(false);
        };
        line
    };
    let epoch = now().to_string();
    if delivered.is_empty() {
        record_set(record, "delivered_epoch", &epoch)?;
    }
    if record_get(record, "acknowledged_epoch").is_empty() {
        record_set(record, "acknowledged_epoch", &epoch)?;
    }
    if !receipt_only && record_get(record, "responded_epoch").is_empty() {
        record_set(record, "responded_epoch", &epoch)?;
    }
    if line_completes(&line) && record_get(record, "completed_epoch").is_empty() {
        record_set(record, "completed_epoch", &epoch)?;
    }
    record_set(record, "resolved_epoch", &epoch)?;
    record_set(
        record,
        "resolved_via",
        if canonical {
            "envelope"
        } else {
            resolve_via(&line)
        },
    )?;
    let request_message = record_get(record, "message_id");
    if !request_message.is_empty()
        && crate::operational_input::read_message_envelope(state, &request_message).is_ok()
    {
        let acknowledgement = if receipt_only {
            super::subagent_model::Acknowledgement::Acknowledged
        } else if line_completes(&line) {
            crate::lifecycle::subagent_model::Acknowledgement::Completed
        } else {
            crate::lifecycle::subagent_model::Acknowledgement::Answered
        };
        crate::operational_input::advance_message_envelope(
            state,
            &request_message,
            acknowledgement,
        )?;
    }
    record_set(record, "phase", "resolved")?;
    let _ = fs::remove_file(marker);
    Ok(true)
}

fn observe_turn(record: &Path, observation: &str) -> Result<(), String> {
    let phase = record_get(record, "phase");
    let (seen_key, completed_key) = match phase.as_str() {
        "awaiting_report" => ("turn_seen_busy", "request_turn_completed_epoch"),
        "recovery_sent" => ("recovery_turn_seen_busy", "recovery_turn_completed_epoch"),
        _ => return Ok(()),
    };
    match observation {
        "busy" => record_set(record, seen_key, "1"),
        "idle" if record_get(record, completed_key).is_empty() => {
            record_set(record, completed_key, &now().to_string())
        }
        "idle" | "unknown" => Ok(()),
        _ => Err("invalid pending reply observation".to_owned()),
    }
}

fn recovery_message(record: &Path, correlation: &str) -> String {
    embed(
        &format!(
            "REPOST REQUIRED: previous marked request had no correlated parent report. Reply through report_status with correlation_id={correlation}, or mx-report --correlation-id {correlation}. Putting corr= in --message does not bind a reply. Each outstanding request requires its own correlated response. Original request: {}",
            record_get(record, "request_summary")
        ),
        correlation,
    )
}

#[derive(Clone, Copy, Debug, Eq, PartialEq)]
enum RecoveryDelivery {
    Confirmed,
    Failed,
    Unknown,
}

fn bounded_delivery(command: &mut Command) -> RecoveryDelivery {
    let timeout = env::var("MX_PENDING_REPLY_SEND_TIMEOUT_MS")
        .ok()
        .and_then(|value| value.parse::<u64>().ok())
        .filter(|value| *value > 0)
        .map(Duration::from_millis)
        .unwrap_or(Duration::from_secs(5));
    bounded_delivery_for(command, timeout)
}

fn bounded_delivery_for(command: &mut Command, timeout: Duration) -> RecoveryDelivery {
    let Ok(mut child) = command.spawn() else {
        return RecoveryDelivery::Failed;
    };
    let started = Instant::now();
    loop {
        match child.try_wait() {
            Ok(Some(status)) => {
                return if status.success() {
                    RecoveryDelivery::Confirmed
                } else {
                    RecoveryDelivery::Failed
                };
            }
            Ok(None) if started.elapsed() < timeout => {
                std::thread::sleep(Duration::from_millis(10));
            }
            Ok(None) => {
                let _ = child.kill();
                let _ = child.wait();
                return RecoveryDelivery::Unknown;
            }
            Err(_) => {
                let _ = child.kill();
                let _ = child.wait();
                return RecoveryDelivery::Unknown;
            }
        }
    }
}

fn send_recovery(source_root: &Path, record: &Path, correlation: &str) -> Result<(), String> {
    if !record_get(record, "recovery_attempted_epoch").is_empty()
        || record_get(record, "request_turn_completed_epoch").is_empty()
    {
        return Ok(());
    }
    let state = record
        .parent()
        .and_then(Path::parent)
        .ok_or("invalid pending reply path")?;
    if !binding_is_current(state, record) {
        record_set(record, "phase", "stale_binding")?;
        return maybe_escalate(record, correlation);
    }
    let delivered = record_get(record, "delivered_epoch")
        .parse::<u64>()
        .map_err(|_| "invalid delivered epoch")?;
    let record_grace = record_get(record, "grace_secs")
        .parse::<u64>()
        .unwrap_or_else(|_| grace());
    if now().saturating_sub(delivered) < record_grace {
        return Ok(());
    }
    let task = record_get(record, "task_id");
    let parent_home = record_get(record, "parent_home");
    let message = recovery_message(record, correlation);
    let epoch = now().to_string();
    record_set(record, "recovery_attempted_epoch", &epoch)?;
    record_set(record, "phase", "recovery_sending")?;
    let delivery = if let Ok(hook) = env::var("MX_PENDING_REPLY_SEND_HOOK") {
        bounded_delivery(
            Command::new("bash")
                .arg("-c")
                .arg(hook)
                .arg("mx-pending-reply")
                .arg(&task)
                .arg(&message),
        )
    } else {
        let parent_state = record
            .parent()
            .and_then(Path::parent)
            .ok_or("invalid pending reply path")?;
        bounded_delivery(
            Command::new(source_root.join("bin/mx-send.sh"))
                .arg(&task)
                .arg(&message)
                .env("MX_HOME", &parent_home)
                .env("MX_STATE_OVERRIDE", parent_state)
                .env("MX_PENDING_REPLY_EXISTING_CORR", correlation),
        )
    };
    match delivery {
        RecoveryDelivery::Confirmed => {
            record_set(record, "recovery_delivery_outcome", "confirmed")?;
            record_set(record, "recovery_sent_epoch", &epoch)?;
            record_set(record, "recovery_turn_seen_busy", "0")?;
            record_set(record, "recovery_turn_completed_epoch", "")?;
            record_set(record, "phase", "recovery_sent")
        }
        RecoveryDelivery::Failed => {
            record_set(record, "recovery_delivery_outcome", "failed")?;
            record_set(record, "phase", "recovery_failed")
        }
        RecoveryDelivery::Unknown => {
            record_set(record, "recovery_delivery_outcome", "unknown")?;
            record_set(record, "phase", "recovery_unknown")
        }
    }
}

fn maybe_escalate(record: &Path, correlation: &str) -> Result<(), String> {
    let phase = record_get(record, "phase");
    let eligible = matches!(
        phase.as_str(),
        "delivery_unknown" | "recovery_failed" | "recovery_unknown" | "stale_binding"
    ) || (phase == "recovery_sent"
        && !record_get(record, "recovery_turn_completed_epoch").is_empty());
    if !eligible || try_resolve(record, correlation)? {
        return Ok(());
    }
    let task = record_get(record, "task_id");
    let summary = record_get(record, "request_summary");
    let outcome = record_get(record, "recovery_delivery_outcome");
    let payload = match phase.as_str() {
        "delivery_unknown" => format!(
            "pending-reply-delivery-unknown: task={task} pending-reply-id={correlation} request={summary}"
        ),
        "recovery_failed" | "recovery_unknown" => format!(
            "pending-reply-recovery-delivery-{outcome}: task={task} pending-reply-id={correlation} request={summary}"
        ),
        "stale_binding" => format!(
            "pending-reply-stale-binding: task={task} pending-reply-id={correlation} request={summary}"
        ),
        _ => format!(
            "pending-reply-missed: task={task} pending-reply-id={correlation} request={summary}"
        ),
    };
    let status = PathBuf::from(record_get(record, "parent_status"));
    let line = format!("blocked: {payload}");
    let current = fs::read_to_string(&status).unwrap_or_default();
    if !current.lines().any(|existing| existing == line) {
        use std::io::Write;
        let mut file = fs::OpenOptions::new()
            .create(true)
            .append(true)
            .open(&status)
            .map_err(|error| error.to_string())?;
        writeln!(file, "{line}").map_err(|error| error.to_string())?;
    }
    record_set(record, "escalated_epoch", &now().to_string())?;
    record_set(record, "phase", "escalated")
}

/// Reconcile every durable parent-owned daemon reply expectation once.
pub fn tick(state: &Path, source_root: &Path, mut observe: impl FnMut(&str) -> &'static str) {
    let directory = directory(state);
    let Ok(entries) = fs::read_dir(directory) else {
        return;
    };
    for record in entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| {
            path.is_file()
                && !path
                    .file_name()
                    .is_some_and(|name| name.as_encoded_bytes().starts_with(b"."))
        })
    {
        let correlation = record_get(&record, "corr_id");
        if is_answer(&record)
            || correlation.is_empty()
            || try_resolve(&record, &correlation).unwrap_or(false)
        {
            continue;
        }
        let task = record_get(&record, "task_id");
        let observation = observe(&task);
        let _ = observe_turn(&record, observation);
        if record_get(&record, "phase") == "awaiting_report" {
            let _ = send_recovery(source_root, &record, &correlation);
        }
        let _ = maybe_escalate(&record, &correlation);
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::PermissionsExt;

    #[test]
    fn rejected_correlation_diagnostics_are_read_only_and_task_scoped() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        let corr = create(temp.path(), &state, "task", "request").unwrap();
        let record = path(&state, &corr);
        let initial = fs::read(&record).unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "request phase requires reconciliation"
        );
        assert_eq!(
            rejected_correlation(&state, "task", "../anything"),
            "invalid correlation"
        );
        assert_eq!(
            rejected_correlation(&state, "other", &corr),
            "no matching task request"
        );
        assert_eq!(
            rejected_correlation(&state, "task", "0000000000000000"),
            "no readable matching task request"
        );
        assert_eq!(fs::read(&record).unwrap(), initial);
        record_set(&record, "phase", "resolved").unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "request phase requires reconciliation"
        );
        record_set(&record, "resolved_epoch", "1").unwrap();
        let settled = fs::read(&record).unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "already settled"
        );
        assert_eq!(fs::read(&record).unwrap(), settled);
        record_set(&record, "attempt_id", "old-attempt").unwrap();
        let stale = fs::read(&record).unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "stale task/attempt/brief binding"
        );
        assert_eq!(fs::read(&record).unwrap(), stale);
        let oversized = vec![b'x'; 64 * 1024 + 1];
        fs::write(&record, &oversized).unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "no readable matching task request"
        );
        assert_eq!(fs::read(&record).unwrap(), oversized);
        for malformed in [
            b"not a record".as_slice(),
            b"schema=first\nschema=second\n".as_slice(),
            b"\xff".as_slice(),
        ] {
            fs::write(&record, malformed).unwrap();
            assert_eq!(
                rejected_correlation(&state, "task", &corr),
                "no readable matching task request"
            );
            assert_eq!(fs::read(&record).unwrap(), malformed);
        }
        fs::remove_file(&record).unwrap();
        std::os::unix::fs::symlink(temp.path().join("absent"), &record).unwrap();
        assert_eq!(
            rejected_correlation(&state, "task", &corr),
            "no readable matching task request"
        );
        assert!(
            fs::symlink_metadata(&record)
                .unwrap()
                .file_type()
                .is_symlink()
        );
    }

    #[test]
    fn report_command_provenance_accepts_current_and_historical_helpers() {
        assert_eq!(resolve_via("done mx-agent-report"), "helper");
        assert_eq!(resolve_via("done mx-daemon-report"), "helper");
        assert_eq!(resolve_via("done plain"), "status");
    }

    #[test]
    fn create_embed_confirm_and_reuse_are_durable() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        let correlation = create(temp.path(), &state, "daemon", "audit\nnow").expect("create");
        assert_eq!(correlation.len(), 16);
        assert_eq!(
            extract_correlation(&embed("audit\n", &correlation)),
            Some(correlation.clone())
        );
        assert!(reusable(&state, &correlation, "daemon"));
        prepare_delivery(&state, &correlation).expect("prepare");
        confirm_delivery(&state, &correlation).expect("confirm");
        assert!(!record_get(&path(&state, &correlation), "delivered_epoch").is_empty());
    }

    #[test]
    fn malformed_reuse_delivery_unknown_and_discard_edges_are_explicit() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("relative-state");
        fs::create_dir(&state).expect("state");
        assert_eq!(extract_correlation("no correlation"), None);
        assert_eq!(
            extract_correlation("corr=ABCDEF0123456789"),
            Some("abcdef0123456789".to_owned())
        );
        assert!(!reusable(&state, "bad", "task"));
        assert_eq!(summarize("\u{7f}  hello\tworld\n"), "hello world");
        let summary = summarize(&format!(
            "{FROM_PARENT_MARK}corr=0123456789abcdef {}",
            "x".repeat(140)
        ));
        assert_eq!(summary, format!("{}...", "x".repeat(117)));
        assert_eq!(fallback_id().len(), 16);
        let embedded = embed(
            &format!("{FROM_PARENT_MARK}corr=fedcba9876543210 old"),
            "0123456789abcdef",
        );
        assert!(embedded.starts_with(&format!("{FROM_PARENT_MARK}corr=0123456789abcdef ")));
        assert!(embedded.ends_with("Request: old"));
        assert!(embedded.contains("--correlation-id 0123456789abcdef"));
        assert_eq!(embed(&embedded, "0123456789abcdef"), embedded);

        let correlation = create(temp.path(), &state, "task", "request").expect("create");
        let record = path(&state, &correlation);
        record_set(&record, "phase", "delivery_unknown").expect("unknown phase");
        prepare_delivery(&state, &correlation).expect("prepare");
        prepare_delivery(&state, &correlation).expect("idempotent prepare");
        confirm_delivery(&state, &correlation).expect("confirm");
        assert_eq!(record_get(&record, "phase"), "awaiting_report");
        assert!(
            discard_undelivered(&state, &correlation)
                .unwrap_err()
                .contains("already delivered")
        );
        assert_eq!(discard_undelivered(&state, "missing"), Ok(()));

        let missing = create(temp.path(), &state, "task", "second").expect("second");
        fs::remove_file(path(&state, &missing)).expect("remove record");
        assert!(
            prepare_delivery(&state, &missing)
                .unwrap_err()
                .contains("missing pending reply")
        );
    }

    #[test]
    fn tick_resolves_correlated_status_and_escalates_failed_recovery_once() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        let correlation = create(temp.path(), &state, "task", "audit now").expect("create");
        confirm_delivery(&state, &correlation).expect("confirm");
        fs::write(
            state.join("task.status"),
            format!("done: corr={correlation} report.md\n"),
        )
        .expect("status");
        tick(&state, temp.path(), |_| "unknown");
        let record = path(&state, &correlation);
        assert_eq!(record_get(&record, "phase"), "resolved");
        assert_eq!(record_get(&record, "resolved_via"), "document");
        assert!(!record_get(&record, "acknowledged_epoch").is_empty());
        assert!(!record_get(&record, "responded_epoch").is_empty());
        assert!(!record_get(&record, "completed_epoch").is_empty());

        let missed = create(temp.path(), &state, "missed", "second").expect("missed");
        confirm_delivery(&state, &missed).expect("confirm missed");
        let missed_record = path(&state, &missed);
        record_set(&missed_record, "phase", "recovery_failed").expect("failed");
        record_set(&missed_record, "recovery_delivery_outcome", "failed").expect("outcome");
        tick(&state, temp.path(), |_| "unknown");
        tick(&state, temp.path(), |_| "unknown");
        assert_eq!(record_get(&missed_record, "phase"), "escalated");
        let status = fs::read_to_string(state.join("missed.status")).expect("escalation");
        assert_eq!(status.lines().count(), 1);
        assert!(status.contains("pending-reply-recovery-delivery-failed"));
    }

    #[test]
    fn recovery_delivery_covers_confirmed_failed_and_observation_edges() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        let bin = temp.path().join("bin");
        fs::create_dir_all(&state).expect("state");
        fs::create_dir(&bin).expect("bin");
        let send = bin.join("mx-send.sh");
        let write_send = |body: &str| {
            fs::write(&send, format!("#!/bin/sh\n{body}\n")).expect("send");
            fs::set_permissions(&send, fs::Permissions::from_mode(0o755)).expect("mode");
        };

        let correlation = create(temp.path(), &state, "task", "audit now").expect("create");
        confirm_delivery(&state, &correlation).expect("confirm");
        let record = path(&state, &correlation);
        record_set(&record, "grace_secs", "0").expect("grace");
        observe_turn(&record, "busy").expect("busy");
        observe_turn(&record, "idle").expect("idle");
        assert!(
            observe_turn(&record, "invalid")
                .expect_err("invalid")
                .contains("invalid")
        );
        write_send("exit 0");
        send_recovery(temp.path(), &record, &correlation).expect("recovery");
        assert_eq!(record_get(&record, "phase"), "recovery_sent");
        assert_eq!(
            record_get(&record, "recovery_delivery_outcome"),
            "confirmed"
        );
        assert!(recovery_message(&record, &correlation).contains("REPOST REQUIRED"));

        let failed = create(temp.path(), &state, "failed", "second").expect("create");
        confirm_delivery(&state, &failed).expect("confirm");
        let failed_record = path(&state, &failed);
        record_set(&failed_record, "grace_secs", "0").expect("grace");
        record_set(&failed_record, "request_turn_completed_epoch", "1").expect("turn");
        write_send("exit 7");
        send_recovery(temp.path(), &failed_record, &failed).expect("failed recovery");
        assert_eq!(record_get(&failed_record, "phase"), "recovery_failed");
        assert_eq!(resolve_via("done via-helper"), "helper");
        assert_eq!(resolve_via("done mx-agent-report"), "helper");
        assert_eq!(resolve_via("done mx-daemon-report"), "helper");
        assert_eq!(resolve_via("done plain"), "status");
    }

    #[test]
    fn recovery_delivery_timeout_kills_and_reaps_the_sender() {
        let started = Instant::now();
        let outcome = bounded_delivery_for(
            Command::new("sh").arg("-c").arg("sleep 10"),
            Duration::from_millis(20),
        );
        assert_eq!(outcome, RecoveryDelivery::Unknown);
        assert!(started.elapsed() < Duration::from_secs(2));
    }

    #[test]
    fn reconciliation_covers_confirmation_grace_and_escalation_variants() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");

        let correlation = create(temp.path(), &state, "task", "request").expect("create");
        let record = path(&state, &correlation);
        assert!(!try_resolve(&record, &correlation).expect("unconfirmed"));
        prepare_delivery(&state, &correlation).expect("prepare");
        fs::write(
            state.join("task.status"),
            format!("done: corr={correlation} via-helper\n"),
        )
        .expect("status");
        assert!(try_resolve(&record, &correlation).expect("resolve"));
        assert_eq!(record_get(&record, "resolved_via"), "helper");
        assert!(try_resolve(&record, &correlation).expect("already resolved"));

        let waiting = create(temp.path(), &state, "waiting", "request").expect("create");
        let waiting_record = path(&state, &waiting);
        send_recovery(temp.path(), &waiting_record, &waiting).expect("not completed");
        assert_eq!(record_get(&waiting_record, "phase"), "awaiting_report");
        confirm_delivery(&state, &waiting).expect("confirm");
        record_set(&waiting_record, "request_turn_completed_epoch", "1").expect("turn");
        record_set(&waiting_record, "grace_secs", "9999999999").expect("grace");
        send_recovery(temp.path(), &waiting_record, &waiting).expect("inside grace");
        assert!(record_get(&waiting_record, "recovery_attempted_epoch").is_empty());

        let unknown = create(temp.path(), &state, "unknown", "third").expect("create");
        let unknown_record = path(&state, &unknown);
        record_set(&unknown_record, "phase", "delivery_unknown").expect("phase");
        maybe_escalate(&unknown_record, &unknown).expect("escalate");
        assert_eq!(record_get(&unknown_record, "phase"), "escalated");
        assert!(
            fs::read_to_string(state.join("unknown.status"))
                .expect("status")
                .contains("pending-reply-delivery-unknown")
        );

        let sent = create(temp.path(), &state, "sent", "fourth").expect("create");
        let sent_record = path(&state, &sent);
        record_set(&sent_record, "phase", "recovery_sent").expect("phase");
        record_set(&sent_record, "recovery_turn_completed_epoch", "1").expect("turn");
        maybe_escalate(&sent_record, &sent).expect("escalate");
        assert!(
            fs::read_to_string(state.join("sent.status"))
                .expect("status")
                .contains("pending-reply-missed")
        );
    }

    #[test]
    fn retry_routing_requires_exact_marked_prefix() {
        let token = "0123456789abcdef";
        assert_eq!(
            routing_correlation(&format!("{FROM_PARENT_MARK}corr={token} retry")),
            Some(token.into())
        );
        assert_eq!(
            routing_correlation(&format!("[mx-from-broker]\u{2063}corr={token} retry")),
            Some(token.into())
        );
        assert_eq!(
            routing_correlation(&format!("new request mentions corr={token}")),
            None
        );
        assert_eq!(
            routing_correlation(&format!(
                "{FROM_PARENT_MARK}new request mentions corr={token}"
            )),
            None
        );
        assert_eq!(
            routing_correlation(&format!("{FROM_PARENT_MARK}corr={token}abcd")),
            None
        );
    }

    #[test]
    fn bound_reply_preserves_route_attempt_and_brief_and_separates_completion() {
        let temp = tempfile::tempdir().expect("tempdir");
        let home = temp.path().join("home");
        let state = home.join("state");
        let recipient = temp.path().join("recipient");
        fs::create_dir_all(&state).expect("state");
        fs::create_dir(&recipient).expect("recipient");
        let correlation = create_bound(
            &home,
            &state,
            "task",
            "question",
            &ReplyBinding {
                message_id: Some("message-1"),
                parent_task_id: Some("parent"),
                recipient_task_id: Some("task"),
                recipient_home: Some(&recipient),
                attempt_id: Some("attempt-2"),
                attempt_generation: Some(2),
                brief_revision: Some(3),
            },
        )
        .expect("bound reply");
        let record = path(&state, &correlation);
        assert_eq!(record_get(&record, "message_id"), "message-1");
        assert_eq!(record_get(&record, "request_id"), correlation);
        assert_eq!(record_get(&record, "parent_task_id"), "parent");
        assert_eq!(record_get(&record, "attempt_id"), "attempt-2");
        assert_eq!(record_get(&record, "attempt_generation"), "2");
        assert_eq!(record_get(&record, "brief_revision"), "3");
        confirm_delivery(&state, &correlation).expect("delivered");
        acknowledge(&state, &correlation).expect("acknowledged");
        assert!(complete(&state, &correlation).is_err());
        let wrong_recipient = temp.path().join("other/recipient");
        fs::create_dir_all(&wrong_recipient).expect("same basename recipient");
        for (message_id, kind, task_home) in [
            ("copied-request", "task-note", &recipient),
            ("wrong-home-response", "blocked", &wrong_recipient),
        ] {
            crate::operational_input::persist_message_envelope(
                &state,
                &crate::lifecycle::subagent_model::MessageEnvelope {
                    schema_version: crate::lifecycle::subagent_model::SCHEMA_VERSION,
                    message_id: message_id.into(),
                    task_id: "task".into(),
                    task_home: Some(task_home.to_string_lossy().into_owned()),
                    parent_home: Some(home.to_string_lossy().into_owned()),
                    attempt: Some(crate::lifecycle::subagent_model::Attempt {
                        id: "attempt-2".into(),
                        generation: 2,
                        brief_revision: 3,
                    }),
                    parent_id: Some("parent".into()),
                    sender: "task".into(),
                    recipient: "parent".into(),
                    brief_revision: Some(3),
                    kind: kind.into(),
                    correlation_id: correlation.clone(),
                    created_at: "2026-09-15T00:00:00Z".into(),
                    summary: "must not settle".into(),
                    artifact: None,
                    acknowledgement: crate::lifecycle::subagent_model::Acknowledgement::Pending,
                    automatic_wake: None,
                },
            )
            .expect("non-settling envelope");
        }
        tick(&state, temp.path(), |_| "unknown");
        assert!(record_get(&record, "responded_epoch").is_empty());
        crate::operational_input::persist_message_envelope(
            &state,
            &crate::lifecycle::subagent_model::MessageEnvelope {
                schema_version: crate::lifecycle::subagent_model::SCHEMA_VERSION,
                message_id: "response-1".into(),
                task_id: "task".into(),
                task_home: Some(recipient.to_string_lossy().into_owned()),
                parent_home: Some(home.to_string_lossy().into_owned()),
                attempt: Some(crate::lifecycle::subagent_model::Attempt {
                    id: "attempt-2".into(),
                    generation: 2,
                    brief_revision: 3,
                }),
                parent_id: Some("parent".into()),
                sender: "task".into(),
                recipient: "parent".into(),
                brief_revision: Some(3),
                kind: "blocked".into(),
                correlation_id: correlation.clone(),
                created_at: "2026-09-15T00:00:00Z".into(),
                summary: "needs input".into(),
                artifact: None,
                acknowledgement: crate::lifecycle::subagent_model::Acknowledgement::Pending,
                automatic_wake: None,
            },
        )
        .expect("response envelope");
        tick(&state, temp.path(), |_| "unknown");
        assert_eq!(record_get(&record, "resolved_via"), "envelope");
        assert!(!record_get(&record, "responded_epoch").is_empty());
        assert!(record_get(&record, "completed_epoch").is_empty());
        complete(&state, &correlation).expect("explicit completion");
        assert!(!record_get(&record, "completed_epoch").is_empty());
    }

    #[test]
    fn identity_binding_and_receipt_order_fail_closed() {
        let temp = tempfile::tempdir().expect("tempdir");
        let state = temp.path().join("state");
        fs::create_dir(&state).expect("state");
        assert!(create(temp.path(), &state, "../task", "request").is_err());
        for binding in [
            ReplyBinding {
                attempt_id: Some("attempt-1"),
                ..ReplyBinding::default()
            },
            ReplyBinding {
                attempt_id: Some("attempt-1"),
                attempt_generation: Some(0),
                ..ReplyBinding::default()
            },
            ReplyBinding {
                brief_revision: Some(0),
                ..ReplyBinding::default()
            },
            ReplyBinding {
                recipient_home: Some(Path::new("relative-home")),
                ..ReplyBinding::default()
            },
            ReplyBinding {
                message_id: Some("../message"),
                ..ReplyBinding::default()
            },
        ] {
            assert!(create_bound(temp.path(), &state, "task", "request", &binding).is_err());
        }

        assert!(acknowledge(&state, "missing").is_err());
        assert!(complete(&state, "missing").is_err());
        let correlation = create(temp.path(), &state, "task", "request").expect("create");
        assert!(acknowledge(&state, &correlation).is_err());
        assert!(complete(&state, &correlation).is_err());
        prepare_delivery(&state, &correlation).expect("prepare");
        confirm_delivery(&state, &correlation).expect("confirm");
        acknowledge(&state, &correlation).expect("acknowledge");
        acknowledge(&state, &correlation).expect("idempotent acknowledge");
        assert!(!record_get(&path(&state, &correlation), "acknowledged_epoch").is_empty());
        fs::write(
            state.join("task.status"),
            format!("done: corr={correlation} result\n"),
        )
        .expect("response");
        tick(&state, temp.path(), |_| "unknown");
        complete(&state, &correlation).expect("complete");
        complete(&state, &correlation).expect("idempotent complete");
        assert!(!record_get(&path(&state, &correlation), "completed_epoch").is_empty());
    }

    #[test]
    fn stale_generation_escalates_without_reinjecting_into_replacement() {
        use crate::lifecycle::subagent_model::{
            ArtifactKind, AssignmentRole, TaskRecord, write_meta,
        };

        let temp = tempfile::tempdir().expect("tempdir");
        let home = temp.path().join("home");
        let state = home.join("state");
        fs::create_dir_all(&state).expect("state");
        let root = format!("root-home:{}", home.display());
        let mut task = TaskRecord::new(
            "task".into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            root.clone(),
            root,
            home.to_string_lossy().into_owned(),
        );
        task.owner_state = Some(state.to_string_lossy().into_owned());
        task.parent_state = task.owner_state.clone();
        let initial = task.attempt.clone().expect("attempt");
        fs::write(
            state.join("task.meta"),
            write_meta("", &task).expect("metadata"),
        )
        .expect("write metadata");
        let correlation = create_bound(
            &home,
            &state,
            "task",
            "request",
            &ReplyBinding {
                parent_task_id: Some("parent"),
                recipient_task_id: Some("task"),
                recipient_home: Some(&home),
                attempt_id: Some(&initial.id),
                attempt_generation: Some(initial.generation),
                brief_revision: Some(initial.brief_revision),
                ..ReplyBinding::default()
            },
        )
        .expect("pending reply");
        confirm_delivery(&state, &correlation).expect("delivery");
        let pending = path(&state, &correlation);
        record_set(&pending, "request_turn_completed_epoch", "1").expect("turn complete");
        record_set(&pending, "grace_secs", "0").expect("grace");

        task.prior_attempts
            .push(task.attempt.take().expect("old attempt"));
        task.attempt = Some(crate::lifecycle::subagent_model::Attempt {
            id: "replacement".into(),
            generation: 2,
            brief_revision: 1,
        });
        fs::write(
            state.join("task.meta"),
            write_meta("", &task).expect("replacement metadata"),
        )
        .expect("write replacement");
        send_recovery(temp.path(), &pending, &correlation).expect("bounded escalation");
        assert_eq!(record_get(&pending, "phase"), "escalated");
        assert!(record_get(&pending, "recovery_attempted_epoch").is_empty());
        assert!(
            fs::read_to_string(state.join("task.status"))
                .expect("escalation")
                .contains("pending-reply-stale-binding")
        );
    }
}
