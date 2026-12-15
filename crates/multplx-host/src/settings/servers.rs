//! Keep saved transports outside the implicit Codex startup profile.
//! Activation is a separate, reversible decision. Never probe on inventory.
use super::{ENCODE, profiles, sensitive, workspace};
use crate::providers::{ApprovedServer, McpStatus};
use multplx_core::mcp::{self, Provider, codex};
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
};

const PRIVATE: &str = "Remove credentials and use the provider’s authentication controls.";
const LIMIT: &str =
    "Enable up to 32 Codex servers with a combined configuration of at most 64 KiB.";

fn files(home: &Path) -> (PathBuf, PathBuf) {
    (
        home.join("config/mcp.json"),
        home.join("config/codex-mcp.toml"),
    )
}

fn safe(entry: &Value) -> Result<(), String> {
    let text = entry.to_string().to_ascii_lowercase();
    if sensitive(&text)
        || [
            "--token",
            "--password",
            "--secret",
            "--authorization",
            "--auth-token",
            "private key",
        ]
        .iter()
        .any(|s| text.contains(s))
    {
        return Err(PRIVATE.into());
    }
    Ok(())
}

pub fn prepare_codex_profile(root: &Path) -> Result<(), String> {
    let home = workspace(root, false)?;
    let (receipt, path) = files(&home);
    let [(_, codex), _, _] = profiles(root)?;
    codex::isolate_profile(&receipt, &codex.join("config.toml"), &path).map_err(String::from)
}

pub fn codex_servers(root: &Path) -> Result<Vec<ApprovedServer>, String> {
    let (receipt, path) = files(&workspace(root, false)?);
    let mut servers = Vec::new();
    let mut bytes = 0;
    for item in codex::enabled(&receipt, &path)? {
        if safe(&item.entry).is_err() {
            continue;
        }
        bytes += item.entry.to_string().len() + item.name.len();
        if servers.len() >= 32 || bytes > 65536 {
            return Err(LIMIT.into());
        }
        servers.push(ApprovedServer {
            name: item.name,
            revision: item.revision,
            entry: item.entry,
            executable_sha256: item.executable_sha256,
        });
    }
    Ok(servers)
}

fn check_room(root: &Path, name: &str, entry: &Value) -> Result<(), String> {
    let existing = codex_servers(root)?;
    let bytes: usize = existing
        .iter()
        .map(|row| row.entry.to_string().len() + row.name.len())
        .sum();
    if existing.len() >= 32 || bytes + name.len() + entry.to_string().len() > 65536 {
        return Err(LIMIT.into());
    }
    Ok(())
}

pub(super) fn review(
    root: &Path,
    home: &Path,
    name: &str,
    revision: &str,
) -> Result<Value, String> {
    let (receipt, path) = files(home);
    let original = profiles(root)?[0].1.join("config.toml");
    let selected = if path.try_exists().map_err(|_| super::UNSAFE)? {
        path
    } else {
        original
    };
    let entry = codex::review(&receipt, &selected, name, revision)?;
    safe(&entry)?;
    Ok(entry)
}

pub(super) fn activate(
    root: &Path,
    home: &Path,
    name: &str,
    revision: &str,
    enabled: bool,
) -> Result<Value, String> {
    prepare_codex_profile(root)?;
    let (receipt, path) = files(home);
    if enabled {
        let (id, _) = revision
            .split_once('.')
            .ok_or("Review the server before enabling it.")?;
        check_room(root, name, &review(root, home, name, id)?)?;
    }
    codex::set_enabled(&receipt, &path, name, revision, enabled)?;
    Ok(Value::Null)
}

