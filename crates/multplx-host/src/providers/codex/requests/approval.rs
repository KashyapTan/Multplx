//! Codex reserves codex_approval_kind for its own approval router. Only
//! accept the provider's session option for the exact active tool. An empty
//! schema, a server message or a read-only annotation alone grants nothing.
//! Never respond with a persistent policy amendment or cache a user decision.
use super::*;

pub(in crate::providers::codex) struct ActiveMcp {
    pub(in crate::providers::codex) identity: (String, Value),
    arguments: Option<[u8; 32]>,
    connector: Option<String>,
    link: Option<String>,
    scoped: bool,
}

fn digest(value: &Value) -> Option<[u8; 32]> {
    value.as_object()?;
    let mut hash = Sha256::new();
    serde_json::to_writer(&mut hash, value).ok()?;
    Some(hash.finalize().into())
}

impl ActiveMcp {
    pub(in crate::providers::codex) fn new(item: &Value) -> Result<Self> {
        let app = &item["appContext"];
        let connector = key(&app["connectorId"]).ok();
        let link = key(&app["linkId"]).ok();
        let scoped = (app.is_null() || connector.is_some())
            && (app["linkId"].is_null() || link.is_some())
            && (item["environmentId"].is_null() || key(&item["environmentId"]).is_ok())
            && (item["pluginId"].is_null() || key(&item["pluginId"]).is_ok());
        Ok(Self {
            identity: (key(&item["server"])?, item["environmentId"].clone()),
            arguments: digest(&item["arguments"]),
            connector,
            link,
            scoped,
        })
    }

    pub(super) fn session_offer(&self, request: &Value, tool: &str) -> bool {
        let meta = &request["_meta"];
        let Some(fields) = meta.as_object() else {
            return false;
        };
        let session =
            meta["persist"] == "session" || meta["persist"] == json!(["session", "always"]);
        let Some(name) = meta["tool_name"].as_str() else {
            return false;
        };
        if !self.scoped
            || !session
            || request["mode"] != "form"
            || request["requestedSchema"] != json!({"type":"object","properties":{}})
            || meta["codex_approval_kind"] != "mcp_tool_call"
            || tool != format!("{}/{name}", self.identity.0)
            || self.arguments.is_none()
            || meta
                .get("tool_params")
                .is_some_and(|args| digest(args) != self.arguments)
            || fields.keys().any(|key| {
                !matches!(
                    key.as_str(),
                    "persist"
                        | "codex_approval_kind"
                        | "tool_name"
                        | "tool_params"
                        | "tool_params_display"
                        | "tool_annotations"
                        | "tool_title"
                        | "tool_description"
                        | "source"
                        | "connector_id"
                        | "connector_name"
                        | "connector_description"
                        | "link_id"
                        | "link_is_implicit"
                )
            })
        {
            return false;
        }
        match &self.connector {
            Some(connector) => {
                meta["source"] == "connector"
                    && meta["connector_id"] == *connector
                    && meta["link_id"] == json!(self.link)
            }
            None => {
                self.identity.0 != "codex_apps"
                    && fields.keys().all(|key| {
                        key != "source"
                            && !key.starts_with("connector_")
                            && !key.starts_with("link_")
                    })
            }
        }
    }
}
