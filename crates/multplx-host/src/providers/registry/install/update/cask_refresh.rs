//! Homebrew's global auto-update includes unrelated taps and can fall back
//! to stale data. Give this one click a new API cache and keep it alive
//! through the named upgrade. Homebrew verifies the JWS itself.
use super::*;
use std::os::unix::fs::PermissionsExt;

fn fresh_index(cache: &Path) -> bool {
    let valid = |path: &Path| {
        trusted(path)
            && path
                .metadata()
                .is_ok_and(|m| (1..=128 * 1024 * 1024).contains(&m.len()))
    };
    let api = cache.join("api");
    if valid(&api.join("cask.jws.json")) {
        return true;
    }
    std::fs::read_dir(api.join("internal")).is_ok_and(|entries| {
        entries.take(64).flatten().any(|entry| {
            entry
                .file_name()
                .to_str()
                .is_some_and(|s| s.starts_with("packages.") && s.ends_with(".jws.json"))
                && valid(&entry.path())
        })
    })
}

fn available(path: &Path, provider: &str, name: &str) -> Option<String> {
    let bytes = read_bounded(path, 256 * 1024)?;
    let json: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let [item] = json["casks"].as_array()?.as_slice() else {
        return None;
    };
    let version = item["version"].as_str()?;
    (item["token"] == name
        && item["tap"] == "homebrew/cask"
        && crate::providers::version::supported(provider, version))
    .then(|| version.to_owned())
}

fn newer(provider: &str, latest: &str, installed: &str) -> Result<bool, Error> {
    if latest == installed {
        return Ok(false);
    }
    if crate::providers::version::compare(provider, latest, installed).is_gt() {
        Ok(true)
    } else {
        Err(Error::Uncertain)
    }
}

impl Plan {
    pub(super) fn upgrade_cask(
        &self,
        provider: &str,
        home: &Path,
        prefix: &Path,
        mut upgrade: Command,
        still_selected: impl FnOnce() -> bool,
    ) -> Result<(), Error> {
        let Owner::Homebrew(name) = self.owner else {
            return Err(Error::Unsupported);
        };
        let scratch = tempfile::tempdir().map_err(|_| Error::Transport)?;
        let cache = scratch
            .path()
            .canonicalize()
            .map_err(|_| Error::Transport)?;
        std::fs::set_permissions(&cache, std::fs::Permissions::from_mode(0o700))
            .map_err(|_| Error::Transport)?;
        let output = cache.join("cask-info.json");
        let out = std::fs::File::create_new(&output).map_err(|_| Error::Transport)?;
        let mut info = package_command(&self.executable, provider, home)?;
        for command in [&mut info, &mut upgrade] {
            command
                .env("HOMEBREW_CACHE", &cache)
                .env("HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK", "1")
                .env("HOMEBREW_NO_ANALYTICS", "1");
        }
        info.args(["info", "--json=v2", "--cask", name]).stdout(out);
        run(&mut info, Duration::from_secs(60))?;
        if !fresh_index(&cache) {
            return Err(Error::Transport);
        }
        let latest = available(&output, provider, name).ok_or(Error::Transport)?;
        if !still_selected() {
            return Err(Error::Stale);
        }
        if !newer(provider, &latest, &self.version)? {
            return Ok(());
        }
        run(&mut upgrade, Duration::from_secs(540))?;
        // A pinned cask can exit successfully without changing anything.
        // Refuse that ambiguous result. Subsequent provider recovery still
        // authenticates the new binary and checks every saved session.
        cask_owner(&prefix.join("Caskroom").join(name), &latest).ok_or(Error::Uncertain)
    }
}

#[test]
fn ambiguous_cursor_or_semver_build_cannot_trigger_replacement() {
    assert_eq!(
        newer("cursor", "2026.12.23-1111111", "2026.12.23-abcdef0"),
        Err(Error::Uncertain)
    );
    assert_eq!(
        newer("codex", "0.180.0+1", "0.180.0"),
        Err(Error::Uncertain)
    );
    assert_eq!(newer("codex", "0.180.1", "0.180.0"), Ok(true));
}
