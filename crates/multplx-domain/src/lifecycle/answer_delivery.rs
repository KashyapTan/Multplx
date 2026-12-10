//! Owner-local delivery of accepted human answers.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::SystemTime;

use multplx_core::filesystem::{
    TransitionWrite, atomic_replace, cleanup_regular, read_bounded_regular,
};
use multplx_core::identifiers::TaskId;
use multplx_core::locks::DirectoryLock;
use multplx_core::process::SystemProcessProbe;
use multplx_core::wake::{WakeKind, WakeQueue};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};

use super::parent_channel::{
    HumanAnswerDisposition, HumanAnswerRecord, LOCK_TIMEOUT, record_state, task_record,
};
use super::pending_reply::{self, AnswerReplyStatus};
use super::subagent_model::{Acknowledgement, Attempt, MessageEnvelope, TaskRecord};

const MAX_ANSWER_BYTES: usize = 128 * 1024;
use multplx_core::supervision::ANSWER_DELIVERY_DIRECTORY as PENDING_DIRECTORY;

#[derive(Clone, Debug, Deserialize, Serialize, Eq, PartialEq)]
#[serde(deny_unknown_fields)]
pub struct AnswerDelivery {
    pub correlation_id: String,
    pub envelope: Option<MessageEnvelope>,
}

#[derive(Deserialize, Serialize)]
#[serde(deny_unknown_fields)]
struct Intent {
    task_id: TaskId,
    answer_id: TaskId,
    notified: bool,
}

#[derive(Serialize)]
pub struct AnswerDeliveryView {
    pub answer_id: String,
    pub question_id: String,
    pub brief_revision: u64,
    pub attempt: Option<Attempt>,
    pub correlation_id: Option<String>,
    pub owner_notified: bool,
    #[serde(flatten)]
    pub status: AnswerReplyStatus,
}

pub(super) fn answer_path(state: &Path, task: &str, answer: &str) -> PathBuf {
    state
        .join("human-answers")
        .join(task)
        .join(format!("{answer}.json"))
}

pub(super) fn read_answer(
    state: &Path,
    task: &str,
    answer: &str,
) -> Result<HumanAnswerRecord, String> {
    let task = TaskId::parse(task).map_err(|error| error.to_string())?;
    let answer = TaskId::parse(answer).map_err(|error| error.to_string())?;
    let task = task.as_str();
    let answer = answer.as_str();
    let record: HumanAnswerRecord = read_json(&answer_path(state, task, answer), MAX_ANSWER_BYTES)?;
    if record.schema_version != super::parent_channel::SCHEMA_VERSION
        || record.task_id != task
        || record.answer_id != answer
    {
        return Err("human answer path and record identity disagree".into());
    }
    if let Some(delivery) = &record.delivery {
        let correlation = &delivery.correlation_id;
        if correlation.len() != 16
            || !correlation.bytes().all(|byte| byte.is_ascii_hexdigit())
            || delivery.envelope.as_ref().is_some_and(|envelope| {
                envelope.correlation_id != *correlation
                    || envelope.message_id != format!("reply-{correlation}")
                    || envelope.task_id != task
                    || envelope.brief_revision != Some(record.brief_revision)
                    || envelope.attempt.is_none()
            })
        {
            return Err("invalid accepted answer delivery identity".into());
        }
    }
    Ok(record)
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path, limit: usize) -> Result<T, String> {
    serde_json::from_slice(&read_bounded_regular(path, limit).map_err(|error| error.to_string())?)
        .map_err(|error| format!("invalid {}: {error}", path.display()))
}

fn identity(task: &str, answer: &str) -> String {
    // NUL cannot occur in either validated ID, so embedded hyphens are unambiguous.
    format!("{:x}", Sha256::digest(format!("{task}\0{answer}")))
}

pub(super) fn operation_id(task: &str, answer: &str) -> String {
    format!("human-answer-v2-{}", identity(task, answer))
}

pub(super) fn transition_present(state: &Path, operation: &str) -> Result<bool, String> {
    state
        .join(".transitions")
        .join(format!("{operation}.json"))
        .try_exists()
        .map_err(|error| error.to_string())
}

pub(super) fn recover_accepted(state: &Path, record: &HumanAnswerRecord) -> Result<(), String> {
    let operation = if record.delivery.is_some() {
        operation_id(&record.task_id, &record.answer_id)
    } else {
        format!("human-answer-{}-{}", record.task_id, record.answer_id)
    };
    if !transition_present(state, &operation)? {
        return Err("accepted human answer is missing its canonical transition receipt".into());
    }
    let receipt: serde_json::Value = read_json(
        &state.join(".transitions").join(format!("{operation}.json")),
        16 * 1024 * 1024,
    )?;
    if receipt["committed"] != true {
        multplx_core::filesystem::recover_transition(state, &operation)
            .map_err(|error| error.to_string())?;
    }
    Ok(())
}

