//! Native registrations remain under Codex. Check injected entries separately.
//! Effective config is additive in both supported releases. A CLI override
//! alone does not exclude user, plugin or workspace registrations.
use super::*;
use multplx_core::mcp::{endpoint, visible};
use std::path::Path;
use std::time::{Duration, Instant};

fn hex(s: &str, len: usize) -> bool {
    s.len() == len && s.bytes().all(|b| b.is_ascii_hexdigit())
}

fn valid(server: &ApprovedServer) -> bool {
    let entry = &server.entry;
    let Some(fields) = entry.as_object() else {
        return false;
    };
    if !visible(&server.name)
        || server.name.len() > 64
        || server.name.contains('.')
        || !hex(&server.revision, 32)
    {
        return false;
    }
    if let Some(url) = entry["url"].as_str() {
        return fields.len() == 1 && endpoint(url) && server.executable_sha256.is_none();
    }
    fields.len() == 2
        && entry["command"].as_str().is_some_and(|cmd| {
            Path::new(cmd).is_absolute() && cmd.len() <= 1024 && !cmd.contains(char::is_control)
        })
        && entry["args"].as_array().is_some_and(|args| {
            args.len() <= 64
                && args.iter().all(|v| {
                    v.as_str()
                        .is_some_and(|s| s.len() <= 4096 && !s.contains(char::is_control))
                })
        })
        && server
            .executable_sha256
            .as_deref()
            .is_some_and(|s| hex(s, 64))
}

pub(super) fn validate(c: &Config) -> Result<()> {
    if !c.codex_inactive_servers.is_empty() {
        if c.existing_codex.is_none() {
            return Err(Error::InvalidConfig);
        }
        validate_inactive(&c.codex_inactive_servers)?;
    }
    if c.mcp_servers.is_empty() {
        return Ok(());
    }
    let mut seen = BTreeSet::new();
    if c.probe
        || !c.codex_inactive_servers.is_empty()
        || c.account.is_none()
        || c.mcp_servers.len() > 32
        || c.mcp_servers
            .iter()
            .any(|s| !valid(s) || !seen.insert(s.name.to_ascii_lowercase().replace('-', "_")))
        || override_arg(c).len() > 64 * 1024
    {
        return Err(Error::InvalidConfig);
    }
    Ok(())
}

// Settings rejects secrets. Only public literal strings and arrays are
// accepted here, JSON quoting provides a TOML basic string for each.
fn override_arg(c: &Config) -> String {
    let values = c
        .mcp_servers
        .iter()
        .map(|s| {
            let body = s
                .entry
                .as_object()
                .expect("validated server object")
                .iter()
                .map(|(key, val)| format!("{key}={val}"))
                .collect::<Vec<_>>()
                .join(",");
            format!("{}={{{body}}}", json!(s.name))
        })
        .collect::<Vec<_>>()
        .join(",");
    format!("mcp_servers={{{values}}}")
}

// A single inline table overrides each server by its literal name, including
// names containing dots. Do not serialize any command, URL, header or secret.
pub(crate) fn validate_inactive(names: &BTreeSet<String>) -> Result<()> {
    if names.len() > 256
        || names.iter().any(|name| {
            name.trim().is_empty()
                || name.len() > 128
                || name.contains(char::is_control)
                || name.contains(['"', '=', '{', '}'])
        })
    {
        return Err(Error::CodexMcpIsolation);
    }
    Ok(())
}

pub(super) fn args(c: &Config, args: &mut Vec<String>) {
    if !c.codex_inactive_servers.is_empty() {
        let entries = c
            .codex_inactive_servers
            .iter()
            .map(|name| format!("{}={{enabled=false}}", json!(name)))
            .collect::<Vec<_>>()
            .join(",");
        args.extend(["-c".into(), format!("mcp_servers={{{entries}}}")]);
    } else if !c.mcp_servers.is_empty() && c.existing_codex.is_none() {
        for value in [
            "features.mcp_connection_sharing=false".into(),
            "features.mcp_lazy_stdio_startup=false".into(),
            "mcp_oauth_credentials_store=\"file\"".into(),
            override_arg(c),
        ] {
            args.extend(["-c".into(), value]);
        }
    }
}

