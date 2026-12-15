//! Passive hints for the Connect sheet. The active link is only a name to
//! compare against known targets, never a path to follow. Read the small
//! release descriptor and stat the fixed package layout. Full content and
//! signature checks still run on the private staged copy after consent.
use super::super::profile::standard_home;
use super::{CLAUDE, CODEX, CURSOR, LAUNCHER_SIZE, Layout, Release};
use rustix::fs::{AtFlags, FileType, Mode, OFlags, openat, readlinkat, statat};
use serde::Serialize;
use sha2::{Digest, Sha256};
use std::fs::File;
use std::io::Read;
use std::path::{Path, PathBuf};

#[derive(Serialize)]
pub(crate) struct Candidate {
    path: PathBuf,
    version: &'static str,
    origin: &'static str,
}

impl Candidate {
    pub(crate) fn matches(&self, path: &Path, version: &str) -> bool {
        self.path == path && self.version == version
    }
}

pub(crate) fn detect(provider: &str) -> Option<Candidate> {
    if !cfg!(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(test),
        not(feature = "host-fixtures")
    )) {
        return None;
    }
    let prefixes = ["/opt/homebrew", "/usr/local"].map(Path::new);
    match provider {
        "codex" => prefixes.into_iter().find_map(at),
        "claude" => prefixes
            .into_iter()
            .find_map(claude_cask)
            .or_else(|| native(&standard_home().ok()?, CLAUDE)),
        "cursor" => native(&standard_home().ok()?, CURSOR),
        _ => None,
    }
}

const READ: OFlags = OFlags::RDONLY
    .union(OFlags::CLOEXEC)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK);

fn directory(base: &File, relative: &Path) -> Option<File> {
    let mut dir = base.try_clone().ok()?;
    for name in relative.components() {
        let std::path::Component::Normal(name) = name else {
            return None;
        };
        dir = openat(&dir, name, READ | OFlags::DIRECTORY, Mode::empty())
            .ok()?
            .into();
    }
    Some(dir)
}

/// Match the active alias without following it, then walk the *expected*
/// target by directory handle. A shell script, shim or newer generation
/// elsewhere on the machine cannot nominate a different package.
fn linked(prefix: &Path, alias: &str, target: &Path) -> Option<File> {
    let base = directory(&File::open("/").ok()?, prefix.strip_prefix("/").ok()?)?;
    let bin = directory(&base, Path::new("bin"))?;
    let link = readlinkat(&bin, alias, Vec::new()).ok()?;
    if link.as_bytes() != prefix.join(target).as_os_str().as_encoded_bytes()
        && link.as_bytes() != Path::new("..").join(target).as_os_str().as_encoded_bytes()
    {
        return None;
    }
    directory(&base, target.parent()?)
}

fn regular(dir: &File, name: &str, size: u64, executable: bool) -> Option<()> {
    let meta = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).ok()?;
    (FileType::from_raw_mode(meta.st_mode) == FileType::RegularFile
        && meta.st_size == size as i64
        && (!executable || meta.st_mode & 0o111 != 0))
        .then_some(())
}

fn claude_cask(prefix: &Path) -> Option<Candidate> {
    let target = Path::new("Caskroom/claude-code")
        .join(CLAUDE.version)
        .join("claude");
    let dir = linked(prefix, "claude", &target)?;
    regular(&dir, "claude", CLAUDE.entry_size, true)?;
    Some(Candidate {
        path: prefix.join(target),
        version: CLAUDE.version,
        origin: "homebrew",
    })
}

fn native(home: &Path, release: Release) -> Option<Candidate> {
    let prefix = home.join(".local");
    let target = match release.layout {
        Layout::Claude => {
            let target = Path::new("share/claude/versions").join(release.version);
            let dir = linked(&prefix, "claude", &target)?;
            regular(&dir, release.version, release.entry_size, true)?;
            target
        }
        Layout::Cursor => {
            // Never follow a generic 'agent' link, which may point at Grok.
            let target = Path::new("share/cursor-agent/versions")
                .join(release.version)
                .join("cursor-agent");
            let dir = linked(&prefix, "cursor-agent", &target)?;
            regular(&dir, "node", release.entry_size, true)?;
            regular(&dir, "index.js", 8200126, false)?;
            regular(&dir, "cursor-agent-worker-sea", 161835888, true)?;
            regular(&dir, "cursor-agent", LAUNCHER_SIZE, true)?;
            let launcher = File::from(openat(&dir, "cursor-agent", READ, Mode::empty()).ok()?);
            let mut bytes = Vec::new();
            launcher
                .take(LAUNCHER_SIZE + 1)
                .read_to_end(&mut bytes)
                .ok()?;
            if format!("{:x}", Sha256::digest(&bytes)) != release.metadata_sha256 {
                return None;
            }
            target
        }
        _ => return None,
    };
    Some(Candidate {
        path: prefix.join(target),
        version: release.version,
        origin: "vendor",
    })
}