fn intent_path(state: &Path, correlation: &str) -> PathBuf {
    state
        .join(PENDING_DIRECTORY)
        .join(format!("{correlation}.json"))
}

fn lock_task(state: &Path, task: &str) -> Result<DirectoryLock, String> {
    DirectoryLock::acquire_wait(
        state.join(format!(".{task}.identity.lock")),
        &SystemProcessProbe::default(),
        LOCK_TIMEOUT,
    )
    .map_err(|error| error.to_string())
}

pub(super) fn bind(
    state: &Path,
    task: &TaskRecord,
    record: &HumanAnswerRecord,
    attempt: Option<&Attempt>,
) -> Result<AnswerDelivery, String> {
    let correlation_id = pending_reply::new_id();
    if intent_path(state, &correlation_id).exists()
        || pending_reply::path(state, &correlation_id).exists()
    {
        return Err("answer delivery correlation conflicts with retained state".into());
    }
    let envelope = if let Some(attempt) = attempt {
        let parent = task
            .parent_id
            .as_ref()
            .ok_or("answer task has no parent identity")?;
        let parent_home = task
            .parent_home
            .as_ref()
            .ok_or("answer task has no parent home")?;
        let task_home = task
            .owner_home
            .as_ref()
            .ok_or("answer task has no worker home")?;
        let created_at = time::OffsetDateTime::from_unix_timestamp(
            record
                .recorded_epoch
                .try_into()
                .map_err(|_| "invalid answer time")?,
        )
        .map_err(|error| error.to_string())?
        .format(&time::format_description::well_known::Rfc3339)
        .map_err(|error| error.to_string())?;
        let record = MessageEnvelope {
            schema_version: super::subagent_model::SCHEMA_VERSION,
            message_id: format!("reply-{correlation_id}"),
            task_id: task.task_id.clone(),
            task_home: Some(task_home.clone()),
            parent_home: Some(parent_home.clone()),
            attempt: Some(attempt.clone()),
            parent_id: Some(parent.clone()),
            sender: parent.clone(),
            recipient: task.task_id.clone(),
            brief_revision: Some(record.brief_revision),
            kind: "human-decision".into(),
            correlation_id: correlation_id.clone(),
            created_at,
            summary: format!(
                "Accepted human decision for question {} (brief {}, answer {}): {}",
                record.question_id, record.brief_revision, record.answer_id, record.answer
            ),
            artifact: None,
            acknowledgement: Acknowledgement::Pending,
            automatic_wake: None,
        };
        record.validate_current(task, parent, &task.task_id)?;
        Some(record)
    } else {
        None
    };
    Ok(AnswerDelivery {
        correlation_id,
        envelope,
    })
}

pub(super) fn intent_write(
    state: &Path,
    answer: &HumanAnswerRecord,
) -> Result<TransitionWrite, String> {
    let delivery = answer
        .delivery
        .as_ref()
        .ok_or("missing accepted answer intent")?;
    let path = intent_path(state, &delivery.correlation_id);
    fs::create_dir_all(state.join(PENDING_DIRECTORY)).map_err(|error| error.to_string())?;
    let intent = Intent {
        task_id: TaskId::parse(&answer.task_id).map_err(|error| error.to_string())?,
        answer_id: TaskId::parse(&answer.answer_id).map_err(|error| error.to_string())?,
        notified: false,
    };
    Ok(TransitionWrite {
        path: path
            .strip_prefix(state)
            .map_err(|error| error.to_string())?
            .to_owned(),
        before: None,
        after: serde_json::to_vec(&intent).map_err(|error| error.to_string())?,
    })
}

