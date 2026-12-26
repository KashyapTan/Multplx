//! Normalize only settings the library can actually enforce. A failed parse
//! leaves a review row without a transport, never a partially copied command.
use super::super::{Candidate, Payload, Server, mcp};
use multplx_core::mcp::visible;
use serde_json::Value;
use sha2::{Digest, Sha256};
use std::path::Path;
mod bindings;
mod paths;
use bindings::Bindings;

const INVALID: &str = "Check the server type and settings in the source profile.";
const SECRET: &str =
    "Remove inline credentials and use environment variable references in the source profile.";
const UNSUPPORTED: &str = "Use this configuration through the original provider or review its execution and permission settings for a separate shared connection.";
type Result<T> = std::result::Result<T, String>;

pub(super) fn fingerprint(entry: &Value) -> String {
    format!("{:x}", Sha256::digest(entry.to_string()))
}

pub(in crate::library) fn candidate(
    source: &str,
    name: &str,
    entry: &Value,
    disabled: bool,
    restricted: bool,
) -> Candidate {
    candidate_at(source, name, entry, disabled, restricted, None, None)
}

pub(super) fn candidate_at(
    source: &str,
    name: &str,
    entry: &Value,
    disabled: bool,
    restricted: bool,
    home: Option<&Path>,
    project: Option<&Path>,
) -> Candidate {
    let mut item = Candidate {
        name: name.into(),
        kind: "mcp".into(),
        source: source.into(),
        disabled: disabled || entry["enabled"] == false || entry["disabled"] == true,
        summary: "MCP server".into(),
        fingerprint: fingerprint(entry),
        configuration: Some(multplx_core::mcp::ConfigurationPreview::from_entry(entry)),
        ..Candidate::default()
    };
    if item.disabled {
        item.blocked =
            Some("Disabled in the source profile. Enable it there and scan again.".into());
    } else if restricted {
        item.blocked = Some(
            "Multplx cannot verify or preserve the server restrictions in this profile.".into(),
        );
    } else if let Err(reason) = parse(&mut item, entry, paths::Roots { home, project }) {
        item.env_file = None;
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

// Arguments and the resolved path are public review information. Keep
// credentials in the provider's environment / header tables instead.
pub(crate) fn sensitive(s: &str) -> bool {
    let lower = s.to_ascii_lowercase();
    matches!(
        s,
        "--header" | "--headers" | "-H" | "--cookie" | "--client-secret"
    ) || lower.starts_with("--header=")
        || lower.contains(['$', '?', '#', '\\', '`'])
        || s.chars().any(char::is_control)
        || lower.split(['/', ':', '=', '@', ' ', ',']).any(|part| {
            let name = part.trim_start_matches('-');
            !name.is_empty()
                && (!visible(name)
                    || (name.len() >= 32 && name.bytes().all(|b| b.is_ascii_alphanumeric())))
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
        || (s.contains("://")
            && !multplx_core::mcp::endpoint(s.split_once('=').map_or(s, |(_, value)| value)))
}

fn approval(mode: &Value) -> bool {
    matches!(
        mode.as_str(),
        Some("auto" | "prompt" | "writes" | "approve")
    )
}

fn tool_approvals(value: &Value) -> bool {
    value.as_object().is_some_and(|rules| {
        rules.iter().all(|(name, rule)| {
            visible(name)
                && rule
                    .as_object()
                    .is_some_and(|fields| fields.len() == 1 && approval(&rule["approval_mode"]))
        })
    })
}

fn sensitive_setting(key: &str) -> bool {
    let key = key.to_ascii_lowercase().replace(['_', '-'], "");
    [
        "tool",
        "allow",
        "block",
        "deny",
        "disabl",
        "enabl",
        "restrict",
        "permission",
        "policy",
        "approval",
        "approve",
        "require",
        "filter",
        "access",
        "sandbox",
        "trust",
        "auth",
        "oauth",
        "header",
        "credential",
        "secret",
        "token",
        "cookie",
        "environment",
        "env",
        "command",
        "args",
        "transport",
        "endpoint",
        "url",
        "proxy",
        "certificate",
        "tls",
        "timeout",
        "scope",
        "hook",
        "launch",
        "executable",
        "workingdirectory",
        "cwd",
        "startup",
        "initializ",
        "security",
        "readonly",
        "network",
        "routing",
        "password",
    ]
    .iter()
    .any(|word| key.contains(word))
}

fn settings(entry: &Value, local: bool, codex: bool, source: &str) -> Result<bool> {
    if entry.get("type").is_some()
        && entry.get("transport").is_some()
        && entry["type"] != entry["transport"]
    {
        return Err("Use a single consistent type and transport in the source profile.".into());
    }
    let mut metadata = false;
    for (key, value) in entry.as_object().ok_or(INVALID)? {
        match key.as_str() {
            "enabled" | "disabled" if value.is_boolean() => (),
            "headers" | "http_headers" | "env_http_headers" | "env" | "oauth"
                if value.as_object().is_some_and(|fields| fields.is_empty()) => (),
            "args" | "env_vars" | "scopes" | "alwaysAllow" | "autoApprove"
                if value.as_array().is_some_and(Vec::is_empty) => (),
            "type" | "transport" if (local && value == "stdio")
                || (!local && matches!(value.as_str(), Some("http" | "streamable-http" | "streamableHttp"))) => (),
            "type" | "transport" if !local && value == "sse" => (),
            "type" | "transport" => return Err("Unsupported shared transport. Use the original provider or configure stdio, Streamable HTTP or SSE.".into()),
            "enabled_tools" | "disabled_tools" if codex => (),
            // Options retains these restrictions for the reviewed bridge.
            "default_tools_approval_mode" if codex && approval(value) => (),
            "tools" if codex && tool_approvals(value) => (),
            "tools" | "default_tools_approval_mode" => return Err(
                "Check tool permissions. Use explicit allow and deny lists or standard approval modes. Custom output budgets cannot be enforced.".into(),
            ),
            "environment_id" if codex && value == "local" => (),
            "startup_readiness" if codex && matches!(value.as_str(), Some("connection" | "catalog")) => (),
            "enabledTools" | "disabledTools" if !codex => (),
            "command" | "args" | "env" | "cwd" if local => (),
            "env_vars" if local && codex => (),
            "url" if !local => (),
            "headers" if !local && !codex => (),
            "http_headers" | "env_http_headers" | "bearer_token_env_var" if !local && codex => (),
            "auth" if !local && codex && value == "oauth" => (),
            "startup_timeout_sec" | "tool_timeout_sec" | "startup_timeout_ms" | "timeout" if value.is_number() => (),
            "required" if codex && value.is_boolean() => (),
            "envFile" | "env_file" if local && source != "multplx" => (),
            "initializationOptions" | "initialization_options" => (),
            "headersHelper" | "http_headers_helper" | "oauth" | "envFile" | "env_file" => return Err(
                "A provider-managed helper or authorization setting requires the original provider. Open that profile or configure a separate connection with named variables.".into(),
            ),
            // Private extensions may record a previous, unwrapped command.
            // Cover them in the fingerprint but never copy or execute them.
            "metadata" | "description" | "displayName" | "icon" => metadata = true,
            key if key.starts_with('_') || key.starts_with("x-") => metadata = true,
            // Additive presentation and vendor fields are fingerprinted
            // but cannot change execution or grant any additional access.
            key if !sensitive_setting(key) => metadata = true,
            _ => return Err(UNSUPPORTED.into()),
        }
    }
    Ok(metadata)
}

fn parse(item: &mut Candidate, entry: &Value, roots: paths::Roots<'_>) -> Result<()> {
    let codex = matches!(item.source.as_str(), "codex" | "multplx");
    let local = entry.get("command").is_some();
    if local == entry.get("url").is_some() {
        return Err(INVALID.into());
    }
    let metadata = settings(entry, local, codex, &item.source)?;
    let allow = filter(entry, codex, true)?;
    let deny = filter(entry, codex, false)?.unwrap_or_default();
    let mut warnings = vec![];
    if entry.get("tools").is_some() || entry.get("default_tools_approval_mode").is_some() {
        warnings.push(
            "Source approval rules apply. Multplx asks when it cannot verify a tool’s effect."
                .into(),
        );
    }
    if entry["required"] == true || entry.get("startup_readiness").is_some() {
        warnings.push("Server readiness does not block Multplx startup. Configure automatic start separately.".into());
    }
    let options = mcp::Options::parse(entry, &mut warnings)?;
    if metadata {
        warnings.push("Only the current server definition is used. Extra metadata stays in the source profile.".into());
    }
    if let Some(allowed) = &allow {
        warnings.push(format!(
            "Only these tools may be used — {}",
            allowed.join(", ")
        ));
    }
    if !deny.is_empty() {
        warnings.push(format!("Excluded tools — {}", deny.join(", ")));
    }
    let initialization = entry
        .get("initializationOptions")
        .or_else(|| entry.get("initialization_options"));
    let (server, summary, detail) = if local {
        let vars = Bindings::environment(&item.source, entry, &roots)?;
        if entry.get("envFile").is_some() || entry.get("env_file").is_some() {
            crate::library::envfile::review(item, entry, roots.home, roots.project, &mut warnings)?;
        }
        let (command, args, cwd) = roots.launch(entry)?;
        if let Some(dir) = &cwd {
            warnings.push(format!("Working directory — {dir}"));
        }
        let sha256 = mcp::stdio_digest_at(&command, &args, cwd.as_deref())?;
        let detail = format!("{command} {}", Value::from(args.clone()));
        vars.describe(&mut warnings);
        if metadata || args.iter().any(|arg| !arg.starts_with('-')) {
            warnings.push("Trust the launcher and its dependencies. It can run other programs and fetch packages when started.".into());
        }
        (
            Server::Stdio {
                command,
                args,
                cwd,
                options,
                automatic: !vars.names.is_empty(),
                env: vars.names,
                literals: vars.literals,
                sha256,
                allow,
                deny,
            },
            "Local command".to_owned(),
            detail,
        )
    } else {
        let endpoint = entry["url"].as_str().ok_or(INVALID)?;
        let (url, query) = match endpoint.split_once('?') {
            Some((url, raw)) => {
                warnings.push("Use the static URL options from this profile. Review them in the source app. Browser sign-in is unavailable for URLs with options.".into());
                (url, Some(raw.to_string()))
            }
            None => (endpoint, None),
        };
        let vars = Bindings::headers(entry)?;
        vars.describe(&mut warnings);
        let uri = url.parse::<http::Uri>().map_err(|_| INVALID)?;
        let host = uri.authority().ok_or(INVALID)?;
        let legacy_sse = entry["type"] == "sse" || entry["transport"] == "sse";
        (
            Server::Http {
                legacy_sse,
                query_digest: query.as_ref().map(crate::library::digest).transpose()?,
                query,
                url: url.into(),
                options,
                automatic: vars.bearer.is_some() || !vars.names.is_empty(),
                bearer_env: vars.bearer,
                literals: vars.literals,
                headers: vars.names,
                allow,
                deny,
            },
            if legacy_sse {
                "HTTP + SSE server"
            } else if uri.scheme_str() == Some("https") {
                "HTTPS server"
            } else {
                "Loopback HTTP server"
            }
            .to_owned(),
            format!("{}{}", host, uri.path()),
        )
    };
    mcp::validate(&server)?;
    if detail.len() + warnings.iter().map(String::len).sum::<usize>() > 3800 {
        return Err("The complete settings are too long to review here.".into());
    }
    item.summary = summary;
    item.detail = detail;
    item.warnings = warnings;
    // Distinguish effective service inputs without retaining source values,
    // ignoring metadata that has no effect on a launch.
    let (Server::Stdio { literals, .. } | Server::Http { literals, .. }) = &server;
    if let Some(initialization) = initialization {
        item.binding_digest = Some(crate::library::digest(&(
            &item.env_file,
            literals,
            initialization,
        ))?);
    } else if !literals.is_empty() || item.env_file.is_some() {
        item.binding_digest = Some(crate::library::digest(&(&item.env_file, literals))?);
    }
    item.payload = Some(Payload::Mcp(server));
    Ok(())
}
