//! Installation receipts. Known packages have an offline digest. Other
//! releases must have the same vendor code signature and protocol family.
//! Never infer compatibility from a matching file length or launcher name.
use super::*;
use crate::providers::version;
use sha2::{Digest, Sha256};
use std::{collections::BTreeMap, ops::Deref, path::Component};

const CODEX_TOOLS: &str =
    "bin/codex\nbin/codex-code-mode-host\nbin/codex-exec-server\ncodex-path/rg";
const MAX_FILES: usize = 4096;
const PACKAGE_LIMIT: u64 = 2 * LIMIT;
// Complete tree digest of the first-install archive after stripping dist-package/.
pub(super) const CURSOR_INSTALL: &str = "2026.12.15-99da7c2";
const CURSOR_TREE: &str = "f4e6875cefb428aea973df471b74ed1615706fc46418101200579a66e88748df";

#[derive(PartialEq, Eq)]
pub(in crate::providers::registry) struct Package {
    template: Release,
    pub version: String,
    pub sha256: String,
    pub(super) tree: String,
    files: String,
    pub(in crate::providers::registry) external: bool,
}

impl Deref for Package {
    type Target = Release;
    fn deref(&self) -> &Release {
        &self.template
    }
}

impl From<Release> for Package {
    fn from(template: Release) -> Self {
        Self {
            template,
            version: template.version.into(),
            sha256: template.sha256.into(),
            tree: template.tree.into(),
            files: template.files().into(),
            external: false,
        }
    }
}

impl Package {
    /// Two releases can use the same executable with different
    /// JavaScript or helper tools.
    /// Compare the full tree to the durable upgrade and account records.
    pub(in crate::providers::registry) fn identity(&self) -> &str {
        if self.external {
            &self.tree
        } else {
            &self.sha256
        }
    }

    pub(super) fn files(&self) -> &str {
        &self.files
    }
    pub(super) fn package_limit(&self) -> u64 {
        if self.external {
            PACKAGE_LIMIT
        } else {
            self.template.package_limit()
        }
    }
    pub(super) fn verify_signature(&self, dir: &Path) -> Result<(), Error> {
        self.template.verify_signature(dir)?;
        if self.external && self.layout == Layout::Codex {
            super::vendor::verify_helpers(dir)?;
        }
        Ok(())
    }

    pub(super) fn confirm_version(&mut self, dir: &Path) -> Result<(), Error> {
        self.probe(&dir.join(self.entry()))
    }

    /// Check a signed executable only after authentication. No personal
    /// credentials or startup files are needed to obtain the version.
    pub(super) fn probe(&mut self, executable: &Path) -> Result<(), Error> {
        if !self.external || !matches!(self.layout, Layout::Codex | Layout::Claude) {
            return Ok(());
        }
        let scratch = tempfile::tempdir().map_err(io_error)?;
        let home = scratch.path().canonicalize().map_err(io_error)?;
        let command = self.version_command(executable, &home)?;
        #[cfg(not(test))]
        let guard = std::env::current_exe().map_err(io_error)?;
        #[cfg(test)]
        let guard = std::path::PathBuf::from(
            std::env::var_os("MULTPLX_VERIFY_GUARD").ok_or(Error::InvalidConfig)?,
        );
        let (proof, bytes) =
            crate::owner::Guard::spawn_verified_probe(&guard, command, &self.sha256)
                .and_then(|mut child| child.finish_probe(Duration::from_secs(10), || false))
                .map_err(|_| Error::Transport)?;
        if proof.code != Some(0) {
            return Err(Error::Protocol);
        }
        self.accept_version(&bytes)
    }

    fn version_command(&self, executable: &Path, home: &Path) -> Result<Command, Error> {
        let mut command = Command::new(executable);
        let provider = if self.layout == Layout::Claude {
            "claude"
        } else {
            "codex"
        };
        crate::providers::driver::environment::configure_native(&mut command, provider, home)?;
        // A version check runs before any account consent. Preserve the
        // resolved identity and networking but isolate all profile paths.
        let probe_environment: Vec<_> = command
            .get_envs()
            .filter_map(|(key, value)| {
                matches!(
                    key.to_str()?,
                    "USER"
                        | "LOGNAME"
                        | "LANG"
                        | "PATH"
                        | "NODE_EXTRA_CA_CERTS"
                        | "SSL_CERT_FILE"
                        | "SSL_CERT_DIR"
                        | "NODE_USE_SYSTEM_CA"
                        | "NODE_USE_ENV_PROXY"
                        | "HTTPS_PROXY"
                        | "HTTP_PROXY"
                        | "NO_PROXY"
                        | "ALL_PROXY"
                        | "https_proxy"
                        | "http_proxy"
                        | "no_proxy"
                        | "all_proxy"
                )
                .then_some((key.to_owned(), value?.to_owned()))
            })
            .collect();
        command
            .arg("--version")
            .env_clear()
            .envs(probe_environment)
            .current_dir(home);
        for key in ["HOME", "TMPDIR", "CLAUDE_CONFIG_DIR", "CODEX_HOME"] {
            command.env(key, home);
        }
        Ok(command)
    }

