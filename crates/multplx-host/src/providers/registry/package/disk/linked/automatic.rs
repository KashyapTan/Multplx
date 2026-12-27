//! Follow a previously selected installation only. Candidate ordering in
//! Connect is never a substitute for the user's original installer choice.
use super::*;
use crate::{providers::version, upgrade::Installation};

fn family<'a>(id: &str, source: &'a Path) -> Option<&'a Path> {
    let parent = source.parent()?;
    let root = match id {
        "codex" if source.ends_with("bin/codex") => parent.parent()?.parent()?,
        "codex" => parent.parent()?,
        "claude" if parent.ends_with(".local/share/claude/versions") => parent,
        "claude" => parent.parent()?,
        "cursor" if parent.ends_with("dist-package") => parent.parent()?.parent()?,
        "cursor" => parent.parent()?,
        _ => return None,
    };
    if id == "codex"
        && root.ends_with(".codex/packages/standalone/releases")
        && source.ends_with("bin/codex")
    {
        let v = parent
            .parent()?
            .file_name()?
            .to_str()?
            .strip_suffix("-aarch64-apple-darwin")?;
        return version::supported(id, v).then_some(root);
    }
    let roots: &[&str] = match id {
        "codex" => &["Caskroom/codex"],
        "claude" => &[
            "Caskroom/claude-code",
            "Caskroom/claude-code@latest",
            ".local/share/claude/versions",
        ],
        "cursor" => &[
            "Caskroom/cursor-cli",
            "Caskroom/cursor-agent",
            ".local/share/cursor-agent/versions",
        ],
        _ => return None,
    };
    roots
        .iter()
        .any(|suffix| root.ends_with(suffix))
        .then_some(root)
}

fn related(id: &str, prior: &Installation, resolved: &Path) -> bool {
    prior.resolved == resolved
        || family(id, &prior.resolved).is_some_and(|root| family(id, resolved) == Some(root))
}

pub(in crate::providers::registry) fn successor(
    id: &str,
    prior: &Installation,
    next: &Installation,
) -> bool {
    prior.origin == next.origin
        && prior.protocol == next.protocol
        && (related(id, prior, &next.resolved)
            || cfg!(all(feature = "host-fixtures", debug_assertions))
                && prior.origin == "controlled-peer")
        && allowed_version(id, prior, &next.version, &next.sha256)
}

fn allowed_version(id: &str, prior: &Installation, next: &str, digest: &str) -> bool {
    version::supported(id, next)
        && (version::compare(id, &prior.version, next).is_lt()
            || (prior.version == next && digest == prior.sha256))
}

pub(super) fn validate_prior(id: &str, prior: &Installation, old: &Selection) -> Result<(), Error> {
    let link = old.link.as_ref().ok_or(Error::Stale)?;
    let executable = if id == "cursor" {
        link.source.with_file_name("node")
    } else {
        link.source.clone()
    };
    ensure(
        old.directory == "native"
            && link.alias == prior.path
            && executable == prior.resolved
            && old.version == prior.version
            && old.tree.as_ref().unwrap_or(&old.sha256) == &prior.sha256,
    )
}

// Unseen Cursor packages require an official archive comparison. Do not
// put arbitrary directory names on the wire or fetch an old release.
pub(super) fn cursor_release(prior: &str, candidate: &str) -> Result<(), Error> {
    if prior == candidate {
        return Ok(());
    }
    let valid = version::supported("cursor", candidate)
        && version::compare("cursor", prior, candidate).is_lt()
        && candidate.split_once('-').is_some_and(|(_, hash)| {
            hash.len() == 7
                && hash
                    .bytes()
                    .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
        });
    if valid {
        Ok(())
    } else {
        Err(Error::CursorPackage)
    }
}

pub(super) fn candidate(id: &str, prior: &Installation, path: &Path) -> Result<(), Error> {
    ensure(related(id, prior, path))
}