pub(super) fn notify_accepted(state: &Path, answer: &HumanAnswerRecord) -> Result<(), String> {
    let intent = if let Some(delivery) = answer.delivery.as_ref() {
        let path = intent_path(state, &delivery.correlation_id);
        if !path.try_exists().map_err(|error| error.to_string())? {
            // Settled intents have already published their wake.
            return Ok(());
        }
        let intent: Intent = read_json(&path, 4096)?;
        if intent.task_id.as_str() != answer.task_id
            || intent.answer_id.as_str() != answer.answer_id
        {
            return Err("answer notification intent does not match the accepted answer".into());
        }
        if intent.notified {
            return Ok(());
        }
        Some((path, intent))
    } else {
        None
    };
    if !current(state, &task_record(state, &answer.task_id)?, answer) {
        return Ok(());
    }
    let answer_record = answer_path(state, &answer.task_id, &answer.answer_id);
    let payload = format!(
        "human-answer: task={} question={} brief={} answer-record={}",
        answer.task_id,
        answer.question_id,
        answer.brief_revision,
        answer_record.display()
    );
    // Answer IDs are caller-chosen within a task. Revision and attempt are
    // immutable for that pair, and are included in the key as independent inputs.
    let binding = serde_json::to_vec(&(
        &answer.task_id,
        &answer.answer_id,
        &answer.question_id,
        answer.brief_revision,
        &answer.workflow_revision,
        answer
            .delivery
            .as_ref()
            .and_then(|d| d.envelope.as_ref())
            .and_then(|envelope| envelope.attempt.as_ref()),
    ))
    .map_err(|error| error.to_string())?;
    let key = format!("human-answer-v2-{:x}", Sha256::digest(binding));
    let legacy = answer
        .delivery
        .is_none()
        .then(|| format!("human-answer-{}", answer.answer_id));
    WakeQueue::new(state)
        .append_once_matching_legacy(
            WakeKind::Signal,
            &key,
            &payload,
            legacy.as_deref(),
            SystemTime::now(),
            &SystemProcessProbe::default(),
        )
        .map_err(|error| error.to_string())?;
    if let Some((path, mut intent)) = intent {
        intent.notified = true;
        atomic_replace(
            &path,
            &serde_json::to_vec(&intent).map_err(|error| error.to_string())?,
            0o600,
        )
        .map_err(|error| error.to_string())?;
    }
    Ok(())
}

fn current(state: &Path, task: &TaskRecord, answer: &HumanAnswerRecord) -> bool {
    let envelope = answer
        .delivery
        .as_ref()
        .and_then(|delivery| delivery.envelope.as_ref());
    let current_state = record_state(task)
        .ok()
        .and_then(|path| fs::canonicalize(path).ok());
    current_state.as_deref() == Some(state)
        && task.accepted_brief_revision == Some(answer.brief_revision)
        && task.schedule.decisions.iter().any(|decision| {
            decision.task_id == answer.task_id
                && decision.id == answer.question_id
                && decision.brief_revision == answer.brief_revision
                && decision.workflow_revision == answer.workflow_revision
                && decision.answer.as_deref() == Some(&answer.answer)
        })
        && envelope.is_none_or(|envelope| {
            task.parent_id.as_deref().is_some_and(|parent| {
                envelope
                    .validate_current(task, parent, &task.task_id)
                    .is_ok()
            })
        })
}

pub fn inspect_answer(
    state: &Path,
    answer: &HumanAnswerRecord,
) -> Result<AnswerDeliveryView, String> {
    let state = fs::canonicalize(state).map_err(|error| error.to_string())?;
    let delivery = answer.delivery.as_ref();
    let envelope = delivery.and_then(|delivery| delivery.envelope.as_ref());
    let correlation_id = delivery.map(|delivery| delivery.correlation_id.clone());
    let owner_notified = if let Some(correlation) = &correlation_id {
        let path = intent_path(&state, correlation);
        if path.try_exists().map_err(|error| error.to_string())? {
            read_json::<Intent>(&path, 4096)?.notified
        } else {
            // A superseded intent can be retired without publishing its wake.
            task_record(&state, &answer.task_id).is_ok_and(|task| current(&state, &task, answer))
        }
    } else {
        false
    };
    let status = if answer.disposition == HumanAnswerDisposition::Historical {
        AnswerReplyStatus::Superseded
    } else if let Some(envelope) = envelope {
        let status = pending_reply::answer_status(&state, &envelope.correlation_id);
        if matches!(
            status,
            AnswerReplyStatus::Pending | AnswerReplyStatus::Uncertain { .. }
        ) && !task_record(&state, &answer.task_id)
            .is_ok_and(|task| current(&state, &task, answer))
        {
            AnswerReplyStatus::Superseded
        } else {
            status
        }
    } else if correlation_id.is_some() && !owner_notified {
        AnswerReplyStatus::Pending
    } else {
        AnswerReplyStatus::Recorded
    };
    Ok(AnswerDeliveryView {
        answer_id: answer.answer_id.clone(),
        question_id: answer.question_id.clone(),
        brief_revision: answer.brief_revision,
        attempt: envelope.and_then(|envelope| envelope.attempt.clone()),
        correlation_id: envelope.map(|envelope| envelope.correlation_id.clone()),
        owner_notified,
        status,
    })
}

pub(super) fn inspect_task(state: &Path, task: &str) -> Result<Vec<AnswerDeliveryView>, String> {
    let directory = state.join("human-answers").join(task);
    let entries = match fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(Vec::new()),
        Err(error) => return Err(error.to_string()),
    };
    let mut paths: Vec<_> = entries
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .collect();
    paths.sort();
    paths
        .into_iter()
        .take(64)
        .map(|path| {
            let name = path
                .file_stem()
                .and_then(|name| name.to_str())
                .ok_or("invalid answer record filename")?;
            inspect_answer(state, &read_answer(state, task, name)?)
        })
        .collect()
}