    fn accept_version(&mut self, bytes: &[u8]) -> Result<(), Error> {
        if self.layout == Layout::Codex && self.version == "unversioned" {
            let version = std::str::from_utf8(bytes)
                .ok()
                .and_then(|line| line.trim().strip_prefix("codex-cli "))
                .ok_or(Error::Protocol)?;
            ensure(version::supported("codex", version))?;
            self.version = version.into();
        } else if self.layout == Layout::Claude && self.version == "unversioned" {
            let version = std::str::from_utf8(bytes)
                .ok()
                .and_then(|line| line.trim().strip_suffix(" (Claude Code)"))
                .ok_or(Error::Protocol)?;
            if !version::supported("claude", version) {
                return Err(Error::Unsupported);
            }
            if version == CLAUDE.version {
                ensure(self.sha256 == CLAUDE.sha256 && self.tree == CLAUDE.tree)?;
                *self = CLAUDE.into();
            } else {
                self.version = version.to_owned();
            }
        } else if !agrees(self.layout, &self.version, bytes) {
            return Err(Error::Protocol);
        }
        Ok(())
    }

    pub(super) fn standalone_codex(source: &Path) -> Result<Self, Error> {
        let mut release = Self::from(CODEX[0]);
        release.files = release.entry().into();
        release.version = "unversioned".into();
        release.external = true;
        release.sha256 = digest(&mut checked_file(source)?)?;
        release.tree = tree_digest(BTreeMap::from([(
            release.entry().into(),
            release.sha256.clone(),
        )]));
        Ok(release)
    }

    pub(in crate::providers::registry) fn resolve(id: &str, source: &Path) -> Result<Self, Error> {
        let hint = Release::hint(id, source);
        if let Ok(pin) = Release::identify(id, source)
            && (pin.order == 0 || hint.as_deref().is_none_or(|v| v == pin.version))
        {
            return Ok(pin.into());
        }
        let version = hint.ok_or(Error::Unsupported)?;
        let dir = match id {
            "codex" => source.parent().and_then(Path::parent),
            _ => source.parent(),
        }
        .ok_or(Error::InvalidConfig)?;
        Self::native(id, &version, dir, Some(source), None)
    }

    pub(super) fn restore(
        id: &str,
        version: &str,
        sha: &str,
        tree: Option<&str>,
        dir: &Path,
    ) -> Result<Self, Error> {
        if let Some(tree) = tree {
            return Self::native(id, version, dir, None, Some((sha, tree)));
        }
        Release::candidates(id)
            .into_iter()
            .find(|r| r.sha256 == sha && r.version == version)
            .map(Into::into)
            .ok_or(Error::InvalidConfig)
    }

