//! Read-only observations for native Chat. Hook success and provider controls
//! never depend on this optional projection.
use multplx_core::{
    filesystem::{atomic_replace, read_bounded_regular},
    process::{ProcessProbe, SystemProcessProbe},
};
use serde_json::{Value, json};
use std::{
    fs::OpenOptions,
    io::Write,
    os::unix::fs::{MetadataExt, OpenOptionsExt},
    path::Path,
    sync::LazyLock,
    time::{SystemTime, UNIX_EPOCH},
};

pub(super) fn observe(home: &Path, provider: &str, event: &str, payload: &str) {
    if !cfg!(target_os = "macos") || std::env::var_os("MX_TASK_ID").is_some() {
        return;
    }
    let Ok(value) = serde_json::from_str(payload) else {
        return;
    };
    let _ = record(
        home,
        provider,
        event,
        &value,
        &SystemProcessProbe::default(),
    );
}

fn record(
    home: &Path,
    provider: &str,
    event: &str,
    value: &Value,
    probe: &impl ProcessProbe,
) -> Option<()> {
    let state = home.join("state");
    let route: Value = serde_json::from_slice(
        &read_bounded_regular(state.join("workspace-connection.json"), 16384).ok()?,
    )
    .ok()?;
    let owner = &route["owner"];
    let pid = u32::try_from(owner["pid"].as_u64()?).ok()?;
    if pid <= 1
        || owner["started"].as_str()?.is_empty()
        || route["schema"] != "mx-workspace-connection.v1"
        || route["home"] != home.to_str()?
        || route["state"] != state.to_str()?
        || route["harness"] != provider
        || !value["parent_tool_call_id"].is_null()
        || value["is_background_agent"] == true
    {
        return None;
    }
    // SessionStart can precede .lock. The launcher publishes this connection
    // before opening its exec gate, and the Mac verifies its lifetime again.
    let mut current = std::process::id();
    for _ in 0..10 {
        current = probe.ancestry_row(current).ok()?.parent_pid;
        if current == pid || current <= 1 {
            break;
        }
    }
    if current != pid {
        return None;
    }
    let cursor = provider == "cursor";
    let session = value[if cursor {
        "conversation_id"
    } else {
        "session_id"
    }]
    .as_str()?;
    if session.is_empty()
        || session.len() > 128
        || !session
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    {
        return None;
    }
    let receipt = state.join(format!(".chat-activity-{provider}.json"));
    let mut binding = json!({"schema":"mx-chat-activity.v1", "owner":owner, "provider":provider, "home":home, "sessionID":session});
    if !cursor {
        let path = Path::new(value["transcript_path"].as_str()?);
        if !path.is_absolute() || path.file_name()? != format!("{session}.jsonl").as_str() {
            return None;
        }
        binding["transcriptPath"] = json!(path);
    }
    if event == "session-start" {
        return atomic_replace(receipt, &serde_json::to_vec(&binding).ok()?, 0o600).ok();
    }
    if !cursor
        || serde_json::from_slice::<Value>(&read_bounded_regular(receipt, 8192).ok()?).ok()?
            != binding
    {
        return None;
    }
    append_cursor(
        &state.join(format!(".chat-cursor-{session}.jsonl")),
        session,
        event,
        value,
    )
}

pub(super) fn append_cursor(path: &Path, session: &str, event: &str, value: &Value) -> Option<()> {
    // Cursor's exported JSONL joins thoughts with response text. Consume only
    // public response hooks, never afterAgentThought or the combined export.
    let mut row = cursor_event(event, value)?;
    row["sessionID"] = json!(session);
    row["timestamp"] = json!(
        SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_millis()
    );
    let mut bytes = serde_json::to_vec(&row).ok()?;
    bytes.push(b'\n');
    let mut file = OpenOptions::new()
        .append(true)
        .create(true)
        .mode(0o600)
        .custom_flags((rustix::fs::OFlags::NOFOLLOW | rustix::fs::OFlags::NONBLOCK).bits() as i32)
        .open(path)
        .ok()?;
    let meta = file.metadata().ok()?;
    if !meta.is_file()
        || meta.nlink() != 1
        || meta.uid() != rustix::process::getuid().as_raw()
        || meta.mode() & 0o077 != 0
    {
        return None;
    }
    file.write_all(&bytes).ok()
}

