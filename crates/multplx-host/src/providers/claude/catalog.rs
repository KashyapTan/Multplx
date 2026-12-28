//! Claude returns all MCP tools in a single control reply. Project only
//! status and names, preserving the session and inventory correlation.
use super::*;
use crate::protocol::{MAX_FRAME_BYTES, NativeCapability};
use crate::providers::common::projection::{Rows, small};
use serde::Deserialize;
use serde_json::value::RawValue;

#[derive(Deserialize)]
struct Frame<'a> {
    #[serde(rename = "type")]
    kind: &'a str,
    #[serde(default, borrow, deserialize_with = "session")]
    session_id: Option<&'a str>,
    #[serde(borrow)]
    response: ReplyBody<'a>,
}

fn session<'de: 'a, 'a, D: serde::Deserializer<'de>>(d: D) -> Result<Option<&'a str>, D::Error> {
    <&str>::deserialize(d).map(Some)
}

#[derive(Deserialize)]
struct ReplyBody<'a> {
    request_id: &'a str,
    subtype: &'a str,
    #[serde(borrow)]
    pending_permission_requests: Option<Rows<'a, 1>>,
    #[serde(borrow)]
    pending_user_dialog_requests: Option<Rows<'a, 1>>,
    #[serde(borrow)]
    response: Inventory<'a>,
}

#[derive(Deserialize)]
struct Inventory<'a> {
    #[serde(borrow, rename = "mcpServers")]
    servers: Rows<'a, 32768>,
}

#[derive(Deserialize)]
struct Server<'a> {
    name: Option<&'a str>,
    source: Option<&'a str>,
    scope: Option<&'a str>,
    status: Option<&'a str>,
    transport: Option<&'a str>,
    #[serde(default, deserialize_with = "flag")]
    enabled: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    restricted: Option<Value>,
    #[serde(borrow)]
    tools: Option<Rows<'a, 32768>>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Tool<'a> {
    #[serde(borrow)]
    name: Option<&'a RawValue>,
    #[serde(default, deserialize_with = "flag")]
    enabled: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    restricted: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    destructive_hint: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    read_only_hint: Option<Value>,
    annotations: Option<Annotations>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Annotations {
    #[serde(default, deserialize_with = "flag")]
    destructive: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    read_only: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    destructive_hint: Option<Value>,
    #[serde(default, deserialize_with = "flag")]
    read_only_hint: Option<Value>,
}

// Absent is distinct from an explicitly malformed or null policy value.
// Never materialize an arbitrary object in place of a boolean.
fn flag<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<Value>, D::Error> {
    let value = <&RawValue>::deserialize(d)?;
    Ok(Some(match value.get() {
        "true" => Value::Bool(true),
        "false" => Value::Bool(false),
        _ => Value::Null,
    }))
}

impl Tool<'_> {
    fn project(self) -> Value {
        let mut tool = json!({"name":small(self.name)});
        for (key, value) in [
            ("enabled", self.enabled),
            ("restricted", self.restricted),
            ("destructiveHint", self.destructive_hint),
            ("readOnlyHint", self.read_only_hint),
        ] {
            if let Some(value) = value {
                tool[key] = value;
            }
        }
        if let Some(annotations) = self.annotations {
            for (key, value) in [
                ("destructive", annotations.destructive),
                ("readOnly", annotations.read_only),
                ("destructiveHint", annotations.destructive_hint),
                ("readOnlyHint", annotations.read_only_hint),
            ] {
                if let Some(value) = value {
                    tool["annotations"][key] = value;
                }
            }
        }
        tool
    }
}

impl Adapter {
    pub(super) fn inventory_limit(&self) -> usize {
        if matches!(self.phase, Phase::Inventory(_)) {
            32 * MAX_FRAME_BYTES
        } else {
            MAX_FRAME_BYTES
        }
    }

