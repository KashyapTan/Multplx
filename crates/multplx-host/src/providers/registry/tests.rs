use super::*;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use tempfile::{TempDir, tempdir};

const PEER: &[u8] = b"inert test data";
pub(super) const PIN: &str = "e289653839fca693cd1030dd3f76a0a20227d4925f1fd0cdcf8b67c3f763fc03";

fn setup() -> (TempDir, Registry, PathBuf) {
    let temp = tempdir().unwrap();
    let root = temp.path().join("root");
    private_directory(&root).unwrap();
    let file = temp.path().join("candidate");
    fs::write(&file, PEER).unwrap();
    let registry = Registry::load(&root);
    (temp, registry, file)
}

#[test]
fn test_transport_cannot_select_the_real_home_or_invoke_the_real_installer() {
    let (_temp, registry, _) = setup();
    assert!(!profile::standard());
    assert_eq!(standard_home(), Err(Error::Unsupported));
    assert!(controlled_digest("unknown").is_none());
    for provider in ["codex", "claude", "cursor"] {
        assert_eq!(install::brew(provider), None);
        assert_eq!(
            registry.install_with_homebrew(provider, false, false),
            Err(Error::Unsupported)
        );
        if !cfg!(all(feature = "host-fixtures", debug_assertions))
            || option_env!("MULTPLX_TEST_CLI_PROFILE") != Some("1")
        {
            assert!(controlled_digest(provider).is_none());
            assert!(!Registry::supports_cli_login(provider));
        }
    }
}

fn target() -> Target {
    Target {
        owner_id: "a".into(),
        home_id: "h".into(),
        conversation_id: "c".into(),
        task_id: "t".into(),
        attempt_id: "a".into(),
        execution_id: "e".into(),
        epoch: 1,
        generation: 1,
        revision: 1,
        session_id: Some("exact".into()),
        turn_id: None,
    }
}

#[test]
fn selection_is_explicit_private_and_independent_of_the_source() {
    let (temp, registry, source) = setup();
    let cwd = temp.path().join("checkout");
    fs::create_dir(&cwd).unwrap();
    let link = temp.path().join("link");
    symlink(&source, &link).unwrap();
    assert_eq!(registry.info()[0].state, "missing");
    assert_eq!(registry.digest("codex"), Err(Error::Unsupported));
    assert!(!registry.root.join("artifacts").exists());
    registry.adopt("codex", &link).unwrap();
    fs::remove_file(&source).unwrap();
    for active in [registry.clone(), Registry::load(&registry.root)] {
        let info = &active.info()[0];
        assert_eq!(info.state, "installed");
        assert!(info.models.is_empty() && info.account.is_none() && info.login_url.is_none());
        let config = active
            .prepare(
                &target(),
                "codex",
                "worker",
                "scope",
                &cwd,
                Some("model"),
                true,
            )
            .unwrap();
        assert_eq!(config.resume, target().session_id);
        assert_eq!(config.instructions, "scope");
        assert_eq!(config.sha256, PIN);
        assert_eq!(
            config.home,
            location(&registry.root, "codex").join("profile")
        );
        assert!(config.executable.starts_with(&registry.root));
        assert_eq!(fs::read(config.executable).unwrap(), PEER);
        assert!(config.writable);
        let mut busy = target();
        busy.turn_id = Some("busy".into());
        assert!(
            active
                .prepare(&busy, "codex", "worker", "", &cwd, None, false)
                .is_err()
        );
        for bad in [&registry.root, &config.home, Path::new(".")] {
            assert!(
                active
                    .prepare(&target(), "codex", "worker", "", bad, None, true)
                    .is_err()
            );
        }
    }
}

