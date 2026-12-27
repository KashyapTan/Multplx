//! Offline verification for reviewed Mac arm64 archives, plus authenticated
//! native installations. Only controlled test peers and old receipts
//! use the workspace package layout.
//!
//! Reproduce from https://github.com/openai/codex/releases/tag/rust-v<VERSION>
//! asset codex-package-aarch64-apple-darwin.tar.gz. Verify GitHub asset size
//! and SHA-256 before inspecting. codex.files lists all regular files, sorted
//! by relative name. Tree = SHA256 of "<path> <lowercase SHA256>\n" per file.
//! Never launch a discovery wrapper or execute package scripts.

pub(super) mod discovery;
mod disk;
mod hint;
mod native;
mod runtime;
pub(super) use native::Package;
mod vendor;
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
use vendor::{CLAUDE, CURSOR, LAUNCHER_SIZE, Layout};

const FILES: &str = include_str!("codex.files");
const LIMIT: u64 = 512 * 1024 * 1024;

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) struct Release {
    layout: Layout,
    pub version: &'static str,
    pub sha256: &'static str,
    pub order: u8,
    tree: &'static str,
    entry_size: u64,
    archive_size: u64,
    archive_sha256: &'static str,
    metadata_sha256: &'static str,
}

const CODEX: [Release; 3] = [
    Release {
        layout: Layout::Codex,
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
        layout: Layout::Codex,
        version: "0.177.4",
        order: 2,
        archive_size: 170807262,
        archive_sha256: "3bde8796924a26ba7a424aca76c739634bad495517d605b712dbf0a1c565c32c",
        metadata_sha256: "159fa433c07c58a8c42a968d334f58acf56e825083eff43d1a6d0d379e750982",
        entry_size: 287628112,
        sha256: "6d04966587a2a8e4673cb93d1e2ea42c750b272b30abfa03c69e70a32012dd53",
        tree: "301f61c3f16643e842fe85d63c1cb7aef6822f9065ae18075e06349a2bda40ef",
    },
    Release {
        layout: Layout::Codex,
        version: "0.179.0",
        order: 3,
        archive_size: 175895402,
        archive_sha256: "f5ddaf7d46079c0129c96a7f338aaa45720dc01ff0c27354c211e7beeecc9333",
        metadata_sha256: "719c59ab71ba593f73cafed0d12211f730b6cf8a5510ddda93761dbea00bb326",
        entry_size: 298985840,
        sha256: "dff4bebb18d09865a49a8175b4872cbeebeef752e60cdce0d061fa94ad5ab7bf",
        tree: "21f47f06de5ea2dd9da3fbffb1829b049914b0bd02d5f8efadf620a8e9f5b94b",
    },
];

impl Release {
    fn candidates(id: &str) -> Vec<Self> {
        // Unit tests use inert bytes and never execute a candidate.
        #[cfg(test)]
        if id == "codex" {
            let mut pins = CODEX.to_vec();
            pins.push(Self::peer("0.174.0", super::tests::PIN));
            pins.push(Self::peer("0.180.0", super::tests::SUCCESSOR_PIN));
            return pins;
        }
        // The controlled peer pin must be fixed at compile time, even on a
        // debug build. A runtime env var or home file can never opt in.
        #[cfg(all(feature = "host-fixtures", debug_assertions))]
        if id == "cursor"
            && let Some(sha) = option_env!("MULTPLX_TEST_CURSOR_NODE_SHA256")
        {
            return vec![Self {
                layout: Layout::CursorPeer,
                ..Self::peer(CURSOR.version, sha)
            }];
        }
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
        if cfg!(all(target_os = "macos", target_arch = "aarch64")) {
            match id {
                "codex" => CODEX.to_vec(),
                "claude" => vec![CLAUDE],
                "cursor" => vec![CURSOR],
                _ => vec![],
            }
        } else {
            vec![]
        }
    }

