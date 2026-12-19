//! Normalize only settings the library can actually enforce. A failed parse
//! leaves a review row without a transport, never a partially copied command.
use super::super::{Candidate, Payload, Server, mcp};
use multplx_core::mcp::visible;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

const INVALID: &str = "Check the server type and settings in the source profile.";
const SECRET: &str =
    "Remove inline credentials and use environment variable references in the source profile.";
const UNSUPPORTED: &str =
    "This server uses settings Multplx cannot preserve. Keep it in the original app.";
type Result<T> = std::result::Result<T, String>;

pub(super) fn fingerprint(entry: &Value) -> String {
    format!("{:x}", Sha256::digest(entry.to_string()))
}

pub(super) fn candidate(
    source: &str,
    name: &str,
    entry: &Value,
    disabled: bool,
    restricted: bool,
) -> Candidate {
    let mut item = Candidate {
        name: name.into(),
        kind: "mcp".into(),
        source: source.into(),
        disabled: disabled || entry["enabled"] == false || entry["disabled"] == true,
        summary: "MCP server".into(),
        fingerprint: fingerprint(entry),
        ..Candidate::default()
    };
    if item.disabled {
        item.blocked =
            Some("Disabled in the source profile. Enable it there and scan again.".into());
    } else if restricted {
        item.blocked = Some(
            "Multplx cannot verify or preserve the server restrictions in this profile.".into(),
        );
    } else if let Err(reason) = parse(&mut item, entry) {
        item.blocked = Some(reason);
    }
    item
}

fn strings(v: &Value) -> Result<Vec<String>> {
    let list = v.as_array().ok_or(INVALID)?;
    if list.len() > 128 {
        return Err(UNSUPPORTED.into());
    }
    list.iter()
        .map(|v| v.as_str().map(String::from).ok_or_else(|| INVALID.into()))
        .collect()
}

fn filter(entry: &Value, codex: bool, allow: bool) -> Result<Option<Vec<String>>> {
    let key = match (codex, allow) {
        (true, true) => "enabled_tools",
        (true, false) => "disabled_tools",
        (false, true) => "enabledTools",
        (false, false) => "disabledTools",
    };
    let values = entry.get(key).map(strings).transpose()?;
    if let Some(list) = &values
        && ((allow && list.is_empty()) || list.iter().any(|name| !visible(name)))
    {
        return Err("The source tool restrictions cannot be applied.".into());
    }
    Ok(values)
}

fn reference(source: &str, value: &Value) -> Result<String> {
    let prefix = match source {
        "claude" => "${",
        "cursor" => "${env:",
        _ => return Err(SECRET.into()),
    };
    let name = value
        .as_str()
        .and_then(|s| s.strip_prefix(prefix))
        .and_then(|s| s.strip_suffix('}'))
        .ok_or(SECRET)?;
    if !visible(name) {
        return Err(SECRET.into());
    }
    Ok(name.to_owned())
}

fn environment(source: &str, entry: &Value) -> Result<BTreeMap<String, String>> {
    let mut vars = BTreeMap::new();
    if let Some(value) = entry.get("env_vars") {
        if source != "codex" {
            return Err(INVALID.into());
        }
        for name in strings(value)? {
            if !visible(&name) || vars.insert(name.clone(), name).is_some() {
                return Err(INVALID.into());
            }
        }
    }
    if let Some(value) = entry.get("env") {
        for (key, value) in value.as_object().ok_or(INVALID)? {
            if !visible(key)
                || vars
                    .insert(key.clone(), reference(source, value)?)
                    .is_some()
            {
                return Err(INVALID.into());
            }
        }
    }
    Ok(vars)
}

fn bearer(source: &str, entry: &Value) -> Result<Option<String>> {
    if let Some(value) = entry.get("bearer_token_env_var") {
        if source != "codex" || entry.get("headers").is_some() {
            return Err(INVALID.into());
        }
        return value
            .as_str()
            .filter(|s| visible(s))
            .map(|s| Some(s.to_owned()))
            .ok_or_else(|| INVALID.into());
    }
    let Some(headers) = entry.get("headers") else {
        return Ok(None);
    };
    let mut bearer = None;
    for (key, value) in headers.as_object().ok_or(INVALID)? {
        if !key.eq_ignore_ascii_case("Authorization") || bearer.is_some() {
            return Err(SECRET.into());
        }
        let var = value
            .as_str()
            .and_then(|s| s.strip_prefix("Bearer "))
            .ok_or(SECRET)?;
        bearer = Some(reference(source, &Value::from(var))?);
    }
    Ok(bearer)
}