pub(super) fn effective(c: &Config, v: &Value) -> bool {
    if c.existing_codex.is_some() && c.codex_inactive_servers.is_empty() {
        if c.mcp_servers.is_empty() {
            return true;
        }
        let Some(registered) = v["mcp_servers"].as_object() else {
            return false;
        };
        // Reject aliases before injecting a thread-only transport. Never merge
        // an approved command with the headers or environment of another.
        let collides = |name: &str| {
            c.mcp_servers.iter().any(|server| {
                server
                    .name
                    .replace('-', "_")
                    .eq_ignore_ascii_case(&name.replace('-', "_"))
            })
        };
        return !registered.keys().any(|name| collides(name))
            && !v["plugins"]
                .as_object()
                .into_iter()
                .flat_map(|p| p.values())
                .filter_map(|p| p["mcp_servers"].as_object())
                .any(|mcp| mcp.keys().any(|name| collides(name)));
    }
    let Some(entries) = v["mcp_servers"].as_object() else {
        return false;
    };
    if c.existing_codex.is_some() {
        return entries.len() == c.codex_inactive_servers.len()
            && c.codex_inactive_servers.iter().all(|name| {
                entries
                    .get(name)
                    .is_some_and(|entry| entry["enabled"] == false)
            });
    }
    entries.len() == c.mcp_servers.len()
        && (entries.is_empty()
            || (v["features"]["mcp_connection_sharing"] == false
                && v["features"]["mcp_lazy_stdio_startup"] == false
                && v["mcp_oauth_credentials_store"] == "file"
                && c.mcp_servers.iter().all(|s| {
                    let mut expected = s.entry.clone();
                    expected["environment_id"] = json!("local");
                    expected["enabled"] = json!(true);
                    expected["tool_timeout_sec"] = Value::Null;
                    entries.get(&s.name) == Some(&expected)
                })))
}

// Recheck at the last host-controlled boundary before thread/start or
// thread/resume, when Codex can actually spawn an approved command.
fn current(s: &ApprovedServer) -> bool {
    multplx_core::mcp::codex::pin(&s.entry).as_deref()
        == Ok(s.executable_sha256.as_deref().unwrap_or("http"))
}

fn row(s: &ApprovedServer, status: &str) -> McpStatus {
    McpStatus {
        name: s.name.clone(),
        revision: s.revision.clone(),
        status: status.into(),
        tools: vec![],
    }
}

fn transport(s: &ApprovedServer, v: &Value) -> bool {
    if !v["pluginId"].is_null() || !v["environmentId"].is_null() {
        return false;
    }
    match s.entry["url"].as_str() {
        None => v["httpOrigin"].is_null() && v["httpUrl"].is_null(),
        Some(url) => {
            let Some((scheme, rest)) = url.split_once("://") else {
                return false;
            };
            let host = rest.split('/').next().unwrap_or_default();
            let origin = format!("{scheme}://{host}");
            v["httpOrigin"]
                .as_str()
                .is_some_and(|actual| actual.eq_ignore_ascii_case(&origin))
                && (v.get("httpUrl").is_none() || v["httpUrl"] == url)
        }
    }
}

// The 32-server approval limit also bounds concurrency. A cursor never
// extends the time available to that server or starts another connection.
const STATUS_TIMEOUT: Duration = Duration::from_secs(4);
const MAX_PAGES: usize = 128;
pub(super) const MAX_TOOLS: usize = 8192;

pub(super) struct Pending {
    index: usize,
    until: Instant,
    cursors: BTreeSet<String>,
    tools: BTreeSet<String>,
}

impl Pending {
    fn inspect<'a>(
        &mut self,
        s: &ApprovedServer,
        v: &'a Value,
    ) -> std::result::Result<Option<&'a str>, &'static str> {
        let Some([server]) = v["data"].as_array().map(Vec::as_slice) else {
            return Err("unavailable");
        };
        let Some(name) = server["name"].as_str() else {
            return Err("unavailable");
        };
        if name != s.name
            || !server["pluginId"].is_null()
            || !server["environmentId"].is_null()
            || ((!server["httpOrigin"].is_null() || !server["httpUrl"].is_null())
                && !transport(s, server))
        {
            return Err("changed");
        }
        if server["runtimeStatus"] == "authenticationRequired"
            || server["authStatus"] == "notLoggedIn"
        {
            return Err("auth_required");
        }
        if server["runtimeStatus"] != "connected" || server.get("toolsError") != Some(&Value::Null)
        {
            return Err("unavailable");
        }
        if !transport(s, server) {
            return Err("changed");
        }
        if !matches!(
            server["authStatus"].as_str(),
            Some("unsupported" | "unknown")
        ) {
            return Err("unavailable");
        }
        let tools = server["tools"].as_object().ok_or("incomplete")?;
        if tools.len() > MAX_TOOLS
            || tools.iter().any(|(name, tool)| {
                name.len() > 64
                    || !visible(name)
                    || tool["name"] != *name
                    || self.tools.len() == MAX_TOOLS
                    || !self.tools.insert(name.clone())
            })
        {
            return Err("incomplete");
        }
        match v.get("nextCursor") {
            Some(Value::Null) => Ok(None),
            Some(Value::String(cursor))
                if !cursor.is_empty()
                    && cursor.len() <= 4096
                    && self.cursors.len() < MAX_PAGES - 1
                    && self.cursors.insert(cursor.clone()) =>
            {
                Ok(Some(cursor))
            }
            _ => Err("incomplete"),
        }
    }
}

