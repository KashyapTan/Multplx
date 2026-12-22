//! Shared application requests. Only the host can determine caller identity.
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use std::collections::BTreeMap;

pub type Values = BTreeMap<String, Value>;
pub type Schema = BTreeMap<String, Field>;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case", deny_unknown_fields)]
pub enum Request {
    Discover {},
    Read {},
    Inspect {
        operation: String,
        #[serde(default)]
        arguments: Values,
    },
    Preview {
        operation: String,
        arguments: Values,
    },
    Validate {
        operation: String,
        arguments: Values,
    },
    Invoke {
        operation: String,
        arguments: Values,
    },
    Set {
        values: Values,
        revision: u64,
    },
    Reset {
        keys: Vec<String>,
        revision: u64,
    },
    Undo {
        id: String,
        revision: u64,
    },
    Register {
        schema: Schema,
        values: Values,
    },
    Decide {
        id: String,
        allow: bool,
    },
    External {
        request: Value,
    },
}

impl std::fmt::Debug for Request {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("[application request]")
    }
}

impl Request {
    pub(crate) fn untrusted(value: Value) -> Result<Self, String> {
        if value.to_string().len() > 32 * 1024 {
            return Err("Send a smaller configuration change.".into());
        }
        let request = serde_json::from_value(value)
            .map_err(|_| "Invalid application request. Start with discover.")?;
        match request {
            Self::Register { .. } | Self::Decide { .. } | Self::External { .. } => {
                Err("Only the Mac app can perform that action.".into())
            }
            _ => Ok(request),
        }
    }
}

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct Field {
    #[serde(rename = "type")]
    kind: Kind,
    pub(crate) default: Value,
    #[serde(default, skip_serializing_if = "Vec::is_empty")]
    values: Vec<Value>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    min: Option<serde_json::Number>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    max: Option<serde_json::Number>,
    #[serde(default)]
    pub(crate) sensitive: bool,
    #[serde(default)]
    scope: Scope,
    #[serde(default, skip_serializing_if = "String::is_empty")]
    description: String,
}

#[derive(Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Kind {
    Boolean,
    Integer,
    Number,
    String,
}

#[derive(Clone, Copy, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "lowercase")]
enum Scope {
    App,
    #[default]
    Workspace,
}

pub(crate) const CLI: &str = "application.cli_access";
pub(crate) const WORKERS: &str = "application.worker_access";
pub(crate) const WORKER_MCP: &str = "application.worker_mcp_proposals";

pub(crate) fn controls() -> Schema {
    [
        (
            WORKERS,
            "Allow workers to configure ordinary workspace preferences.",
        ),
        (
            WORKER_MCP,
            "Allow workers to propose new MCP servers. Each addition requires your review in Inbox.",
        ),
        (
            CLI,
            "Allow local CLI inspection and proposals. Changes require review.",
        ),
    ]
    .into_iter()
    .map(|(key, description)| {
        (
            key.into(),
            Field {
                kind: Kind::Boolean,
                default: json!(false),
                values: vec![],
                min: None,
                max: None,
                sensitive: true,
                scope: Scope::Workspace,
                description: description.into(),
            },
        )
    })
    .collect()
}

impl Field {
    pub(crate) fn check(&self, key: &str) -> Result<(), String> {
        if key.is_empty()
            || key.len() > 128
            || !key
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            || key.starts_with("application.")
            || self.description.len() > 512
            || self.values.len() > 256
            || ((self.min.is_some() || self.max.is_some())
                && !matches!(self.kind, Kind::Number | Kind::Integer))
        {
            return Err("Invalid preference definition.".into());
        }
        for value in self.values.iter().chain([&self.default]) {
            self.validate(key, value)?;
        }
        Ok(())
    }

    pub(crate) fn validate(&self, key: &str, value: &Value) -> Result<(), String> {
        let valid = match self.kind {
            Kind::Boolean => value.is_boolean(),
            Kind::Integer => value.is_i64(),
            Kind::Number => value.is_number(),
            Kind::String => value.as_str().is_some_and(|s| {
                s.len() <= 512 && !s.chars().any(char::is_control) && !crate::settings::sensitive(s)
            }),
        };
        if !valid
            || !self.values.is_empty() && !self.values.contains(value)
            || value.as_f64().is_some_and(|v| {
                self.min
                    .as_ref()
                    .and_then(|n| n.as_f64())
                    .is_some_and(|n| v < n)
                    || self
                        .max
                        .as_ref()
                        .and_then(|n| n.as_f64())
                        .is_some_and(|n| v > n)
            })
        {
            return Err(format!(
                "Invalid value for {key}. Check its type, allowed values and range in discover."
            ));
        }
        Ok(())
    }
}
