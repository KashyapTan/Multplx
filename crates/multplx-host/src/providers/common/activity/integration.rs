//! Closed metadata for the private inventory channel, separate from public activity.
//! A source identifier can select a catalog row, never a permission.
use crate::tools::digest;
use serde_json::Value;

#[derive(Clone, PartialEq, Eq)]
pub(crate) struct Integration {
    pub server: String,
    pub tool: String,
    pub source: String,
    pub native: Option<String>,
    pub native_tool: Option<String>,
    pub connector: Option<String>,
    pub organization: bool,
}

impl std::fmt::Debug for Integration {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Integration(redacted)")
    }
}

fn public(name: &str) -> bool {
    !name.trim().is_empty()
        && name.len() <= 160
        && name
            .chars()
            .all(|c| c.is_alphanumeric() || " -_.@()+&:".contains(c))
        && !crate::settings::sensitive(name)
        && !crate::library::skills::sensitive(name)
}

impl Integration {
    pub(crate) fn new(server: &str, tool: &str, source: String) -> Option<Self> {
        if !public(server) || !public(tool) {
            return None;
        }
        Some(Self {
            server: server.to_owned(),
            tool: tool.to_owned(),
            source,
            native: None,
            native_tool: None,
            connector: None,
            organization: false,
        })
    }

    pub(in crate::providers) fn codex(item: &Value) -> Option<Self> {
        let server = item["server"].as_str()?;
        let tool = item["tool"].as_str()?;
        // Identical to the provider inventory key. Do not preserve environment,
        // plugin, or configuration payloads in an observation.
        let id = digest(&(&item["environmentId"], &item["pluginId"], server));
        let connector = item["connectorId"].as_str().filter(|s| public(s));
        let mut result = Self::new(server, tool, digest(&(&id, &item["connectorId"])))?;
        result.native = Some(match connector {
            Some(app) => format!("app:{app}"),
            None => format!("mcp:{id}"),
        });
        result.native_tool = Some(format!("tool:{id}:{tool}"));
        result.connector = connector.map(str::to_owned);
        result.organization = matches!(
            item["source"].as_str(),
            Some("managed" | "policy" | "organization")
        );
        Some(result)
    }

    pub(in crate::providers) fn cursor(update: &Value) -> Option<Self> {
        // ACP titles and rawInput are free text. Require explicit MCP metadata.
        let metadata = &update["_meta"];
        let fields = if metadata.get("mcpServerName").is_some() {
            metadata
        } else {
            update
        };
        let server = fields["mcpServerName"].as_str()?;
        if server == "multplx" {
            return None;
        }
        Self::new(
            server,
            fields["mcpToolName"].as_str()?,
            digest(&(
                server,
                &fields["mcpServerId"],
                &fields["environmentId"],
                &fields["pluginId"],
            )),
        )
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::ToolActivity;
    use serde_json::json;

    #[test]
    fn observations_ignore_private_data_and_never_infer_from_tool_titles() {
        let mut item = json!({
            "server":"reports", "tool":"lookup", "status":"completed",
            "environmentId":"PRIVATE-ENV", "pluginId":"PRIVATE-PLUGIN",
            "arguments":{"token":"PRIVATE-ARG"}, "result":{"content":"PRIVATE-RESULT"},
            "connectorId":"example_app"
        });
        let source = Integration::codex(&item).unwrap();
        assert_eq!(source.native.as_deref(), Some("app:example_app"));
        let activity =
            ToolActivity::codex("mcpToolCall", &item).with_integration(Some(source.clone()));
        assert!(activity.integration.is_some());
        assert_eq!(activity.text(), "Integration tool");
        assert!(!format!("{activity:?}").contains("PRIVATE"));
        item["result"]["isError"] = json!(true);
        assert!(
            ToolActivity::codex("mcpToolCall", &item)
                .with_integration(Some(source.clone()))
                .integration
                .is_none()
        );
        item["environmentId"] = json!("other");
        assert_ne!(Integration::codex(&item).unwrap().source, source.source);
        for invalid in [
            "https://service.invalid",
            "sk-example",
            "Bearer example",
            "a\nheader",
            "/private/file",
        ] {
            item["server"] = json!(invalid);
            assert!(Integration::codex(&item).is_none());
        }
        assert!(Integration::cursor(&json!({"title":"mcp__reports__lookup","rawInput":{"mcpServerName":"reports","mcpToolName":"lookup"}})).is_none());
        assert!(
            Integration::cursor(&json!({"_meta":{"mcpServerName":"multplx","mcpToolName":"call"}}))
                .is_none()
        );
        let cursor = Integration::cursor(
            &json!({"_meta":{"mcpServerName":"reports","mcpToolName":"lookup"}}),
        )
        .unwrap();
        assert_eq!(cursor.server, "reports");
        assert_eq!(cursor.tool, "lookup");
    }
}
