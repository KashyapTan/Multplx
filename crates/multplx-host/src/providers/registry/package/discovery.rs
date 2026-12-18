//! Passive Connect hints. Discovery never starts a shell, wrapper, provider
//! or login. Only the staged package can pass verification after consent.
mod pins;
#[cfg(test)]
mod tests;

use super::super::profile::standard_home;
use super::Release;
use crate::providers::version;
use serde::Serialize;
use std::{
    collections::BTreeSet,
    env, fs,
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
};

#[derive(Serialize)]
struct Candidate {
    path: PathBuf,
    version: String,
    origin: &'static str,
}

#[derive(Serialize, PartialEq)]
struct Rejected {
    origin: &'static str,
    version: String,
    reason: &'static str,
}

#[derive(Default, Serialize)]
pub(crate) struct Detection {
    candidate: Option<Candidate>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    alternatives: Vec<Candidate>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    rejected: Vec<Rejected>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cli_profile: Option<bool>,
}

impl Detection {
    pub(crate) fn matches(&self, path: &Path, version: &str) -> bool {
        self.candidate
            .iter()
            .chain(&self.alternatives)
            .any(|c| c.path == path && c.version == version)
    }
}

pub(crate) fn detect(provider: &str) -> Detection {
    if !cfg!(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(test),
        not(feature = "host-fixtures")
    )) {
        return Detection::default();
    }
    let home = standard_home().ok();
    // HostRelay forwards only a discovery hint. It is never a child PATH.
    let path = env::var_os("MULTPLX_DISCOVERY_PATH")
        .or_else(|| env::var_os("PATH"))
        .unwrap_or_default();
    discover(
        provider,
        home.as_deref(),
        &["/opt/homebrew", "/usr/local"].map(Path::new),
        env::split_paths(&path),
        Some(Path::new("/Applications")),
    )
}

const MAX_RESULTS: usize = 16;
const MAX_ENTRIES: usize = 128;

// Existence is not proof of authentication. Never open a credential file
// or consult Keychain to populate a discovery result or installed snapshot.
pub(in crate::providers::registry) fn profile_hint(provider: &str, home: &Path) -> Option<bool> {
    matches!(provider, "codex" | "claude").then(|| {
        home.join(format!(".{provider}"))
            .symlink_metadata()
            .is_ok_and(|m| m.is_dir() && m.uid() == rustix::process::geteuid().as_raw())
    })
}

fn discover(
    provider: &str,
    home: Option<&Path>,
    prefixes: &[&Path],
    path: impl Iterator<Item = PathBuf>,
    applications: Option<&Path>,
) -> Detection {
    let (name, cask) = match provider {
        "claude" => ("claude", "claude-code"),
        "codex" => ("codex", "codex"),
        "cursor" => ("cursor-agent", "cursor-agent"),
        _ => return Detection::default(),
    };
    let mut scan = Scan {
        provider,
        seen: BTreeSet::new(),
        result: Detection::default(),
    };
    for prefix in prefixes {
        scan.alias(&prefix.join("bin").join(name));
        if provider == "cursor" {
            scan.versions(
                &prefix.join("Caskroom/cursor-cli"),
                "dist-package/cursor-agent",
            );
        }
        scan.versions(
            &prefix.join("Caskroom").join(cask),
            if provider == "codex" {
                "bin/codex"
            } else {
                name
            },
        );
    }
    if let Some(home) = home {
        scan.result.cli_profile = profile_hint(provider, home);
        for dir in [
            ".local/bin",
            "bin",
            ".npm-global/bin",
            ".volta/bin",
            ".bun/bin",
            ".asdf/shims",
            ".local/share/mise/shims",
            "Library/pnpm",
        ] {
            scan.alias(&home.join(dir).join(name));
        }
        // Both 'agent' and 'cursor-agent' can now be Grok dispatchers.
        // Inspect the fixed vendor tree even when the links are shadowed.
        if provider == "cursor" {
            scan.alias(&home.join(".local/bin/agent"));
            scan.versions(&home.join(".local/share/cursor-agent/versions"), name);
        } else if provider == "claude" {
            scan.versions(&home.join(".local/share/claude/versions"), "");
        }
    }
    if provider == "codex" {
        for root in home
            .map(|h| h.join("Applications"))
            .into_iter()
            .chain(applications.map(Path::to_path_buf))
        {
            for file in [
                "Codex.app/Contents/Resources/codex/bin/codex",
                "Codex.app/Contents/Resources/codex",
                "ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
            ] {
                scan.alias(&root.join(file));
            }
        }
    }
    for dir in path.take(MAX_ENTRIES).filter(|dir| safe_path(dir)) {
        scan.alias(&dir.join(name));
        if provider == "cursor" {
            scan.alias(&dir.join("agent"));
        }
    }
    let result = &mut scan.result;
    result.alternatives.sort_by(|a, b| {
        (a.version == "unversioned")
            .cmp(&(b.version == "unversioned"))
            .then_with(|| version::compare(provider, &b.version, &a.version))
    });
    result.alternatives.truncate(MAX_RESULTS);
    if !result.alternatives.is_empty() {
        result.candidate = Some(result.alternatives.remove(0));
    }
    scan.result
}

