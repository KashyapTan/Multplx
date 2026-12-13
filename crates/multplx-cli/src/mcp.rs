//! User-scoped MCP configuration. Discovery never starts a server, invokes a
//! provider, opens a URL or treats an allowlist as a live tool inventory.

mod config;
mod storage;

use std::collections::{BTreeMap, BTreeSet};
use std::ffi::OsString;
use std::io::Read;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};

use config::{Config, PROVIDERS, Provider};
use storage::{Change, read};

type Result<T> = std::result::Result<T, &'static str>;
const HELP: &str = r#"Usage: mx mcp <list|add|remove> --json

list      Read the active user's Codex, Claude, Cursor and Pi MCP configuration.
          Configured servers may require approval, login or a new session.
add       Read one JSON object on stdin. Select user profiles explicitly.
          {"name":"docs","transport":"http","url":"https://example.org/mcp","targets":["codex","claude","cursor","pi"]}
          {"name":"local","transport":"stdio","command":"my-server","args":[],"targets":["pi"]}
remove    Read {"name":"docs","revision":"..."} using the revision from list.
          Only unchanged entries added by Multplx can be removed.

Changes affect selected user profiles outside Multplx too. Only add trusted
servers. A harness can run the command or connect automatically. Supply no
secrets. Use provider-native authentication and approval controls.
"#;

pub(crate) fn run(args: &[OsString]) -> i32 {
    if args.is_empty() || args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return 0;
    }
    let result = match args {
        [action, flag] if flag == "--json" => {
            execute(action.to_str().unwrap_or_default(), std::io::stdin().lock())
        }
        _ => Err("Expected mx mcp <list|add|remove> --json."),
    };
    match result {
        Ok(value) => {
            println!("{value}");
            0
        }
        Err(message) => {
            println!("{}", json!({"error":message}));
            1
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Add {
    name: String,
    targets: Vec<Provider>,
    transport: String,
    command: Option<String>,
    #[serde(default)]
    args: Vec<String>,
    url: Option<String>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Remove {
    name: String,
    revision: String,
}

/// Store only fingerprints, never a second copy of commands or credentials.
/// A fresh revision protects against a stale removal after reusing a name.
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    revision: String,
    transport: String,
    targets: BTreeMap<Provider, Ownership>,
}
#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Ownership {
    profile: String,
    digest: String,
}
type Registry = BTreeMap<String, Receipt>;

fn key(name: &str) -> String {
    name.to_ascii_lowercase().replace('-', "_")
}

fn visible(name: &str) -> bool {
    let lower = name.to_ascii_lowercase();
    !name.is_empty()
        && name.len() <= 128
        && ![
            "sk-",
            "ghp_",
            "github_pat_",
            "xoxb-",
            "xoxp-",
            "akia",
            "eyj",
        ]
        .iter()
        .any(|prefix| lower.starts_with(prefix))
        && name
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
}

fn literal(s: &str) -> bool {
    !s.chars().any(char::is_control) && !s.contains(['$', '`']) && !s.starts_with("~/")
}

fn endpoint(url: &str) -> bool {
    if url.len() > 2048 || !literal(url) || url.contains(['#', '?', '\\', '@']) {
        return false;
    }
    let Ok(uri) = url.parse::<http::Uri>() else {
        return false;
    };
    let Some(authority) = uri.authority() else {
        return false;
    };
    let host = authority.host();
    if host.is_empty() || (authority.as_str() != host && authority.port_u16().is_none()) {
        return false;
    }
    let ip = host
        .trim_start_matches('[')
        .trim_end_matches(']')
        .parse::<std::net::IpAddr>();
    let dns = host.len() <= 253
        && host.split('.').all(|part| {
            !part.is_empty()
                && part.len() <= 63
                && !part.starts_with('-')
                && !part.ends_with('-')
                && part.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
        });
    match uri.scheme_str() {
        Some("https") => ip.is_ok() || dns,
        Some("http") => {
            host.eq_ignore_ascii_case("localhost") || ip.is_ok_and(|addr| addr.is_loopback())
        }
        _ => false,
    }
}

impl Add {
    fn validate(&self) -> Result<()> {
        if !visible(&self.name)
            || self.name.len() > 64
            || self.name.contains('.')
            || matches!(
                key(&self.name).as_str(),
                "multplx_status" | "__proto__" | "constructor" | "prototype"
            )
        {
            return Err(
                "Choose an unreserved name of 1–64 ASCII letters, digits, underscores or hyphens.",
            );
        }
        if self.targets.is_empty()
            || self.targets.iter().collect::<BTreeSet<_>>().len() != self.targets.len()
        {
            return Err("Choose one or more distinct harnesses.");
        }
        match (self.transport.as_str(), &self.command, &self.url) {
            ("http", None, Some(url)) if self.args.is_empty() && endpoint(url) => Ok(()),
            ("http", _, _) => {
                Err("Use HTTPS or loopback HTTP without credentials, query or fragment.")
            }
            ("stdio", Some(command), None)
                if command.len() <= 1024
                    && literal(command)
                    && (Path::new(command).is_absolute()
                        || (visible(command) && !command.starts_with(['.', '-'])))
                    && self.args.len() <= 64
                    && self.args.iter().all(|a| a.len() <= 4096 && literal(a)) =>
            {
                Ok(())
            }
            _ => Err(
                "Supply an executable name or absolute path and up to 64 literal arguments without expansions or control characters.",
            ),
        }
    }

    fn entry(&self, provider: Provider) -> Value {
        let mut entry = if self.transport == "stdio" {
            json!({"command":self.command,"args":self.args})
        } else {
            json!({"url":self.url})
        };
        if provider == Provider::Claude {
            entry["type"] = json!(self.transport);
        }
        entry
    }
}

fn profile(path: &Path) -> String {
    format!("{:x}", Sha256::digest(path.as_os_str().as_encoded_bytes()))
}

fn fingerprint(entry: &Value) -> String {
    let mut normalized = entry.clone();
    normalized.sort_all_objects();
    let mut hash = Sha256::new();
    hash.update(normalized.to_string());
    format!("{:x}", hash.finalize())
}

fn execute(action: &str, input: impl Read) -> Result<Value> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or("Missing user home.")?;
    let user = |env: &str, default: &str| {
        std::env::var_os(env)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(default))
    };
    let receipt = user("XDG_CONFIG_HOME", ".config").join("multplx/mcp.json");
    let paths = BTreeMap::from([
        (
            Provider::Codex,
            user("CODEX_HOME", ".codex").join("config.toml"),
        ),
        (
            Provider::Claude,
            std::env::var_os("CLAUDE_CONFIG_DIR")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.clone())
                .join(".claude.json"),
        ),
        (Provider::Cursor, home.join(".cursor/mcp.json")),
        (
            Provider::Pi,
            user("PI_CODING_AGENT_DIR", ".pi/agent").join("mcp.json"),
        ),
    ]);
    manage(action, input, &receipt, &paths)
}