fn public_text(value: &Value) -> Option<String> {
    let text = value.as_str()?;
    if text.is_empty() {
        return None;
    }
    let mut bounded = text.chars().take(8192).collect::<String>();
    let lower = bounded.to_lowercase();
    // Match credential prefixes at word boundaries, as in Swift's ActivityText.
    // An embedded "sk-" is common in task IDs and skill names. Keep hiding
    // standalone prefixes even when the projection cuts off the token.
    static CREDENTIAL: LazyLock<regex::Regex> = LazyLock::new(|| {
        regex::Regex::new(r"\b(?:sk-|gh[pousr]_|github_pat_|xox[baprs]-|akia)")
            .expect("static credential prefix matcher")
    });
    if CREDENTIAL.is_match(&lower)
        || [
            "authorization",
            "password",
            "passwd",
            "secret",
            "token",
            "api_key",
            "api-key",
            "apikey",
            "cookie",
            "private key",
            "bearer ",
            "<think",
            "encrypted_content",
            "multplx_op:",
            "environment_context",
            "[mx-from-",
            "# agents.md instructions",
            ";base64,",
        ]
        .iter()
        .any(|key| lower.contains(key))
    {
        return Some("[Sensitive content hidden]".into());
    }
    if bounded.len() < text.len() {
        bounded.push('…');
    }
    Some(bounded)
}

fn cursor_event(event: &str, value: &Value) -> Option<Value> {
    let generation = value["generation_id"].as_str()?;
    if generation.is_empty() || generation.len() > 256 {
        return None;
    }
    let mut row = json!({"type":event, "turn":generation});
    match event {
        "prompt" => {
            let text = value["prompt"].as_str()?;
            if text.contains("MULTPLX_OP:") || text.contains("[mx-from-") {
                return None;
            }
            row["text"] = json!(public_text(&value["prompt"])?);
        }
        "response" => row["text"] = json!(public_text(&value["text"])?),
        "pre-tool" | "result" | "failure" => {
            let args = &value["tool_input"];
            row["id"] = json!(public_text(&value["tool_use_id"])?);
            row["name"] = json!(public_text(&value["tool_name"])?);
            for key in [
                "command",
                "path",
                "file_path",
                "query",
                "description",
                "subagent_type",
            ] {
                if let Some(text) = public_text(&args[key]) {
                    row[key] = json!(text);
                }
            }
            if event != "pre-tool" {
                row["duration"] = json!(value["duration"].as_u64());
                let output = if event == "failure" {
                    &value["error_message"]
                } else {
                    &value["tool_output"]
                };
                row["output"] = json!(public_text(output));
            }
        }
        "stop" => row["status"] = json!(public_text(&value["status"])),
        _ => return None,
    }
    Some(row)
}

#[cfg(test)]
mod tests {
    use super::*;
    use multplx_core::{
        error::Result,
        process::{AncestryRow, ProcessIdentity},
    };
    use std::fs;

    struct Parent(u32);
    impl ProcessProbe for Parent {
        fn is_alive(&self, _: u32) -> bool {
            true
        }
        fn identity(&self, _: u32) -> Result<ProcessIdentity> {
            unreachable!()
        }
        fn ancestry_row(&self, _: u32) -> Result<AncestryRow> {
            Ok(AncestryRow {
                parent_pid: self.0,
                command: String::new(),
                arguments: String::new(),
            })
        }
    }

