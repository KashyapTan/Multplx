//! One environment for the installed CLI, from discovery through resume.
//! Swift transports allowlisted values as inert MULTPLX_PROVIDER_* data.
//! A directly launched host can also receive the corresponding native names.
//! Do not inspect shell startup files, copy arbitrary environment variables,
//! substitute API keys for a login or forward one provider's settings to another.
use super::Error;
use nix::unistd::{Uid, User};
use std::{
    env,
    path::{Path, PathBuf},
    process::Command,
};

type Lookup<'a> = dyn Fn(&str) -> Option<String> + 'a;

const TRUST: &[&str] = &["NODE_EXTRA_CA_CERTS", "SSL_CERT_FILE", "SSL_CERT_DIR"];
const PROXIES: &[&str] = &[
    "HTTPS_PROXY",
    "HTTP_PROXY",
    "ALL_PROXY",
    "https_proxy",
    "http_proxy",
    "all_proxy",
];
const BYPASS: &[&str] = &["NO_PROXY", "no_proxy"];
const CONFIG: &[&str] = &[
    "XDG_CONFIG_HOME",
    "XDG_CACHE_HOME",
    "XDG_DATA_HOME",
    "XDG_STATE_HOME",
    "XDG_RUNTIME_DIR",
    "XDG_CONFIG_DIRS",
    "XDG_DATA_DIRS",
    "TMPDIR",
];
const CLAUDE: &[&str] = &[
    "ANTHROPIC_BASE_URL",
    "ANTHROPIC_BEDROCK_BASE_URL",
    "ANTHROPIC_VERTEX_BASE_URL",
    "CLAUDE_CODE_USE_BEDROCK",
    "CLAUDE_CODE_USE_VERTEX",
    "CLAUDE_CODE_USE_FOUNDRY",
    "AWS_PROFILE",
    "AWS_REGION",
    "AWS_DEFAULT_REGION",
    "AWS_CONFIG_FILE",
    "AWS_SHARED_CREDENTIALS_FILE",
    "AWS_CA_BUNDLE",
    "ANTHROPIC_VERTEX_PROJECT_ID",
    "CLOUD_ML_REGION",
    "GOOGLE_APPLICATION_CREDENTIALS",
    "ANTHROPIC_FOUNDRY_RESOURCE",
    "ANTHROPIC_FOUNDRY_BASE_URL",
];

fn inherited(key: &str) -> Option<String> {
    if cfg!(any(test, feature = "host-fixtures")) {
        return if cfg!(all(feature = "host-fixtures", debug_assertions))
            && matches!(key, "NODE_EXTRA_CA_CERTS" | "HTTPS_PROXY")
        {
            env::var(format!("MULTPLX_TEST_PROVIDER_{key}")).ok()
        } else {
            None
        };
    }
    let hint = if key == "PATH" {
        "MULTPLX_DISCOVERY_PATH".into()
    } else {
        format!("MULTPLX_PROVIDER_{key}")
    };
    let value = env::var(hint).or_else(|_| env::var(key)).ok()?;
    if key == "NODE_EXTRA_CA_CERTS"
        && let Ok(pin) = env::var("MULTPLX_PROVIDER_CA_SHA256")
        && !matches_certificate(Path::new(&value), &pin)
    {
        return None;
    }
    (!value.is_empty()).then_some(value)
}

// The host outlives individual sessions. Recheck the user's selected file
// before every launch or tool connection, even after Swift has validated it.
fn matches_certificate(path: &Path, expected: &str) -> bool {
    use sha2::{Digest, Sha256};
    use std::{
        fs::OpenOptions,
        io::Read,
        os::unix::fs::{MetadataExt, OpenOptionsExt},
    };
    let Ok(file) = OpenOptions::new()
        .read(true)
        .custom_flags(nix::libc::O_NOFOLLOW | nix::libc::O_NONBLOCK)
        .open(path)
    else {
        return false;
    };
    let Ok(meta) = file.metadata() else {
        return false;
    };
    const LIMIT: u64 = 4 * 1024 * 1024;
    if !meta.is_file()
        || meta.len() == 0
        || meta.len() > LIMIT
        || meta.mode() & 0o022 != 0
        || meta.uid() != 0 && meta.uid() != Uid::effective().as_raw()
    {
        return false;
    }
    let mut sha = Sha256::new();
    std::io::copy(&mut file.take(LIMIT + 1), &mut sha).is_ok_and(|n| n == meta.len())
        && format!("{:x}", sha.finalize()) == expected
}

pub(crate) fn network(key: &str) -> Option<String> {
    if TRUST.contains(&key) || PROXIES.contains(&key) || BYPASS.contains(&key) {
        return inherited(key);
    }
    None
}