fn manage(
    action: &str,
    input: impl Read,
    receipt: &Path,
    paths: &BTreeMap<Provider, PathBuf>,
) -> Result<Value> {
    if action == "list" {
        return inventory(receipt, paths);
    }
    if action != "add" && action != "remove" {
        return Err("Unknown MCP action.");
    }
    let mut bytes = vec![];
    input
        .take(65537)
        .read_to_end(&mut bytes)
        .map_err(|_| "Cannot read request.")?;
    if bytes.len() > 65536 {
        return Err("MCP request exceeds 64 KiB.");
    }
    let _lock = storage::lock(receipt)?;
    let previous = read(receipt)?;
    let mut registry = decode(previous.as_deref())?;
    let mut changes = vec![];
    if action == "add" {
        let add: Add = serde_json::from_slice(&bytes).map_err(|_| "Invalid MCP add request.")?;
        add.validate()?;
        let mut targets = BTreeMap::new();
        let conflict = |name: &String| key(name) == key(&add.name);
        if registry.keys().any(conflict) {
            return Err("A managed server already uses this name.");
        }
        for provider in &add.targets {
            let path = &paths[provider];
            let mut config = Config::load(*provider, path)?;
            if config.entries.keys().any(conflict) {
                return Err(
                    "A selected profile already defines this server. Existing entries are preserved.",
                );
            }
            let entry = add.entry(*provider);
            targets.insert(
                *provider,
                Ownership {
                    profile: profile(path),
                    digest: fingerprint(&entry),
                },
            );
            changes.push(config.edit(&add.name, Some(entry))?);
        }
        let mut seed = [0; 16];
        getrandom::fill(&mut seed).map_err(|_| "Cannot assign a removal revision.")?;
        let random = u128::from_be_bytes(seed);
        registry.insert(
            add.name,
            Receipt {
                revision: format!("{random:032x}"),
                transport: add.transport,
                targets,
            },
        );
    } else {
        let remove: Remove =
            serde_json::from_slice(&bytes).map_err(|_| "Invalid MCP removal request.")?;
        let owned = registry
            .remove(&remove.name)
            .filter(|r| r.revision == remove.revision)
            .ok_or(
                "This server changed or is not managed by Multplx. Refresh before removing it.",
            )?;
        for (provider, expected) in owned.targets {
            let path = &paths[&provider];
            if expected.profile != profile(path) {
                return Err(
                    "Switch back to the original provider profile before removing this server.",
                );
            }
            let mut config = Config::load(provider, path)?;
            if let Some(entry) = config.entries.get(&remove.name) {
                if expected.digest != fingerprint(entry) {
                    return Err(
                        "A provider entry changed. Review it in the original profile before removal.",
                    );
                }
                changes.push(config.edit(&remove.name, None)?);
            }
        }
    }
    changes.push(Change {
        path: receipt.to_owned(),
        before: previous,
        after: serde_json::to_vec(&registry).map_err(|_| "Cannot encode ownership record.")?,
    });
    storage::commit(changes)?;
    inventory(receipt, paths)
}

