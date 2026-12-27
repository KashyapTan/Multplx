//! Source-only MCP options. Never change the client's negotiated capabilities,
//! credentials, request ID or protocol version on behalf of a configuration.
use super::{Budget, Duration, Instant, Server, Value};

#[derive(Default, Clone)]
pub(crate) struct Options {
    pub(crate) approvals: crate::providers::policy::SourceApprovals,
    pub(super) startup: Option<Duration>,
    pub(super) tool: Option<Duration>,
    pub(super) initialization: Option<Value>,
}

impl Server {
    pub(super) fn options(&self) -> &Options {
        match self {
            Self::Http { options, .. } | Self::Stdio { options, .. } => options,
        }
    }
}

impl Budget<'_> {
    pub(super) fn phase(&self, limit: Option<Duration>) -> Budget<'_> {
        Budget {
            cancelled: self.cancelled,
            until: limit.map_or(self.until, |duration| {
                self.until.min(Instant::now() + duration)
            }),
        }
    }
}

const TIMEOUT: &str = "Use one positive numeric startup timeout and one tool timeout. Seconds and milliseconds cannot both be specified.";
const INITIAL: &str = "Review initializationOptions in the original provider. Use one small JSON object without credentials, shell expressions or environment substitutions.";

impl Options {
    pub(in crate::library) fn parse(
        entry: &Value,
        warnings: &mut Vec<String>,
    ) -> Result<Self, String> {
        let timeout = |sec: &str, ms: &str| -> Result<Option<Duration>, String> {
            let seconds = match (entry.get(sec), entry.get(ms)) {
                (None, None) => return Ok(None),
                (Some(s), None) => s.as_f64().ok_or(TIMEOUT)?,
                (None, Some(m)) => m.as_f64().ok_or(TIMEOUT)? / 1000.0,
                _ => return Err(TIMEOUT.into()),
            };
            let d = Duration::try_from_secs_f64(seconds).map_err(|_| TIMEOUT)?;
            if d.is_zero() {
                return Err(TIMEOUT.into());
            }
            Ok(Some(d.min(Duration::from_secs(30))))
        };
        let startup = timeout("startup_timeout_sec", "startup_timeout_ms")?;
        let tool = timeout("tool_timeout_sec", "timeout")?;
        if startup.is_some() || tool.is_some() {
            warnings.push("Source timeouts apply within the 30-second operation limit. Automatic startup allows up to 10 seconds.".into());
        }
        let initialization = match (
            entry.get("initializationOptions"),
            entry.get("initialization_options"),
        ) {
            (None, None) => None,
            (Some(v), None) | (None, Some(v))
                if v.is_object() && v.to_string().len() <= 8192 && safe(v) =>
            {
                warnings.push("Send the custom initialization options to this server. Review their values in the source configuration.".into());
                Some(v.clone())
            }
            _ => return Err(INITIAL.into()),
        };
        Ok(Self {
            approvals: crate::providers::policy::SourceApprovals::from_entry(entry),
            startup,
            tool,
            initialization,
        })
    }
}

fn safe(value: &Value) -> bool {
    match value {
        Value::Array(items) => items.iter().all(safe),
        Value::Object(fields) => fields.iter().all(|(key, v)| {
            let key = key.to_ascii_lowercase().replace(['_', '-'], "");
            ![
                "key",
                "auth",
                "cookie",
                "token",
                "secret",
                "pass",
                "credential",
                "header",
                "env",
                "script",
                "command",
                "proxy",
                "url",
            ]
            .iter()
            .any(|s| key.contains(s))
                && safe(v)
        }),
        Value::String(s) => {
            !crate::library::skills::sensitive(s)
                && !s.contains(['$', '`', '?', '#', '@'])
                && !s.chars().any(char::is_control)
        }
        _ => true,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::library::{Payload, discovery::server_candidate};
    use serde_json::json;

    #[test]
    fn initialization_options_are_ephemeral_and_cannot_change_client_fields() {
        let raw = json!({"url":"https://example.org/mcp","initializationOptions":{"capabilities":{"roots":true},"label":"fixture-only"},"startup_timeout_sec":1.5,"tool_timeout_sec":120});
        let item = server_candidate("codex", "reviewed", &raw, false, false);
        let Some(Payload::Mcp(server)) = item.payload else {
            panic!("missing server");
        };
        assert_eq!(server.options().startup, Some(Duration::from_millis(1500)));
        assert_eq!(server.options().tool, Some(Duration::from_secs(30)));
        assert!(
            !serde_json::to_string(&server)
                .unwrap()
                .contains("fixture-only")
        );

        struct Mock;
        impl super::super::Transport for Mock {
            fn exchange(
                &mut self,
                msg: Value,
                budget: &Budget,
            ) -> Result<super::super::Output, String> {
                assert!(budget.until <= Instant::now() + Duration::from_millis(1500));
                if msg["method"] == "initialize" {
                    assert_eq!(msg["params"]["capabilities"], json!({}));
                    assert_eq!(
                        msg["params"]["initializationOptions"]["label"],
                        "fixture-only"
                    );
                    return Ok(
                        json!({"protocolVersion":super::super::VERSION,"capabilities":{"tools":{}}}).into(),
                    );
                }
                assert_eq!(msg["method"], "notifications/initialized");
                Ok(Value::Null.into())
            }
        }
        let budget = Budget {
            until: Instant::now() + Duration::from_secs(30),
            cancelled: &|| false,
        };
        super::super::initialize(&mut Mock, &budget, &server).unwrap();
    }
}