fn sensitive(s: &str) -> bool {
    if matches!(s, "--transport=stdio" | "--mode=stdio") {
        return false;
    }
    let lower = s.to_ascii_lowercase();
    lower.contains(['=', '$', '?', '#', '\\', '`', ':'])
        || s.chars().any(char::is_control)
        || lower.split('/').any(|part| {
            if part.is_empty() {
                return false;
            }
            let name = if s.starts_with('/') {
                part.strip_prefix('@').unwrap_or(part).replace(' ', "_")
            } else {
                part.trim_start_matches('-').to_owned()
            };
            !visible(&name) || (name.len() >= 32 && name.bytes().all(|b| b.is_ascii_alphanumeric()))
        })
        || [
            "--auth",
            "--key",
            "token",
            "api-key",
            "apikey",
            "api_key",
            "password",
            "passwd",
            "secret",
            "credential",
            "bearer",
            "authorization",
            "private-key",
        ]
        .iter()
        .any(|needle| lower.contains(needle))
}

fn parse(item: &mut Candidate, entry: &Value) -> Result<()> {
    let codex = item.source == "codex";
    let local = entry.get("command").is_some();
    if local == entry.get("url").is_some() {
        return Err(INVALID.into());
    }
    for (key, value) in entry.as_object().ok_or(INVALID)? {
        match key.as_str() {
            "enabled" | "disabled" if value.is_boolean() => (),
            "type"
                if !codex
                    && ((local && value == "stdio")
                        || (!local && (value == "http" || value == "streamable-http"))) => {}
            "enabled_tools" | "disabled_tools" if codex => (),
            "enabledTools" | "disabledTools" if !codex => (),
            "command" | "args" | "env" | "env_vars" if local => (),
            "url" | "headers" | "bearer_token_env_var" if !local => (),
            "http_headers" | "env_http_headers"
                if !local && codex && value.as_object().is_some_and(|m| m.is_empty()) => {}
            "startup_timeout_sec" | "tool_timeout_sec" | "startup_timeout_ms"
                if codex && value.is_number() => {}
            "required" if codex && value == false => (),
            "http_headers" | "headersHelper" | "env_http_headers" | "oauth" | "envFile" => {
                return Err(
                    "Custom authentication or environment files require setup in the source app."
                        .into(),
                );
            }
            "cwd" => {
                return Err(
                    "A custom working directory is required. Keep this server in the source app."
                        .into(),
                );
            }
            _ => return Err(UNSUPPORTED.into()),
        }
    }
    let allow = filter(entry, codex, true)?;
    let deny = filter(entry, codex, false)?.unwrap_or_default();
    let mut warnings = vec![];
    if let Some(allowed) = &allow {
        warnings.push(format!(
            "Only these tools may be used — {}",
            allowed.join(", ")
        ));
    }
    if !deny.is_empty() {
        warnings.push(format!("Excluded tools — {}", deny.join(", ")));
    }
    let (server, summary, detail) = if local {
        let env = environment(&item.source, entry)?;
        let command = entry["command"].as_str().ok_or(INVALID)?;
        let args = entry
            .get("args")
            .map(strings)
            .transpose()?
            .unwrap_or_default();
        if command.is_empty() || sensitive(command) || args.iter().any(|s| sensitive(s)) {
            return Err("The command may contain credentials or unsupported arguments. Review it in the source app.".into());
        }
        let command = mcp::resolve(command)?;
        if sensitive(&command) {
            return Err(SECRET.into());
        }
        let sha256 = mcp::stdio_digest(&command, &args)?;
        let detail = format!("{command} {}", Value::from(args.clone()));
        for (target, source) in &env {
            warnings.push(format!(
                "Supply {source} in Multplx to share it as {target} with this server."
            ));
        }
        (
            Server::Stdio {
                command,
                args,
                env,
                sha256,
                allow,
                deny,
            },
            "Local command".to_owned(),
            detail,
        )
    } else {
        let url = entry["url"].as_str().ok_or(INVALID)?;
        let bearer_env = bearer(&item.source, entry)?;
        let uri = url.parse::<http::Uri>().map_err(|_| INVALID)?;
        let host = uri.authority().ok_or(INVALID)?;
        if let Some(name) = &bearer_env {
            warnings.push(format!(
                "Supply {name} in Multplx to send a bearer token to this host."
            ));
        }
        (
            Server::Http {
                url: url.into(),
                bearer_env,
                allow,
                deny,
            },
            if uri.scheme_str() == Some("https") {
                "HTTPS server"
            } else {
                "Loopback HTTP server"
            }
            .to_owned(),
            host.to_string(),
        )
    };
    mcp::validate(&server)?;
    if detail.len() + warnings.iter().map(String::len).sum::<usize>() > 3800 {
        return Err("The complete settings are too long to review here.".into());
    }
    item.summary = summary;
    item.detail = detail;
    item.warnings = warnings;
    item.payload = Some(Payload::Mcp(server));
    Ok(())
}
