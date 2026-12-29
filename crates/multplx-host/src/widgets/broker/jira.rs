//! One fixed MCP query. Tool library review and widget review are separate
//! requirements. No conversation, provider process or execution handle is used.
use super::{Cell, Dispatch, Failure, Refresh};
use crate::library::{self, Server, mcp};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    io::Read,
    path::Path,
    sync::{
        Arc, OnceLock,
        atomic::{AtomicBool, Ordering},
    },
    time::{Duration, Instant},
};

const TOOL: &str = "jira_search";
const LIMIT: usize = 25;
const UNAVAILABLE: &str = "Enable one reviewed widget-jira web server with only jira_search in the Tool library and check its sign-in.";
const FAILED: &str = "Jira could not return assigned issues. Check the read-only search tool and reopen this widget.";
const QUERY: &str = "assignee = currentUser() AND statusCategory != Done ORDER BY updated DESC";

/// Identifies the reviewed source and the current sign-in, never its secrets.
#[derive(Clone, PartialEq, Eq)]
pub(super) struct Binding {
    id: String,
    revision: String,
    credentials: u64,
    oauth: u64,
}

pub(super) struct Review {
    pub(super) pin: String,
    destination: String,
    catalog: Arc<AtomicBool>,
    pub(super) binding: Binding,
    pub(super) checked: Instant,
}

impl Review {
    // Called only on a broker worker. Never retain the live server, an
    // environment binding or any authorization material in the cache.
    pub(super) fn resolve(home: &Path) -> Result<Self, &'static str> {
        let catalog = library::watch_catalog(home);
        let (binding, server) = Binding::resolve(home)?;
        let Server::Http { url, query, .. } = server else {
            return Err(UNAVAILABLE);
        };
        let destination = query.map_or_else(|| url.clone(), |q| format!("{url}?{q}"));
        let pin = binding.pin()?;
        let review = Self {
            binding,
            destination,
            catalog,
            pin,
            checked: Instant::now(),
        };
        if !review.current(home) {
            return Err(super::CHANGED);
        }
        Ok(review)
    }

    pub(super) fn details(&self) -> Value {
        json!({"name":"widget-jira","destination":self.destination,
               "identity":&self.pin[..12],"pin":self.pin})
    }

    // Only cheap in-process revocation and expiry checks on delivery.
    pub(super) fn current(&self, home: &Path) -> bool {
        let b = &self.binding;
        self.catalog.load(Ordering::Acquire)
            && self.checked.elapsed() < Duration::from_secs(120)
            && library::secrets::generation(home, &b.id, &b.revision) == b.credentials
            && library::auth::generation(home, &b.id, &b.revision) == b.oauth
    }
}