    #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
    pub(super) fn peer(version: &'static str, sha256: &'static str) -> Self {
        Self {
            layout: Layout::Peer,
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
        match self.layout {
            Layout::Codex => FILES,
            Layout::Claude => "claude",
            Layout::Cursor => include_str!("cursor.files"),
            #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
            Layout::Peer => "bin/codex",
            #[cfg(all(feature = "host-fixtures", debug_assertions))]
            Layout::CursorPeer => "index.js\nnode",
        }
    }

    pub fn identify(id: &str, source: &Path) -> Result<Self, Error> {
        let meta = source.symlink_metadata().map_err(io_error)?;
        ensure(meta.is_file() && meta.len() > 0 && meta.len() <= LIMIT)?;
        #[cfg(test)]
        if id == "codex"
            && meta.len() == super::tests::SUCCESSOR.len() as u64
            && digest(&mut checked_file(source)?)? == super::tests::SUCCESSOR_PIN
        {
            return Ok(Self::peer("0.180.0", super::tests::SUCCESSOR_PIN));
        }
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
            .find(|r| match r.layout {
                Layout::Codex => {
                    (r.entry_size == meta.len() && source.ends_with(r.entry()))
                        || (r.archive_size == meta.len()
                            && source.to_string_lossy().ends_with(".tar.gz"))
                }
                Layout::Claude => {
                    r.entry_size == meta.len()
                        && (source.ends_with(r.entry()) || source.ends_with(r.version))
                }
                Layout::Cursor => meta.len() == LAUNCHER_SIZE && source.ends_with("cursor-agent"),
                #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
                Layout::Peer => true,
                #[cfg(all(feature = "host-fixtures", debug_assertions))]
                Layout::CursorPeer => true,
            })
            .ok_or(Error::Unsupported)
    }

    #[cfg(test)]
    pub fn stage(self, base: &Path, source: &Path) -> Result<Staged, Error> {
        Package::from(self).stage(base, source)
    }
}

impl Package {
    pub fn stage(mut self, base: &Path, source: &Path) -> Result<Staged, Error> {
        let stage = tempfile::Builder::new()
            .prefix("release-")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in(base)
            .map_err(io_error)?;
        let dir = stage.path();
        if !self.external
            && self.archive_size != 0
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
            let mut left = self.package_limit();
            for name in self.files().lines() {
                let src = match self.layout {
                    Layout::Codex => source
                        .parent()
                        .and_then(Path::parent)
                        .ok_or(Error::InvalidConfig)?
                        .join(name),
                    Layout::Cursor => source.with_file_name(name),
                    _ => source.to_owned(),
                };
                let dest = dir.join(name);
                private_directory(dest.parent().ok_or(Error::InvalidConfig)?).map_err(io_error)?;
                let mut out = File::create_new(dest).map_err(io_error)?;
                // The controlled peer consumes argv itself. Its index.js is
                // an inert, zero-byte marker, never caller-supplied script.
                #[cfg(all(feature = "host-fixtures", debug_assertions))]
                if self.layout == Layout::CursorPeer && name == "index.js" {
                    continue;
                }
                left -= copy(&src, &mut out, left)?;
            }
        }
        for name in self.files().lines() {
            let path = dir.join(name);
            let mode = if self.executable(name) { 0o500 } else { 0o400 };
            let file = checked_file(&path)?;
            file.set_permissions(fs::Permissions::from_mode(mode))
                .map_err(io_error)?;
            file.sync_all().map_err(io_error)?;
        }
        let stamp = scan(dir, &self, true)?;
        self.verify_signature(dir)?;
        ensure(scan(dir, &self, false)? == stamp)?;
        self.confirm_version(dir)?;
        Ok(Staged {
            stage,
            stamp,
            release: std::sync::Arc::new(self),
        })
    }
}

pub(super) struct Staged {
    stage: TempDir,
    stamp: [u8; 32],
    pub release: std::sync::Arc<Package>,
}

fn copy(path: &Path, out: &mut File, limit: u64) -> Result<u64, Error> {
    let source = checked_file(path)?;
    let size = source.metadata().map_err(io_error)?.len();
    // Cursor ships one empty build stamp. A missing or truncated file
    // still fails the exact tree hash before publication.
    ensure(size <= limit && size <= LIMIT)?;
    ensure(io::copy(&mut source.take(size + 1), out).map_err(io_error)? == size)?;
    Ok(size)
}

/// Bound fixed system tools for copying and authenticating packages.
fn run(command: &mut Command) -> Result<(), Error> {
    run_with_output(command, Stdio::null())
}

// Only a completed curl exit, before any archive is trusted, may signal
// loss of connectivity. Preserve hard failures for proxies/TLS, HTTP status,
// size limits, malformed responses, local writes and uncertain process exit.
fn archive_offline(code: Option<i32>) -> bool {
    matches!(code, Some(6 | 7 | 28 | 56))
}

fn run_with_output(command: &mut Command, output: Stdio) -> Result<(), Error> {
    command.env_clear();
    if command.get_program() == "/usr/bin/curl" {
        for key in [
            "SSL_CERT_FILE",
            "SSL_CERT_DIR",
            "HTTPS_PROXY",
            "https_proxy",
            "ALL_PROXY",
            "all_proxy",
            "NO_PROXY",
            "no_proxy",
        ] {
            if let Some(value) = crate::providers::driver::environment::network(key) {
                command.env(key, value);
            }
        }
    }
    let mut child = command
        .stdout(output)
        .stderr(Stdio::null())
        .spawn()
        .map_err(io_error)?;
    let until = Instant::now() + Duration::from_secs(60);
    loop {
        match child.try_wait() {
            Ok(Some(status))
                if command.get_program() == "/usr/bin/curl" && archive_offline(status.code()) =>
            {
                return Err(Error::Outage);
            }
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

#[test]
fn automatic_archive_offline_excludes_uncertain_exits_and_integrity_failures() {
    for code in [6, 7, 28, 56] {
        assert!(archive_offline(Some(code)));
    }
    for code in [0, 1, 5, 18, 22, 23, 35, 47, 60, 63] {
        assert!(!archive_offline(Some(code)));
    }
    assert!(!archive_offline(None));
}