    #[test]
    fn cursor_projection_bounds_public_output_and_never_appends_to_aliases() {
        let root = tempfile::tempdir().unwrap();
        let path = root.path().join("activity.jsonl");
        for (turn, content) in [("", "message"), ("turn", "")] {
            assert!(
                append_cursor(
                    &path,
                    "s",
                    "response",
                    &json!({"generation_id": turn, "text": content})
                )
                .is_none()
            );
        }
        assert!(!path.exists());
        let response =
            json!({"generation_id":"turn", "text":"x".repeat(9000), "thinking":"hidden"});
        append_cursor(&path, "s", "response", &response).unwrap();
        let original = fs::read_to_string(&path).unwrap();
        assert!(original.contains('…') && !original.contains("hidden"));
        let alias = root.path().join("copy");
        fs::hard_link(&path, &alias).unwrap();
        assert!(append_cursor(&path, "s", "response", &response).is_none());
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink(&alias, &path).unwrap();
        assert!(append_cursor(&path, "s", "response", &response).is_none());
        assert_eq!(original, fs::read_to_string(alias).unwrap());
    }

    #[test]
    fn cursor_responses_distinguish_task_references_from_credentials() {
        let response = |text: &str| {
            cursor_event("response", &json!({"generation_id":"g", "text":text})).unwrap()["text"]
                .clone()
        };
        for answer in [
            "Completed task-17",
            "Run task-dispatch",
            "See .agents/skills/task-supervision",
        ] {
            assert_eq!(response(answer), answer);
        }
        for sensitive in [
            "sk-example123",
            "Run task-dispatch with `sk-proj-example123`",
            "key=SK-EXAMPLE123",
            "ghp_example123",
            "github_pat_example123",
            "xoxb-example123",
            "AKIAEXAMPLE123",
            "api_key=hidden",
            "Authorization: Bearer hidden",
        ] {
            assert_eq!(response(sensitive), "[Sensitive content hidden]");
        }
    }

    #[test]
    fn activity_requires_the_exact_primary_generation_and_filters_private_content() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        let state = home.join("state");
        fs::create_dir(&state).unwrap();
        let route = |provider: &str, start: &str| {
            fs::write(
                state.join("workspace-connection.json"),
                json!({"schema":"mx-workspace-connection.v1",
                "owner":{"pid":80,"started":start},"home":home,"state":state,"harness":provider})
                .to_string(),
            )
            .unwrap();
        };
        route("claude", "first");
        let mut claude = json!({"session_id":"s", "transcript_path":"/tmp/wrong.jsonl"});
        assert!(record(home, "claude", "session-start", &claude, &Parent(80)).is_none());
        claude["transcript_path"] = json!("/tmp/s.jsonl");
        assert!(record(home, "claude", "session-start", &claude, &Parent(1)).is_none());
        record(home, "claude", "session-start", &claude, &Parent(80)).unwrap();
        route("cursor", "first");
        let mut payload = json!({"conversation_id":"s", "generation_id":"g", "tool_name":"Shell","tool_use_id":"a",
            "tool_input":{"command":"echo hi","env":"hidden"},"tool_output":"api_key=hidden", "thinking":"hidden",
            "prompt":"hello", "text":"done", "duration":45,"error_message":"failed"});
        let send =
            |event: &str, payload: &Value| record(home, "cursor", event, payload, &Parent(80));
        assert!(send("pre-tool", &payload).is_none());
        for event in [
            "session-start",
            "prompt",
            "pre-tool",
            "result",
            "failure",
            "response",
            "stop",
        ] {
            send(event, &payload).unwrap();
        }
        assert!(send("afterAgentThought", &payload).is_none());
        let log = state.join(".chat-cursor-s.jsonl");
        let text = fs::read_to_string(&log).unwrap();
        assert_eq!(text.lines().count(), 6);
        assert!(!text.contains("api_key") && !text.contains("env") && !text.contains("thinking"));
        assert!(text.contains("echo hi") && text.contains("Sensitive content hidden"));
        route("cursor", "second");
        assert!(send("stop", &payload).is_none());
        payload["conversation_id"] = json!("../other");
        assert!(send("session-start", &payload).is_none());
        assert_eq!(fs::read_to_string(log).unwrap(), text);
    }
}