impl Binding {
    fn pin(&self) -> Result<String, &'static str> {
        // A credential generation is unique only for the lifetime of this
        // host process. Never let a future sign-in inherit an old grant.
        static SESSION: OnceLock<Option<[u8; 32]>> = OnceLock::new();
        let mut digest = Sha256::new();
        digest.update(self.id.as_bytes());
        digest.update(self.revision.as_bytes());
        digest.update(self.credentials.to_be_bytes());
        digest.update(self.oauth.to_be_bytes());
        if self.credentials != 0 || self.oauth != 0 {
            let nonce = SESSION.get_or_init(|| {
                let mut bytes = [0; 32];
                std::fs::File::open("/dev/urandom")
                    .ok()?
                    .read_exact(&mut bytes)
                    .ok()?;
                Some(bytes)
            });
            digest.update(nonce.as_ref().ok_or(UNAVAILABLE)?);
        }
        Ok(format!("{:x}", digest.finalize()))
    }

    pub(super) fn resolve(home: &Path) -> Result<(Self, Server), &'static str> {
        let (id, revision, server) = library::widget_jira(home).map_err(|_| UNAVAILABLE)?;
        let credentials = library::secrets::generation(home, &id, &revision);
        let oauth = library::auth::generation(home, &id, &revision);
        if library::auth::status(home, &id, &revision, &server).as_deref() == Some("required") {
            return Err(UNAVAILABLE);
        }
        Ok((
            Self {
                id,
                revision,
                credentials,
                oauth,
            },
            server,
        ))
    }

    pub(super) fn fetch(
        &self,
        home: &Path,
        cancelled: &dyn Fn() -> bool,
        dispatch: &Cell<Dispatch>,
    ) -> Refresh {
        self.search(home, cancelled, dispatch)
            .map(|data| (data, 300))
            // Never replay an uncertain tools/call on an automatic retry.
            .ok_or_else(|| Failure::stop(FAILED))
    }

    fn search(
        &self,
        home: &Path,
        cancelled: &dyn Fn() -> bool,
        dispatch: &Cell<Dispatch>,
    ) -> Option<Value> {
        let resolve = || {
            Self::resolve(home)
                .ok()
                .filter(|(current, _)| current == self && !cancelled())
                .map(|(_, server)| server)
        };
        let check = || resolve().map(|_| ()).ok_or_else(|| UNAVAILABLE.to_owned());
        let invoke = |request| {
            mcp::invoke(
                home,
                (&self.id, &self.revision, None),
                &resolve()?,
                request,
                cancelled,
                &|| {
                    check()?;
                    // For Call, mcp::output invokes this after re-listing,
                    // schema and capacity checks, immediately before exchange.
                    if matches!(request, mcp::Request::Call(..)) {
                        dispatch.set(Dispatch::Submitted);
                    }
                    Ok(())
                },
            )
            .ok()
        };
        let listing = invoke(mcp::Request::ReadOnlyList(TOOL))?;
        let row = &listing.value["tools"][0];
        let properties = &row["inputSchema"]["properties"];
        if row["name"] != TOOL
            || ["jql", "fields", "limit"]
                .iter()
                .any(|k| properties.get(k).is_none())
        {
            return None;
        }
        let digest = row["schema_digest"].as_str()?;
        let args = json!({"jql":QUERY, "fields":"summary,status", "limit":LIMIT});
        let result = invoke(mcp::Request::Call(TOOL, &args, digest))?;
        check().ok()?;
        if result.omitted || !result.images.is_empty() || result.value["isError"] != false {
            return None;
        }
        project(&result.value)
    }
}

fn field(value: &Value, limit: usize) -> Option<&str> {
    value.as_str().filter(|s| {
        !s.trim().is_empty()
            && s.len() <= limit
            && !s.contains(['<', '>'])
            && !s.chars().any(char::is_control)
            && !library::skills::sensitive_arguments(value)
    })
}

// Support structured output and a single JSON text block. No free-form notes,
// service links, descriptions, metadata, tool instructions or error bodies.
fn project(result: &Value) -> Option<Value> {
    let text;
    let data = match result.get("structuredContent") {
        // FastMCP wraps typed string results in {"result":...}. Decode
        // exactly one JSON document and still enforce the issue projection.
        Some(value) if value.get("result").is_some() => {
            if value.as_object()?.len() != 1 {
                return None;
            }
            text = serde_json::from_str::<Value>(value["result"].as_str()?).ok()?;
            &text
        }
        Some(value) => value,
        None => {
            let [block] = result["content"].as_array()?.as_slice() else {
                return None;
            };
            if block["type"] != "text" {
                return None;
            }
            text = serde_json::from_str::<Value>(block["text"].as_str()?).ok()?;
            &text
        }
    };
    let issues = data["issues"].as_array()?;
    if issues.len() > LIMIT {
        return None;
    }
    let mut rows = Vec::with_capacity(issues.len());
    for issue in issues {
        let key = field(&issue["key"], 64)?;
        let (project, number) = key.split_once('-')?;
        if project.is_empty()
            || number.is_empty()
            || !project
                .bytes()
                .all(|b| b.is_ascii_uppercase() || b.is_ascii_digit() || b == b'_')
            || !number.bytes().all(|b| b.is_ascii_digit())
        {
            return None;
        }
        let fields = issue.get("fields").unwrap_or(issue);
        let summary = field(&fields["summary"], 1024)?;
        let status = &fields["status"];
        let status = field(status.get("name").unwrap_or(status), 128)?;
        rows.push(json!({"key":key, "summary":summary, "status":status}));
    }
    Some(json!({"issues":rows}))
}

#[cfg(test)]
mod tests;