#[test]
fn failed_import_is_inert_and_rollback_checks_both_ends() {
    let (_tmp, r, src) = setup();
    assert!(r.adopt("codex", Path::new("relative")).is_err());
    r.adopt("codex", &src).unwrap();
    let first = r.installation("codex").unwrap();
    fs::write(&src, b"tampered").unwrap();
    assert!(r.adopt("codex", &src).is_err());
    assert_eq!(r.installation("codex").unwrap(), first);
    fs::write(&src, PEER).unwrap();
    r.adopt("codex", &src).unwrap();
    let second = r.installation("codex").unwrap();
    assert_ne!(first, second);
    assert_eq!(r.rollback("codex", &first, &second), Err(Error::Stale));
    assert_eq!(r.rollback("codex", &second, &second), Err(Error::Stale));
    r.rollback("codex", &second, &first).unwrap();
    assert_eq!(
        Registry::load(&r.root).installation("codex").unwrap(),
        first
    );
    assert_eq!(r.rollback("codex", &second, &first), Err(Error::Stale));
    assert!(second.path.exists());
}

#[test]
fn private_state_swaps_and_hidden_helpers_fence_reuse() {
    for attack in [
        "binary", "profile", "pointer", "helper", "symlink", "hardlink",
    ] {
        let (temp, r, source) = setup();
        r.adopt("codex", &source).unwrap();
        let exe = r.installation("codex").unwrap().path;
        let base = location(&r.root, "codex");
        let profile = base.join("profile");
        match attack {
            "binary" => {
                fs::set_permissions(&exe, fs::Permissions::from_mode(0o700)).unwrap();
                fs::write(&exe, b"fake! test data").unwrap();
                fs::set_permissions(&exe, fs::Permissions::from_mode(0o500)).unwrap();
            }
            "profile" => {
                fs::rename(&profile, temp.path().join("old")).unwrap();
                private_directory(&profile).unwrap();
            }
            "pointer" => {
                let path = base.join("current.json");
                let mut value: serde_json::Value =
                    serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
                value["current"]["directory"] = "release-../../outside".into();
                fs::write(path, value.to_string()).unwrap();
            }
            "helper" => fs::write(exe.with_file_name("extra.dylib"), PEER).unwrap(),
            "symlink" => {
                fs::remove_file(&exe).unwrap();
                symlink(&source, &exe).unwrap();
            }
            "hardlink" => fs::hard_link(&exe, temp.path().join("link")).unwrap(),
            _ => unreachable!(),
        }
        for active in [r.clone(), Registry::load(&r.root)] {
            assert!(active.installation("codex").is_none(), "{attack}");
            assert_eq!(active.info()[0].state, "changed", "{attack}");
            assert!(active.adopt("codex", &source).is_err());
        }
    }
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
#[test]
#[ignore = "Optional verification of public vendor packages. Pass a dedicated temporary archive directory."]
fn verify_vendor_packages_without_publishing() {
    let folder = PathBuf::from(std::env::var_os("MULTPLX_VERIFY_ARCHIVES").unwrap());
    for version in ["0.174.0", "0.177.4"] {
        let stage = tempdir().unwrap();
        let archive = folder
            .join(format!("{version}.tar.gz"))
            .canonicalize()
            .unwrap();
        let release = Release::identify("codex", &archive).unwrap();
        assert_eq!(release.version, version);
        let staged = release
            .stage(&stage.path().canonicalize().unwrap(), &archive)
            .unwrap();
        assert!(!stage.path().join("current.json").exists());
        drop(staged);
        assert_eq!(fs::read_dir(stage.path()).unwrap().count(), 0);
    }
}

#[cfg(all(target_os = "macos", target_arch = "aarch64"))]
#[test]
#[ignore = "Optional verification of a user-selected official installation, no launch or publication."]
fn verify_selected_release_without_publishing() {
    let selected = PathBuf::from(std::env::var_os("MULTPLX_VERIFY_SELECTED").unwrap())
        .canonicalize()
        .unwrap();
    let stage = tempdir().unwrap();
    let release = Release::identify("codex", &selected).unwrap();
    assert!(release.order > 0);
    let staged = release
        .stage(&stage.path().canonicalize().unwrap(), &selected)
        .unwrap();
    drop(staged);
    assert_eq!(fs::read_dir(stage.path()).unwrap().count(), 0);
}

#[test]
fn unselected_workspaces_and_interrupted_updates_do_not_activate_candidates() {
    let (temp, r, source) = setup();
    let alias = temp.path().join("alias");
    symlink(&r.root, &alias).unwrap();
    assert!(Registry::load(&alias).adopt("codex", &source).is_err());
    r.adopt("codex", &source).unwrap();
    let first = r.installation("codex").unwrap();
    let base = location(&r.root, "codex");
    let stage = Release::identify("codex", &source)
        .unwrap()
        .stage(&base, &source.canonicalize().unwrap())
        .unwrap();
    assert_eq!(
        Registry::load(&r.root).installation("codex"),
        Some(first.clone())
    );
    drop(stage);
    assert_eq!(r.installation("codex"), Some(first.clone()));
    fs::remove_file(first.path).unwrap();
    assert!(r.digest("codex").is_err());
    assert!(Registry::load(&r.root).installation("codex").is_none());
}

#[test]
fn a_missing_detected_package_does_not_fall_back_to_a_manual_import() {
    let (_tmp, registry, candidate) = setup();
    assert_eq!(
        registry.adopt_expected("codex", &candidate, Some("0.174.0")),
        Err(Error::Stale)
    );
    assert!(!registry.root.join("artifacts").exists());
    registry.adopt("codex", &candidate).unwrap();
    assert_eq!(registry.digest("codex").unwrap(), PIN);
}

#[test]
fn installed_profile_hint_refreshes_without_opening_login_files_or_following_redirects() {
    let (temp, mut registry, source) = setup();
    registry.profile_home = Some(temp.path().to_owned());
    assert_eq!(registry.info()[0].cli_profile, None);
    registry.adopt("codex", &source).unwrap();
    assert_eq!(registry.info()[0].cli_profile, Some(false));
    let path = temp.path().join(".codex");
    symlink(&registry.root, &path).unwrap();
    assert_eq!(registry.info()[0].cli_profile, Some(false));
    fs::remove_file(&path).unwrap();
    fs::create_dir(&path).unwrap();
    let info = registry.info();
    assert_eq!(info[0].cli_profile, Some(true));
    assert_eq!(info[0].auth_source, None);
    assert_eq!(info[0].state, "installed");
    assert_eq!(
        package::discovery::profile_hint("cursor", temp.path()),
        Some(false)
    );
    assert_eq!(
        package::discovery::profile_hint("claude", temp.path()),
        Some(false)
    );
}

pub(super) fn linked_package(root: &Path) -> PathBuf {
    let src = root.join("bin/codex");
    fs::create_dir_all(src.parent().unwrap()).unwrap();
    fs::write(&src, PEER).unwrap();
    fs::set_permissions(&src, fs::Permissions::from_mode(0o755)).unwrap();
    fs::write(root.join("codex-package.json"), br#"{"version":"0.174.0","entrypoint":"bin/codex","variant":"codex","target":"aarch64-apple-darwin","layoutVersion":1}"#).unwrap();
    src
}

#[test]
fn direct_registration_preserves_legacy_state_and_rechecks_moving_alias() {
    let (temp, legacy, src) = setup();
    legacy.adopt("codex", &src).unwrap();
    let root = temp.path().canonicalize().unwrap();
    let base = location(&legacy.root, "codex");
    let saved = base.join("profile/retained");
    fs::write(&saved, b"previous state").unwrap();
    let original = legacy.installation("codex").unwrap();
    let first = linked_package(&root.join("first"));
    let next = linked_package(&root.join("next"));
    let alias = root.join("codex");
    symlink(&first, &alias).unwrap();
    let register = || Installed::register(&base, "codex", &alias, None, true, false);
    register().unwrap();
    let direct = Registry::load(&legacy.root);
    let selected = direct.installation("codex").unwrap();
    assert_eq!(selected.path, alias);
    assert_eq!(selected.resolved, first);
    assert!(original.path.is_file());
    assert_eq!(fs::read(&saved).unwrap(), b"previous state");
    let config = direct
        .prepare(&target(), "codex", "worker", "", &root, None, false)
        .unwrap();
    let evidence = config.installation_pin.as_ref().unwrap();
    evidence.verify(&config).unwrap();
    fs::remove_file(&alias).unwrap();
    symlink(&next, &alias).unwrap();
    assert!(first.is_file());
    assert!(evidence.verify(&config).is_err());
    assert_eq!(direct.info()[0].state, "changed");
    assert!(Registry::load(&legacy.root).installation("codex").is_none());
    // A package manager may remove the previous generation entirely.
    // Reloading must still require explicit registration of the new link.
    fs::remove_file(&first).unwrap();
    assert!(Registry::load(&legacy.root).installation("codex").is_none());
    register().unwrap();
    let active = Registry::load(&legacy.root);
    assert_eq!(active.installation("codex").unwrap().resolved, next);
    assert_eq!(fs::read(&saved).unwrap(), b"previous state");
    fs::write(&next, b"replacement").unwrap();
    assert!(register().is_err());
    assert!(active.digest("codex").is_err());
    assert!(Registry::load(&legacy.root).installation("codex").is_none());
}

#[cfg(all(
    target_os = "macos",
    target_arch = "aarch64",
    not(feature = "host-fixtures")
))]
#[test]
#[ignore = "Requires public signed binaries and a host guard. Verifies receipts without account access."]
fn signed_in_place_registration() {
    let tmp = tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap().join("scratch");
    private_directory(&root).unwrap();
    let mut verified_count = 0;
    for (id, key) in [
        ("codex", "MULTPLX_VERIFY_CODEX"),
        ("codex", "MULTPLX_VERIFY_STANDALONE"),
        ("claude", "MULTPLX_VERIFY_CLAUDE"),
        ("cursor", "MULTPLX_VERIFY_CURSOR"),
        ("cursor", "MULTPLX_VERIFY_CURSOR_NEXT"),
    ] {
        let Some(path) = std::env::var_os(key).map(PathBuf::from) else {
            continue;
        };
        let base = location(&root, id);
        private_directory(&base).unwrap();
        let installed = Installed::register(&base, id, &path, None, true, false).unwrap();
        let verified = identity(id, &installed);
        assert_eq!(verified.path, path);
        assert!(!verified.resolved.starts_with(&root));
        assert!(!base.join("profile").exists());
        let reopened = Installed::load(&base, id).unwrap().unwrap();
        assert_eq!(identity(id, &reopened), verified);
        println!("Verified {} {}", id, verified.version);
        verified_count += 1;
    }
    assert!(
        verified_count > 0,
        "Specify a public fixture using MULTPLX_VERIFY_CODEX, MULTPLX_VERIFY_CLAUDE or MULTPLX_VERIFY_CURSOR"
    );
}