fn has_pending(state: &Path) -> bool {
    fs::read_dir(state.join(PENDING_DIRECTORY)).is_ok_and(|mut entries| {
        entries.any(|entry| {
            entry.is_ok_and(|entry| entry.path().extension().is_some_and(|ext| ext == "json"))
        })
    })
}

pub(super) fn maintenance_retirement_clear(state: &Path, task: Option<&str>) -> Result<(), String> {
    let directory = state.join(PENDING_DIRECTORY);
    let entries = match fs::read_dir(directory) {
        Ok(entries) => entries,
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(error) => return Err(error.to_string()),
    };
    for (index, entry) in entries.enumerate() {
        if index >= 4096 {
            return Err("answer handoffs exceed bounded maintenance preview; retained".into());
        }
        let entry = entry.map_err(|error| error.to_string())?;
        let intent: Intent = read_json(&entry.path(), 4096)?;
        if task.is_none_or(|task| task == intent.task_id.as_str()) {
            return Err(format!(
                "pending answer {} for {}; retained",
                intent.answer_id, intent.task_id
            ));
        }
    }
    Ok(())
}

fn reconcile_one<T>(
    state: &Path,
    path: &Path,
    resolve: &mut impl FnMut(&TaskRecord, &str) -> Result<Option<T>, String>,
    submit: &mut impl FnMut(T, &str) -> Result<(), String>,
) -> Result<(), String> {
    let initial: Intent = read_json(path, 4096)?;
    let task_id = initial.task_id.as_str();
    let answer_id = initial.answer_id.as_str();
    let _lock = lock_task(state, task_id)?;
    if !path.try_exists().map_err(|error| error.to_string())? {
        return Ok(());
    }
    let operation = operation_id(task_id, answer_id);
    let answer_file = answer_path(state, task_id, answer_id);
    if !answer_file
        .try_exists()
        .map_err(|error| error.to_string())?
    {
        multplx_core::filesystem::recover_transition(state, &operation)
            .map_err(|error| error.to_string())?;
    }
    let answer = read_answer(state, task_id, answer_id)?;
    let delivery = answer
        .delivery
        .as_ref()
        .ok_or("pending answer lacks a delivery intent")?;
    if intent_path(state, &delivery.correlation_id) != path
        || answer.disposition != HumanAnswerDisposition::Accepted
    {
        return Err("pending answer intent identity conflicts with accepted answer".into());
    }
    recover_accepted(state, &answer)?;
    let task = task_record(state, task_id)?;
    if !current(state, &task, &answer) {
        pending_reply::mark_answer_superseded(state, &delivery.correlation_id)?;
        return cleanup_regular(path).map_err(|error| error.to_string());
    }
    notify_accepted(state, &answer)?;
    let Some(envelope) = delivery.envelope.as_ref() else {
        return cleanup_regular(path).map_err(|error| error.to_string());
    };
    let correlation = &envelope.correlation_id;
    pending_reply::ensure_answer_reply(state, envelope)?;
    crate::operational_input::persist_message_envelope(state, envelope)?;
    match pending_reply::reconcile_answer_reply(state, correlation)? {
        AnswerReplyStatus::Acknowledged | AnswerReplyStatus::Abandoned => {
            cleanup_regular(path).map_err(|error| error.to_string())?;
        }
        AnswerReplyStatus::Uncertain { submission_token } => {
            let key = format!("answer-delivery-{correlation}-{submission_token}");
            WakeQueue::new(state)
                .append_once(
                    WakeKind::Check, &key,
                    &format!("human-answer-delivery-uncertain: task={task_id} answer={answer_id}; inspect the current delivery before recovery"),
                    SystemTime::now(), &SystemProcessProbe::default(),
                )
                .map_err(|error| error.to_string())?;
        }
        AnswerReplyStatus::Pending => {
            // Endpoint discovery and readiness cannot submit input. A failed
            // preflight leaves the intent eligible for a later safe retry.
            use super::subagent_model::WorkState;
            let message = pending_reply::embed_answer(&envelope.summary, correlation);
            if matches!(
                task.schedule.state,
                WorkState::Runnable | WorkState::Running | WorkState::WaitingHuman
            ) && let Some(target) = resolve(&task, &message)?
            {
                pending_reply::begin_answer_submission(state, correlation)?;
                submit(target, &message)?;
                pending_reply::confirm_delivery(state, correlation)?;
                crate::operational_input::advance_message_envelope(
                    state,
                    &envelope.message_id,
                    Acknowledgement::Delivered,
                )?;
            }
        }
        _ => {}
    }
    Ok(())
}