pub(super) fn version_allowed(
    id: &str,
    prior: &Installation,
    package: &Package,
) -> Result<(), Error> {
    if allowed_version(id, prior, &package.version, package.identity()) {
        Ok(())
    } else {
        Err(Error::Policy)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::registry::{identity, tests::linked_package};
    use std::os::unix::fs::symlink;

    #[test]
    fn automatic_cursor_comparison_checks_the_release_before_any_download() {
        let prior = "2026.12.15-99da7c2";
        for held in [
            "2026.12.15-045d656",
            "2026.10.01-e373342",
            "2026.12.21-private-group",
            "2026.12.21-abcdef0/next",
            "2026.12.21-ABCDEF0",
            "2026.12.45-aaaaaaa",
        ] {
            assert!(cursor_release(prior, held).is_err());
        }
        assert!(cursor_release(prior, prior).is_ok());
        assert!(cursor_release(prior, "2026.12.23-045d656").is_ok());
    }

    #[test]
    fn automatic_only_follows_the_original_installer_and_forward_versions() {
        for (id, path, old, next) in [
            (
                "codex",
                "/opt/homebrew/Caskroom/codex/V/bin/codex",
                "0.174.0",
                "0.180.0",
            ),
            (
                "codex",
                "/home/u/.codex/packages/standalone/releases/V-aarch64-apple-darwin/bin/codex",
                "0.180.0",
                "0.181.0",
            ),
            (
                "claude",
                "/opt/homebrew/Caskroom/claude-code/V/claude",
                "2.1.332",
                "2.1.352",
            ),
            (
                "claude",
                "/opt/homebrew/Caskroom/claude-code@latest/V/claude",
                "2.1.332",
                "2.1.352",
            ),
            (
                "claude",
                "/home/u/.local/share/claude/versions/V",
                "2.1.332",
                "2.1.352",
            ),
            (
                "cursor",
                "/home/u/.local/share/cursor-agent/versions/V/node",
                "2026.12.13-aaa",
                "2026.12.21-bbb",
            ),
            (
                "cursor",
                "/opt/homebrew/Caskroom/cursor-cli/V/dist-package/node",
                "2026.12.13-aaa",
                "2026.12.21-bbb",
            ),
        ] {
            let installation = |version: &str| Installation {
                path: format!("/bin/{id}").into(),
                resolved: path.replace('V', version).into(),
                version: version.into(),
                origin: id.into(),
                protocol: "native".into(),
                sha256: version.into(),
            };
            let prior = installation(old);
            let current = installation(next);
            assert!(successor(id, &prior, &current));
            assert!(!successor(id, &current, &prior));
            if path.contains("claude-code@latest") {
                let mut switched = current.clone();
                switched.resolved = path.replace('V', next).replace("@latest", "").into();
                assert!(!successor(id, &prior, &switched));
            }
            let mut changed = prior.clone();
            changed.sha256 = "repacked".into();
            assert!(!successor(id, &prior, &changed));
            for i in 0..3 {
                let mut moved = current.clone();
                match i {
                    0 => {
                        moved.resolved = format!("/elsewhere{}", current.resolved.display()).into()
                    }
                    1 => moved.origin = "another".into(),
                    _ => moved.protocol = "another".into(),
                }
                assert!(!successor(id, &prior, &moved));
            }
        }
    }

    #[test]
    fn automatic_matches_the_persisted_alias_and_retains_invalid_receipts() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let base = home.join("workspace/artifacts/providers/codex");
        private_directory(&base).unwrap();
        let file = linked_package(&home.join("Caskroom/codex/0.174.0"));
        let alias = home.join("codex");
        symlink(&file, &alias).unwrap();
        let active = Installed::register(&base, "codex", &alias, None, true, false).unwrap();
        let prior = identity("codex", &active);
        let receipt = || fs::read(base.join("current.json")).unwrap();
        let original = receipt();
        let mut stale = prior.clone();
        stale.sha256 = "0".repeat(64);
        assert!(Installed::follow(&base, "codex", &stale).is_err());
        fs::remove_file(&alias).unwrap();
        symlink(linked_package(&home.join("different")), &alias).unwrap();
        assert!(Installed::follow(&base, "codex", &prior).is_err());
        assert_eq!(receipt(), original);
        fs::remove_file(&alias).unwrap();
        symlink(&file, &alias).unwrap();
        let restored = Installed::follow(&base, "codex", &prior).unwrap();
        assert_eq!(identity("codex", &restored), prior);
        assert_eq!(receipt(), original);
    }
}