    fn native(
        id: &str,
        v: &str,
        dir: &Path,
        source: Option<&Path>,
        receipt: Option<(&str, &str)>,
    ) -> Result<Self, Error> {
        let inspect = id == "claude" && v == "unversioned" && source.is_some() && receipt.is_none();
        if !cfg!(all(target_os = "macos", target_arch = "aarch64"))
            || !(inspect || version::supported(id, v))
        {
            return Err(Error::Unsupported);
        }
        // An invalid copy of a reviewed build must fail its reviewed digest,
        // even when a launcher's byte count or package metadata changed.
        if let Some(pin) = Release::candidates(id)
            .iter()
            .find(|r| r.order > 0 && r.version == v)
        {
            // An app update may introduce an offline pin for a previously
            // verified native install. Preserve its authenticated subset.
            ensure(receipt.is_some_and(|(sha, tree)| {
                sha == pin.sha256 && (id == "codex" || tree == pin.tree)
            }))?;
        }
        let (template, files) = match id {
            "claude" => (CLAUDE, "claude".to_owned()),
            "codex" => (CODEX[0], CODEX_TOOLS.to_owned()),
            "cursor" => (CURSOR, cursor_files(dir)?),
            _ => return Err(Error::Unsupported),
        };
        let (sha256, tree) = if let Some((sha, tree)) = receipt {
            ensure(sha.len() == 64 && tree.len() == 64)?;
            (sha.to_owned(), tree.to_owned())
        } else {
            let mut hashes = BTreeMap::new();
            let mut left = PACKAGE_LIMIT;
            for name in files.lines() {
                let path = if id == "claude" {
                    source.ok_or(Error::InvalidConfig)?.to_owned()
                } else {
                    dir.join(name)
                };
                let mut file = checked_file(&path)?;
                left = left
                    .checked_sub(file.metadata().map_err(io_error)?.len())
                    .ok_or(Error::Oversize)?;
                hashes.insert(name.to_owned(), digest(&mut file)?);
            }
            let sha = hashes
                .get(template.entry())
                .ok_or(Error::InvalidConfig)?
                .clone();
            (sha, tree_digest(hashes))
        };
        if id == "cursor" {
            if v == CURSOR_INSTALL {
                ensure(tree == CURSOR_TREE)?;
            } else if receipt.is_none() {
                ensure(tree == cursor_vendor(v)?)?;
            }
        }
        Ok(Self {
            template,
            version: v.to_owned(),
            sha256,
            tree,
            files,
            external: true,
        })
    }
}

fn agrees(layout: Layout, version: &str, bytes: &[u8]) -> bool {
    let Ok(line) = std::str::from_utf8(bytes) else {
        return false;
    };
    let line = line.trim();
    match layout {
        Layout::Claude => line.strip_suffix(" (Claude Code)") == Some(version),
        Layout::Codex => line.strip_prefix("codex-cli ") == Some(version),
        _ => false,
    }
}

pub(super) fn tree_digest(files: BTreeMap<String, String>) -> String {
    let mut hash = Sha256::new();
    for (name, sha) in files {
        hash.update(format!("{name} {sha}\n"));
    }
    format!("{:x}", hash.finalize())
}

fn file_name(name: &Path) -> Result<&str, Error> {
    let name = name.to_str().ok_or(Error::InvalidConfig)?;
    ensure(
        !name.is_empty()
            && name.len() <= 1024
            && !name.chars().any(char::is_control)
            && Path::new(name)
                .components()
                .all(|part| matches!(part, Component::Normal(_))),
    )?;
    Ok(name)
}

pub(super) fn cursor_files(root: &Path) -> Result<String, Error> {
    let mut pending = vec![root.to_owned()];
    let mut files = Vec::new();
    let mut budget = MAX_FILES;
    while let Some(dir) = pending.pop() {
        ensure(dir.canonicalize().map_err(io_error)? == dir)?;
        for entry in fs::read_dir(&dir).map_err(io_error)? {
            let entry = entry.map_err(io_error)?;
            let path = entry.path();
            let name = file_name(path.strip_prefix(root).map_err(io_error)?)?;
            if name == runtime::DIRECTORY {
                runtime::check(&path)?;
                continue;
            }
            budget = budget.checked_sub(1).ok_or(Error::Oversize)?;
            let kind = entry.file_type().map_err(io_error)?;
            if kind.is_dir() {
                pending.push(path);
            } else {
                ensure(kind.is_file())?;
                files.push(name.to_owned());
            }
        }
    }
    files.sort();
    for name in [
        "node",
        "cursor-agent-worker-sea",
        "cursor-agent",
        "index.js",
    ] {
        ensure(files.iter().any(|f| f == name))?;
    }
    Ok(files.join("\n"))
}

// Node's signature does not authenticate the JavaScript it loads. For a
// previously unseen release, compare every byte to the fixed vendor origin
// once, during import. No redirects, inherited curl config, scripts or
// extraction to disk. Restarts rehash the private package against its receipt.
fn cursor_vendor(v: &str) -> Result<String, Error> {
    ensure(version::supported("cursor", v))?;
    let mut archive = tempfile::tempfile().map_err(io_error)?;
    run_with_output(
        Command::new("/usr/bin/curl")
            .args([
                "-q",
                "--silent",
                "--fail",
                "--proto",
                "=https",
                "--max-time",
                "55",
                "--max-filesize",
                "536870912",
            ])
            .arg(format!(
                "https://downloads.cursor.com/lab/{v}/darwin/arm64/agent-cli-package.tar.gz"
            ))
            .stdin(Stdio::null())
            .current_dir("/"),
        archive.try_clone().map_err(io_error)?.into(),
    )
    .map_err(|error| {
        if error == Error::Outage {
            error
        } else {
            Error::Transport
        }
    })?;
    ensure(archive.metadata().map_err(io_error)?.len() <= LIMIT)?;
    archive.rewind().map_err(io_error)?;
    archive_tree(archive)
}

