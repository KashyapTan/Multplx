//! Passive Connect hints. Discovery never starts a shell, wrapper, provider
//! or login. Authenticate the resolved executable in place on adoption.
#[cfg(all(feature = "host-fixtures", debug_assertions))]
mod fixture;
mod pins;
#[cfg(test)]
mod tests;

use super::super::profile::standard_home;
use super::Release;
use crate::providers::version;
use serde::Serialize;
use std::{
    collections::BTreeSet,
    fs,
    os::unix::fs::MetadataExt,
    path::{Component, Path, PathBuf},
};

#[derive(Serialize)]
struct Candidate {
    #[serde(skip)]
    alias: PathBuf,
    #[serde(skip_serializing_if = "std::ops::Not::not")]
    requires_download: bool,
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
    homebrew: bool,
    candidate: Option<Candidate>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    alternatives: Vec<Candidate>,
    #[serde(skip_serializing_if = "Vec::is_empty")]
    rejected: Vec<Rejected>,
    #[serde(skip_serializing_if = "Option::is_none")]
    cli_profile: Option<bool>,
}

impl Detection {
    pub(in crate::providers::registry) fn only_alias(
        &self,
        matches: impl Fn(&Path) -> bool,
    ) -> Option<PathBuf> {
        // A truncated passive inventory cannot prove uniqueness.
        if self.alternatives.len() >= MAX_RESULTS - 1 {
            return None;
        }
        let mut choices = self
            .candidate
            .iter()
            .chain(&self.alternatives)
            .filter(|c| matches(&c.path));
        let first = choices.next()?;
        choices.next().is_none().then(|| first.alias.clone())
    }

    pub(in crate::providers::registry) fn active(&self) -> Option<(&Path, &str)> {
        self.candidate
            .as_ref()
            .map(|c| (c.path.as_path(), c.version.as_str()))
    }

    pub(in crate::providers::registry) fn alias(
        &self,
        path: &Path,
        version: &str,
    ) -> Option<PathBuf> {
        self.candidate
            .iter()
            .chain(&self.alternatives)
            .find(|c| c.path == path && c.version == version)
            .map(|c| c.alias.clone())
    }

    pub(crate) fn matches(&self, path: &Path, version: &str) -> bool {
        self.alias(path, version).is_some()
    }
}

pub(crate) fn detect(provider: &str) -> Detection {
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    if let Some(result) = fixture::detect(provider) {
        return result;
    }
    if !cfg!(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(test),
        not(feature = "host-fixtures")
    )) {
        return Detection::default();
    }
    let Ok(home) = standard_home() else {
        return Detection::default();
    };
    let mut result = discover(
        provider,
        Some(&home),
        &["/opt/homebrew", "/usr/local"].map(Path::new),
        crate::providers::driver::environment::search_path(&home).into_iter(),
        Some(Path::new("/Applications")),
    );
    result.homebrew = super::super::install::brew(provider).is_some();
    result
}

const MAX_RESULTS: usize = 16;
const MAX_ENTRIES: usize = 128;

// Existence is not proof of authentication. Never open a credential file
// or consult Keychain to populate a discovery result or installed snapshot.
pub(in crate::providers::registry) fn profile_hint(provider: &str, home: &Path) -> Option<bool> {
    super::super::PROVIDERS.contains(&provider).then(|| {
        crate::providers::driver::environment::profile(provider, home).is_ok_and(|p| {
            p.symlink_metadata()
                .is_ok_and(|m| m.is_dir() && m.uid() == rustix::process::geteuid().as_raw())
        })
    })
}

pub(in crate::providers::registry) fn discover(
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
    for dir in path.take(MAX_ENTRIES).filter(|dir| safe_path(dir)) {
        scan.commands(&dir, name);
    }
    // Preserve shell resolution order. Rank only the fallback locations.
    let on_path = scan.result.alternatives.len();
    for prefix in prefixes {
        scan.commands(&prefix.join("bin"), name);
        if provider == "claude" {
            scan.versions(&prefix.join("Caskroom/claude-code@latest"), "claude");
        }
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
            scan.commands(&home.join(dir), name);
        }
        // Both 'agent' and 'cursor-agent' can now be Grok dispatchers.
        // Inspect the fixed vendor tree even when the links are shadowed.
        if provider == "cursor" {
            scan.dispatcher(&home.join(".grok/bin/agent-host"));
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
    let result = &mut scan.result;
    result.alternatives[on_path..].sort_by(|a, b| {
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

// Follow real symlinks (including relative links and linked parent directories).
// Package internals are validated independently. Never run a package shim.
pub(in crate::providers::registry) fn resolve_alias(
    provider: &str,
    alias: &Path,
) -> Option<PathBuf> {
    if !safe_path(alias) {
        return None;
    }
    let file = alias.canonicalize().ok()?;
    if !safe_path(&file) || !file.is_file() {
        return None;
    }
    if provider == "codex" && file.ends_with("@openai/codex/bin/codex.js") {
        let root = file.parent()?.parent()?;
        for dir in [
            root.join("node_modules/@openai/codex-darwin-arm64"),
            root.with_file_name("codex-darwin-arm64"),
            root.to_owned(),
        ] {
            for name in ["bin/codex", "codex/codex"] {
                let native = dir.join("vendor/aarch64-apple-darwin").join(name);
                if let Ok(path) = native.canonicalize()
                    && safe_path(&path)
                    && path.is_file()
                {
                    return Some(path);
                }
            }
        }
        return None;
    }
    if provider == "cursor" && !file.ends_with("cursor-agent") {
        return None;
    }
    Some(file)
}

struct Scan<'a> {
    provider: &'a str,
    seen: BTreeSet<PathBuf>,
    result: Detection,
}

impl Scan<'_> {
    fn commands(&mut self, dir: &Path, name: &str) {
        self.alias(&dir.join(name));
        if self.provider == "cursor" {
            self.alias(&dir.join("agent"));
            self.dispatcher(&dir.join("grok"));
        }
    }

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
                self.consider(file.clone(), file);
            }
        }
    }

    // Grok Build owns a separate ACP implementation. Its installer can
    // redirect both public Cursor commands, but neither alias grants access.
    fn dispatcher(&mut self, alias: &Path) -> bool {
        if let Ok(file) = alias.canonicalize()
            && safe_path(&file)
            && file.is_file()
            && file
                .file_name()
                .and_then(|name| name.to_str())
                .is_some_and(|name| {
                    matches!(name, "agent-host" | "grok") || name.starts_with("agent-host-")
                })
        {
            self.reject("path", None, "grok");
            return true;
        }
        false
    }

    fn alias(&mut self, alias: &Path) {
        let Some(file) = resolve_alias(self.provider, alias) else {
            if self.provider == "cursor"
                && !self.dispatcher(alias)
                && alias.ends_with("cursor-agent")
                && alias.exists()
            {
                self.reject("path", None, "unsupported");
            }
            return;
        };
        self.consider(file, alias.to_owned());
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

    fn consider(&mut self, path: PathBuf, alias: PathBuf) {
        if !self.seen.insert(path.clone()) {
            return;
        }
        let origin = if path.to_str().is_some_and(|s| s.contains("/node_modules/")) {
            "npm"
        } else if path.starts_with("/opt/homebrew/Caskroom")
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
        if version == "unversioned" {
            self.result.alternatives.push(Candidate {
                alias,
                path,
                version,
                origin,
                requires_download: false,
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
            alias,
            path,
            requires_download: self.provider == "cursor"
                && version != super::CURSOR.version
                && version != super::native::CURSOR_INSTALL,
            version,
            origin,
        });
    }
}