fn safe_path(path: &Path) -> bool {
    path.is_absolute()
        && path
            .components()
            .all(|c| matches!(c, Component::RootDir | Component::Normal(_)))
        && path
            .to_str()
            .is_some_and(|s| s.len() <= 4096 && !s.chars().any(char::is_control))
        && !["/dev", "/Volumes", "/Network", "/net", "/proc", "/sys"]
            .iter()
            .any(|root| path.starts_with(root))
}

// Follow only the alias itself, never a redirected directory within the
// package. Normalize relative links before touching their destination.
fn alias_target(alias: &Path) -> Option<PathBuf> {
    let mut current = alias.to_owned();
    for _ in 0..8 {
        if !safe_path(&current) {
            return None;
        }
        let meta = current.symlink_metadata().ok()?;
        if !meta.is_symlink() {
            return (meta.is_file() && current.canonicalize().ok()? == current).then_some(current);
        }
        let target = current.parent()?.join(fs::read_link(&current).ok()?);
        current.clear();
        for part in target.components() {
            match part {
                Component::ParentDir => {
                    if !current.pop() {
                        return None;
                    }
                }
                Component::CurDir => (),
                _ => current.push(part.as_os_str()),
            }
        }
    }
    None
}

struct Scan<'a> {
    provider: &'a str,
    seen: BTreeSet<PathBuf>,
    result: Detection,
}

impl Scan<'_> {
    fn versions(&mut self, root: &Path, entry: &str) {
        if root.canonicalize().as_deref().ok() != Some(root) {
            return;
        }
        let Ok(entries) = fs::read_dir(root) else {
            return;
        };
        for item in entries.take(MAX_ENTRIES).flatten() {
            if !item
                .file_name()
                .to_str()
                .is_some_and(|v| version::recognized(self.provider, v))
            {
                continue;
            }
            let mut file = item.path();
            if !entry.is_empty() {
                file.push(entry);
            }
            if file.canonicalize().as_deref().ok() == Some(&file) {
                self.consider(file);
            }
        }
    }

    fn alias(&mut self, alias: &Path) {
        let Some(file) = alias_target(alias) else {
            return;
        };
        if self.provider == "codex" && file.ends_with("@openai/codex/bin/codex.js") {
            let root = file.parent().unwrap().parent().unwrap();
            // Native optional dependency may be nested or hoisted. Never
            // execute the JS shim or resolve arbitrary package metadata.
            for dir in [
                root.join("node_modules/@openai/codex-darwin-arm64"),
                root.with_file_name("codex-darwin-arm64"),
                root.to_owned(),
            ] {
                let native = dir.join("vendor/aarch64-apple-darwin/bin/codex");
                if let Ok(path) = native.canonicalize()
                    && safe_path(&path)
                {
                    self.consider(path);
                    return;
                }
            }
        }
        if self.provider == "cursor" && !file.ends_with("cursor-agent") {
            if alias.ends_with("cursor-agent") {
                self.reject("path", None, "unsupported");
            }
            return;
        }
        self.consider(file);
    }

    fn reject(&mut self, origin: &'static str, version: Option<&str>, reason: &'static str) {
        let rejected = Rejected {
            origin,
            version: version.unwrap_or("unknown").to_owned(),
            reason,
        };
        if self.result.rejected.len() < MAX_RESULTS && !self.result.rejected.contains(&rejected) {
            self.result.rejected.push(rejected);
        }
    }

    fn consider(&mut self, path: PathBuf) {
        if !self.seen.insert(path.clone()) {
            return;
        }
        let origin = if path.starts_with("/opt/homebrew/Caskroom")
            || path.starts_with("/usr/local/Caskroom")
        {
            "homebrew"
        } else if path.to_str().is_some_and(|s| {
            s.contains("/.local/share/claude/versions/")
                || s.contains("/.local/share/cursor-agent/versions/")
        }) {
            "vendor"
        } else if path.to_str().is_some_and(|s| s.contains(".app/Contents/")) {
            "application"
        } else {
            "path"
        };
        let Ok(meta) = path.symlink_metadata() else {
            return;
        };
        if !meta.is_file() {
            return;
        }
        if meta.len() == 0 || meta.mode() & 0o111 == 0 {
            return self.reject(origin, None, "layout");
        }
        let Some(version) = Release::hint(self.provider, &path) else {
            let ver = path
                .ancestors()
                .take(3)
                .filter_map(|part| part.file_name()?.to_str())
                .find(|v| version::recognized(self.provider, v));
            return self.reject(origin, ver, if ver.is_some() { "layout" } else { "shim" });
        };
        if self.provider == "claude" && version == "unversioned" {
            self.result.alternatives.push(Candidate {
                path,
                version,
                origin: "path",
            });
            return;
        }
        if !version::supported(self.provider, &version) {
            return self.reject(origin, Some(&version), "too_old");
        }
        if pins::valid(self.provider, &path, &version).is_none() {
            return self.reject(origin, Some(&version), "layout");
        }
        self.result.alternatives.push(Candidate {
            path,
            version,
            origin,
        });
    }
}
