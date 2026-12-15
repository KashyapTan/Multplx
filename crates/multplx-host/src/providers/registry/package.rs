//! Immutable package pins. Only the macOS arm64 release archives listed here
//! have a reviewed layout. The selected package is private even when its
//! source was a symlink to a package manager's moving generation.
//!
//! Reproduce from https://github.com/openai/codex/releases/tag/rust-v<VERSION>
//! asset codex-package-aarch64-apple-darwin.tar.gz. Verify GitHub asset size
//! and SHA-256 before inspecting. codex.files lists all regular files, sorted
//! by relative name. Tree = SHA256 of "<path> <lowercase SHA256>\n" per file.
//! No links, wrappers, extra libraries, PATH discovery or post-install steps.

pub(super) mod discovery;
mod disk;
use super::{Error, private_directory};
pub(super) use disk::{Installed, private};
use disk::{checked_file, digest, ensure, io_error, scan};
use std::fs::{self, File};
use std::io::{self, Read, Seek};
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};
use std::time::{Duration, Instant};
use tempfile::TempDir;

const FILES: &str = include_str!("codex.files");
const LIMIT: u64 = 512 * 1024 * 1024;

#[derive(Clone, Copy)]
pub(super) struct Release {
    pub version: &'static str,
    pub sha256: &'static str,
    pub order: u8,
    tree: &'static str,
    entry_size: u64,
    archive_size: u64,
    archive_sha256: &'static str,
    metadata_sha256: &'static str,
}

const CODEX: [Release; 2] = [
    Release {
        version: "0.174.0",
        order: 1,
        archive_size: 167025079,
        archive_sha256: "60613f4f92d319ffc3065b8c07bb1339069eaec7b8e29050c69aed1f59224ef5",
        metadata_sha256: "57c25aa8f9eb9f8c6955725b929470f8e191894ecda047163b582064d070e09f",
        entry_size: 279061520,
        sha256: "5a636cfee64f3f39399a37ba9808fdeb737c6d90c5534dfa90deab7b8b9126c7",
        tree: "10c7ff548a45fcca3b6470fbd22c87d3637c22035f9c3f442887ccdc7a88b37f",
    },
    Release {
        version: "0.177.4",
        order: 2,
        archive_size: 170807262,
        archive_sha256: "3bde8796924a26ba7a424aca76c739634bad495517d605b712dbf0a1c565c32c",
        metadata_sha256: "159fa433c07c58a8c42a968d334f58acf56e825083eff43d1a6d0d379e750982",
        entry_size: 287628112,
        sha256: "6d04966587a2a8e4673cb93d1e2ea42c750b272b30abfa03c69e70a32012dd53",
        tree: "301f61c3f16643e842fe85d63c1cb7aef6822f9065ae18075e06349a2bda40ef",
    },
];

