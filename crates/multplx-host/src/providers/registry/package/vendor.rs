//! Immutable Mac arm64 pins for user-selected, already installed CLIs.
//! No automatic installer, endpoint discovery, PATH search or package scripts.
//!
//! Claude: https://downloads.claude.ai/claude-code-releases/2.1.332/manifest.json
//! platforms.darwin-arm64, also the unmodified Homebrew claude-code binary.
//!
//! Cursor: https://downloads.cursor.com/lab/2026.10.01-e373342/darwin/arm64/agent-cli-package.tar.gz
//! (URL and layout from https://cursor.com/install). 176796992 bytes, SHA-256
//! 629e51de43a0b7fb3b86f5ebc7e579f7df7df941b39f29e82945cde750145afc.
//! Strip dist-package/ and the two ._ AppleDouble records consumed by macOS
//! tar. Include all 447 regular files, including an empty build stamp. The
//! vendor launcher is hashed as data. Only the signed node runs, with this
//! package's absolute index.js selected by the adapter. No Grok CLI aliases.

use super::{Error, Release, run};
use std::path::Path;
use std::process::{Command, Stdio};

#[derive(Clone, Copy, PartialEq, Eq)]
pub(super) enum Layout {
    Codex,
    Claude,
    Cursor,
    #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
    Peer,
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    CursorPeer,
}

pub(super) const CLAUDE: Release = Release {
    layout: Layout::Claude,
    version: "2.1.332",
    order: 1,
    entry_size: 383795280,
    sha256: "5b8214f8f082f3187420b27b4063b9b4f4d9412cd66ea436d6d1966ad582700f",
    tree: "21068f9c09e8eef8b6129f1f7a45fe0aa16003b8e7581e6eb2db54a958be0bc2",
    archive_size: 0,
    archive_sha256: "",
    metadata_sha256: "",
};

pub(super) const CURSOR: Release = Release {
    layout: Layout::Cursor,
    version: "2026.10.01-e373342",
    order: 1,
    entry_size: 145803984,
    sha256: "ebd2d552c7bebde593dd0390530963ad28de56bccde6ce387cdbe55fb0b6fb8e",
    tree: "afdca71ee6bb1129c06a7e239c215b0f356cccab8d28d65dd45ffba111c20638",
    archive_size: 0,
    archive_sha256: "",
    metadata_sha256: "2ccc9a8e167797641448b5e5c936f006ba137a2555f117f38c5eb76a5238a233",
};
pub(super) const LAUNCHER_SIZE: u64 = 1096;

impl Release {
    pub(super) fn entry(self) -> &'static str {
        match self.layout {
            Layout::Claude => "claude",
            Layout::Cursor => "node",
            #[cfg(all(feature = "host-fixtures", debug_assertions))]
            Layout::CursorPeer => "node",
            _ => "bin/codex",
        }
    }

    pub(super) fn package_limit(self) -> u64 {
        match self.layout {
            Layout::Cursor => 619056524,
            _ => super::LIMIT,
        }
    }

    pub(super) fn executable(self, name: &str) -> bool {
        match self.layout {
            Layout::Cursor => matches!(
                name,
                "node"
                    | "cursor-agent-worker-sea"
                    | "rg"
                    | "spawn-helper"
                    | "crepectl"
                    | "cursorsandbox"
                    | "cursor-askpass"
            ),
            #[cfg(all(feature = "host-fixtures", debug_assertions))]
            Layout::CursorPeer => name == self.entry(),
            Layout::Claude => name == self.entry(),
            _ => name.contains("bin/") || name == "codex-path/rg" || name.ends_with(".dylib"),
        }
    }

    pub(super) fn verify_signature(self, dir: &Path) -> Result<(), Error> {
        // The full tree digest also covers JS, dependencies and nested code.
        // Cursor uses a Node.js Foundation runtime and an Anysphere worker.
        match self.layout {
            Layout::Codex => verify(dir, self.entry(), "codex", "2DC432GLL2"),
            Layout::Claude => verify(dir, self.entry(), "com.anthropic.claude-code", "Q6L2SF6YDW"),
            Layout::Cursor => {
                verify(dir, self.entry(), "node", "HX7739G8FX")?;
                verify(
                    dir,
                    "cursor-agent-worker-sea",
                    "com.anysphere.cursor-agent-worker",
                    "DCNK4UB866",
                )
            }
            #[cfg(any(test, all(feature = "host-fixtures", debug_assertions)))]
            Layout::Peer => Ok(()),
            #[cfg(all(feature = "host-fixtures", debug_assertions))]
            Layout::CursorPeer => Ok(()),
        }
    }
}

