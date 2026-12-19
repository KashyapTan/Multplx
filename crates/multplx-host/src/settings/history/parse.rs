//! Allowlist display events. In particular a Codex response_item may repeat
//! a visible message alongside injected context. Never ingest it as history.
use super::{HistoryProvider, INVALID, LARGE, MAX_CHAT, Message, Transcript};
use crate::settings::sensitive;
use serde_json::Value;

fn display(text: &str) -> String {
    let lower = text.to_ascii_lowercase();
    if sensitive(text)
        || [
            "-----begin ",
            "password",
            "secret=",
            "token:",
            "cookie:",
            "token =",
            "access_token",
            "private_key",
            "client_secret",
            "x-api-key",
            "authorization",
            "sk_live_",
        ]
        .iter()
        .any(|key| lower.contains(key))
        || lower
            .split_whitespace()
            .any(|s| s.contains("://") && s.contains('@'))
    {
        return "[Possible secret hidden]".into();
    }
    text.chars()
        .filter(|c| {
            matches!(c, '\n' | '\t')
                || !(c.is_control()
                    || matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
        })
        .collect()
}

fn text_blocks(content: &Value) -> Option<String> {
    if let Some(text) = content.as_str() {
        return Some(text.to_owned());
    }
    let blocks = content.as_array()?;
    if blocks.iter().any(|b| b["type"] == "tool_result") {
        return None;
    }
    Some(
        blocks
            .iter()
            .filter(|b| b["type"] == "text")
            .filter_map(|b| b["text"].as_str())
            .collect::<Vec<_>>()
            .join("\n"),
    )
}

fn message(provider: HistoryProvider, row: &Value) -> Option<(bool, String)> {
    if provider == HistoryProvider::Codex {
        let p = &row["payload"];
        if row["type"] != "event_msg" {
            return None;
        }
        return match p["type"].as_str()? {
            "user_message" => Some((true, p["message"].as_str()?.to_owned())),
            "agent_message" => Some((false, p["message"].as_str()?.to_owned())),
            _ => None,
        };
    }
    if row["isMeta"] == true
        || row["isSidechain"] == true
        || row["isCompactSummary"] == true
        || row.get("toolUseResult").is_some()
        || row.get("sourceToolAssistantUUID").is_some()
    {
        return None;
    }
    // Claude Code session records and Cursor stream-json. Some Cursor
    // transcript files instead have a top-level role and no type.
    let role = row["type"].as_str().or_else(|| {
        (provider == HistoryProvider::Cursor)
            .then(|| row["role"].as_str())
            .flatten()
    })?;
    if !matches!(role, "user" | "assistant") {
        return None;
    }
    let msg = &row["message"];
    if msg["role"].as_str().is_some_and(|r| r != role) {
        return None;
    }
    let text = text_blocks(&msg["content"])?;
    if [
        "<local-command",
        "<command-",
        "<system-reminder",
        "<task-notification",
    ]
    .iter()
    .any(|s| text.trim_start().starts_with(s))
    {
        return None;
    }
    Some((role == "user", text))
}

pub(super) fn transcript(provider: HistoryProvider, bytes: &[u8]) -> Result<Transcript, String> {
    let mut messages = Vec::new();
    let mut project = None;
    let mut session = None;
    let mut total = 0;
    for line in bytes
        .split(|b| *b == b'\n')
        .filter(|line| !line.trim_ascii().is_empty())
    {
        // Keep the cost of decoding a single untrusted JSON tree bounded.
        if line.len() > 4 * 1024 * 1024 {
            return Err("A transcript record exceeds 4 MiB.".into());
        }
        let row: Value = serde_json::from_slice(line).map_err(|_| INVALID)?;
        // A hidden tool event or sidechain must not set the project label
        // or supply the identity for an otherwise unrelated conversation.
        let visible = message(provider, &row);
        let (meta, key) = match provider {
            HistoryProvider::Codex if row["type"] == "session_meta" => (&row["payload"], "id"),
            HistoryProvider::Codex => (&Value::Null, "id"),
            HistoryProvider::Claude if visible.is_some() => (&row, "sessionId"),
            HistoryProvider::Cursor
                if visible.is_some() || (row["type"] == "system" && row["subtype"] == "init") =>
            {
                (&row, "session_id")
            }
            _ => continue,
        };
        if let Some(id) = meta[key].as_str() {
            if session.as_deref().is_some_and(|s| s != id) {
                return Err("Choose a file containing just one chat.".into());
            }
            session.get_or_insert_with(|| id.to_string());
        }
        if project.is_none()
            && let Some(path) = meta["cwd"]
                .as_str()
                .filter(|p| !p.is_empty() && p.len() <= 1024)
        {
            project = Some(display(path));
        }
        if let Some((user, text)) = visible {
            let text = display(text.trim());
            if !text.is_empty() {
                total += text.len();
                if total > MAX_CHAT as usize || messages.len() >= 4096 {
                    return Err(LARGE.into());
                }
                messages.push(Message { user, text });
            }
        }
    }
    if messages.is_empty() || (provider == HistoryProvider::Codex && session.is_none()) {
        return Err(INVALID.into());
    }
    Ok(Transcript {
        provider,
        project,
        messages,
    })
}