pub(super) const SUCCESSOR: &[u8] = b"inert successor fixture";
pub(super) const SUCCESSOR_PIN: &str =
    "a69cee1ef2042ef3bfad3fda5d357d7fa4336d32a6e18c3814cfe1c1fca5239b";

impl Registry {
    pub(crate) fn linked_fixture(&self, prefix: &Path) -> impl FnOnce() + use<> {
        let base = location(&self.root, "codex");
        private_directory(&base).unwrap();
        let cask = prefix.join("Caskroom/codex");
        let old = linked_package(&cask.join("0.174.0"));
        let next = linked_package(&cask.join("0.180.0"));
        fs::write(&next, SUCCESSOR).unwrap();
        let manifest = cask.join("0.180.0/codex-package.json");
        let original = fs::read_to_string(&manifest).unwrap();
        fs::write(manifest, original.replace("0.174.0", "0.180.0")).unwrap();
        let bin = prefix.join("bin");
        fs::create_dir(&bin).unwrap();
        let alias = bin.join("codex");
        symlink(&old, &alias).unwrap();
        Installed::register(&base, "codex", &alias, None, true, false).unwrap();
        move || {
            fs::remove_file(&alias).unwrap();
            symlink(&next, &alias).unwrap();
            fs::remove_file(&old).unwrap();
        }
    }
}

#[test]
fn automatic_cursor_backoff_allows_only_one_offline_retry() {
    let mut attempts = CursorBackoff::default();
    assert!(!attempts.paused());
    attempts.record(Some(&Error::Outage));
    assert!(!attempts.paused());
    attempts.record(Some(&Error::Outage));
    assert!(attempts.paused());
    attempts.record(None);
    assert!(!attempts.paused());
    for hard in [
        Error::Transport,
        Error::Uncertain,
        Error::Policy,
        Error::CursorPackage,
    ] {
        attempts.record(Some(&hard));
        assert!(attempts.paused());
        attempts.record(None);
    }
}