impl Release {
    fn candidates(id: &str) -> Vec<Self> {
        // Unit tests use inert bytes and never execute a candidate.
        #[cfg(test)]
        if id == "codex" {
            let mut pins = CODEX.to_vec();
            pins.push(Self::peer("0.174.0", super::tests::PIN));
            return pins;
        }
        // The controlled peer pin must be fixed at compile time, even on a
        // debug build. A runtime env var or home file can never opt in.
        #[cfg(all(feature = "host-fixtures", debug_assertions))]
        if let Some(sha) = match id {
            "codex" => option_env!("MULTPLX_TEST_CODEX_SHA256"),
            "claude" => option_env!("MULTPLX_TEST_CLAUDE_SHA256"),
            "cursor" => option_env!("MULTPLX_TEST_CURSOR_SHA256"),
            _ => None,
        } {
            let version = match id {
                "claude" => "2.1.332",
                "cursor" => "2.0.0",
                _ => "0.174.0",
            };
            let mut pins = vec![Self::peer(version, sha)];
            if id == "codex"
                && let Some(next) = option_env!("MULTPLX_TEST_CODEX_NEXT_SHA256")
            {
                pins.push(Self::peer("0.177.4", next));
            }
            return pins;
        }
        if id == "codex" && cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            CODEX.to_vec()
        } else {
            vec![]
        }
    }

    #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
    pub(super) fn peer(version: &'static str, sha256: &'static str) -> Self {
        Self {
            version,
            sha256,
            order: 0,
            tree: "",
            archive_sha256: "",
            metadata_sha256: "",
            entry_size: 0,
            archive_size: 0,
        }
    }

    pub fn available(id: &str) -> bool {
        !Self::candidates(id).is_empty()
    }

    fn files(self) -> &'static str {
        if self.tree.is_empty() {
            "bin/codex"
        } else {
            FILES
        }
    }

    pub fn identify(id: &str, source: &Path) -> Result<Self, Error> {
        let meta = source.symlink_metadata().map_err(io_error)?;
        ensure(meta.is_file() && meta.len() > 0 && meta.len() <= LIMIT)?;
        #[cfg(all(feature = "host-fixtures", debug_assertions))]
        if id == "codex" && option_env!("MULTPLX_TEST_CODEX_NEXT_SHA256").is_some() {
            let hash = digest(&mut checked_file(source)?)?;
            return Self::candidates(id)
                .into_iter()
                .find(|candidate| candidate.tree.is_empty() && candidate.sha256 == hash)
                .ok_or(Error::Unsupported);
        }
        Self::candidates(id)
            .into_iter()
            .find(|r| {
                r.tree.is_empty()
                    || (r.entry_size == meta.len() && source.ends_with("bin/codex"))
                    || (r.archive_size == meta.len()
                        && source.to_string_lossy().ends_with(".tar.gz"))
            })
            .ok_or(Error::Unsupported)
    }

    pub fn stage(self, base: &Path, source: &Path) -> Result<Staged, Error> {
        let stage = tempfile::Builder::new()
            .prefix("release-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(base)
            .map_err(io_error)?;
        let dir = stage.path();
        if self.archive_size != 0
            && source.symlink_metadata().map_err(io_error)?.len() == self.archive_size
        {
            // Pin an unlinked, bounded copy. Never unpack a path the caller can
            // swap after verification. These exact archives contain only
            // regular files and relative directories.
            let mut archive = tempfile::tempfile_in(base).map_err(io_error)?;
            let count = copy(source, &mut archive, self.archive_size)?;
            archive.rewind().map_err(io_error)?;
            ensure(count == self.archive_size && digest(&mut archive)? == self.archive_sha256)?;
            archive.rewind().map_err(io_error)?;
            run(Command::new("/usr/bin/tar")
                .args(["-xzf", "-", "--no-same-owner"])
                .stdin(archive)
                .current_dir(dir))?;
        } else {
            // A Finder-selected package may be installed in a directory with
            // unrelated files. Copy only the exact allowlist.
            let mut left = LIMIT;
            for name in self.files().lines() {
                let src = if self.tree.is_empty() {
                    source.to_owned()
                } else {
                    source
                        .parent()
                        .and_then(Path::parent)
                        .ok_or(Error::InvalidConfig)?
                        .join(name)
                };
                let dest = dir.join(name);
                private_directory(dest.parent().ok_or(Error::InvalidConfig)?).map_err(io_error)?;
                let mut out = File::create_new(dest).map_err(io_error)?;
                left -= copy(&src, &mut out, left)?;
            }
        }
        for name in self.files().lines() {
            let path = dir.join(name);
            let mode =
                if name.contains("bin/") || name == "codex-path/rg" || name.ends_with(".dylib") {
                    0o500
                } else {
                    0o400
                };
            let file = checked_file(&path)?;
            file.set_permissions(fs::Permissions::from_mode(mode))
                .map_err(io_error)?;
            file.sync_all().map_err(io_error)?;
        }
        let stamp = scan(dir, self, true)?;
        if !self.tree.is_empty() {
            // The full package digest also covers the vendor's nested code
            // signatures, dependencies, notices and license files.
            run(Command::new("/usr/bin/codesign").args(["--verify", "--strict",
                r#"-R=anchor apple generic and identifier "codex" and certificate leaf[subject.OU] = "2DC432GLL2" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#])
                .arg(dir.join("bin/codex")).stdin(Stdio::null()).current_dir("/"))?;
        }
        Ok(Staged {
            stage,
            stamp,
            release: self,
        })
    }
}

pub(super) struct Staged {
    stage: TempDir,
    stamp: [u8; 32],
    release: Release,
}

fn copy(path: &Path, out: &mut File, limit: u64) -> Result<u64, Error> {
    let source = checked_file(path)?;
    let size = source.metadata().map_err(io_error)?.len();
    ensure(size > 0 && size <= limit)?;
    ensure(io::copy(&mut source.take(size + 1), out).map_err(io_error)? == size)?;
    Ok(size)
}

/// Only fixed system binaries and arguments. No provider, shell or package
/// manager executes during adoption. Bound slow system policy checks.
fn run(command: &mut Command) -> Result<(), Error> {
    let mut child = command
        .env_clear()
        .stdout(Stdio::null())
        .stderr(Stdio::null())
        .spawn()
        .map_err(io_error)?;
    let until = Instant::now() + Duration::from_secs(60);
    loop {
        match child.try_wait() {
            Ok(Some(status)) => return ensure(status.success()),
            Ok(None) if Instant::now() < until => std::thread::sleep(Duration::from_millis(25)),
            _ => {
                let _ = child.kill();
                child.wait().map_err(|_| Error::Uncertain)?;
                return Err(Error::Transport);
            }
        }
    }
}
