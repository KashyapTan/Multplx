//! Public tool activity is a closed projection. Never use provider titles,
//! tool identifiers, arguments, results, paths or command text as labels.
use crate::pull_requests::CreatedPull;
use serde_json::Value;
pub(crate) mod display;
mod images;
pub(in crate::providers) use images::AcpImages;
mod integration;
pub(crate) use integration::Integration;

#[derive(Clone, Debug, PartialEq, Eq)]
pub struct ToolActivity {
    pub(crate) display: Option<Box<crate::protocol::WorkDetail>>,
    label: &'static str,
    pub(crate) status: &'static str,
    exit: Option<i32>,
    pub(crate) integration: Option<Box<Integration>>,
    pub(crate) images: Vec<crate::media::ImagePayload>,
    pub(crate) omitted_images: bool,
    pub(crate) created_pull: Option<CreatedPull>,
}

impl ToolActivity {
    pub(crate) fn text(&self) -> String {
        let mut text = match self.exit {
            Some(code) => format!("{} · exit {code}", self.label),
            None => self.label.into(),
        };
        if self.status == "completed" && self.omitted_images {
            text.push_str(if self.images.is_empty() {
                " · Image unavailable"
            } else {
                " · Some images unavailable"
            });
        }
        text
    }

    pub(in crate::providers) fn with_integration(mut self, use_: Option<Integration>) -> Self {
        if self.status == "completed" {
            self.integration = use_.map(Box::new);
        }
        self
    }

    pub(in crate::providers) fn with_created_pull(mut self, pull: Option<CreatedPull>) -> Self {
        if self.status == "completed" {
            self.created_pull = pull;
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
        let created_pull = match kind {
            "commandExecution"
                if status == "completed"
                    && exit == Some(0)
                    && item["command"].as_str().is_some_and(CreatedPull::gh_create) =>
            {
                CreatedPull::command(&item["aggregatedOutput"])
            }
            "mcpToolCall" if status == "completed" => item["tool"]
                .as_str()
                .and_then(|tool| CreatedPull::integration(tool, &item["result"])),
            _ => None,
        };
        Self {
            display: display::codex(kind, item),
            label,
            status,
            exit,
            created_pull,
            images: vec![],
            omitted_images: false,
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
            display: None,
            label,
            status,
            exit: None,
            images: vec![],
            omitted_images: false,
            integration: None,
            created_pull: None,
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
            display: None,
            label,
            status,
            exit: None,
            images: vec![],
            omitted_images: false,
            integration: None,
            created_pull: None,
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
        let workspace = ToolActivity::codex(
            "dynamicToolCall",
            &json!({"status":"completed","success":false,"tool":"mx_application",
                "arguments":{"request":"PRIVATE"},"contentItems":[{"type":"inputText","text":"PRIVATE"}]}),
        );
        assert_eq!(
            (workspace.text().as_str(), workspace.status),
            ("Workspace tool", "failed")
        );
        assert!(!format!("{workspace:?}").contains("PRIVATE"));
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
    fn pull_requests_from_codex_require_a_matching_success_and_unambiguous_output() {
        let url = "https://github.com/org/project/pull/43";
        let mut item = json!({
            "type":"commandExecution", "status":"completed", "exitCode":0,
            "command":"/bin/zsh -lc 'gh pr create --title PRIVATE --body PRIVATE'",
            "aggregatedOutput":format!("{url}\n")
        });
        let activity = ToolActivity::codex("commandExecution", &item);
        assert_eq!(activity.text(), "Command · exit 0");
        let rendered = format!("{activity:?}");
        assert!(!rendered.contains("PRIVATE") && !rendered.contains(url));
        assert_eq!(activity.created_pull.unwrap().url(), url);
        item["status"] = json!("failed");
        assert!(
            ToolActivity::codex("commandExecution", &item)
                .created_pull
                .is_none()
        );
        item["status"] = json!("completed");
        item["exitCode"] = json!(1);
        assert!(
            ToolActivity::codex("commandExecution", &item)
                .created_pull
                .is_none()
        );
        item["exitCode"] = json!(0);
        item["command"] = json!("cat PRIVATE");
        assert!(
            ToolActivity::codex("commandExecution", &item)
                .created_pull
                .is_none()
        );

        let mut item = json!({
            "status":"completed", "server":"github", "tool":"create_pull_request",
            "arguments":{"title":"PRIVATE"}, "result":{"structuredContent":{"html_url":url,"body":"PRIVATE"}}
        });
        let activity = ToolActivity::codex("mcpToolCall", &item);
        assert_eq!(activity.text(), "Integration tool");
        assert!(!format!("{activity:?}").contains("PRIVATE"));
        assert_eq!(activity.created_pull.unwrap().url(), url);
        item["result"]["isError"] = json!(true);
        assert!(
            ToolActivity::codex("mcpToolCall", &item)
                .created_pull
                .is_none()
        );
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
