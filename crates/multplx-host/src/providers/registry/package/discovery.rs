//! Passive hints for the Connect sheet. The active link is only a name to
//! compare against known targets, never a path to follow. Read the small
//! release descriptor and stat the fixed package layout. Full content and
//! signature checks still run on the private staged copy after consent.
use super::{CODEX, Release};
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
    if provider != "codex"
        || !cfg!(all(
            target_os = "macos",
            target_arch = "aarch64",
            not(test),
            not(feature = "host-fixtures")
        ))
    {
        return None;
    }
    ["/opt/homebrew", "/usr/local"]
        .into_iter()
        .find_map(|prefix| at(Path::new(prefix)))
}

const READ: OFlags = OFlags::RDONLY
    .union(OFlags::CLOEXEC)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK);

fn directory(base: &File, relative: &Path) -> Option<File> {
    let mut dir = base.try_clone().ok()?;
    for name in relative {
        dir = openat(&dir, name, READ | OFlags::DIRECTORY, Mode::empty())
            .ok()?
            .into();
    }
    Some(dir)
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
}