pub(super) fn inventory(
    root: &Path,
    home: &Path,
    action: mcp::Action,
    body: &Value,
) -> Result<Value, String> {
    let [(_, codex), (_, claude), (_, cursor)] = profiles(root)?;
    let (receipt, path) = files(home);
    let read_only = action == mcp::Action::List;
    if !read_only {
        prepare_codex_profile(root)?;
    }
    let path = if read_only && !path.try_exists().map_err(|_| super::UNSAFE)? {
        codex.join("config.toml")
    } else {
        path
    };
    let paths = BTreeMap::from([
        (Provider::Codex, path),
        (Provider::Claude, claude.join(".claude.json")),
        (Provider::Cursor, cursor.join("mcp.json")),
    ]);
    let mut body = body.clone();
    if action == mcp::Action::Add {
        if body["command"]
            .as_str()
            .is_some_and(|s| !Path::new(s).is_absolute())
        {
            return Err("Choose a local executable by its absolute path.".into());
        }
        safe(&body)?;
        if let Some(enable) = body
            .as_object_mut()
            .and_then(|obj| obj.remove("enable_codex"))
            && enable
                .as_bool()
                .ok_or("Expected an explicit activation choice.")?
        {
            check_room(root, body["name"].as_str().unwrap_or_default(), &body)?;
            codex::add_enabled(&body, &receipt, &paths)?;
            return Ok(Value::Null);
        }
    }
    let input = serde_json::to_vec(&body).map_err(|_| ENCODE)?;
    let mut value = mcp::manage(action, input.as_slice(), &receipt, &paths)?;
    if !read_only {
        return Ok(Value::Null);
    }
    let enabled = codex_servers(root)?;
    if let Some(servers) = value["servers"].as_array_mut() {
        for server in servers {
            if server["managed"] == false {
                server["source"] = json!("Private profile");
            }
            let active = server["codexEnabled"] == true;
            let matches = enabled
                .iter()
                .any(|s| server["name"] == s.name && server["revision"] == s.revision);
            if let Some(rows) = server["harnesses"].as_array_mut() {
                for row in rows.iter_mut().filter(|r| r["status"] == "configured") {
                    row["detail"] = if row["harness"] != "codex" {
                        json!(
                            "Saved configuration only. No verified runtime connection is available."
                        )
                    } else if !active {
                        json!("Not enabled for Codex sessions.")
                    } else if !matches {
                        row["status"] = json!("conflict");
                        json!(
                            "Server changed or unavailable. Disable it and review the original before enabling again."
                        )
                    } else {
                        json!("Enabled for a new Codex session. No active connection confirmed.")
                    };
                }
            }
        }
    }
    Ok(value)
}

/// Join live observations only by exact managed revision, never by label alone.
pub fn apply_mcp_status(inventory: &mut Value, observed: &[McpStatus]) {
    let Some(servers) = inventory["servers"].as_array_mut() else {
        return;
    };
    for server in servers
        .iter_mut()
        .filter(|s| s["managed"] == true && s["codexEnabled"] == true)
    {
        let mut matching = observed
            .iter()
            .filter(|s| server["name"] == s.name && server["revision"] == s.revision);
        let Some(sample) = matching.next() else {
            continue;
        };
        if matching.next().is_some() {
            continue;
        }
        let Some(row) = server["harnesses"].as_array_mut().and_then(|rows| {
            rows.iter_mut()
                .find(|r| r["harness"] == "codex" && r["status"] == "configured")
        }) else {
            continue;
        };
        let (status, detail) = match sample.status.as_str() {
            "active" => ("connected", "Connected in the active Codex session."),
            "unavailable" => ("failed", "Unavailable in the active Codex session."),
            "changed" => (
                "conflict",
                "The active session reported a different configuration.",
            ),
            _ => continue,
        };
        row["status"] = json!(status);
        row["detail"] = json!(detail);
        if status == "connected" {
            server["tools"] = json!(
                sample
                    .tools
                    .iter()
                    .filter(|s| s.len() <= 64 && mcp::visible(s) && !sensitive(s))
                    .take(128)
                    .collect::<Vec<_>>()
            );
        }
    }
}
