//! The OpenAI installer places one signed package inside the default profile.
//! Its stable launcher and current release must still select the pinned bytes.
use super::Config;
use crate::providers::registry::{Release, identity};
use crate::upgrade::Installation;
use std::{fs, os::unix::fs::MetadataExt, path::Path};

// Structural checks shared with the updater. They confer no trust on a file.
pub(in crate::providers::registry) fn selected(installed: &Installation, home: &Path) -> bool {
    let root = home.join(".codex/packages/standalone");
    let current = root.join("current");
    let dir = root
        .join("releases")
        .join(format!("{}-aarch64-apple-darwin", installed.version));
    let entry = dir.join("bin/codex");
    let alias = home.join(".local/bin/codex");
    let uid = rustix::process::geteuid().as_raw();
    let owned = |path: &Path| path.symlink_metadata().is_ok_and(|m| m.uid() == uid);
    home.is_absolute()
        && installed.path == alias
        && installed.resolved == entry
        && owned(&alias)
        && owned(&current)
        && fs::read_link(&alias).is_ok_and(|link| link == current.join("bin/codex"))
        && fs::read_link(&current).is_ok_and(|link| link == dir)
        && alias.canonicalize().is_ok_and(|path| path == entry)
        && [&entry, &alias].into_iter().all(|path| {
            path.ancestors()
                .skip(1)
                .take_while(|p| p.starts_with(home))
                .all(|p| {
                    p.symlink_metadata()
                        .is_ok_and(|m| m.is_dir() && m.uid() == uid && m.mode() & 0o022 == 0)
                })
        })
        && entry.symlink_metadata().is_ok_and(|m| {
            m.is_file()
                && m.uid() == uid
                && m.nlink() == 1
                && m.mode() & 0o6022 == 0
                && m.mode() & 0o100 != 0
        })
        && Release::hint("codex", &entry).as_ref() == Some(&installed.version)
}

pub(super) fn permitted(config: &Config, profile: &Path) -> bool {
    let (Some(home), Some(pin)) = (&config.native_home, &config.installation_pin) else {
        return false;
    };
    // Only the registry can issue a launch pin after package authentication.
    // This excludes a loose executable even if a manifest is later added.
    config.provider == "codex"
        && profile == home.join(".codex")
        && pin.0.linked_codex_package()
        && pin.verify(config).is_ok()
        && selected(&identity("codex", &pin.0), home)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::registry::{
        Error, Installed, LaunchPin, Registry, location, private_directory,
        profile::binding,
        tests::{SUCCESSOR, linked_package},
    };
    use std::{
        os::unix::fs::{PermissionsExt, symlink},
        sync::Arc,
    };

    fn config(home: &Path, installed: Installed) -> Config {
        Config {
            provider: "codex".into(),
            home: installed.profile(),
            executable: installed.executable(),
            sha256: installed.release.identity().to_owned(),
            version: installed.release.version.clone(),
            native_home: Some(home.to_owned()),
            codex_home: Some(home.join(".codex")),
            cwd: home.join("project"),
            codex_store: Some("file".into()),
            installation_pin: Some(LaunchPin(Arc::new(installed))),
            ..Default::default()
        }
    }

    #[test]
    fn automatic_standalone_keeps_the_profile_pin_after_a_verified_package_rotation() {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().canonicalize().unwrap();
        let base = location(&home.join("workspace"), "codex");
        private_directory(&base).unwrap();
        let profile = home.join(".codex");
        let root = profile.join("packages/standalone");
        let first = root.join("releases/0.174.0-aarch64-apple-darwin");
        let initial = linked_package(&first);
        let current = root.join("current");
        let alias = home.join(".local/bin/codex");
        fs::create_dir_all(alias.parent().unwrap()).unwrap();
        symlink(&first, &current).unwrap();
        symlink(current.join("bin/codex"), &alias).unwrap();
        let installed = Installed::register(&base, "codex", &alias, None, true, false).unwrap();
        let prior = identity("codex", &installed);
        let mut c = config(&home, installed);
        let pin = binding(&c, &profile).unwrap().0;
        c.existing_codex = Some(pin.clone());
        let check = Registry::check_codex_launch;
        check(&c).unwrap();

        let mut bad = c.clone();
        bad.installation_pin = None;
        assert_eq!(check(&bad), Err(Error::Policy));
        bad = c.clone();
        bad.sha256.clear();
        assert_eq!(check(&bad), Err(Error::Policy));
        bad = c.clone();
        bad.native_home = Some(home.join("other"));
        assert_eq!(check(&bad), Err(Error::Policy));
        bad = c.clone();
        bad.executable = profile.join("cli");
        assert_eq!(check(&bad), Err(Error::Policy));
        bad = c.clone();
        bad.home = profile.join("scratch");
        assert_eq!(check(&bad), Err(Error::Policy));
        bad = c.clone();
        bad.cwd = first.clone();
        assert_eq!(check(&bad), Err(Error::ProjectProfileOverlap));
        bad.probe = true;
        assert_eq!(check(&bad), Err(Error::Policy));

        // Even an alias pointing directly at the same authenticated file
        // no longer represents the installer's selected current release.
        fs::remove_file(&alias).unwrap();
        symlink(&initial, &alias).unwrap();
        assert_eq!(check(&c), Err(Error::Policy));
        fs::remove_file(&alias).unwrap();
        symlink(current.join("bin/codex"), &alias).unwrap();
        fs::set_permissions(&first, fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(check(&c), Err(Error::Policy));
        fs::set_permissions(&first, fs::Permissions::from_mode(0o755)).unwrap();

        let next = root.join("releases/0.180.0-aarch64-apple-darwin");
        let entry = linked_package(&next);
        fs::write(&entry, SUCCESSOR).unwrap();
        let manifest = next.join("codex-package.json");
        let data = fs::read_to_string(&manifest).unwrap();
        fs::write(&manifest, data.replace("0.174.0", "0.180.0")).unwrap();
        fs::remove_file(&current).unwrap();
        symlink(&next, &current).unwrap();
        fs::remove_file(initial).unwrap();
        assert_eq!(check(&c), Err(Error::Policy));
        let updated = Installed::follow(&base, "codex", &prior).unwrap();
        let mut c = config(&home, updated);
        assert_eq!(binding(&c, &profile).unwrap().0, pin);
        c.existing_codex = Some(pin);
        check(&c).unwrap();
        fs::write(&manifest, &data).unwrap();
        assert_eq!(check(&c), Err(Error::Policy));
        fs::write(&manifest, data.replace("0.174.0", "0.180.0")).unwrap();
        check(&c).unwrap();
        fs::write(&entry, b"unexpected replacement").unwrap();
        assert_eq!(check(&c), Err(Error::Policy));
    }
}
