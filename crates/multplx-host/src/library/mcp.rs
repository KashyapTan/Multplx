//! Outbound, tools-only MCP. Only explicit startup consent can initialize
//! an idle program. The bridge authorizes every list and call separately.
//! Re-list before every call. Never replay an operation on transport failure.
mod http;
mod options;
mod pin;
pub(crate) use options::Options;
mod schema;
mod stdio;
#[cfg(test)]
mod tests;

use super::{Server, secrets::credentials};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;
use std::path::Path;
use std::time::{Duration, Instant};

pub(crate) use http::https_agent;
#[cfg(test)]
use pin::stdio_digest;
pub(crate) use pin::{resolve, stdio_digest_at, working_directory};
pub(crate) use stdio::lifecycle::{LocalServers, catalog_changed, refresh, startup_status};

const VERSION: &str = "2025-11-25";
const INVALID: &str = "The MCP server returned an incompatible response.";
const UNAVAILABLE: &str = "The MCP connection failed. Check this server’s configuration.";
const EXPIRED: &str = "The MCP operation timed out.";
const TOO_LARGE: &str = "The MCP response exceeds the supported size.";
const CHANGED: &str = "MCP tools changed. List the tools and review the request again.";
const LIMIT: usize = 128 * 1024;
const FRAME: usize = LIMIT * 2;
const TICK: Duration = Duration::from_millis(50);

struct Budget<'a> {
    until: Instant,
    cancelled: &'a dyn Fn() -> bool,
}

impl Budget<'_> {
    fn check(&self) -> Result<(), String> {
        if (self.cancelled)() {
            return Err("The MCP operation was cancelled.".into());
        }
        if Instant::now() >= self.until {
            return Err(EXPIRED.into());
        }
        Ok(())
    }
}

trait Transport {
    fn exchange(&mut self, msg: Value, budget: &Budget) -> Result<Value, String>;
    fn initialized(&mut self, _version: &str) {}
    fn ready(&self) -> bool {
        false
    }
}

fn valid_name(name: &str) -> bool {
    (1..=128).contains(&name.len())
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
}

fn allowed(server: &Server, name: &str) -> bool {
    let (allow, deny) = match server {
        Server::Stdio { allow, deny, .. } | Server::Http { allow, deny, .. } => (allow, deny),
    };
    !deny.iter().any(|s| s == name)
        && allow
            .as_ref()
            .is_none_or(|list| list.iter().any(|s| s == name))
}

// Names describe explicitly approved bindings, never the host environment.
// Keep process-wide settings and runtime injection knobs out of the child.
fn reference(key: &str) -> bool {
    let upper = key.to_ascii_uppercase();
    if matches!(
        upper.as_str(),
        "NODE_ENV" | "PYTHONUNBUFFERED" | "PYTHONNOUSERSITE"
    ) {
        return true;
    }
    multplx_core::mcp::visible(key)
        && key.starts_with(|c: char| c.is_ascii_alphabetic() || c == '_')
        && !matches!(
            upper.as_str(),
            "HOME"
                | "USER"
                | "LOGNAME"
                | "PATH"
                | "TMPDIR"
                | "TMP"
                | "TEMP"
                | "SHELL"
                | "ENV"
                | "IFS"
                | "CDPATH"
                | "ZDOTDIR"
                | "JAVA_TOOL_OPTIONS"
                | "_JAVA_OPTIONS"
                | "JDK_JAVA_OPTIONS"
                | "RUBYOPT"
                | "RUBYLIB"
                | "GIT_SSH_COMMAND"
                | "NO_PROXY"
                | "ALL_PROXY"
                | "HTTP_PROXY"
                | "HTTPS_PROXY"
                | "SSL_CERT_FILE"
                | "SSL_CERT_DIR"
        )
        && ![
            "DYLD_",
            "LD_",
            "PYTHON",
            "NODE_",
            "BASH_",
            "MULTPLX_",
            "MX_",
            "PERL5",
            "GIT_CONFIG",
            "NPM_CONFIG_",
        ]
        .iter()
        .any(|p| upper.starts_with(p))
}

fn binding(reference_name: &str, target: &str) -> bool {
    match reference_name.strip_prefix('@') {
        Some(name) => name == target,
        None => reference(reference_name),
    }
}

