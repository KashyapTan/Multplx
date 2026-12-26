//! A passive display projection. Even seemingly harmless URLs, option names,
//! command basenames and environment keys can contain personal data. No
//! source strings, fingerprints or nested values cross this boundary.
use super::*;

#[derive(Clone, Copy, Serialize)]
pub struct ConfigurationPreview {
    transport: &'static str,
    tls: Option<bool>,
    arguments: Option<usize>,
    environment: bool,
    headers: bool,
    authentication: bool,
    cwd: bool,
    tool_rules: bool,
}

impl ConfigurationPreview {
    pub fn from_entry(entry: &Value) -> Self {
        let present = |keys: &[&str]| {
            keys.iter().any(|key| match entry.get(key) {
                None | Some(Value::Null) => false,
                Some(Value::Array(list)) => !list.is_empty(),
                Some(Value::Object(map)) => !map.is_empty(),
                _ => true,
            })
        };
        let url = entry["url"].as_str();
        let kind = entry.get("type").or_else(|| entry.get("transport"));
        let transport = match (entry.get("command"), url, kind) {
            (Some(Value::String(_)), None, None) => "stdio",
            (Some(Value::String(_)), None, Some(value)) if value == "stdio" => "stdio",
            (None, Some(_), Some(value)) if value == "sse" => "sse",
            (None, Some(_), None) => "http",
            (None, Some(_), Some(value))
                if matches!(
                    value.as_str(),
                    Some("http" | "streamable-http" | "streamableHttp")
                ) =>
            {
                "http"
            }
            _ => "unknown",
        };
        let tls = url.and_then(|s| match s.split_once("://")?.0 {
            "https" => Some(true),
            "http" => Some(false),
            _ => None,
        });
        Self {
            transport,
            tls,
            arguments: entry["args"].as_array().map(Vec::len),
            environment: present(&["env", "env_vars", "env_file", "envFile"]),
            headers: present(&[
                "headers",
                "http_headers",
                "env_http_headers",
                "headersHelper",
                "http_headers_helper",
            ]),
            authentication: present(&[
                "auth",
                "oauth",
                "bearer_token_env_var",
                "token",
                "credentials",
            ]),
            cwd: present(&["cwd"]),
            tool_rules: present(&[
                "enabled_tools",
                "disabled_tools",
                "enabledTools",
                "disabledTools",
                "tools",
                "default_tools_approval_mode",
                "alwaysAllow",
                "autoApprove",
            ]),
        }
    }
}

#[test]
fn configuration_shape_never_copies_keys_or_values() {
    let preview = |v: Value| json!(ConfigurationPreview::from_entry(&v));
    let remote = preview(json!({
        "type":"sse","url":"https://private@private.example/private?key=private#private",
        "env_http_headers":{"private":"private"},"oauth":{"client_id":"private"},
        "tools":{"private":{"approval_mode":"prompt"}},"x-private":"private"
    }));
    assert_eq!(remote["transport"], "sse");
    assert_eq!(remote["tls"], true);
    assert_eq!(remote["headers"], true);
    assert_eq!(remote["authentication"], true);
    assert_eq!(remote["tool_rules"], true);
    let local = preview(json!({
        "command":"/private","args":["private","private"],"cwd":"private",
        "env":{"private":"private"},"metadata":{"private":"private"}
    }));
    assert_eq!(local["transport"], "stdio");
    assert_eq!(local["environment"], true);
    assert_eq!(local["arguments"], 2);
    assert_eq!(local["cwd"], true);
    let unsupported = preview(json!({"type":"private","url":"private://private"}));
    assert_eq!(unsupported["transport"], "unknown");
    assert!(unsupported["tls"].is_null());
    for item in [local, remote, unsupported] {
        assert!(!item.to_string().contains("private"));
    }
}