    pub(super) fn inventory_frame(&mut self, bytes: &[u8]) -> Result<Value, Error> {
        let Phase::Inventory(attempt) = self.phase else {
            return Err(Error::Oversize);
        };
        if bytes.len() > self.inventory_limit() {
            return Err(Error::Oversize);
        }
        let frame: Frame = serde_json::from_slice(bytes).map_err(|_| Error::Oversize)?;
        let body = frame.response;
        if frame.kind != "control_response"
            || body.subtype != "success"
            || body.request_id != format!("inventory-{attempt}")
        {
            return Err(Error::Oversize);
        }
        if body
            .pending_permission_requests
            .is_some_and(|r| !r.0.is_empty())
            || body
                .pending_user_dialog_requests
                .is_some_and(|r| !r.0.is_empty())
        {
            return Err(Error::Uncertain);
        }

        let mut servers = Vec::new();
        let mut remaining = NativeCapability::MAX_ITEMS;
        for row in body.response.servers.0 {
            let Ok(server) = serde_json::from_str::<Server>(row.get()) else {
                if !self.config.discovery {
                    return Err(Error::ClaudeInventory);
                }
                self.native.partial = true;
                continue;
            };
            let mut tools = None;
            if let Some(items) = server.tools {
                let mut projected = Vec::new();
                for raw in items.0 {
                    if remaining == 0 {
                        if !self.config.discovery {
                            return Err(Error::Oversize);
                        }
                        self.native.partial = true;
                        break;
                    }
                    remaining -= 1;
                    let Ok(tool) = serde_json::from_str::<Tool>(raw.get()) else {
                        if !self.config.discovery {
                            return Err(Error::ClaudeInventory);
                        }
                        self.native.partial = true;
                        continue;
                    };
                    projected.push(tool.project());
                }
                tools = Some(projected);
            }
            let mut projected = json!({
                "name":server.name, "status":server.status,
                "source":server.source,"scope":server.scope,
                "transport":server.transport, "tools":tools
            });
            if let Some(enabled) = server.enabled {
                projected["enabled"] = enabled;
            }
            if let Some(restricted) = server.restricted {
                projected["restricted"] = restricted;
            }
            servers.push(projected);
        }
        let mut compact = json!({"type":"control_response","response":{
            "request_id": body.request_id, "subtype":"success",
            "response":{"mcpServers":servers}
        }});
        if let Some(session) = frame.session_id {
            compact["session_id"] = json!(session);
        }
        Ok(compact)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn projected_and_ordinary_inventory_enforce_the_same_tool_restrictions() {
        let tools = json!([
            {"name":"allowed","enabled":true,"restricted":false},
            {"name":"disabled","enabled":false},
            {"name":"restricted","restricted":true},
            {"name":"invalid","restricted":"no"},
            {"name":"null","enabled":null},
            {"name":"duplicate"},{"name":"duplicate"},
            {"name":"write","annotations":{"readOnlyHint":false}},
            {"name":"destroy","destructiveHint":true},
            {"name":"sdkWrite","annotations":{"readOnly":false,"readOnlyHint":true}},
            {"name":"sdkDestroy","annotations":{"destructive":true,"destructiveHint":false}},
            {"name":"read","readOnlyHint":true,"annotations":{"destructiveHint":false}}
        ]);
        let mut ordinary = json!({"type":"control_response","response":{
            "subtype":"success","request_id":"inventory-0","response":{
                "mcpServers":[{"name":"Remote","status":"connected","source":"user","tools":tools}]
            }
        }});
        ordinary["response"]["response"]["mcpServers"][0]["tools"][0]["schema"] =
            json!("s".repeat(MAX_FRAME_BYTES));
        let mut adapter = Adapter {
            phase: Phase::Inventory(0),
            ..Default::default()
        };
        let projected = adapter
            .inventory_frame(&serde_json::to_vec(&ordinary).unwrap())
            .unwrap();
        assert!(projected.to_string().len() < 2048);
        let mut inventories = vec![];
        for frame in [ordinary, projected] {
            let servers = frame["response"]["response"]["mcpServers"]
                .as_array()
                .unwrap();
            let mut native = native::Native::default();
            let id = format!(
                "mcp:{:x}",
                Sha256::digest(json!(["user", "Remote"]).to_string())
            );
            native.servers(
                servers,
                &[
                    id.clone(),
                    format!("{id}:allowed"),
                    format!("{id}:restricted"),
                ],
            );
            assert!(native.confirmed_tool("mcp__Remote__allowed"));
            for name in ["disabled", "restricted", "invalid", "null", "duplicate"] {
                assert!(!native.authorized(&format!("mcp__Remote__{name}"), &Value::Null));
            }
            for name in ["write", "destroy", "sdkWrite", "sdkDestroy"] {
                assert!(native.reports_write(&format!("mcp__Remote__{name}")));
            }
            assert!(!native.reports_write("mcp__Remote__read"));
            let rows = native.finish();
            let row = |name: &str| {
                rows.iter()
                    .find(|r| r.id == format!("{id}:{name}"))
                    .unwrap()
            };
            assert_eq!(row("allowed").accessible, Some(true));
            assert_eq!(row("disabled").enabled, Some(false));
            assert!(row("restricted").restricted && row("invalid").partial && row("null").partial);
            for name in ["disabled", "restricted", "invalid", "null", "duplicate"] {
                assert_eq!(row(name).accessible, Some(false));
            }
            inventories.push(rows);
        }
        assert!(inventories[0] == inventories[1]);
    }
}