// Only non-secret, static service options are eligible. Keep the raw query
// in a live candidate and verify its fingerprint again before opening a socket.
fn static_options(url: &str, raw: &str) -> bool {
    if url.len() + 1 + raw.len() > 2048 {
        return false;
    }
    let mut seen = BTreeSet::new();
    raw.split('&').all(|field| {
        let Some((key, value)) = field.split_once('=') else {
            return false;
        };
        let name = key.to_ascii_lowercase().replace(['_', '-', '.'], "");
        multplx_core::mcp::visible(key)
            && !name.is_empty()
            && !matches!(
                name.as_str(),
                "key"
                    | "sig"
                    | "code"
                    | "state"
                    | "nonce"
                    | "session"
                    | "sessionid"
                    | "url"
                    | "redirect"
                    | "callback"
            )
            && ![
                "token",
                "password",
                "passwd",
                "auth",
                "apikey",
                "secret",
                "signature",
                "credential",
                "cookie",
                "bearer",
                "accesskey",
                "privatekey",
            ]
            .iter()
            .any(|word| name.contains(word))
            && seen.insert(key.to_ascii_lowercase())
            && seen.len() <= 32
            && value.split(',').all(|v| {
                multplx_core::mcp::visible(v)
                    && !(v.len() >= 32 && v.bytes().all(|b| b.is_ascii_alphanumeric()))
            })
    })
}

/// Pure validation. Neither env references nor DNS are resolved for discovery.
pub(crate) fn validate(server: &Server) -> Result<(), String> {
    let (allow, deny) = match server {
        Server::Stdio {
            command,
            args,
            sha256,
            env,
            cwd,
            allow,
            deny,
            ..
        } => {
            if cwd
                .as_ref()
                .is_some_and(|dir| !Path::new(dir).is_absolute() || dir.contains(char::is_control))
            {
                return Err(
                    "Set cwd to an absolute working directory in the source profile.".into(),
                );
            }
            if !Path::new(command).is_absolute()
                || args.len() > 64
                || sha256.len() != 64
                || !sha256.bytes().all(|b| b.is_ascii_hexdigit())
            {
                return Err("Select an installed MCP executable and review it again.".into());
            }
            if env.len() > 64 || env.iter().any(|(k, v)| !reference(k) || !binding(v, k)) {
                return Err(
                    "Use up to 64 named service variables. Remove overrides of PATH, HOME, proxy and runtime settings.".into(),
                );
            }
            (allow, deny)
        }
        Server::Http {
            url,
            bearer_env,
            headers,
            query,
            query_digest,
            allow,
            deny,
            ..
        } => {
            http::validate_url(url)?;
            match (query, query_digest) {
                (None, None) => (),
                (Some(raw), Some(hash)) if static_options(url, raw)
                    && &crate::library::digest(raw)? == hash => (),
                _ => return Err("Use static URL options only. Move credentials to HTTPS headers and remove redirects, repeated names and encoded values.".into()),
            }
            if (bearer_env.is_some() || !headers.is_empty()) && !url.starts_with("https://") {
                return Err("Credentials and custom headers require an HTTPS endpoint.".into());
            }
            if headers.len() > 32
                || headers
                    .iter()
                    .any(|(key, name)| !http::custom_header(key) || !binding(name, key))
                || (bearer_env.is_some() && headers.contains_key("authorization"))
            {
                return Err("Use distinct service header names and variables. Remove transport or routing header overrides.".into());
            }
            if bearer_env
                .as_deref()
                .is_some_and(|name| !binding(name, "authorization"))
            {
                return Err("Use a named service token variable for this MCP server.".into());
            }
            (allow, deny)
        }
    };
    if allow.as_ref().is_some_and(|v| v.len() > 256)
        || deny.len() > 256
        || allow.iter().flatten().chain(deny).any(|s| !valid_name(s))
    {
        return Err("The MCP tool restrictions are incompatible.".into());
    }
    Ok(())
}

pub(crate) fn auth_ready(
    home: &Path,
    id: &str,
    revision: &str,
    server: &Server,
) -> Result<(), String> {
    validate(server)?;
    credentials(home, id, revision, server).map(|_| ())
}

// Some services echo only the token portion of an Authorization header.
fn secret_parts(value: &str) -> impl Iterator<Item = &str> {
    let token = value.split_once(' ').and_then(|(scheme, rest)| {
        let token = rest.trim();
        (!token.is_empty()
            && (scheme.eq_ignore_ascii_case("Bearer") || scheme.eq_ignore_ascii_case("Basic")))
        .then_some(token)
    });
    std::iter::once(value).chain(token)
}

// The server is untrusted. In particular, credential echoes in either keys
// or values of its schemas/results must never become model or receipt text.
fn checked(value: Value, secrets: &[&String]) -> Result<Value, String> {
    let encoded = serde_json::to_string(&value).map_err(|_| INVALID)?;
    if encoded.len() > LIMIT {
        return Err(TOO_LARGE.into());
    }
    for secret in secrets.iter().flat_map(|value| secret_parts(value)) {
        let quoted = serde_json::to_string(secret).map_err(|_| INVALID)?;
        if encoded.contains(&quoted[1..quoted.len() - 1]) {
            return Err(
                "The MCP response contains private service information and was withheld.".into(),
            );
        }
    }
    Ok(value)
}