pub(super) fn verify(dir: &Path, name: &str, identifier: &str, team: &str) -> Result<(), Error> {
    let requirement = format!(
        r#"-R=anchor apple generic and identifier "{identifier}" and certificate leaf[subject.OU] = "{team}" and certificate 1[field.1.2.840.113635.100.6.2.6] exists and certificate leaf[field.1.2.840.113635.100.6.1.13] exists"#
    );
    run(Command::new("/usr/bin/codesign")
        .args(["--verify", "--strict", &requirement])
        .arg(dir.join(name))
        .stdin(Stdio::null())
        .current_dir("/"))
}

pub(super) fn verify_helpers(dir: &Path) -> Result<(), Error> {
    for (path, id) in [
        ("bin/codex-code-mode-host", "codex-code-mode-host"),
        ("bin/codex-exec-server", "codex-exec-server"),
        ("codex-path/rg", "com.openai.codex.rg"),
    ] {
        verify(dir, path, id, "2DC432GLL2")?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::registry::package::{private_directory, scan};
    use sha2::{Digest, Sha256};
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };
    use tempfile::tempdir;

    #[test]
    fn complete_cursor_tree_covers_dependencies_and_launcher_without_running_them() {
        let tmp = tempdir().unwrap();
        let dir = tmp.path().canonicalize().unwrap().join("release-test");
        private_directory(&dir).unwrap();
        let mut tree = Sha256::new();
        let mut last = "";
        for name in CURSOR.files().lines() {
            assert!(last < name);
            last = name;
            assert!(
                Path::new(name)
                    .components()
                    .all(|c| matches!(c, std::path::Component::Normal(_)))
            );
            let path = dir.join(name);
            private_directory(path.parent().unwrap()).unwrap();
            fs::write(&path, name).unwrap();
            let mode = if CURSOR.executable(name) {
                0o500
            } else {
                0o400
            };
            fs::set_permissions(&path, fs::Permissions::from_mode(mode)).unwrap();
            tree.update(format!("{name} {:x}\n", Sha256::digest(name.as_bytes())));
        }
        assert_eq!(CURSOR.files().lines().count(), 447);
        assert!(!CURSOR.executable("cursor-agent"));
        assert_eq!(CURSOR.entry(), "node");
        let fixture = Release {
            sha256: Box::leak(format!("{:x}", Sha256::digest(b"node")).into_boxed_str()),
            tree: Box::leak(format!("{:x}", tree.finalize()).into_boxed_str()),
            ..CURSOR
        };
        assert!(scan(&dir, &CURSOR.into(), true).is_err());
        let stamp = scan(&dir, &fixture.into(), true).unwrap();
        assert_eq!(scan(&dir, &fixture.into(), false).unwrap(), stamp);
        let running = dir.join(".running");
        private_directory(&running).unwrap();
        fs::write(running.join("721"), []).unwrap();
        assert_eq!(scan(&dir, &fixture.into(), true).unwrap(), stamp);
        for identity in ["node|", "cursor-agent|Fri Oct  2 12:33:04 2026"] {
            fs::write(running.join("721"), identity).unwrap();
            assert_eq!(scan(&dir, &fixture.into(), true).unwrap(), stamp);
            assert_eq!(scan(&dir, &fixture.into(), false).unwrap(), stamp);
        }
        fs::write(running.join("721"), b"x").unwrap();
        assert_eq!(
            scan(&dir, &fixture.into(), false),
            Err(Error::CursorRuntime)
        );
        fs::remove_file(running.join("721")).unwrap();
        fs::write(dir.join("unknown.js"), b"extra").unwrap();
        assert!(scan(&dir, &fixture.into(), false).is_err());
        fs::remove_file(dir.join("unknown.js")).unwrap();
        let script = dir.join("index.js");
        fs::remove_file(&script).unwrap();
        fs::write(&script, b"changed!").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o400)).unwrap();
        assert_ne!(stamp, scan(&dir, &fixture.into(), false).unwrap());
        assert!(scan(&dir, &fixture.into(), true).is_err());
        fs::remove_file(&script).unwrap();
        symlink("node", &script).unwrap();
        assert!(scan(&dir, &fixture.into(), false).is_err());
    }

    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    #[test]
    fn cursor_fixture_accepts_only_pinned_peer_and_empty_script_marker() {
        let tmp = tempdir().unwrap();
        let dir = tmp.path().canonicalize().unwrap();
        let base = dir.join("cursor");
        private_directory(&base).unwrap();
        let peer = dir.join("peer");
        fs::write(&peer, b"inert test data").unwrap();
        let release = Release {
            layout: Layout::CursorPeer,
            ..Release::peer(CURSOR.version, crate::providers::registry::tests::PIN)
        };
        let staged = release.stage(&base, &peer).unwrap();
        let installed = staged.publish(&base, None).unwrap();
        let executable = installed.executable();
        assert!(executable.ends_with("node"));
        let script = executable.with_file_name("index.js");
        assert_eq!(script.metadata().unwrap().len(), 0);
        installed.check().unwrap();
        fs::remove_file(&script).unwrap();
        fs::write(&script, b"unexpected").unwrap();
        fs::set_permissions(&script, fs::Permissions::from_mode(0o400)).unwrap();
        assert!(installed.check().is_err());
        assert!(scan(executable.parent().unwrap(), &release.into(), true).is_err());
        fs::write(&peer, b"wrong peer").unwrap();
        assert!(release.stage(&base, &peer).is_err());
    }

    #[cfg(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(feature = "host-fixtures")
    ))]
    #[test]
    #[ignore = "Supply signed native Claude and Cursor installation paths. Imports into a temporary workspace only, no launch, account or network use."]
    fn verify_selected_native_clis_in_disposable_workspace() {
        use crate::providers::Registry;
        let tmp = tempdir().unwrap();
        let root = tmp.path().join("workspace");
        private_directory(&root).unwrap();
        for (id, selection, release, origin) in [
            (
                "claude",
                "MULTPLX_VERIFY_CLAUDE",
                CLAUDE,
                "anthropic-native",
            ),
            ("cursor", "MULTPLX_VERIFY_CURSOR", CURSOR, "cursor-agent"),
        ] {
            let selected = std::path::PathBuf::from(std::env::var_os(selection).unwrap());
            let registry = Registry::load(&root);
            registry.adopt(id, &selected).unwrap();
            let initial = registry.installation(id).unwrap();
            assert_eq!(initial.version, release.version);
            assert_eq!(initial.origin, origin);
            assert_eq!(initial.sha256, release.sha256);
            assert!(initial.path.starts_with(root.canonicalize().unwrap()));
            assert!(initial.path.ends_with(release.entry()));
            registry.adopt(id, &selected).unwrap();
            assert_eq!(registry.installation(id).as_ref(), Some(&initial));
            assert_eq!(
                Registry::load(&root).installation(id).as_ref(),
                Some(&initial)
            );
            if id == "cursor" {
                fs::remove_file(initial.path.with_file_name("index.js")).unwrap();
                assert!(registry.installation(id).is_none());
                assert!(Registry::load(&root).installation(id).is_none());
            }
        }
    }
}
