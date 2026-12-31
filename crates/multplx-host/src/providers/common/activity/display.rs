//! App-only display hints. Never serialize whole provider objects, tool
//! result bodies, bindings, arbitrary command arguments or environments.
use crate::protocol::WorkDetail;
use serde_json::Value;

pub(crate) fn excerpt(text: &str) -> Option<String> {
    let text = text.trim();
    if text.is_empty()
        || text.len() > 8192
        || crate::library::skills::sensitive(text)
        || text
            .chars()
            .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
        || [
            "<think",
            "encrypted_content",
            "MULTPLX_OP:",
            "[mx-from-",
            "base64,",
            "<environment_context>",
        ]
        .iter()
        .any(|k| text.contains(k))
    {
        return None;
    }
    Some(text.to_string())
}

fn count(value: &Value, noun: &str) -> Option<String> {
    let n = value.as_array()?.len();
    if noun == "children" {
        return Some(format!("{n} {}", if n == 1 { "child" } else { "children" }));
    }
    Some(format!("{n} {noun}{}", if n == 1 { "" } else { "s" }))
}

fn native(name: &str, args: &Value) -> Option<Box<WorkDetail>> {
    let mut action = name;
    let input = match name {
        "mx_application" => {
            let request: Value =
                serde_json::from_str(args["request"].as_str().unwrap_or("")).unwrap_or_default();
            match request["operation"].as_str() {
                Some("send_peer") => {
                    action = "peer";
                    request["arguments"]["text"].as_str().and_then(excerpt)
                }
                Some("list_peers") => Some("List peers".into()),
                Some("read_chat_reference") => Some("Read shared conversation".into()),
                Some("widget_guide") => Some("Read widget guide".into()),
                _ => None,
            }
        }
        "mx_delegate" => {
            let names = args["items"]
                .as_array()
                .into_iter()
                .flatten()
                .take(6)
                .filter_map(|i| i["name"].as_str().and_then(excerpt))
                .collect::<Vec<_>>();
            if names.is_empty() {
                count(&args["items"], "assignment")
            } else {
                excerpt(&names.join(", "))
            }
        }
        "mx_report_status" => {
            if args["status"] == "done" {
                action = "done";
            }
            args["text"].as_str().and_then(excerpt)
        }
        "mx_ask" | "mx_send" | "mx_reply" => args["text"].as_str().and_then(excerpt),
        "mx_record_evidence" => args["summary"].as_str().and_then(excerpt),
        "mx_read_skill" => args["name"].as_str().and_then(excerpt),
        "mx_inspect"
        | "mx_revise"
        | "mx_deliver"
        | "mx_cancel"
        | "mx_read_evidence"
        | "mx_cleanup"
        | "mx_wait"
        | "mx_list_capabilities"
        | "mx_list_mcp_tools"
        | "mx_call_mcp"
        | "mx_images"
        | "mx_start_hold" => None,
        _ => return None,
    };
    Some(Box::new(WorkDetail {
        name: action.into(),
        input,
        ..Default::default()
    }))
}

