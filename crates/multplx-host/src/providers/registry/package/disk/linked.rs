//! Native registrations retain the user's alias and its current verified
//! target. The receipt contains no credentials or provider configuration.
use super::super::{Layout, Release, discovery::resolve_alias, native, vendor};
use super::*;
mod automatic;
use crate::upgrade::Installation;

#[derive(Clone, Debug, Deserialize, Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub(super) struct Link {
    alias: PathBuf,
    source: PathBuf,
    standalone: bool,
}

// Keep package failures distinct from an invalid account profile. Preserve
// more specific failures (runtime state, redirected aliases, network, etc.).
fn package_error(id: &str, error: Error) -> Error {
    if id == "cursor" && error == Error::InvalidConfig {
        Error::CursorPackage
    } else {
        error
    }
}

impl Link {
    fn id(&self, release: &Package) -> &'static str {
        match release.layout {
            Layout::Claude => "claude",
            Layout::Cursor => "cursor",
            _ => "codex",
        }
    }

    pub(super) fn executable(&self, release: &Package) -> PathBuf {
        if release.layout == Layout::Cursor {
            self.source.with_file_name("node")
        } else {
            self.source.clone()
        }
    }

    fn directory(&self, id: &str) -> Result<&Path, Error> {
        let parent = self.source.parent().ok_or(Error::InvalidConfig)?;
        if id == "codex" && !self.standalone {
            parent.parent().ok_or(Error::InvalidConfig)
        } else {
            Ok(parent)
        }
    }

    fn signatures(&self, release: &Package) -> Result<(), Error> {
        let parent = self.source.parent().ok_or(Error::InvalidConfig)?;
        let name = self
            .source
            .file_name()
            .and_then(|s| s.to_str())
            .ok_or(Error::InvalidConfig)?;
        match release.layout {
            Layout::Claude => {
                vendor::verify(parent, name, "com.anthropic.claude-code", "Q6L2SF6YDW")
            }
            Layout::Codex if self.standalone => vendor::verify(parent, name, "codex", "2DC432GLL2"),
            _ => release.verify_signature(self.directory(self.id(release))?),
        }
    }

    // Recheck the alias as well as the target. A Homebrew update may
    // keep the previous keg untouched while redirecting its public link.
    fn check_alias(&self, id: &str) -> Result<(), Error> {
        ensure(resolve_alias(id, &self.alias).as_ref() == Some(&self.source)).map_err(|error| {
            if id == "cursor" {
                Error::CursorAlias
            } else {
                error
            }
        })
    }

    pub(super) fn check(&self, release: &Package, expected: [u8; 32]) -> Result<(), Error> {
        ensure(self.scan(release, false)? == expected)
            .map_err(|error| package_error(self.id(release), error))
    }

    fn scan(&self, release: &Package, hash: bool) -> Result<[u8; 32], Error> {
        self.scan_files(release, hash)
            .map_err(|error| package_error(self.id(release), error))
    }

    fn scan_files(&self, release: &Package, hash: bool) -> Result<[u8; 32], Error> {
        let id = self.id(release);
        self.check_alias(id)?;
        let directory = self.directory(id)?;
        if release.layout == Layout::Cursor {
            ensure(native::cursor_files(directory)? == release.files().trim_end())?;
        }
        let mut snapshot = Sha256::new();
        let mut tree = Sha256::new();
        let mut budget = release.package_limit();
        for name in release.files().lines() {
            let path = if name == release.entry() {
                self.executable(release)
            } else {
                directory.join(name)
            };
            let meta = path.symlink_metadata().map_err(io_error)?;
            ensure(
                meta.is_file()
                    && meta.mode() & 0o6002 == 0
                    && (meta.uid() == rustix::process::geteuid().as_raw() || meta.uid() == 0)
                    && (name != release.entry() || meta.mode() & 0o111 != 0),
            )?;
            budget = budget.checked_sub(meta.len()).ok_or(Error::Oversize)?;
            let before = stamp(&meta);
            if hash {
                let mut file = checked_file(&path)?;
                let sha = digest(&mut file)?;
                ensure(stamp(&file.metadata().map_err(io_error)?) == before)?;
                if name == release.entry() {
                    ensure(sha == release.sha256)?;
                }
                tree.update(format!("{name} {sha}\n"));
            }
            for component in before {
                snapshot.update(component.to_le_bytes());
            }
        }
        if hash && !release.tree.is_empty() {
            ensure(format!("{:x}", tree.finalize()) == release.tree)?;
        }
        Ok(snapshot.finalize().into())
    }

    fn authenticate(&self, package: &Package) -> Result<[u8; 32], Error> {
        let stamp = self.scan(package, true)?;
        self.signatures(package)
            .map_err(|error| package_error(self.id(package), error))?;
        self.check(package, stamp)?;
        Ok(stamp)
    }
}

