//! Normalize named bindings and keep profile values ephemeral. The '@' namespace
//! is disjoint from user environment names and never resolved against PATH.
use super::{Result, Value, visible};
use std::collections::BTreeMap;

const ENV: &str = "Set env to a table of variable names and quoted string values, including numbers and booleans.";
const ENV_VARS: &str =
    "Set env_vars to an array of variable names or entries with a name and local source.";
const HEADERS: &str = "Use a table of HTTP header names and quoted string values.";
const VARIABLE: &str = "Use a single named variable or a literal value for each setting. Remove nested substitutions and fallback expressions.";
const HEADER: &str = "Define each HTTP header once, including Authorization. Choose either a bearer variable or an authorization header.";

#[derive(Default)]
pub(super) struct Bindings {
    pub names: BTreeMap<String, String>,
    pub literals: BTreeMap<String, String>,
    pub bearer: Option<String>,
    overridden: bool,
}

impl Bindings {
    fn bind(&mut self, target: &str, text: &str) -> Result<String> {
        if text.len() > 8192 || text.chars().any(char::is_control) {
            return Err(
                "Shorten the setting to 8192 bytes or less and remove control characters.".into(),
            );
        }
        if text.contains("${") {
            let var = text
                .strip_prefix("${env:")
                .or_else(|| text.strip_prefix("${"))
                .and_then(|s| s.strip_suffix('}'))
                .filter(|s| visible(s))
                .ok_or(VARIABLE)?;
            return Ok(var.into());
        }
        let key = format!("@{target}");
        self.literals.insert(key.clone(), text.to_owned());
        Ok(key)
    }

    pub fn environment(
        source: &str,
        entry: &Value,
        roots: &super::paths::Roots<'_>,
    ) -> Result<Self> {
        let mut vars = Self::default();
        if let Some(list) = entry.get("env_vars") {
            for value in list.as_array().ok_or(ENV_VARS)? {
                let name = if let Some(name) = value.as_str() {
                    name
                } else {
                    let spec = value.as_object().ok_or(ENV_VARS)?;
                    if spec
                        .keys()
                        .any(|k| !matches!(k.as_str(), "name" | "source"))
                        || value.get("source").is_some_and(|v| v != "local")
                    {
                        return Err("Set env_vars source to local or supply a local variable. Remote executor variables are unavailable on this Mac.".into());
                    }
                    value["name"].as_str().ok_or(ENV_VARS)?
                };
                if !visible(name) {
                    return Err(VARIABLE.into());
                }
                vars.names.insert(name.into(), name.into());
            }
        }
        if let Some(table) = entry.get("env") {
            for (key, value) in table.as_object().ok_or(ENV)? {
                let text = value.as_str().ok_or(ENV)?;
                let expanded;
                let text = if source == "cursor" && text.starts_with("${") {
                    expanded = roots.expand(text)?;
                    &expanded
                } else {
                    text
                };
                let name = vars.bind(key, text)?;
                // Codex builds the local pass-through set first. An explicit
                // value, including an empty one, replaces that binding.
                vars.overridden |= vars.names.insert(key.clone(), name).is_some();
            }
        }
        Ok(vars)
    }

    pub fn headers(entry: &Value) -> Result<Self> {
        let mut vars = Self::default();
        if let Some(value) = entry.get("bearer_token_env_var") {
            vars.bearer = Some(
                value
                    .as_str()
                    .filter(|s| visible(s))
                    .ok_or(VARIABLE)?
                    .into(),
            );
        }
        for field in ["http_headers", "env_http_headers", "headers"] {
            let Some(table) = entry.get(field) else {
                continue;
            };
            for (key, value) in table.as_object().ok_or(HEADERS)? {
                let name = key.to_ascii_lowercase();
                let text = value.as_str().ok_or(HEADERS)?;
                if text.trim().is_empty() || !text.is_ascii() {
                    return Err("Use non-empty ASCII HTTP header values.".into());
                }
                if vars.names.contains_key(&name)
                    || (name == "authorization" && vars.bearer.is_some())
                {
                    return Err(HEADER.into());
                }
                if field == "env_http_headers" {
                    if !visible(text) {
                        return Err(VARIABLE.into());
                    }
                    vars.names.insert(name, text.to_owned());
                } else if name == "authorization"
                    && let Some((scheme, token)) = text.split_once(' ')
                    && scheme.eq_ignore_ascii_case("bearer")
                {
                    if token.is_empty() || token.contains(char::is_whitespace) {
                        return Err("Supply one bearer token without spaces.".into());
                    }
                    vars.bearer = Some(vars.bind(&name, token)?);
                } else {
                    let reference = vars.bind(&name, text)?;
                    vars.names.insert(name, reference);
                }
            }
        }
        Ok(vars)
    }

    pub fn describe(&self, warnings: &mut Vec<String>) {
        if self.overridden {
            warnings.push("Explicit env settings override matching env_vars names.".into());
        }
        for (target, name) in &self.names {
            warnings.push(if name.starts_with('@') {
                format!("Share the source value for {target} with this server.")
            } else {
                format!("Share {name} as {target} with this server.")
            });
        }
        if let Some(name) = &self.bearer {
            warnings.push(if name.starts_with('@') {
                "Send the source bearer token to this host.".into()
            } else {
                format!("Send {name} as a bearer token to this host.")
            });
        }
    }
}