/// Process a bounded rotating batch from the local durable active index.
pub fn reconcile<T>(
    state: &Path,
    limit: usize,
    mut resolve: impl FnMut(&TaskRecord, &str) -> Result<Option<T>, String>,
    mut submit: impl FnMut(T, &str) -> Result<(), String>,
) -> Result<(), String> {
    if !has_pending(state) {
        return Ok(());
    }
    let state = fs::canonicalize(state).map_err(|error| error.to_string())?;
    let cursor_path = state.join(".human-answer-cursor");
    let cursor = fs::read_to_string(&cursor_path).unwrap_or_default();
    let mut paths: Vec<_> = fs::read_dir(state.join(PENDING_DIRECTORY))
        .map_err(|error| error.to_string())?
        .filter_map(Result::ok)
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "json"))
        .collect();
    paths.sort();
    let split = paths.partition_point(|path| {
        path.file_name()
            .is_some_and(|name| name <= std::ffi::OsStr::new(&cursor))
    });
    paths.rotate_left(split);
    let mut first_error = None;
    let mut last = None;
    for path in paths.into_iter().take(limit) {
        if let Err(error) = reconcile_one(&state, &path, &mut resolve, &mut submit) {
            first_error.get_or_insert(error);
        }
        last = Some(path);
    }
    if let Some(last) = last {
        atomic_replace(
            &cursor_path,
            last.file_name().expect("indexed answer").as_encoded_bytes(),
            0o600,
        )
        .map_err(|error| error.to_string())?;
    }
    first_error.map_or(Ok(()), Err)
}

