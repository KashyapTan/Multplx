//! Codex named permissions for one checkout. A legacy "read-only" sandbox
//! restricts writes, but does not by itself restrict reads. Require the
//! profile's provenance *and* its effective rules before starting a turn.
use super::{Config, Error};
use crate::projects::Checkout;
use serde_json::{Value, json};
use std::{
    collections::{BTreeMap, BTreeSet},
    path::{Path, PathBuf},
};

#[derive(Clone, PartialEq)]
pub struct GitScope {
    checkout: PathBuf,
    common: PathBuf,
    admin: PathBuf,
    branch: String,
    git: PathBuf,
}

impl GitScope {
    /// Checkout is issued by the worktree owner after checking the lease,
    /// project, branch and Git history. Never infer authority from .git text.
    pub fn new(checkout: &Checkout) -> Result<Self, Error> {
        let git = crate::projects::git_directory()
            .map_err(|_| Error::Policy)?
            .join("git");
        let scope = Self {
            checkout: checkout.path.clone(),
            common: checkout.git_common.clone(),
            admin: checkout.git_dir.clone(),
            branch: checkout.branch.clone(),
            git,
        };
        scope.validate()?;
        Ok(scope)
    }

    fn validate(&self) -> Result<(), Error> {
        if self.admin.parent() != Some(self.common.join("worktrees").as_path())
            || !self.branch.strip_prefix("multplx/").is_some_and(|tail| {
                !tail.is_empty()
                    && tail
                        .bytes()
                        .all(|c| c.is_ascii_alphanumeric() || matches!(c, b'-' | b'_'))
            })
            || !self.git.is_file()
        {
            return Err(Error::Policy);
        }
        for path in [&self.checkout, &self.common, &self.admin, &self.git] {
            if path.canonicalize().as_ref().ok() != Some(path) {
                return Err(Error::Policy);
            }
        }
        Ok(())
    }

    pub(super) fn program(&self) -> &Path {
        &self.git
    }

    fn rules(&self, writable: bool, files: &mut Rules) {
        // Keep the common repository read-restricted. A normal linked-worktree
        // commit creates loose objects, locks its own ref and updates its own
        // index and logs. Do not grant a whole refs, hooks or worktrees tree.
        let access = if writable { "write" } else { "read" };
        files.insert(self.git.clone(), "read");
        files.insert(self.admin.clone(), "read");
        for key in [
            "config",
            "HEAD",
            "packed-refs",
            "objects/pack",
            "objects/info",
        ] {
            files.insert(self.common.join(key), "read");
        }
        files.insert(self.common.join("objects"), access);
        for dir in ["refs/heads", "logs/refs/heads"] {
            let branch = self.common.join(dir).join(&self.branch);
            files.insert(branch.clone(), access);
            if writable {
                files.insert(branch.with_extension("lock"), access);
            }
        }
        if writable {
            // Git takes this shared lock during cleanup even if packed-refs
            // stays untouched. The packed-refs file itself remains read-only.
            files.insert(self.common.join("packed-refs.lock"), "write");
            for path in [
                "index",
                "index.lock",
                "HEAD",
                "HEAD.lock",
                "COMMIT_EDITMSG",
                "logs/HEAD",
                "logs/HEAD.lock",
                "AUTO_MERGE",
                "AUTO_MERGE.lock",
            ] {
                files.insert(self.admin.join(path), "write");
            }
        }
    }
}

type Rules = BTreeMap<PathBuf, &'static str>;

pub(super) fn profile(c: &Config) -> &'static str {
    if c.writable {
        "multplx-workspace-write"
    } else {
        "multplx-read-only"
    }
}

fn rules(c: &Config) -> Rules {
    let mut files = Rules::new();
    files.insert(":minimal".into(), "read");
    files.insert(c.cwd.clone(), if c.writable { "write" } else { "read" });
    if c.writable {
        for name in [".git", ".codex", ".agents", ".aws"] {
            files.insert(c.cwd.join(name), "read");
        }
    }
    if let Some(scope) = &c.git_scope {
        scope.rules(c.writable, &mut files);
    }
    files
}

pub(super) fn validate(c: &Config) -> Result<(), Error> {
    if let Some(scope) = &c.git_scope {
        scope.validate()?;
        if c.probe || c.cwd != scope.checkout {
            return Err(Error::Policy);
        }
    }
    // Codex interprets some path characters as glob syntax. Never turn a
    // literal path into a wider grant. No symlink may redirect metadata.
    for path in rules(c).keys().filter(|p| p.is_absolute()) {
        if path
            .to_str()
            .is_none_or(|p| p.contains(['*', '?', '[', ']']) || p.contains(char::is_control))
        {
            return Err(Error::Policy);
        }
        let mut existing = path.as_path();
        loop {
            match existing.symlink_metadata() {
                Ok(_) if existing.canonicalize().as_deref().ok() == Some(existing) => break,
                Err(e) if e.kind() == std::io::ErrorKind::NotFound => {
                    existing = existing.parent().ok_or(Error::Policy)?;
                }
                _ => return Err(Error::Policy),
            }
        }
    }
    Ok(())
}

pub(super) fn args(c: &Config, args: &mut Vec<String>) {
    let name = profile(c);
    let files = rules(c)
        .iter()
        .map(|(p, v)| format!("{}={}", json!(p), json!(v)))
        .collect::<Vec<_>>()
        .join(",");
    for flag in [
        format!("default_permissions=\"{name}\""),
        format!("permissions.{name}.filesystem={{{files}}}"),
        format!("permissions.{name}.network.enabled=false"),
    ] {
        args.extend(["-c".into(), flag]);
    }
}

pub(super) fn effective(c: &Config, v: &Value) -> bool {
    let name = profile(c);
    let p = &v["permissions"][name];
    let Some(mut files) = p["filesystem"].as_object().cloned() else {
        return false;
    };
    files.remove("glob_scan_max_depth");
    v["sandbox_mode"].is_null()
        && v["default_permissions"] == name
        && p["extends"].is_null()
        && p["workspace_roots"].is_null()
        && p["network"]["enabled"] == false
        && Value::Object(files) == json!(rules(c))
}

pub(super) fn active(c: &Config, v: &Value, field: &str) -> bool {
    let p = &v["activePermissionProfile"];
    if p["id"] != profile(c) || !p["extends"].is_null() {
        return false;
    }
    let s = &v[field];
    if !c.writable {
        return s["type"] == "readOnly";
    }
    let expected: BTreeSet<_> = rules(c)
        .into_iter()
        .filter_map(|(path, access)| (access == "write" && path != c.cwd).then_some(path))
        .collect();
    let actual = serde_json::from_value::<BTreeSet<PathBuf>>(s["writableRoots"].clone());
    s["type"] == "workspaceWrite"
        && actual.as_ref().ok() == Some(&expected)
        && s["excludeTmpdirEnvVar"] == true
        && s["excludeSlashTmp"] == true
}

#[cfg(test)]
mod tests;