impl Adapter {
    pub(super) fn mcp_changed(&mut self) -> Outputs {
        if self.config.existing_codex.is_some() && self.config.mcp_servers.is_empty() {
            return Err(Error::CodexMcpIsolation);
        }
        if self.config.mcp_servers.is_empty() {
            return Err(Error::Policy);
        }
        self.phase = Phase::Done;
        let rows = self
            .config
            .mcp_servers
            .iter()
            .map(|s| row(s, "changed"))
            .collect();
        Ok(vec![
            event(Event::McpStatus(rows)),
            event(Event::Blocked(Error::Policy)),
        ])
    }

    pub(super) fn mcp_current(&self) -> bool {
        self.config.mcp_servers.iter().all(current)
    }

    pub(super) fn inventory(&mut self) -> Outputs {
        if self.config.mcp_servers.is_empty() {
            return Ok(vec![self.prepare_submission()]);
        }
        let until = Instant::now() + STATUS_TIMEOUT;
        let mut requests = Vec::new();
        for index in 0..self.config.mcp_servers.len() {
            self.mcp.push(row(&self.config.mcp_servers[index], "slow"));
            requests.push(self.mcp_request(
                Pending {
                    index,
                    until,
                    cursors: BTreeSet::new(),
                    tools: BTreeSet::new(),
                },
                None,
            ));
        }
        Ok(requests)
    }

    fn mcp_request(&mut self, pending: Pending, cursor: Option<&str>) -> Output {
        // Omitting either selector starts a separate discovery connection.
        let server = &self.config.mcp_servers[pending.index];
        let mut params =
            json!({"threadId":self.session,"serverName":server.name,"detail":"toolsAndAuthOnly"});
        if let Some(cursor) = cursor {
            params["cursor"] = json!(cursor);
        }
        let request = self.request(Rpc::Mcp, params);
        self.mcp_pending.insert(self.next, pending);
        request
    }

    pub(super) fn mcp_status(
        &mut self,
        id: u64,
        result: std::result::Result<&Value, &'static str>,
    ) -> Outputs {
        let mut pending = self.mcp_pending.remove(&id).ok_or(Error::Protocol)?;
        let index = pending.index;
        if Instant::now() < pending.until {
            match result.and_then(|v| pending.inspect(&self.config.mcp_servers[index], v)) {
                Ok(Some(cursor)) => return Ok(vec![self.mcp_request(pending, Some(cursor))]),
                Ok(None) => {
                    self.mcp[index].status = "active".into();
                    self.mcp[index].tools = pending.tools.into_iter().collect();
                }
                Err(reason) => self.mcp[index].status = reason.into(),
            }
        }
        Ok(self.finish_mcp())
    }

    pub(super) fn expire_mcp(&mut self, now: Instant) -> Vec<Output> {
        if self.mcp_pending.is_empty() {
            return vec![];
        }
        self.mcp_pending.retain(|&id, pending| {
            if now < pending.until {
                return true;
            }
            self.waiting.remove(&id);
            self.discovery.expired.insert(id, Rpc::Mcp);
            false
        });
        self.finish_mcp()
    }

    fn finish_mcp(&mut self) -> Vec<Output> {
        if !self.mcp_pending.is_empty() {
            return vec![];
        }
        // No page or timeout can confer authority. Recheck all pins, even
        // on error, and fail closed on evidence of a different transport.
        for (status, approved) in self.mcp.iter_mut().zip(&self.config.mcp_servers) {
            if !current(approved) {
                *status = row(approved, "changed");
            }
        }
        let mut out = vec![event(Event::McpStatus(self.mcp.clone()))];
        if self.mcp.iter().any(|s| s.status == "changed") {
            self.phase = Phase::Done;
            out.push(event(Event::Blocked(Error::Policy)));
        } else {
            out.push(self.prepare_submission());
        }
        out
    }

    pub(super) fn mcp_tool(&self, v: &Value) -> Result<String> {
        let server = key(&v["server"])?;
        let tool = key(&v["tool"])?;
        if self.config.existing_codex.is_some()
            && !self.config.codex_inactive_servers.contains(&server)
            && !self
                .config
                .native_disabled
                .contains(&format!("mcp:{server}"))
            && !self
                .config
                .mcp_servers
                .iter()
                .any(|s| crate::settings::same_server_name(&s.name, &server))
        {
            // This is an observation, never an authorization to run a tool.
            return Ok(format!("{server}/{tool}"));
        }
        if !v["pluginId"].is_null()
            || !v["environmentId"].is_null()
            || !self.mcp.iter().any(|s| {
                s.name == server && s.status == "active" && s.tools.binary_search(&tool).is_ok()
            })
        {
            return Err(Error::Policy);
        }
        Ok(format!("{server}/{tool}"))
    }
}