fn at(prefix: &Path) -> Option<Candidate> {
    let base = directory(&File::open("/").ok()?, prefix.strip_prefix("/").ok()?)?;
    let bin = directory(&base, Path::new("bin"))?;
    let link = readlinkat(&bin, "codex", Vec::new()).ok()?;
    for release in CODEX {
        let package = Path::new("Caskroom/codex").join(release.version);
        let entry = package.join("bin/codex");
        let path = prefix.join(&entry);
        if link.as_bytes() != path.as_os_str().as_encoded_bytes()
            && link.as_bytes() != Path::new("..").join(&entry).as_os_str().as_encoded_bytes()
        {
            continue;
        }
        let dir = directory(&base, &package)?;
        inspect(&dir, release)?;
        return Some(Candidate {
            path,
            version: release.version,
            origin: "homebrew",
        });
    }
    None
}

fn inspect(dir: &File, release: Release) -> Option<()> {
    for name in release.files().lines() {
        let file = Path::new(name);
        let parent = directory(dir, file.parent()?)?;
        let meta = statat(&parent, file.file_name()?, AtFlags::SYMLINK_NOFOLLOW).ok()?;
        if FileType::from_raw_mode(meta.st_mode) != FileType::RegularFile
            || meta.st_size <= 0
            || (name == "bin/codex"
                && (meta.st_size as u64 != release.entry_size || meta.st_mode & 0o111 == 0))
        {
            return None;
        }
    }
    let manifest = File::from(openat(dir, "codex-package.json", READ, Mode::empty()).ok()?);
    let mut bytes = Vec::new();
    manifest.take(1025).read_to_end(&mut bytes).ok()?;
    (format!("{:x}", Sha256::digest(&bytes)) == release.metadata_sha256).then_some(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};
    use tempfile::tempdir;

    // Sparse, inert stand-ins reproduce the published layout and descriptor,
    // not a trusted binary. No global installation or account is inspected.
    fn package(prefix: &Path, release: Release) -> PathBuf {
        let root = prefix.join("Caskroom/codex").join(release.version);
        for name in release.files().lines() {
            let path = root.join(name);
            fs::create_dir_all(path.parent().unwrap()).unwrap();
            fs::write(path, b"sample").unwrap();
        }
        let entry = root.join("bin/codex");
        File::create(&entry)
            .unwrap()
            .set_len(release.entry_size)
            .unwrap();
        fs::set_permissions(&entry, fs::Permissions::from_mode(0o755)).unwrap();
        let manifest = serde_json::json!({
            "layoutVersion":1, "version":release.version, "target":"aarch64-apple-darwin",
            "variant":"codex","entrypoint":"bin/codex","execServer":"bin/codex-exec-server",
            "resourcesDir":"codex-resources","pathDir":"codex-path"
        });
        fs::write(root.join("codex-package.json"), format!("{manifest:#}\n")).unwrap();
        entry
    }

    #[test]
    fn only_the_linked_version_is_offered_and_never_silently_retargeted() {
        let temp = tempdir().unwrap();
        let prefix = temp.path().canonicalize().unwrap();
        let alias = prefix.join("bin/codex");
        assert!(at(&prefix).is_none());
        fs::create_dir(prefix.join("bin")).unwrap();
        let original = package(&prefix, CODEX[0]);
        let next = package(&prefix, CODEX[1]);
        assert!(at(&prefix).is_none());
        symlink(&original, &alias).unwrap();
        let candidate = at(&prefix).unwrap();
        assert!(candidate.matches(&original, "0.174.0"));
        assert!(!candidate.matches(&original, "0.177.4"));
        assert_eq!(
            serde_json::to_value(&candidate).unwrap(),
            serde_json::json!({
                "origin":"homebrew","version":"0.174.0","path":original,
            })
        );
        fs::remove_file(&alias).unwrap();
        symlink("../Caskroom/codex/0.177.4/bin/codex", &alias).unwrap();
        let replacement = at(&prefix).unwrap();
        assert!(!replacement.matches(&original, "0.174.0"));
        assert!(replacement.matches(&next, "0.177.4"));
        fs::write(&next, b"#!/bin/sh").unwrap();
        assert!(at(&prefix).is_none());
    }

    #[test]
    fn altered_metadata_missing_files_and_redirects_do_not_match() {
        let temp = tempdir().unwrap();
        let prefix = temp.path().canonicalize().unwrap();
        let alias = prefix.join("bin/codex");
        fs::create_dir(prefix.join("bin")).unwrap();
        let entry = package(&prefix, CODEX[1]);
        symlink(&entry, &alias).unwrap();
        let base = entry.parent().unwrap().parent().unwrap();
        let manifest = base.join("codex-package.json");
        let descriptor = fs::read(&manifest).unwrap();
        fs::write(&manifest, b"{}").unwrap();
        assert!(at(&prefix).is_none());
        fs::write(&manifest, descriptor).unwrap();
        let helper = base.join("bin/codex-code-mode-host");
        fs::remove_file(&helper).unwrap();
        assert!(at(&prefix).is_none());
        symlink(&entry, &helper).unwrap();
        assert!(at(&prefix).is_none());
        fs::remove_file(&helper).unwrap();
        fs::write(helper, b"sample").unwrap();
        let other = prefix.join("other");
        fs::rename(base, &other).unwrap();
        symlink(&other, base).unwrap();
        assert!(at(&prefix).is_none());
        fs::remove_file(&alias).unwrap();
        symlink(other.join("bin/codex"), &alias).unwrap();
        assert!(at(&prefix).is_none());
    }

    fn sparse(path: &Path, size: u64) {
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        File::create(path).unwrap().set_len(size).unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }

    #[test]
    fn claude_hints_require_a_pinned_active_cask_or_native_alias() {
        let temp = tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let cask = home.join("Caskroom/claude-code/2.1.332/claude");
        let user = home.join(".local/share/claude/versions/2.1.332");
        sparse(&cask, CLAUDE.entry_size);
        sparse(&user, CLAUDE.entry_size);
        fs::create_dir(home.join("bin")).unwrap();
        fs::create_dir(home.join(".local/bin")).unwrap();
        assert!(claude_cask(&home).is_none() && native(&home, CLAUDE).is_none());
        symlink(
            "../Caskroom/claude-code/2.1.332/claude",
            home.join("bin/claude"),
        )
        .unwrap();
        symlink(&user, home.join(".local/bin/claude")).unwrap();
        assert!(claude_cask(&home).unwrap().matches(&cask, "2.1.332"));
        assert!(native(&home, CLAUDE).unwrap().matches(&user, "2.1.332"));
        fs::write(cask, b"#!/bin/sh").unwrap();
        fs::remove_file(&user).unwrap();
        symlink("/dev/null", user).unwrap();
        assert!(claude_cask(&home).is_none() && native(&home, CLAUDE).is_none());
    }

    #[test]
    fn cursor_requires_native_layout_and_ignores_generic_agent_and_grok() {
        let temp = tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let bin = home.join(".local/bin");
        let root = home.join(".local/share/cursor-agent/versions/2026.10.01-e373342");
        let launcher = root.join("cursor-agent");
        let alias = bin.join("cursor-agent");
        fs::create_dir_all(&bin).unwrap();
        sparse(&launcher, LAUNCHER_SIZE);
        sparse(&root.join("node"), CURSOR.entry_size);
        sparse(&root.join("cursor-agent-worker-sea"), 161835888);
        sparse(&root.join("index.js"), 8200126);
        // Only this synthetic pin recognizes the inert launcher.
        let fixture = Release {
            metadata_sha256: "5eebf4d5a9061c19c2ff04fa54c5bab61039354420847de2548a93fea74c458c",
            ..CURSOR
        };
        symlink(&launcher, bin.join("agent")).unwrap();
        assert!(native(&home, fixture).is_none());
        symlink("../share/grok/versions/2.0.0/agent", &alias).unwrap();
        assert!(native(&home, fixture).is_none());
        fs::remove_file(&alias).unwrap();
        symlink(&launcher, &alias).unwrap();
        assert!(native(&home, CURSOR).is_none());
        let candidate = native(&home, fixture).unwrap();
        assert!(candidate.matches(&launcher, CURSOR.version));
        assert!(!candidate.matches(&launcher, "2.0.0"));
        assert_eq!(candidate.origin, "vendor");
        fs::remove_file(root.join("node")).unwrap();
        symlink(&launcher, root.join("node")).unwrap();
        assert!(native(&home, fixture).is_none());
        let redirected = home.join("elsewhere");
        fs::rename(&root, &redirected).unwrap();
        fs::remove_file(redirected.join("node")).unwrap();
        sparse(&redirected.join("node"), CURSOR.entry_size);
        symlink(redirected, root).unwrap();
        assert!(native(&home, fixture).is_none());
    }
}