pub(crate) fn invoke(
    home: &Path,
    (id, revision, recipient): (&str, &str, Option<&str>),
    server: &Server,
    call: Option<(&str, &Value, &str)>,
    cancelled: &dyn Fn() -> bool,
    revalidate: &dyn Fn() -> Result<(), String>,
) -> Result<Value, String> {
    let budget = Budget {
        until: Instant::now() + Duration::from_secs(30),
        cancelled,
    };
    budget.check()?;
    validate(server)?;
    if let Some((name, args, digest)) = call
        && (!valid_name(name)
            || !allowed(server, name)
            || digest.len() != 64
            || !args.is_object()
            || args.to_string().len() > 64 * 1024)
    {
        return Err("This MCP tool or request is outside the approved limits.".into());
    }
    let values = credentials(home, id, revision, server)?;
    let endpoint = super::auth::endpoint(server);
    let oauth = || {
        endpoint
            .map(|url| super::auth::bearer(home, id, revision, url))
            .transpose()
            .map(Option::flatten)
    };
    let grant = oauth()?;
    // A sign-out or replacement invalidates even an in-flight connection.
    // Never continue with a cached token or switch identities mid-session.
    let stale = || {
        cancelled()
            || (!values.is_empty()
                && !credentials(home, id, revision, server)
                    .is_ok_and(|current| std::sync::Arc::ptr_eq(&current, &values)))
            || !oauth().is_ok_and(|current| current == grant)
    };
    let budget = Budget {
        cancelled: &stale,
        ..budget
    };
    match server {
        Server::Stdio { .. } => {
            let operation = |session: &mut stdio::Session, budget: &Budget| {
                run(
                    session,
                    server,
                    call,
                    budget,
                    &values.sensitive(),
                    revalidate,
                )
            };
            if let Some(recipient) = recipient {
                return stdio::lifecycle::invoke(
                    home,
                    (id, revision, recipient),
                    &budget,
                    revalidate,
                    |budget| stdio::Session::connect(server, &values, budget),
                    operation,
                );
            }
            budget.check()?;
            let mut session = stdio::Session::connect(server, &values, &budget)?;
            operation(&mut session, &budget)
        }
        Server::Http {
            url,
            bearer_env,
            headers,
            legacy_sse,
            query,
            ..
        } => {
            let token = match bearer_env {
                Some(name) => Some(values.get(name).ok_or(INVALID)?),
                None => grant.as_ref(),
            };
            let mut session = http::Session::new(url, token.map(String::as_str), headers, &values)?
                .with_options(query.as_deref())?;
            if *legacy_sse {
                session.use_legacy_sse();
            }
            let mut secrets = values.sensitive();
            secrets.extend(token);
            // Suppress URL echoes without treating common public option values
            // such as "true" or "read" as credentials in tool schemas.
            let options: Vec<_> = query
                .iter()
                .flat_map(|s| s.split('&'))
                .map(String::from)
                .collect();
            secrets.extend(&options);
            let result = run(&mut session, server, call, &budget, &secrets, revalidate);
            if budget.check().is_ok() {
                if session.rejected && endpoint.is_some() {
                    let challenge = session.challenge.as_deref().filter(|s| {
                        !secrets
                            .iter()
                            .flat_map(|value| secret_parts(value))
                            .any(|v| s.contains(v))
                    });
                    super::auth::reject(home, id, revision, url, challenge);
                } else {
                    session.close();
                }
            }
            result
        }
    }
}

// Ignore bounded, unsolicited notifications. Do not service sampling,
// roots, elicitation or arbitrary server requests on the caller's authority.
fn response(mut msg: Value, id: u64) -> Result<Option<Value>, String> {
    if msg["jsonrpc"] != "2.0" {
        return Err(INVALID.into());
    }
    if msg.get("id").is_none()
        && msg["method"]
            .as_str()
            .is_some_and(|s| s.starts_with("notifications/"))
    {
        if msg["method"] == "notifications/tools/list_changed" {
            return Err(CHANGED.into());
        }
        return Ok(None);
    }
    if msg["id"] != id || msg.get("method").is_some() {
        return Err(INVALID.into());
    }
    if msg.get("error").is_some() {
        return Err("The MCP server reported a request error.".into());
    }
    if !msg["result"].is_object() {
        return Err(INVALID.into());
    }
    Ok(Some(msg["result"].take()))
}