impl Installed {
    pub(in crate::providers::registry) fn direct(&self) -> bool {
        self.pointer.current.link.is_some()
    }

    pub(in crate::providers::registry) fn linked_codex_package(&self) -> bool {
        self.pointer
            .current
            .link
            .as_ref()
            .is_some_and(|link| !link.standalone && link.id(&self.release) == "codex")
    }

    pub(in crate::providers::registry) fn alias(&self) -> PathBuf {
        self.pointer
            .current
            .link
            .as_ref()
            .map_or_else(|| self.executable(), |l| l.alias.clone())
    }

    pub(super) fn inspect(base: &Path, id: &str, pointer: Pointer) -> Result<Self, Error> {
        let s = &pointer.current;
        let link = s.link.as_ref().ok_or(Error::InvalidConfig)?;
        ensure(
            s.directory == "native"
                && !link.source.starts_with(base)
                && crate::providers::version::supported(id, &s.version),
        )?;
        link.check_alias(id)?;
        let release = if link.standalone {
            ensure(
                id == "codex" && Release::hint(id, &link.source).as_deref() == Some("unversioned"),
            )?;
            let mut package = Package::standalone_codex(&link.source)?;
            ensure(package.sha256 == s.sha256 && s.tree.as_deref() == Some(&package.tree))?;
            package.version.clone_from(&s.version);
            package
        } else {
            Package::restore(
                id,
                &s.version,
                &s.sha256,
                s.tree.as_deref(),
                link.directory(id)?,
            )
            .map_err(|error| package_error(id, error))?
        };
        ensure(link.id(&release) == id && (cfg!(test) || release.order != 0))?;
        let stamp = link.authenticate(&release)?;
        Ok(Self {
            base: base.into(),
            pointer,
            release: release.into(),
            stamp,
        })
    }

    pub(in crate::providers::registry) fn register(
        base: &Path,
        id: &str,
        alias: &Path,
        expected: Option<(&Path, &str)>,
        allow_replacement: bool,
        allow_downgrade: bool,
    ) -> Result<Self, Error> {
        Self::register_checked(
            base,
            id,
            alias,
            expected,
            allow_replacement,
            allow_downgrade,
            None,
        )
    }

    pub(in crate::providers::registry) fn successor(
        id: &str,
        prior: &Installation,
        next: &Installation,
    ) -> bool {
        automatic::successor(id, prior, next)
    }

    pub(in crate::providers::registry) fn follow(
        base: &Path,
        id: &str,
        prior: &Installation,
    ) -> Result<Self, Error> {
        let mut alias = prior.path.clone();
        if resolve_alias(id, &alias).is_none() {
            // A removed, version-specific path may move within one installer.
            // Do not follow a broken, shadowed or unreadable launcher.
            if alias.try_exists().map_err(io_error)? || alias.symlink_metadata().is_ok() {
                return Err(Error::Stale);
            }
            alias = crate::providers::registry::detect(id)
                .only_alias(|source| automatic::candidate(id, prior, source).is_ok())
                .ok_or(Error::Stale)?;
        }
        Self::register_checked(base, id, &alias, None, true, false, Some(prior))
    }

