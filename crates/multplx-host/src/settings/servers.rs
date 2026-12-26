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

pub(crate) fn validate_mcp_add(body: &Value) -> Result<(), String> {
    if body["command"]
        .as_str()
        .is_some_and(|s| !Path::new(s).is_absolute())
    {
        return Err("Choose a local executable by its absolute path.".into());
    }
    safe(body)
}

fn cursor_file(home: &Path) -> PathBuf {
    home.join("config/cursor-mcp.json")
}

pub(crate) fn prepare_cursor_profile(root: &Path) -> Result<(), String> {
    let [_, _, (_, cursor)] = profiles(root)?;
    let source = cursor.join("mcp.json");
    // A damaged, inactive Settings copy must not block sign-in. If the
    // migration was interrupted, the next edit can repair its receipt.
    if source
        .symlink_metadata()
        .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
    {
        return Ok(());
    }
    let home = workspace(root, false)?;
    mcp::cursor::isolate_profile(&files(&home).0, &source, &cursor_file(&home))
        .map_err(String::from)
}

pub(crate) fn same_server_name(first: &str, second: &str) -> bool {
    let key = |s: &str| s.to_ascii_lowercase().replace('-', "_");
    key(first) == key(second)
}

/// A native approval and a library destination must never expose the same
/// server twice. Compare just the transport, ignoring UI and review metadata.
pub(crate) fn same_server(name: &str, entry: &Value, other_name: &str, other: &Value) -> bool {
    if same_server_name(name, other_name) {
        return true;
    }
    let url = |v: &Value| v["url"].as_str().and_then(|url| url::Url::parse(url).ok());
    if let Some(endpoint) = url(entry) {
        return Some(endpoint) == url(other);
    }
    let empty = json!([]);
    entry["command"].is_string()
        && entry["command"] == other["command"]
        && entry.get("args").unwrap_or(&empty) == other.get("args").unwrap_or(&empty)
}