fn initialize(session: &mut dyn Transport, budget: &Budget, server: &Server) -> Result<(), String> {
    let budget = &budget.phase(server.options().startup);
    let mut params = json!({
        "protocolVersion":VERSION,"capabilities":{},"clientInfo":{"name":"Multplx","version":env!("CARGO_PKG_VERSION")}
    });
    if let Some(extra) = &server.options().initialization {
        params["initializationOptions"] = extra.clone();
    }
    let init = session.exchange(
        json!({"jsonrpc":"2.0","id":1,"method":"initialize","params":params}),
        budget,
    )?;
    let version = init["protocolVersion"].as_str().ok_or(INVALID)?;
    if !matches!(
        version,
        VERSION | "2025-06-18" | "2025-03-26" | "2024-11-05"
    ) || !init["capabilities"]["tools"].is_object()
    {
        return Err("This server does not support compatible MCP tools.".into());
    }
    session.initialized(version);
    session.exchange(
        json!({"jsonrpc":"2.0","method":"notifications/initialized"}),
        budget,
    )?;
    Ok(())
}

fn run(
    session: &mut dyn Transport,
    server: &Server,
    call: Option<(&str, &Value, &str)>,
    budget: &Budget,
    secrets: &[&String],
    revalidate: &dyn Fn() -> Result<(), String>,
) -> Result<Value, String> {
    if !session.ready() {
        initialize(session, budget, server)?;
    }
    let mut cursor = json!({});
    let mut names = BTreeSet::new();
    let mut tools = vec![];
    let mut unavailable = vec![];
    for id in 2..=9 {
        let page = session.exchange(
            json!({"jsonrpc":"2.0","id":id,"method":"tools/list","params":cursor}),
            budget,
        )?;
        for tool in page["tools"].as_array().ok_or(INVALID)? {
            let name = tool["name"]
                .as_str()
                .filter(|s| valid_name(s))
                .ok_or(INVALID)?;
            if !names.insert(name.to_owned()) || names.len() > 256 {
                return Err("The MCP server returned duplicate or too many tools.".into());
            }
            if !allowed(server, name) {
                continue;
            }
            let input = &tool["inputSchema"];
            if tool["execution"]["taskSupport"] == "required" {
                unavailable.push(json!({"name":name,"reason":"Requires asynchronous MCP tasks."}));
                continue;
            }
            if !schema::supported(input) {
                unavailable.push(json!({"name":name,"reason":"Unsupported input schema."}));
                continue;
            }
            let mut pinned = tool.clone();
            pinned.sort_all_objects();
            let digest = format!("{:x}", Sha256::digest(pinned.to_string()));
            tools.push(
                json!({"name":name,"description":tool["description"].as_str().unwrap_or_default(),
                "inputSchema":input,"schema_digest":digest}),
            );
        }
        if page["nextCursor"].is_null() {
            break;
        }
        let next = page["nextCursor"].as_str().ok_or(INVALID)?;
        if id == 9 || next.len() > 4096 || next.is_empty() {
            return Err(TOO_LARGE.into());
        }
        cursor = json!({"cursor":next});
    }
    budget.check()?;
    let inventory = checked(json!({"tools":tools,"unavailable":unavailable}), secrets)?;
    let Some((name, args, digest)) = call else {
        return Ok(inventory);
    };
    let tool = tools
        .iter()
        .find(|t| t["name"] == name && t["schema_digest"] == digest)
        .ok_or(CHANGED)?;
    if !schema::accepts(&tool["inputSchema"], args) {
        return Err("The arguments do not match the MCP tool’s input schema.".into());
    }
    // The source may have changed during initialize or paginated listing.
    // Check the grant at the last boundary before disclosing arguments.
    revalidate()?;
    budget.check()?;
    let msg = json!({"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":name,"arguments":args}});
    let budget = &budget.phase(server.options().tool);
    session
        .exchange(msg, budget)
        .and_then(|result| {
            budget.check()?;
            tool_result(result, secrets)
        })
        .map_err(|e| format!("{e} The call may have run. Check the service before retrying."))
}

fn tool_result(result: Value, secrets: &[&String]) -> Result<Value, String> {
    let content = result["content"].as_array().ok_or(INVALID)?;
    if !content
        .iter()
        .all(|c| c["type"] == "text" && c["text"].is_string())
    {
        return Err("This tool returned unsupported non-text MCP content.".into());
    }
    let text: Vec<_> = content
        .iter()
        .map(|c| json!({"type":"text","text":c["text"]}))
        .collect();
    let mut output = json!({"content":text,"isError":result.get("isError").unwrap_or(&Value::Bool(false)).as_bool().ok_or(INVALID)?});
    if let Some(structured) = result.get("structuredContent") {
        if !structured.is_object() {
            return Err(INVALID.into());
        }
        output["structuredContent"] = structured.clone();
    }
    checked(output, secrets)
}