    fn register_checked(
        base: &Path,
        id: &str,
        alias: &Path,
        expected: Option<(&Path, &str)>,
        allow_replacement: bool,
        allow_downgrade: bool,
        prior: Option<&Installation>,
    ) -> Result<Self, Error> {
        private(base)?;
        let read = || match base.join("current.json").symlink_metadata() {
            Err(e) if e.kind() == io::ErrorKind::NotFound => Ok(None),
            _ => Pointer::read(base).map(Some),
        };
        let previous = read()?;
        let source = resolve_alias(id, alias).ok_or(Error::Unsupported)?;
        if let Some(prior) = prior {
            automatic::validate_prior(id, prior, &previous.as_ref().ok_or(Error::Stale)?.current)?;
            let resolved = if id == "cursor" {
                source.with_file_name("node")
            } else {
                source.clone()
            };
            automatic::candidate(id, prior, &resolved)?;
        }
        ensure(!source.starts_with(base.ancestors().nth(2).ok_or(Error::InvalidConfig)?))?;
        let hint = Release::hint(id, &source).ok_or(Error::Unsupported)?;
        if expected.is_some_and(|(selected, v)| selected != source || v != hint) {
            return Err(Error::Stale);
        }
        let standalone = id == "codex" && hint == "unversioned";
        let link = Link {
            alias: alias.into(),
            source,
            standalone,
        };
        let mut package = if standalone {
            Package::standalone_codex(&link.source)?
        } else if id == "cursor" && prior.is_some() {
            let old = &previous.as_ref().ok_or(Error::Stale)?.current;
            automatic::cursor_release(&old.version, &hint)?;
            if old.version == hint {
                // Rehash the complete local package against its retained
                // receipt rather than downloading the same archive again.
                Package::restore(
                    id,
                    &hint,
                    &old.sha256,
                    old.tree.as_deref(),
                    link.directory(id)?,
                )?
            } else {
                Package::resolve(id, &link.source).map_err(|error| package_error(id, error))?
            }
        } else {
            Package::resolve(id, &link.source).map_err(|error| package_error(id, error))?
        };
        ensure(cfg!(test) || package.order != 0)?;
        let stamp = link.authenticate(&package)?;
        package.probe(&link.source)?;
        ensure(crate::providers::version::supported(id, &package.version))?;
        if let Some(prior) = prior {
            automatic::version_allowed(id, prior, &package)?;
        }
        if let Some(old) = &previous {
            if !allow_downgrade
                && crate::providers::version::compare(id, &old.current.version, &package.version)
                    .is_gt()
            {
                return Err(Error::Policy);
            }
            if !allow_replacement
                && (old.current.sha256 != package.sha256
                    || old.current.tree.as_deref()
                        != package.external.then_some(package.tree.as_str()))
            {
                return Err(Error::Resume);
            }
        }
        link.check(&package, stamp)?;
        let current = Selection {
            directory: "native".into(),
            version: package.version.clone(),
            sha256: package.sha256.clone(),
            tree: package.external.then(|| package.tree.clone()),
            link: Some(link),
            package: [0; 2],
            profile: [0; 2],
        };
        if expected.is_some_and(|(path, version)| {
            crate::providers::registry::detect(id)
                .alias(path, version)
                .as_deref()
                != Some(alias)
        }) {
            return Err(Error::Stale);
        }
        ensure(read()? == previous)?;
        let pointer = if let Some(prior) = previous.as_ref().filter(|p| p.current == current) {
            prior.clone()
        } else {
            let p = Pointer {
                current,
                previous: previous.map(|p| p.current),
            };
            p.publish(base)?;
            p
        };
        Ok(Self {
            base: base.into(),
            pointer,
            release: package.into(),
            stamp,
        })
    }
}

#[cfg(test)]
mod tests;