pub(crate) fn describe(kind: &str, input: &Value, result: &Value) -> Option<Box<WorkDetail>> {
    if let Some(name) = kind.strip_prefix("mcp__multplx__") {
        return native(name, input);
    }
    let mut output = count(result, "result item");
    let (action, hint) = match kind {
        "execute" | "Bash" | "commandExecution" => {
            let cmd = input["command"].as_str().unwrap_or_default();
            let cmd = ["/bin/zsh -lc ", "/bin/bash -lc ", "/bin/sh -c "]
                .into_iter()
                .find_map(|prefix| cmd.strip_prefix(prefix))
                .unwrap_or(cmd)
                .trim_matches(['\'', '"']);
            let family = [
                "cargo test",
                "swift test",
                "cargo check",
                "cargo build",
                "git status",
                "git diff",
                "git log",
                "git show",
                "gh pr view",
                "gh pr checks",
                "npm test",
                "bun test",
                "pytest",
                "rg",
                "ls",
                "sed",
                "cat",
                "find",
                "pwd",
            ]
            .into_iter()
            .find(|s| cmd == *s || cmd.strip_prefix(s).is_some_and(|r| r.starts_with(' ')));
            if matches!(
                family,
                Some("cargo test" | "swift test" | "pytest" | "npm test" | "bun test")
            ) && let Some(text) = result.as_str()
            {
                output = text
                    .lines()
                    .rev()
                    .find(|line| {
                        line.len() <= 180
                            && (line.starts_with("test result: ")
                                || line.starts_with("Executed ")
                                || line.starts_with("✔ Test run with "))
                            && (line.contains("passed")
                                || line.contains("failed")
                                || line.contains("failures"))
                    })
                    .and_then(excerpt);
            }
            if kind == "commandExecution"
                && let Some(code) = input["exitCode"].as_i64()
            {
                output = Some(format!(
                    "{}Exit code {code}",
                    output.map(|s| format!("{s}\n")).unwrap_or_default()
                ));
            }
            ("command", family.map(String::from))
        }
        "fileChange" => ("edit", count(&input["changes"], "file")),
        "Read" | "read" | "Edit" | "Write" | "edit" | "move" | "delete" => {
            let path = input["file_path"]
                .as_str()
                .and_then(|s| s.rsplit('/').next())
                .and_then(excerpt);
            (
                if matches!(kind, "read" | "Read") {
                    "read"
                } else {
                    "edit"
                },
                path,
            )
        }
        "Grep" | "Glob" | "search" => ("search", input["pattern"].as_str().and_then(excerpt)),
        "webSearch" | "WebSearch" => ("web", input["query"].as_str().and_then(excerpt)),
        "WebFetch" | "fetch" => ("fetch", None),
        "Skill" => ("mx_read_skill", None),
        "imageGeneration" => ("image", None),
        "Agent" | "Task" => ("spawn", None),
        n if n == "mcpToolCall" || n.starts_with("mcp__") => ("mx_call_mcp", None),
        _ => return None,
    };
    Some(Box::new(WorkDetail {
        name: action.into(),
        input: hint,
        output,
        ..Default::default()
    }))
}

pub(super) fn codex(kind: &str, item: &Value) -> Option<Box<WorkDetail>> {
    if kind == "dynamicToolCall" {
        let args = &item["arguments"];
        let parsed = args.as_str().and_then(|s| serde_json::from_str(s).ok());
        if !item["namespace"].is_null() {
            return None;
        }
        let mut detail = native(item["tool"].as_str()?, parsed.as_ref().unwrap_or(args))?;
        if let Some(text) = item["contentItems"].get(0).and_then(|v| v["text"].as_str())
            && text.len() <= 65536
            && let Ok(result) = serde_json::from_str::<Value>(text)
        {
            detail.output = [
                "assignments",
                "tasks",
                "children",
                "questions",
                "agents",
                "tools",
                "skills",
                "images",
                "peers",
            ]
            .into_iter()
            .filter_map(|key| count(&result[key], key.trim_end_matches('s')))
            .reduce(|a, b| format!("{a} · {b}"));
            if item["success"] == false
                && let Some(code) = result["code"].as_str()
                && code.len() <= 48
                && code.chars().all(|c| c.is_ascii_lowercase() || c == '_')
            {
                detail.output = Some(format!("Error: {}", code.replace('_', " ")));
            }
        }
        return Some(detail);
    }
    let result = if kind == "commandExecution" {
        &item["aggregatedOutput"]
    } else {
        &item["result"]["content"]
    };
    describe(kind, item, result)
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn work_details_project_only_known_fields() {
        let item = json!({"tool":"mx_delegate","arguments":{"items":[{"name":"Review","text":"PRIVATE"}]},
            "contentItems":[{"text":"{\"children\":[{\"binding\":\"PRIVATE\"}]}"}]});
        let d = codex("dynamicToolCall", &item).unwrap();
        assert_eq!(d.input.as_deref(), Some("Review"));
        assert_eq!(d.output.as_deref(), Some("1 child"));
        assert!(!format!("{d:?}").contains("PRIVATE"));
        let cmd = json!({"command":"/bin/zsh -lc 'cargo test PRIVATE'","aggregatedOutput":"PRIVATE\ntest result: ok. 3 passed","exitCode":0});
        let d = codex("commandExecution", &cmd).unwrap();
        assert_eq!(d.input.as_deref(), Some("cargo test"));
        assert_eq!(
            d.output.as_deref(),
            Some("test result: ok. 3 passed\nExit code 0")
        );
        assert_eq!(excerpt("password=realcredential"), None);
        assert_eq!(excerpt("<think>"), None);
        assert!(native("mx_unknown", &item).is_none());
        let send = json!({"request":"{\"operation\":\"send_peer\"}"});
        assert_eq!(native("mx_application", &send).unwrap().name, "peer");
        assert_eq!(
            native("mx_report_status", &json!({"status":"done"}))
                .unwrap()
                .name,
            "done"
        );
    }
}