fn decode(bytes: Option<&[u8]>) -> Result<Registry> {
    let records: Registry = serde_json::from_slice(bytes.unwrap_or(b"{}"))
        .map_err(|_| "Cannot read MCP ownership records. No changes were made.")?;
    if records.iter().any(|(name, r)| {
        !visible(name)
            || !matches!(r.transport.as_str(), "stdio" | "http")
            || r.revision.len() != 32
            || !r.revision.bytes().all(|b| b.is_ascii_hexdigit())
            || r.targets.is_empty()
    }) {
        return Err("Invalid MCP ownership record.");
    }
    Ok(records)
}

// Existing provider settings may include native auth and expansion fields
// that Add deliberately excludes. Validate the transport's basic shape only.
fn transport(provider: Provider, entry: &Value) -> &'static str {
    let present = |key: &str| entry[key].as_str().is_some_and(|s| !s.trim().is_empty());
    let valid_args = entry
        .get("args")
        .is_none_or(|v| v.as_array().is_some_and(|a| a.iter().all(Value::is_string)));
    let kind = match entry.get("type") {
        Some(Value::String(kind)) => kind.as_str(),
        None if entry.get("url").is_some() && provider != Provider::Claude => "http",
        None => "stdio",
        _ => return "unknown",
    };
    match kind {
        "stdio" if present("command") && entry.get("url").is_none() && valid_args => "stdio",
        "http" | "streamable-http" if present("url") && entry.get("command").is_none() => "http",
        "sse" if present("url") && entry.get("command").is_none() => "sse",
        _ => "unknown",
    }
}

fn inventory(receipt: &Path, paths: &BTreeMap<Provider, PathBuf>) -> Result<Value> {
    let registry = decode(read(receipt)?.as_deref())?;
    let mut warnings = Vec::new();
    let mut servers = Vec::new();
    let mut configs = BTreeMap::new();
    for provider in PROVIDERS {
        match Config::load(provider, &paths[&provider]) {
            Ok(config) => {
                configs.insert(provider, config);
            }
            Err(_) => warnings.push(format!(
                "{provider:?} user configuration could not be read safely."
            )),
        }
    }
    for (name, owned) in registry {
        let mut harnesses = Vec::new();
        for (provider, expected) in owned.targets {
            let (status, detail) = match configs.get_mut(&provider) {
                None => ("unknown", "Configuration unavailable."),
                Some(config) => match config.entries.remove(&name) {
                    None => ("missing", "Entry absent from this profile."),
                    Some(entry)
                        if fingerprint(&entry) != expected.digest
                            || profile(&paths[&provider]) != expected.profile =>
                    {
                        (
                            "conflict",
                            "Entry differs from the installed configuration.",
                        )
                    }
                    Some(_) => provider.configured(),
                },
            };
            harnesses.push(json!({"harness":provider,"status":status,"detail":detail}));
        }
        servers.push(json!({"name":name,"transport":owned.transport,"source":"Multplx","managed":true,"revision":owned.revision,"harnesses":harnesses,"tools":[]}));
    }
    for (provider, config) in configs {
        for (name, entry) in config.entries {
            if !visible(&name) {
                warnings.push(format!(
                    "{provider:?} has a server whose name cannot be displayed safely."
                ));
                continue;
            }
            let transport = transport(provider, &entry);
            let (status, detail) = if entry["enabled"] == false || entry["disabled"] == true {
                ("disabled", "Disabled in this profile.")
            } else if transport == "unknown" {
                ("unknown", "Check the provider's transport configuration.")
            } else {
                provider.configured()
            };
            servers.push(json!({"name":name,"transport":transport,"source":format!("{provider:?} user"),"managed":false,
                "harnesses":[{"harness":provider,"status":status,"detail":detail}],"tools":[]}));
        }
    }
    Ok(json!({"servers":servers,"warnings":warnings}))
}

#[cfg(test)]
mod tests;