pub fn recover(
    state: &Path,
    task: &str,
    answer: &str,
    token: &str,
    retry: bool,
) -> Result<AnswerDeliveryView, String> {
    let task = TaskId::parse(task).map_err(|error| error.to_string())?;
    let answer = TaskId::parse(answer).map_err(|error| error.to_string())?;
    let state = fs::canonicalize(state).map_err(|error| error.to_string())?;
    let _lock = lock_task(&state, task.as_str())?;
    let record = read_answer(&state, task.as_str(), answer.as_str())?;
    recover_accepted(&state, &record)?;
    let current_task = task_record(&state, task.as_str())?;
    if !current(&state, &current_task, &record) {
        return Err(
            "answer recovery requires the current owner, attempt and accepted brief".into(),
        );
    }
    let delivery = record
        .delivery
        .as_ref()
        .ok_or("answer has no tracked delivery")?;
    let envelope = delivery
        .envelope
        .as_ref()
        .ok_or("answer has no worker route")?;
    pending_reply::ensure_answer_reply(&state, envelope)?;
    pending_reply::recover_answer_submission(&state, &envelope.correlation_id, token, retry)?;
    inspect_answer(&state, &record)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::lifecycle::parent_channel::{bind_human_question, record_human_answer};
    use crate::lifecycle::subagent_model::{ArtifactKind, AssignmentRole, write_meta};
    use std::cell::Cell;

    fn setup(state: &Path, id: &str) -> TaskRecord {
        let home = state.parent().unwrap().display().to_string();
        let root = format!("root-home:{home}");
        let mut task = TaskRecord::new(
            id.into(),
            AssignmentRole::Implementer,
            ArtifactKind::Implementation,
            false,
            root.clone(),
            root,
            home,
        );
        bind_human_question(&mut task, "format", 1, None, "Which format?").unwrap();
        write_task(state, &task);
        task
    }

    fn write_task(state: &Path, task: &TaskRecord) {
        fs::write(
            state.join(format!("{}.meta", task.task_id)),
            write_meta("kind=delivery\n", task).unwrap(),
        )
        .unwrap();
    }

    fn accept(state: &Path, task: &str, id: &str) -> Result<HumanAnswerRecord, String> {
        record_human_answer(state, task, "format", 1, None, id, "JSON")
    }

    fn attempt_response(state: &Path, answer: &HumanAnswerRecord) {
        let request = answer.delivery.as_ref().unwrap().envelope.as_ref().unwrap();
        let mut response = request.clone();
        response.message_id = "worker-got-answer".into();
        response.sender = request.task_id.clone();
        response.recipient = request.sender.clone();
        response.kind = "resolved".into();
        crate::operational_input::persist_message_envelope(state, &response).unwrap();
    }

    #[test]
    fn recover_owner_notification_and_retry_only_before_submission() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        fs::create_dir(state.join(".wake-queue")).unwrap();
        assert!(accept(&state, "worker", "answer").is_err());
        let accepted = read_answer(&state, "worker", "answer").unwrap();
        assert_eq!(accepted.disposition, HumanAnswerDisposition::Accepted);
        assert!(!inspect_answer(&state, &accepted).unwrap().owner_notified);
        assert!(maintenance_retirement_clear(&state, Some("worker")).is_err());

        fs::remove_dir(state.join(".wake-queue")).unwrap();
        // Start a new observation with no live endpoint yet.
        reconcile::<()>(
            &state,
            8,
            |_, _| Ok(None),
            |_, _| panic!("preflight failed"),
        )
        .unwrap();
        let pending = inspect_answer(&state, &accepted).unwrap();
        assert_eq!(pending.status, AnswerReplyStatus::Pending);
        assert!(pending.owner_notified);
        assert!(
            fs::read_to_string(state.join(".wake-queue"))
                .unwrap()
                .contains("human-answers/worker/answer.json")
        );
        assert!(
            pending_reply::pending_correlations_readonly(&state, "worker")
                .unwrap()
                .is_empty()
        );

        // The backend stops returning after the possible submission boundary.
        let sends = Cell::new(0);
        assert!(
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, text| {
                    sends.set(sends.get() + 1);
                    assert!(text.contains("Accepted human decision for question format"));
                    Err("transport interrupted".into())
                }
            )
            .is_err()
        );
        let unknown = inspect_answer(&state, &accepted).unwrap();
        let AnswerReplyStatus::Uncertain { submission_token } = unknown.status else {
            panic!("post-submission interruption should remain uncertain");
        };
        for _ in 0..2 {
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| panic!("blind replay"),
            )
            .unwrap();
        }
        assert_eq!(sends.get(), 1);
        assert!(recover(&state, "worker", "answer", "wrong-token", true).is_err());
        attempt_response(&state, &accepted);
        reconcile(
            &state,
            8,
            |_, _| Ok(Some(())),
            |_, _| panic!("reply reconciled"),
        )
        .unwrap();
        let view = inspect_answer(&state, &accepted).unwrap();
        assert_eq!(view.status, AnswerReplyStatus::Acknowledged);
        let corr = view.correlation_id.unwrap();
        let reply =
            crate::operational_input::read_message_envelope(&state, &format!("reply-{corr}"))
                .unwrap();
        assert_eq!(reply.acknowledgement, Acknowledgement::Answered);
        assert!(!has_pending(&state));
        assert!(recover(&state, "worker", "answer", &submission_token, true).is_err());
    }

    #[test]
    fn confirmed_transport_repairs_its_reply_record_without_resubmission() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        let answer = accept(&state, "worker", "answer").unwrap();
        assert!(
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| Err("interrupted".into())
            )
            .is_err()
        );
        let request = answer.delivery.as_ref().unwrap().envelope.as_ref().unwrap();
        let marker = pending_reply::directory(&state)
            .join(format!(".delivery-confirmed-{}", request.correlation_id));
        // The transport receipt survived while its pending-reply commit did not.
        fs::write(&marker, "confirmed=123\n").unwrap();
        for _ in 0..2 {
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| panic!("confirmed input must not replay"),
            )
            .unwrap();
        }
        assert!(!marker.exists());
        let delivered =
            crate::operational_input::read_message_envelope(&state, &request.message_id).unwrap();
        assert_eq!(delivered.acknowledgement, Acknowledgement::Delivered);
        assert_eq!(
            inspect_answer(&state, &answer).unwrap().status,
            AnswerReplyStatus::Submitted
        );
    }

    #[test]
    fn a_legacy_question_without_attempt_binding_records_without_replay() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        let mut task = setup(&state, "worker");
        task.schedule.decisions[0].attempt = None;
        write_task(&state, &task);
        let answer = accept(&state, "worker", "answer").unwrap();
        assert_eq!(answer.disposition, HumanAnswerDisposition::Accepted);
        assert!(has_pending(&state));
        reconcile(
            &state,
            8,
            |_, _| Ok(Some(())),
            |_, _| panic!("legacy question has no worker binding"),
        )
        .unwrap();
        assert!(!has_pending(&state));
        assert_eq!(
            inspect_answer(&state, &answer).unwrap().status,
            AnswerReplyStatus::Recorded
        );
    }

    #[test]
    fn exact_receipt_acknowledges_an_uncertain_answer_without_claiming_completion() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        let answer = accept(&state, "worker", "answer").unwrap();
        assert!(
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| Err("uncertain".into())
            )
            .is_err()
        );

        let request = answer.delivery.as_ref().unwrap().envelope.as_ref().unwrap();
        let mut response = request.clone();
        response.kind = "working".into();
        response.sender = request.task_id.clone();
        response.recipient = request.sender.clone();
        fs::create_dir(state.join("evidence")).unwrap();
        for (message, correlation) in [
            ("wrong-receipt", "0000000000000000"),
            ("correct-receipt", request.correlation_id.as_str()),
        ] {
            response.message_id = message.into();
            response.correlation_id = correlation.into();
            crate::operational_input::persist_message_envelope(&state, &response).unwrap();
            fs::write(
                state
                    .join("evidence")
                    .join(format!("worker-{message}.json")),
                serde_json::to_vec(&serde_json::json!({
                    "accepted": true,
                    "envelope": response,
                    "reply_disposition": "acknowledged",
                }))
                .unwrap(),
            )
            .unwrap();
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| panic!("blind replay"),
            )
            .unwrap();
            let status = inspect_answer(&state, &answer).unwrap().status;
            if message == "wrong-receipt" {
                assert!(matches!(status, AnswerReplyStatus::Uncertain { .. }));
            } else {
                assert_eq!(status, AnswerReplyStatus::Acknowledged);
            }
        }
        let delivered =
            crate::operational_input::read_message_envelope(&state, &request.message_id).unwrap();
        assert_eq!(delivered.acknowledgement, Acknowledgement::Acknowledged);
        assert_eq!(
            task_record(&state, "worker").unwrap().schedule.state,
            super::super::subagent_model::WorkState::Runnable
        );
    }

    #[test]
    fn uncertain_submission_requires_the_current_token_and_current_attempt() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        let accepted = accept(&state, "worker", "answer").unwrap();
        let send_unknown = || {
            assert!(
                reconcile(
                    &state,
                    8,
                    |_, _| Ok(Some(())),
                    |_, _| Err("uncertain".into())
                )
                .is_err()
            );
            let AnswerReplyStatus::Uncertain { submission_token } =
                inspect_answer(&state, &accepted).unwrap().status
            else {
                panic!("submission must be uncertain");
            };
            submission_token
        };
        let first = send_unknown();
        let pending = recover(&state, "worker", "answer", &first, true).unwrap();
        assert_eq!(pending.status, AnswerReplyStatus::Pending);
        let second = send_unknown();
        assert_ne!(first, second);
        assert!(recover(&state, "worker", "answer", &first, true).is_err());

        // Retain the previous question but replace its execution at the same brief.
        let mut task = task_record(&state, "worker").unwrap();
        task.attempt.as_mut().unwrap().id = "replacement".into();
        task.attempt.as_mut().unwrap().generation = 2;
        write_task(&state, &task);
        assert!(recover(&state, "worker", "answer", &second, true).is_err());
        reconcile(
            &state,
            8,
            |_, _| Ok(Some(())),
            |_, _| panic!("stale attempt"),
        )
        .unwrap();
        assert_eq!(
            inspect_answer(&state, &accepted).unwrap().status,
            AnswerReplyStatus::Superseded
        );
        assert!(!has_pending(&state));
    }

    #[test]
    fn inspection_and_delivery_reject_corrupt_answer_identity() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        let mut answer = accept(&state, "worker", "answer").unwrap();
        let path = answer_path(&state, "worker", "answer");
        answer.delivery.as_mut().unwrap().correlation_id = "../unrelated".into();
        fs::write(&path, serde_json::to_vec(&answer).unwrap()).unwrap();
        assert!(
            inspect_task(&state, "worker")
                .err()
                .unwrap()
                .contains("invalid accepted answer delivery identity")
        );
        assert!(
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| panic!("corrupt intent was routed")
            )
            .is_err()
        );
        assert!(has_pending(&state));

        answer.task_id = "another-task".into();
        fs::write(path, serde_json::to_vec(&answer).unwrap()).unwrap();
        assert!(
            inspect_task(&state, "worker")
                .err()
                .unwrap()
                .contains("path and record identity disagree")
        );
    }

    #[test]
    fn bounded_batches_deliver_other_answers_while_one_worker_is_paused() {
        use super::super::subagent_model::WorkState;
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "paused-worker");
        setup(&state, "ready-worker");
        let paused = accept(&state, "paused-worker", "answer").unwrap();
        let ready = accept(&state, "ready-worker", "answer").unwrap();
        let mut paused_task = task_record(&state, "paused-worker").unwrap();
        paused_task.schedule.state = WorkState::WaitingExternal;
        paused_task.schedule.waiting_condition = Some("paused".into());
        write_task(&state, &paused_task);

        let mut submitted = Vec::new();
        for _ in 0..2 {
            reconcile(
                &state,
                1,
                |task, _| Ok(Some(task.task_id.clone())),
                |target, _| {
                    submitted.push(target);
                    Ok(())
                },
            )
            .unwrap();
        }
        assert_eq!(submitted, ["ready-worker"]);
        assert_eq!(
            inspect_answer(&state, &paused).unwrap().status,
            AnswerReplyStatus::Pending
        );
        assert_eq!(
            inspect_answer(&state, &ready).unwrap().status,
            AnswerReplyStatus::Submitted
        );

        paused_task.schedule.state = WorkState::Running;
        paused_task.schedule.waiting_condition = None;
        write_task(&state, &paused_task);
        for _ in 0..2 {
            reconcile(
                &state,
                1,
                |task, _| Ok(Some(task.task_id.clone())),
                |target, _| {
                    submitted.push(target);
                    Ok(())
                },
            )
            .unwrap();
        }
        assert_eq!(submitted, ["ready-worker", "paused-worker"]);
    }

    #[test]
    fn abandoning_the_current_uncertainty_keeps_the_decision_and_ends_retries() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        setup(&state, "worker");
        let answer = accept(&state, "worker", "answer").unwrap();
        assert!(
            reconcile(
                &state,
                8,
                |_, _| Ok(Some(())),
                |_, _| Err("uncertain".into())
            )
            .is_err()
        );
        let AnswerReplyStatus::Uncertain { submission_token } =
            inspect_answer(&state, &answer).unwrap().status
        else {
            panic!("submission must be uncertain");
        };
        assert_eq!(
            recover(&state, "worker", "answer", &submission_token, false)
                .unwrap()
                .status,
            AnswerReplyStatus::Abandoned
        );
        reconcile(
            &state,
            8,
            |_, _| Ok(Some(())),
            |_, _| panic!("abandoned answer replayed"),
        )
        .unwrap();
        assert!(!has_pending(&state));
        assert_eq!(
            task_record(&state, "worker").unwrap().schedule.decisions[0]
                .answer
                .as_deref(),
            Some("JSON")
        );
        assert_eq!(
            inspect_task(&state, "worker").unwrap()[0].status,
            AnswerReplyStatus::Abandoned
        );
    }

    #[test]
    fn task_scoped_answer_ids_and_hyphens_do_not_collide() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        let pairs = [
            ("first", "same-id"),
            ("second", "same-id"),
            ("three-part", "id"),
            ("three", "part-id"),
        ];
        for (task, id) in pairs {
            setup(&state, task);
            assert_eq!(
                accept(&state, task, id).unwrap().disposition,
                HumanAnswerDisposition::Accepted
            );
        }
        let queue_before = fs::read_to_string(state.join(".wake-queue")).unwrap();
        assert_eq!(queue_before.lines().count(), pairs.len());
        for (task, id) in pairs {
            assert_eq!(
                accept(&state, task, id).unwrap().disposition,
                HumanAnswerDisposition::Accepted
            );
        }
        assert_eq!(
            fs::read_to_string(state.join(".wake-queue")).unwrap(),
            queue_before
        );
    }

    #[test]
    fn legacy_wake_is_reused_only_for_its_original_answer() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().canonicalize().unwrap().join("state");
        fs::create_dir(&state).unwrap();
        let first = setup(&state, "first");
        let second = setup(&state, "second");
        let mut answers = Vec::new();
        for mut task in [first, second] {
            task.answer_decision("format", 1, None, "JSON".into())
                .unwrap();
            write_task(&state, &task);
            let answer = HumanAnswerRecord {
                schema_version: super::super::parent_channel::SCHEMA_VERSION,
                answer_id: "same".into(),
                task_id: task.task_id,
                question_id: "format".into(),
                brief_revision: 1,
                workflow_revision: None,
                answer: "JSON".into(),
                recorded_epoch: 1,
                disposition: HumanAnswerDisposition::Accepted,
                reason: None,
                delivery: None,
            };
            answers.push(answer);
        }
        let queue = WakeQueue::new(state.clone());
        let first_path = answer_path(&state, "first", "same");
        queue
            .append_once(
                WakeKind::Signal,
                "human-answer-same",
                &format!(
                    "human-answer: task=first question=format brief=1 answer-record={}",
                    first_path.display()
                ),
                SystemTime::now(),
                &SystemProcessProbe::default(),
            )
            .unwrap();
        for _ in 0..2 {
            for answer in &answers {
                notify_accepted(&state, answer).unwrap();
            }
        }
        let wakes = fs::read_to_string(state.join(".wake-queue")).unwrap();
        assert_eq!(wakes.lines().count(), 2);
        assert!(wakes.contains("human-answer-same"));
        assert!(wakes.contains("human-answer-v2-"));
    }

    #[test]
    fn new_answer_to_prior_attempt_question_stays_historical() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path().join("state");
        fs::create_dir(&state).unwrap();
        let mut task = setup(&state, "worker");
        task.attempt.as_mut().unwrap().id = "replacement".into();
        task.attempt.as_mut().unwrap().generation = 2;
        write_task(&state, &task);
        assert_eq!(
            accept(&state, "worker", "stale").unwrap().disposition,
            HumanAnswerDisposition::Historical
        );
        assert!(!has_pending(&state));
    }
}