pub(crate) fn network_status() -> (bool, bool) {
    (
        TRUST.iter().any(|k| network(k).is_some()),
        PROXIES.iter().any(|k| network(k).is_some()),
    )
}

// Paths are passed as literal strings. Expanding variables or canonicalizing
// symlinks here can change a CLI's selected profile or credential lookup key.
fn directory(path: &str) -> bool {
    path.len() <= 4096
        && path.starts_with('/')
        && !path.contains(char::is_control)
        && path.split('/').all(|part| part != ".." && part != ".")
}

fn paths(home: &Path, lookup: &Lookup<'_>) -> Vec<PathBuf> {
    let mut paths = Vec::new();
    let mut add = |p: PathBuf| {
        if p.to_str().is_some_and(|s| directory(s) && !s.contains(':')) && !paths.contains(&p) {
            paths.push(p);
        }
    };
    if let Some(path) = lookup("PATH") {
        for p in env::split_paths(&path).take(128) {
            add(p);
        }
    }
    // Finder and login items often supply only the system directories.
    for p in [
        ".local/bin",
        "bin",
        ".npm-global/bin",
        ".volta/bin",
        ".bun/bin",
        ".asdf/shims",
        ".local/share/mise/shims",
        "Library/pnpm",
        ".cargo/bin",
    ] {
        add(home.join(p));
    }
    for p in [
        "/opt/homebrew/bin",
        "/usr/local/bin",
        "/usr/bin",
        "/bin",
        "/usr/sbin",
        "/sbin",
    ] {
        add(p.into());
    }
    paths
}

pub(crate) fn search_path(home: &Path) -> Vec<PathBuf> {
    paths(home, &inherited)
}

fn location(
    provider: &str,
    home: &Path,
    lookup: &Lookup<'_>,
) -> Result<(&'static str, PathBuf, bool), Error> {
    let key = match provider {
        "codex" => "CODEX_HOME",
        "claude" => "CLAUDE_CONFIG_DIR",
        "cursor" => "CURSOR_CONFIG_DIR",
        _ => return Err(Error::Unsupported),
    };
    let custom = lookup(key);
    let explicit = custom.is_some();
    let path = if let Some(path) = custom {
        PathBuf::from(path)
    } else if provider == "cursor"
        && let Some(xdg) = lookup("XDG_CONFIG_HOME")
    {
        PathBuf::from(xdg).join("cursor")
    } else {
        home.join(format!(".{provider}"))
    };
    if !path.to_str().is_some_and(directory) || path.parent().is_none() {
        return Err(Error::Environment);
    }
    Ok((key, path, explicit))
}

pub(crate) fn profile(provider: &str, home: &Path) -> Result<PathBuf, Error> {
    location(provider, home, &inherited).map(|(_, p, _)| p)
}

// Cursor's project and trust data is independent of its XDG config root.
fn data_directory(home: &Path, value: Option<String>) -> Result<PathBuf, Error> {
    let path = value.map_or_else(|| home.join(".cursor"), PathBuf::from);
    if !path.to_str().is_some_and(directory) || path.parent().is_none() {
        return Err(Error::Environment);
    }
    Ok(path)
}

pub(crate) fn cursor_data(home: &Path) -> Result<PathBuf, Error> {
    data_directory(home, inherited("CURSOR_DATA_DIR"))
}

fn resolve_user(uid: Uid, record: nix::Result<Option<User>>) -> Result<User, Error> {
    let user = record
        .map_err(|_| Error::Environment)?
        .ok_or(Error::Environment)?;
    if user.uid != uid
        || !super::id(&user.name)
        || !user.dir.is_absolute()
        || user.dir.parent().is_none()
    {
        return Err(Error::Environment);
    }
    Ok(user)
}

pub(crate) fn effective_user() -> Result<User, Error> {
    let uid = Uid::effective();
    if uid != Uid::current() {
        return Err(Error::Policy);
    }
    resolve_user(uid, User::from_uid(uid))
}

pub(crate) fn configure_native(
    cmd: &mut Command,
    provider: &str,
    home: &Path,
) -> Result<(), Error> {
    let user = effective_user()?;
    configure(cmd, provider, home, &user.name, &inherited)
}