pub(crate) fn conflicts_native_codex(
    root: &Path,
    name: &str,
    entry: &Value,
) -> Result<bool, String> {
    let (receipt, path) = files(&workspace(root, false)?);
    Ok(codex::reserved(&receipt, &path)?
        .iter()
        .any(|(existing, config)| same_server(name, entry, existing, config)))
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
    if crate::library::conflicts_bridge_codex(root, name, entry)? {
        return Err(
            "Disable the matching server for Codex in the library before enabling it here.".into(),
        );
    }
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

fn profile_paths(
    root: &Path,
    home: &Path,
    read_only: bool,
) -> Result<BTreeMap<Provider, PathBuf>, String> {
    let [(_, codex), (_, claude), (_, cursor)] = profiles(root)?;
    let (receipt, path) = files(home);
    if !read_only {
        prepare_codex_profile(root)?;
    }
    let path = if read_only && !path.try_exists().map_err(|_| super::UNSAFE)? {
        codex.join("config.toml")
    } else {
        path
    };
    let detached = cursor_file(home);
    let original = cursor.join("mcp.json");
    let cursor_path = if read_only && !detached.try_exists().map_err(|_| super::UNSAFE)? {
        original
    } else {
        if !read_only {
            mcp::cursor::isolate_profile(&receipt, &original, &detached)?;
        }
        detached
    };
    Ok(BTreeMap::from([
        (Provider::Codex, path),
        (Provider::Claude, claude.join(".claude.json")),
        (Provider::Cursor, cursor_path),
    ]))
}

pub(crate) fn validate_mcp_edit(body: &Value) -> Result<(), String> {
    validate_mcp_add(body)?;
    let arguments = body["args"]
        .as_array()
        .into_iter()
        .flatten()
        .filter_map(Value::as_str);
    if crate::library::skills::sensitive(&body.to_string())
        || body["command"]
            .as_str()
            .into_iter()
            .chain(arguments)
            .any(crate::library::discovery::sensitive_server_argument)
    {
        return Err(PRIVATE.into());
    }
    Ok(())
}

pub(super) fn definition(
    root: &Path,
    home: &Path,
    name: &str,
    revision: &str,
) -> Result<Value, String> {
    let paths = profile_paths(root, home, true)?;
    let body = mcp::read_owned(&files(home).0, &paths, name, revision)?;
    validate_mcp_edit(&body)?;
    Ok(body)
}

pub(super) fn edit(
    root: &Path,
    home: &Path,
    name: &str,
    revision: &str,
    server: &Value,
) -> Result<Value, String> {
    validate_mcp_edit(server)?;
    mcp::validate_add(server)?;
    let paths = profile_paths(root, home, false)?;
    mcp::edit_owned(&files(home).0, &paths, name, revision, server)?;
    Ok(Value::Null)
}

pub(super) fn inventory(
    root: &Path,
    home: &Path,
    action: mcp::Action,
    body: &Value,
) -> Result<Value, String> {
    let read_only = action == mcp::Action::List;
    let paths = profile_paths(root, home, read_only)?;
    let receipt = files(home).0;
    let mut body = body.clone();
    if action == mcp::Action::Add {
        validate_mcp_add(&body)?;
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
    if !read_only {
        let input = serde_json::to_vec(&body).map_err(|_| ENCODE)?;
        mcp::manage(action, input.as_slice(), &receipt, &paths)?;
        return Ok(Value::Null);
    }
    let mut value = mcp::configuration_inventory(&receipt, &paths)?;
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
    if observed.is_empty() {
        return;
    }
    // Reserve the reply envelope and space for every status update. A full
    // catalog remains usable by the adapter even if this display needs a
    // preview. Include the count so Settings can disclose omitted names.
    let mut remaining = crate::protocol::MAX_FRAME_BYTES
        .saturating_sub(inventory.to_string().len() + 4096 + observed.len() * 256);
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
            "unavailable" => (
                "failed",
                "Unavailable in this Codex session. Check the connection and try again.",
            ),
            "slow" => (
                "unavailable",
                "The server took too long to respond. Codex will retry on the next turn.",
            ),
            "incomplete" => (
                "failed",
                "The server returned an incomplete or invalid tool list. Check the server and try again.",
            ),
            "auth_required" => (
                "auth_required",
                "Sign in to the server through Codex and try again.",
            ),
            "changed" => (
                "conflict",
                "The active session reported a different configuration.",
            ),
            _ => continue,
        };
        row["status"] = json!(status);
        row["detail"] = json!(detail);
        if status == "connected" {
            server["tool_count"] = json!(sample.tools.len());
            let mut tools = vec![];
            for name in &sample.tools {
                if name.len() > 64 || !mcp::visible(name) || sensitive(name) {
                    continue;
                }
                // Visible names use an ASCII alphabet with no JSON escapes.
                let cost = name.len() + 3;
                if remaining < cost {
                    break;
                }
                remaining -= cost;
                tools.push(Value::String(name.clone()));
            }
            server["tools"] = Value::Array(tools);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn native_and_library_duplicates_include_aliases_and_transport_copies() {
        let definition = json!({"command":"/opt/books","args":[]});
        assert!(same_server(
            "Book-Search",
            &definition,
            "book_search",
            &json!({"url":"https://example.invalid"})
        ));
        assert!(same_server(
            "books",
            &definition,
            "other",
            &json!({"command":"/opt/books","revision":"copy"})
        ));
        assert!(!same_server(
            "books",
            &definition,
            "other",
            &json!({"command":"/opt/books","args":["extra"]})
        ));
        assert!(same_server(
            "books",
            &json!({"url":"https://example.invalid:443"}),
            "other",
            &json!({"url":"https://example.invalid/"})
        ));
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("home");
        crate::store::private_directory(&root).unwrap();
        let home = workspace(&root, true).unwrap();
        let add = json!({"name":"Test-Books","url":"https://example.invalid","transport":"http","targets":["codex"],"enable_codex":true});
        inventory(&root, &home, mcp::Action::Add, &add).unwrap();
        assert!(conflicts_native_codex(&root, "test_books", &definition).unwrap());
        assert!(
            conflicts_native_codex(&root, "other", &json!({"url":"https://example.invalid"}))
                .unwrap()
        );
        assert!(!conflicts_native_codex(&root, "other", &definition).unwrap());
    }

    #[test]
    fn native_and_library_approvals_cannot_race_to_claim_the_same_codex_transport() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("home");
        crate::store::private_directory(&root).unwrap();
        let home = workspace(&root, true).unwrap();
        let source = root.join("test-user/.codex");
        std::fs::create_dir_all(&source).unwrap();
        std::fs::write(
            source.join("config.toml"),
            "[mcp_servers.alias]\nurl='https://example.org:443/mcp'\n",
        )
        .unwrap();
        let library = |v| crate::library::execute(&root, None, &serde_json::from_value(v).unwrap());
        let scan = || library(json!({"kind":"library_scan"})).unwrap()["items"][0].clone();
        let approve = |row: &Value| {
            library(json!({"kind":"library_apply","choices":[{
                "id":row["id"], "revision":row["revision"], "enabled":true,
                "providers":["codex"], "roles":["reviewer"]
            }]}))
        };
        let prior = scan();
        let native = json!({
            "name":"docs", "url":"https://example.org/mcp", "transport":"http",
            "targets":["codex"], "enable_codex":true
        });
        inventory(&root, &home, mcp::Action::Add, &native).unwrap();
        assert!(approve(&prior).is_err());
        let incompatible = &scan()["incompatible"];
        assert!(incompatible["codex"].is_string());
        assert!(incompatible["claude"].is_null());
        let revision = &codex_servers(&root).unwrap()[0].revision;
        activate(&root, &home, "docs", revision, false).unwrap();
        approve(&scan()).unwrap();
        let mut duplicate = native;
        duplicate["name"] = json!("third");
        let error = inventory(&root, &home, mcp::Action::Add, &duplicate).unwrap_err();
        assert!(error.contains("library"));
        assert!(codex_servers(&root).unwrap().is_empty());
        let list = inventory(&root, &home, mcp::Action::List, &Value::Null).unwrap();
        assert_eq!(list["servers"].as_array().unwrap().len(), 1);
    }
}
