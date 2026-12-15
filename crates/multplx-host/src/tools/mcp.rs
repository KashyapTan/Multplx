//! Embedded SDK control messages on the provider's authenticated pipe only.
//! The adapter keeps the JSON-RPC response id separate from the provider call
//! identity used by the owner for durable deduplication.

use serde_json::{Value, json};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq)]
pub enum Mcp {
    #[default]
    New,
    Initializing,
    Ready,
}

#[derive(Clone, Debug, PartialEq)]
pub enum McpEvent {
    Reply(Value),
    Notification,
    Call {
        id: Value,
        name: String,
        args: Value,
    },
}

fn reply(id: Value, result: Value) -> Value {
    json!({"jsonrpc":"2.0","id":id,"result":result})
}

fn error(id: Value, code: i32, message: &str) -> McpEvent {
    McpEvent::Reply(json!({"jsonrpc":"2.0","id":id,"error":{"code":code,"message":message}}))
}

pub fn mcp_result(id: Value, result: Value, error: bool) -> Value {
    let text = result
        .as_str()
        .map(str::to_owned)
        .unwrap_or_else(|| result.to_string());
    reply(
        id,
        json!({"content":[{"type":"text","text":text}],"isError":error}),
    )
}

impl Mcp {
    pub fn receive(&mut self, request: Value, tools: &[Value]) -> Result<McpEvent, String> {
        let method = request["method"].as_str().ok_or("invalid MCP method")?;
        if request["jsonrpc"] != "2.0"
            || request.get("result").is_some()
            || request.get("error").is_some()
        {
            return Err("invalid MCP request".into());
        }
        let Some(id) = request.get("id").cloned() else {
            if method == "notifications/initialized" && *self == Self::Initializing {
                *self = Self::Ready;
                return Ok(McpEvent::Notification);
            }
            return Err("unexpected MCP notification".into());
        };
        if !id.is_i64()
            && !id.is_u64()
            && !id.as_str().is_some_and(|s| !s.is_empty() && s.len() <= 512)
        {
            return Err("invalid MCP id".into());
        }
        let params = &request["params"];
        Ok(match method {
            "ping" => McpEvent::Reply(reply(id, json!({}))),
            "initialize" if *self == Self::New => {
                let version = params["protocolVersion"]
                    .as_str()
                    .ok_or("missing MCP version")?;
                if !matches!(
                    version,
                    "2025-11-25" | "2025-06-18" | "2025-03-26" | "2024-11-05"
                ) {
                    return Ok(error(id, -32602, "Unsupported MCP version"));
                }
                *self = Self::Initializing;
                McpEvent::Reply(reply(
                    id,
                    json!({
                        "protocolVersion":version,
                        "capabilities":{"tools":{"listChanged":false}},
                        "serverInfo":{"name":"multplx","version":env!("CARGO_PKG_VERSION")}
                    }),
                ))
            }
            _ if *self != Self::Ready => error(id, -32002, "MCP initialization required"),
            "tools/list" => McpEvent::Reply(reply(id, json!({"tools":tools}))),
            "tools/call" => {
                let name = params["name"].as_str().ok_or("missing tool name")?;
                let args = params
                    .get("arguments")
                    .cloned()
                    .unwrap_or_else(|| json!({}));
                if !args.is_object() || !tools.iter().any(|tool| tool["name"] == name) {
                    return Ok(error(id, -32602, "Unavailable tool or invalid arguments"));
                }
                McpEvent::Call {
                    id,
                    name: name.to_owned(),
                    args,
                }
            }
            _ => error(id, -32601, "Unsupported MCP method"),
        })
    }
}
