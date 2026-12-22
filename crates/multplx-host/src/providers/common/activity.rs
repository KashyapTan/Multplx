//! Public tool activity is a closed projection. Never use provider titles,
//! tool identifiers, arguments, results, paths or command text as labels.
use serde_json::Value;
mod integration;
pub(crate) use integration::Integration;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolActivity {
    label: &'static str,
    pub(crate) status: &'static str,
    exit: Option<i32>,
    pub(crate) integration: Option<Box<Integration>>,
}

impl ToolActivity {
    pub(crate) fn text(&self) -> String {
        match self.exit {
            Some(code) => format!("{} · exit {code}", self.label),
            None => self.label.into(),
        }
    }

    pub(in crate::providers) fn with_integration(mut self, use_: Option<Integration>) -> Self {
        if self.status == "completed" {
            self.integration = use_.map(Box::new);
        }
        self
    }

    pub(in crate::providers) fn codex(kind: &str, item: &Value) -> Self {
        let label = match kind {
            "commandExecution" => "Command",
            "fileChange" => "File change",
            "webSearch" => "Web search",
            "imageGeneration" => "Image generation",
            "mcpToolCall" => "Integration tool",
            _ => "Workspace tool",
        };
        let exit = if kind == "commandExecution" {
            item["exitCode"]
                .as_i64()
                .and_then(|n| i32::try_from(n).ok())
        } else {
            None
        };
        let status = match item["status"].as_str() {
            Some("declined") => "declined",
            Some("failed") => "failed",
            _ if exit.is_some_and(|code| code != 0)
                || kind == "dynamicToolCall" && item["success"] == false
                || kind == "mcpToolCall"
                    && (!item["error"].is_null() || item["result"]["isError"] == true) =>
            {
                "failed"
            }
            Some("completed") => "completed",
            _ => "ended",
        };
        Self {
            label,
            status,
            exit,
            integration: None,
        }
    }

    pub(in crate::providers) fn claude(name: &str, error: Option<bool>) -> Self {
        let label = match name {
            "Bash" => "Command",
            "Skill" => "Skill invocation",
            "Read" => "File read",
            "Glob" | "Grep" => "File search",
            "Edit" | "Write" => "File change",
            _ => "Workspace tool",
        };
        let status = match error {
            Some(true) => "failed",
            Some(false) => "completed",
            None => "ended",
        };
        Self {
            label,
            status,
            exit: None,
            integration: None,
        }
    }

    pub(in crate::providers) fn cursor(kind: &str, state: Option<&str>) -> Self {
        let label = match kind {
            "read" => "File read",
            "search" => "Search",
            "edit" => "File change",
            "move" => "File move",
            "delete" => "File deletion",
            "execute" => "Command",
            _ => "Tool call",
        };
        let status = match state {
            Some("failed") => "failed",
            Some("completed") => "completed",
            Some("cancelled") => "cancelled",
            _ => "ended",
        };
        Self {
            label,
            status,
            exit: None,
            integration: None,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::ToolActivity;
    use serde_json::json;

    #[test]
    fn tool_activity_reports_known_codex_outcomes_without_arguments_or_results() {
        let item = json!({"command": "PRIVATE", "aggregatedOutput": "PRIVATE", "status":"completed", "exitCode": 42});
        let command = ToolActivity::codex("commandExecution", &item);
        assert_eq!(command.text(), "Command · exit 42");
        assert_eq!(command.status, "failed");
        let file = ToolActivity::codex(
            "fileChange",
            &json!({"status":"declined", "path":"PRIVATE"}),
        );
        assert_eq!(
            (file.text().as_str(), file.status),
            ("File change", "declined")
        );
        let mcp = ToolActivity::codex(
            "mcpToolCall",
            &json!({"status":"completed", "result":{"isError":true,"text":"PRIVATE"}}),
        );
        assert_eq!(
            (mcp.text().as_str(), mcp.status),
            ("Integration tool", "failed")
        );
        let search = ToolActivity::codex("webSearch", &json!({"query":"PRIVATE"}));
        assert_eq!(
            (search.text().as_str(), search.status),
            ("Web search", "ended")
        );
        let bad = ToolActivity::codex(
            "commandExecution",
            &json!({"status":"failed","exitCode":"PRIVATE"}),
        );
        assert_eq!((bad.text().as_str(), bad.status), ("Command", "failed"));
    }

    #[test]
    fn tool_activity_keeps_missing_or_cancelled_outcomes_distinct() {
        for (activity, label, status) in [
            (
                ToolActivity::cursor("read", Some("completed")),
                "File read",
                "completed",
            ),
            (
                ToolActivity::cursor("execute", Some("cancelled")),
                "Command",
                "cancelled",
            ),
            (
                ToolActivity::cursor("other", Some("failed")),
                "Tool call",
                "failed",
            ),
            (
                ToolActivity::claude("Grep", Some(true)),
                "File search",
                "failed",
            ),
            (
                ToolActivity::claude("Bash", Some(false)),
                "Command",
                "completed",
            ),
            (
                ToolActivity::claude("Skill", Some(false)),
                "Skill invocation",
                "completed",
            ),
            (
                ToolActivity::claude("Edit", Some(false)),
                "File change",
                "completed",
            ),
            (
                ToolActivity::claude("mcp__multplx__PRIVATE", None),
                "Workspace tool",
                "ended",
            ),
        ] {
            assert_eq!((activity.text().as_str(), activity.status), (label, status));
        }
    }
}