fn configure(
    cmd: &mut Command,
    provider: &str,
    home: &Path,
    user: &str,
    lookup: &Lookup<'_>,
) -> Result<(), Error> {
    let (key, profile, explicit) = location(provider, home, lookup)?;
    let path = env::join_paths(paths(home, lookup)).map_err(|_| Error::Environment)?;
    cmd.env_clear()
        .env("USER", user)
        .env("LOGNAME", user)
        .env("HOME", home)
        .env("LANG", "en_US.UTF-8")
        .env("PATH", path);
    // Even spelling out ~/.claude as CLAUDE_CONFIG_DIR can change the
    // Keychain entry. Preserve the distinction between unset and explicit.
    if explicit {
        cmd.env(key, profile);
    }
    if provider == "cursor"
        && let Some(data) = lookup("CURSOR_DATA_DIR")
    {
        cmd.env("CURSOR_DATA_DIR", data_directory(home, Some(data))?);
    }
    let provider_keys: &[&str] = match provider {
        "codex" => &["OPENAI_BASE_URL"],
        "claude" => CLAUDE,
        "cursor" => &["AGENT_CLI_CREDENTIAL_STORE"],
        _ => return Err(Error::Unsupported),
    };
    for &key in CONFIG
        .iter()
        .chain(TRUST)
        .chain(PROXIES)
        .chain(BYPASS)
        .chain(provider_keys)
    {
        let Some(value) = lookup(key) else {
            continue;
        };
        if value.len() > 16_384 || value.contains(char::is_control) {
            return Err(Error::Environment);
        }
        if CONFIG.contains(&key)
            || TRUST.contains(&key)
            || matches!(
                key,
                "AWS_CONFIG_FILE"
                    | "AWS_SHARED_CREDENTIALS_FILE"
                    | "AWS_CA_BUNDLE"
                    | "GOOGLE_APPLICATION_CREDENTIALS"
            )
        {
            let list = matches!(key, "XDG_CONFIG_DIRS" | "XDG_DATA_DIRS" | "SSL_CERT_DIR");
            let valid = if list {
                value.split(':').all(directory)
            } else {
                directory(&value)
            };
            if !valid {
                return Err(if TRUST.contains(&key) {
                    Error::Certificate
                } else {
                    Error::Environment
                });
            }
        }
        if key.ends_with("_BASE_URL") {
            let url = url::Url::parse(&value).map_err(|_| Error::Environment)?;
            let loopback = matches!(url.host_str(), Some("localhost" | "127.0.0.1" | "[::1]"));
            if !(url.scheme() == "https" || loopback && url.scheme() == "http")
                || !url.username().is_empty()
                || url.password().is_some()
            {
                return Err(Error::Environment);
            }
        }
        cmd.env(key, value);
    }
    // On supporting runtimes, include managed roots in the system trust
    // store and use the configured proxies. Never disable TLS verification.
    for key in ["NODE_USE_SYSTEM_CA", "NODE_USE_ENV_PROXY"] {
        if key == "NODE_USE_SYSTEM_CA" || PROXIES.iter().any(|name| lookup(name).is_some()) {
            cmd.env(key, lookup(key).unwrap_or_else(|| "1".into()));
        }
    }
    Ok(())
}

// Interpret only provider error text, never assistant output or successful
// account payloads. No upstream string, token or network address leaves here.
pub(crate) fn failure(message: &str) -> Option<Error> {
    let lower = message.to_ascii_lowercase();
    let has = |patterns: &[&str]| patterns.iter().any(|s| lower.contains(s));
    Some(
        if has(&[
            "certificate",
            "cert_",
            "self signed",
            "unknown issuer",
            "unknownissuer",
            "unable_to_verify_leaf_signature",
            "tls handshake",
            "x509:",
        ]) {
            Error::Certificate
        } else if has(&["proxy", "tunnel connection failed", "http 407"]) {
            Error::Proxy
        } else if has(&["timed out", "timeout", "etimedout", "deadline exceeded"]) {
            Error::Timeout
        } else if has(&[
            "service unavailable",
            "bad gateway",
            "temporarily unavailable",
            "http 503",
            "http 502",
        ]) {
            Error::Outage
        } else if has(&[
            "organization policy",
            "organisation policy",
            "blocked by policy",
            "restricted by administrator",
            "disabled by your organization",
        ]) {
            Error::OrganizationPolicy
        } else if has(&[
            "invalid_token",
            "invalid token",
            "invalid api key",
            "token expired",
            "token has expired",
            "revoked token",
            "token revoked",
            "token has been revoked",
            "token was revoked",
            "token_revoked",
            "invalid_grant",
            "unauthorized",
            "http 401",
        ]) {
            Error::InvalidAuth
        } else if has(&[
            "missing environment",
            "environment variable",
            "config directory",
            "config dir",
            "config path",
        ]) {
            Error::Environment
        } else {
            return None;
        },
    )
}

#[cfg(test)]
mod tests;