fn archive_tree(reader: impl Read) -> Result<String, Error> {
    let decoded = flate2::read::GzDecoder::new(reader).take(PACKAGE_LIMIT);
    let mut archive = tar::Archive::new(decoded);
    let mut files = BTreeMap::new();
    for (n, entry) in archive.entries().map_err(io_error)?.enumerate() {
        ensure(n < MAX_FILES)?;
        let mut entry = entry.map_err(io_error)?;
        let path = entry.path().map_err(io_error)?;
        let name = path.strip_prefix("dist-package").map_err(io_error)?;
        if entry.header().entry_type().is_dir() {
            continue;
        }
        let name = file_name(name)?.to_owned();
        ensure(entry.header().entry_type().is_file() && entry.size() <= LIMIT)?;
        if name.rsplit('/').next().is_some_and(|n| n.starts_with("._")) {
            continue;
        }
        let mut hash = Sha256::new();
        ensure(io::copy(&mut entry, &mut hash).map_err(io_error)? == entry.size())?;
        ensure(
            files
                .insert(name, format!("{:x}", hash.finalize()))
                .is_none(),
        )?;
    }
    ensure(!files.is_empty() && archive.into_inner().limit() > 0)?;
    Ok(tree_digest(files))
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::symlink;

    fn archive(files: &[(&str, tar::EntryType)]) -> Vec<u8> {
        let compressed = flate2::write::GzEncoder::new(Vec::new(), flate2::Compression::fast());
        let mut archive = tar::Builder::new(compressed);
        for &(path, kind) in files {
            let mut header = tar::Header::new_gnu();
            header.set_entry_type(kind);
            header.set_size(4);
            archive
                .append_data(&mut header, path, &b"test"[..])
                .unwrap();
        }
        archive.into_inner().unwrap().finish().unwrap()
    }

    #[test]
    fn version_command_preserves_identity_but_isolates_profile_and_working_directory() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let source = home.join("inert");
        for release in [CODEX[0], CLAUDE] {
            let command = Package::from(release)
                .version_command(&source, &home)
                .unwrap();
            assert_eq!(command.get_program(), source.as_os_str());
            assert_eq!(command.get_current_dir(), Some(home.as_path()));
            assert_eq!(command.get_args().collect::<Vec<_>>(), ["--version"]);
            let vars: BTreeMap<_, _> = command
                .get_envs()
                .map(|(k, v)| (k.to_str().unwrap(), v.unwrap()))
                .collect();
            for key in ["HOME", "TMPDIR", "CODEX_HOME", "CLAUDE_CONFIG_DIR"] {
                assert_eq!(vars[key], home.as_os_str());
            }
            assert_eq!(vars["USER"], vars["LOGNAME"]);
            assert!(!vars["USER"].is_empty() && !vars["PATH"].is_empty());
            for key in [
                "OPENAI_API_KEY",
                "ANTHROPIC_API_KEY",
                "AWS_PROFILE",
                "AWS_SHARED_CREDENTIALS_FILE",
                "XDG_CONFIG_HOME",
            ] {
                assert!(!vars.contains_key(key));
            }
        }
        assert!(!source.exists());
    }

    #[test]
    fn standalone_version_answers_require_the_expected_product_and_a_supported_release() {
        let temp = tempfile::tempdir().unwrap();
        let source = temp.path().canonicalize().unwrap().join("codex");
        fs::write(&source, b"inert").unwrap();
        let mut codex = Package::standalone_codex(&source).unwrap();
        for response in [
            "codex-cli 0.173.99",
            "wrong 1.0.0",
            "codex-cli 1.2.3\nextra",
        ] {
            assert!(codex.accept_version(response.as_bytes()).is_err());
            assert_eq!(codex.version, "unversioned");
        }
        codex
            .accept_version(b"codex-cli 0.179.0-alpha.5.1\n")
            .unwrap();
        assert_eq!(codex.version, "0.179.0-alpha.5.1");
        assert_eq!(
            codex.accept_version(b"codex-cli 0.180.0"),
            Err(Error::Protocol)
        );
        let mut claude = Package::from(CLAUDE);
        claude.version = "unversioned".into();
        claude.external = true;
        assert_eq!(
            claude.accept_version(b"2.1.331 (Claude Code)"),
            Err(Error::Unsupported)
        );
        claude.sha256 = "0".repeat(64);
        assert_eq!(
            claude.accept_version(b"2.1.332 (Claude Code)"),
            Err(Error::InvalidConfig)
        );
        assert_eq!(claude.version, "unversioned");
        claude.sha256 = CLAUDE.sha256.into();
        claude.accept_version(b"2.1.332 (Claude Code)").unwrap();
        assert!(!claude.external);
        claude.version = "unversioned".into();
        claude.external = true;
        claude.accept_version(b"20.7.4 (Claude Code)").unwrap();
        assert_eq!(claude.version, "20.7.4");
        assert!(claude.external);
    }

    #[test]
    fn executable_must_confirm_product_and_exact_release() {
        for (product, v, text) in [
            (Layout::Claude, "2.1.352", "2.1.352 (Claude Code)\n"),
            (Layout::Codex, "0.179.0", "codex-cli 0.179.0\n"),
        ] {
            assert!(agrees(product, v, text.as_bytes()));
            assert!(!agrees(product, "9.9.9", text.as_bytes()));
            assert!(!agrees(product, v, format!("other {v}").as_bytes()));
            assert!(!agrees(product, v, format!("{text}more").as_bytes()));
            assert!(!agrees(product, v, &[0xff]));
        }
    }

    #[test]
    fn identical_node_does_not_reauthorize_a_changed_script_or_receipt() {
        let mut package = Package::from(CURSOR);
        let node = package.sha256.clone();
        assert_eq!(package.identity(), node);
        package.external = true;
        let prior = package.identity().to_owned();
        assert_eq!(prior, CURSOR.tree);
        package.tree = format!("{:x}", Sha256::digest(b"different scripts"));
        assert_ne!(package.identity(), prior);
        assert_eq!(package.sha256, node);
        let config = crate::providers::Config {
            executable_sha256: Some(node.clone()),
            sha256: package.identity().into(),
            ..Default::default()
        };
        assert_eq!(config.launch_sha256(), node);
        assert_ne!(config.sha256, node);
    }

    #[cfg(all(target_os = "macos", target_arch = "aarch64"))]
    #[test]
    fn earlier_verified_codex_subset_survives_a_new_offline_pin() {
        let pin = CODEX[2];
        let subset = "a".repeat(64);
        let dir = tempfile::tempdir().unwrap();
        let retained =
            Package::restore("codex", pin.version, pin.sha256, Some(&subset), dir.path()).unwrap();
        assert_eq!(retained.identity(), subset);
        assert_eq!(retained.files(), CODEX_TOOLS);
        assert!(
            Package::restore(
                "codex",
                pin.version,
                CODEX[0].sha256,
                Some(&subset),
                dir.path()
            )
            .is_err()
        );
    }

    #[test]
    fn vendor_comparison_covers_scripts_and_rejects_ambiguous_archive_entries() {
        use tar::EntryType::{Regular, Symlink};
        let script = ("dist-package/index.js", Regular);
        let node = ("dist-package/node", Regular);
        let apple = ("dist-package/._index.js", Regular);
        let hash = archive_tree(archive(&[node, script, apple]).as_slice()).unwrap();
        let expected = format!("{:x}", Sha256::digest(b"test"));
        assert_eq!(
            hash,
            tree_digest(BTreeMap::from([
                ("index.js".into(), expected.clone()),
                ("node".into(), expected)
            ]))
        );
        assert_ne!(hash, archive_tree(archive(&[node]).as_slice()).unwrap());
        for files in [
            vec![script, script],
            vec![("dist-package/node", Symlink)],
            vec![("outside", Regular)],
            vec![],
        ] {
            assert!(archive_tree(archive(&files).as_slice()).is_err());
        }
        assert!(archive_tree(&b"bad"[..]).is_err());
        assert!(cursor_vendor("../../invalid").is_err());
        for f in ["../script", "/root", "script\nnode", ""] {
            assert!(file_name(Path::new(f)).is_err());
        }
    }

    #[test]
    fn passive_layout_hints_do_not_trust_scripts_redirects_or_an_oversized_manifest() {
        let tmp = tempfile::tempdir().unwrap();
        let root = tmp.path().canonicalize().unwrap();
        for (id, v, entry) in [
            ("claude", "2.1.352", "claude"),
            ("cursor", "2026.12.15-99da7c2", "cursor-agent"),
            ("codex", "1.2.3-beta.2", "bin/codex"),
        ] {
            let dir = root.join(v);
            let source = dir.join(entry);
            fs::create_dir_all(source.parent().unwrap()).unwrap();
            let write = |p: &Path| {
                fs::write(p, b"inert").unwrap();
                fs::set_permissions(p, fs::Permissions::from_mode(0o700)).unwrap();
            };
            write(&source);
            if id == "cursor" {
                assert!(Release::hint(id, &source).is_none());
                for name in ["node", "cursor-agent-worker-sea", "index.js"] {
                    write(&dir.join(name));
                }
                assert!(cursor_files(&dir).unwrap().contains("index.js"));
                symlink("index.js", dir.join("alias")).unwrap();
                assert!(cursor_files(&dir).is_err());
                fs::remove_file(dir.join("alias")).unwrap();
            }
            if id == "codex" {
                let p = dir.join("codex-package.json");
                fs::write(&p, vec![b' '; 4097]).unwrap();
                assert!(Release::hint(id, &source).is_none());
                let mut manifest = serde_json::json!({"layoutVersion":1,"target":"aarch64-apple-darwin","variant":"codex","entrypoint":"other","version":v});
                fs::write(&p, manifest.to_string()).unwrap();
                assert!(Release::hint(id, &source).is_none());
                manifest["entrypoint"] = "bin/codex".into();
                fs::write(p, manifest.to_string()).unwrap();
            }
            assert_eq!(Release::hint(id, &source).as_deref(), Some(v));
            let link = dir.join("alias");
            symlink(&source, &link).unwrap();
            assert!(Release::hint(id, &link).is_none());
            if cfg!(all(target_os = "macos", target_arch = "aarch64")) && id != "codex" {
                // Shape alone grants no launch authority, including the exact
                // reported version with a replacement executable or JS.
                if let Ok(package) = Package::resolve(id, &source) {
                    assert!(package.stage(&root, &source).is_err());
                }
            }
        }
    }

    #[cfg(all(
        target_os = "macos",
        target_arch = "aarch64",
        not(feature = "host-fixtures")
    ))]
    #[test]
    #[ignore = "Requires signed public downloads, disposable directories and a built host guard. Only --version, no login."]
    fn verify_installers_and_private_receipts() {
        use crate::providers::Registry;
        let archive =
            File::open(std::env::var_os("MULTPLX_VERIFY_CURSOR_ARCHIVE").unwrap()).unwrap();
        assert_eq!(archive_tree(archive).unwrap(), CURSOR_TREE);
        for (id, v, key) in [
            ("codex", "0.179.0", "MULTPLX_VERIFY_CODEX_ARCHIVE"),
            ("cursor", CURSOR_INSTALL, "MULTPLX_VERIFY_CURSOR"),
            ("claude", "2.1.352", "MULTPLX_VERIFY_CLAUDE"),
        ] {
            let temp = tempfile::tempdir().unwrap();
            let root = temp.path().join("workspace");
            private_directory(&root).unwrap();
            let registry = Registry::load(&root);
            let path = std::path::PathBuf::from(std::env::var_os(key).unwrap());
            registry.adopt(id, &path).unwrap();
            let installed = registry.installation(id).unwrap();
            assert_eq!(installed.version, v);
            assert_eq!(
                Registry::load(&root).installation(id).as_ref(),
                Some(&installed)
            );
            if id == "claude" {
                let direct = temp.path().join("bin/claude");
                fs::create_dir(direct.parent().unwrap()).unwrap();
                fs::copy(&path, &direct).unwrap();
                registry.adopt(id, &direct).unwrap();
                assert_eq!(registry.installation(id).as_ref(), Some(&installed));
                let wrong = temp.path().join("2.1.999/claude");
                fs::create_dir(wrong.parent().unwrap()).unwrap();
                fs::copy(&path, &wrong).unwrap();
                assert_eq!(registry.adopt(id, &wrong), Err(Error::Protocol));
                assert_eq!(registry.installation(id).as_ref(), Some(&installed));
            }
            fs::remove_file(&installed.path).unwrap();
            assert!(registry.installation(id).is_none());
            assert!(Registry::load(&root).installation(id).is_none());
        }
    }
}
