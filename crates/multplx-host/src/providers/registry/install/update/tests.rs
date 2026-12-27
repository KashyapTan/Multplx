use super::*;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};

fn file(path: &Path, body: &str) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, body).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
}

fn selected(path: PathBuf, resolved: PathBuf, version: &str) -> Installation {
    Installation {
        path,
        resolved,
        version: version.into(),
        origin: "fixture".into(),
        sha256: "a".repeat(64),
        protocol: "fixture".into(),
    }
}

#[test]
fn only_an_owned_named_cask_may_be_upgraded_without_cleanup_or_dependents() {
    for (provider, package, version, entry) in [
        ("codex", "codex", "0.180.0", "bin/codex"),
        ("claude", "claude-code", "2.1.352", "claude"),
        ("claude", "claude-code@latest", "2.1.358", "claude"),
        (
            "cursor",
            "cursor-cli",
            "2026.12.23-045d656",
            "dist-package/node",
        ),
    ] {
        let tmp = tempfile::tempdir().unwrap();
        let home = tmp.path().canonicalize().unwrap();
        let prefix = home.join("brew");
        let bin = prefix.join("bin");
        let manager = bin.join("brew");
        file(
            &manager,
            "#!/bin/sh\nset -eu\n[ \"$#\" = 3 ]\n[ \"$HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK\" = 1 ]\n[ \"$HOMEBREW_NO_INSTALL_CLEANUP\" = 1 ]\n[ \"$HOMEBREW_NO_AUTO_UPDATE\" = 1 ]\n[ \"$PWD\" = / ]\nprintf '%s' \"$*\" > \"$HOME/called\"\n",
        );
        let dir = prefix.join("Caskroom").join(package);
        let path = dir.join(version).join(entry);
        file(&path, "not launched");
        let alias = destination(&bin, provider).unwrap();
        let source = if provider == "cursor" {
            let path = path.with_file_name("cursor-agent");
            file(&path, "not launched");
            path
        } else {
            path.clone()
        };
        symlink(&source, &alias).unwrap();
        let installed = selected(alias, path, version);
        let plan = || Plan::for_selection(provider, &installed, &home, &prefix);
        let marker = home.join("called");
        assert!(plan().is_none());
        let receipt = dir.join(".metadata/INSTALL_RECEIPT.json");
        let write = |tap: &str, v: &str| {
            file(
                &receipt,
                &serde_json::json!({"source":{"tap":tap,"version":v}}).to_string(),
            )
        };
        write("other/tap", version);
        assert!(plan().is_none());
        write("homebrew/cask", "1.0.0");
        assert!(plan().is_none());
        write("homebrew/cask", version);
        let approved = plan().unwrap().offer();
        assert_eq!(approved.channel, "homebrew");
        assert_eq!(approved.expected.len(), 64);
        assert!(matches!(
            plan().unwrap().command(provider, &home, "stale"),
            Err(Error::Stale)
        ));
        assert!(!marker.exists());
        let mut cmd = plan()
            .unwrap()
            .command(provider, &home, &approved.expected)
            .unwrap();
        assert_eq!(cmd.get_program(), manager.as_os_str());
        run(&mut cmd, Duration::from_secs(5)).unwrap();
        assert_eq!(
            fs::read_to_string(marker).unwrap(),
            format!("upgrade --cask {package}")
        );
        fs::rename(&manager, home.join("old")).unwrap();
        file(&manager, "replacement");
        assert!(matches!(
            plan().unwrap().command(provider, &home, &approved.expected),
            Err(Error::Stale)
        ));
        fs::remove_file(&installed.path).unwrap();
        symlink(&manager, &installed.path).unwrap();
        assert!(plan().is_none());
    }
}

#[test]
fn cursor_native_never_overwrites_an_alias_owned_by_a_different_dispatcher() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let bin = home.join(".local/bin");
    fs::create_dir_all(&bin).unwrap();
    let version = "2026.12.23-045d656";
    let dir = home
        .join(".local/share/cursor-agent/versions")
        .join(version);
    let entry = dir.join("cursor-agent");
    let node = dir.join("node");
    file(&node, "never executed");
    file(&entry, "never executed");
    file(&dir.join("index.js"), "never executed");
    let alias = bin.join("cursor-agent");
    let other = bin.join("agent");
    symlink(&entry, &alias).unwrap();
    let selection = selected(alias, node.clone(), version);
    let plan = || Plan::for_selection("cursor", &selection, &home, &home);
    assert_eq!(plan().unwrap().offer().channel, "cursor_native");
    symlink(&entry, &other).unwrap();
    let approved = plan().unwrap();
    let command = approved
        .command("cursor", &home, &approved.expected)
        .unwrap();
    assert_eq!(command.get_program(), node.as_os_str());
    assert_eq!(
        command.get_args().collect::<Vec<_>>(),
        [dir.join("index.js"), PathBuf::from("update")]
    );
    fs::remove_file(&other).unwrap();
    let grok = home.join("agent-host");
    symlink(&grok, &other).unwrap();
    assert!(plan().is_none());
    file(&grok, "never executed");
    assert!(plan().is_none());
    assert_eq!(fs::read_link(&other).unwrap(), grok);
    fs::remove_file(&other).unwrap();
    file(&home.join(".cursor/grok-switch.json"), "{}");
    assert!(plan().is_none());
}

#[test]
fn native_claude_runs_only_the_selected_executable_without_a_channel_switch() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let bin = home.join(".local/bin");
    fs::create_dir_all(&bin).unwrap();
    let path = home.join(".local/share/claude/versions/2.1.358");
    file(
        &path,
        "#!/bin/sh\n[ \"$*\" = update ] || exit 12\nexit 77\n",
    );
    let alias = bin.join("claude");
    symlink(&path, &alias).unwrap();
    let selection = selected(alias, path.clone(), "2.1.358");
    let plan = Plan::for_selection("claude", &selection, &home, &home).unwrap();
    let mut command = plan.command("claude", &home, &plan.expected).unwrap();
    assert_eq!(command.get_program(), path.as_os_str());
    assert_eq!(command.get_args().collect::<Vec<_>>(), ["update"]);
    assert_eq!(
        run(&mut command, Duration::from_secs(5)),
        Err(Error::Transport)
    );
    assert_eq!(plan.offer().channel, "claude_native");
    fs::remove_file(&selection.path).unwrap();
    file(&selection.path, "custom launcher");
    assert!(Plan::for_selection("claude", &selection, &home, &home).is_none());
}

#[test]
fn application_bundles_npm_shims_and_ambient_managers_are_never_run() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let alias = home.join("bin/codex");
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    file(&home.join("bin/npm"), "never executed");
    for item in [
        "Codex.app/Contents/Resources/codex",
        "lib/node_modules/@openai/codex/bin/codex.js",
        "some/bin/codex",
    ] {
        let path = home.join(item);
        file(&path, "never executed");
        symlink(&path, &alias).unwrap();
        let selected = selected(alias.clone(), path, "0.180.0");
        assert!(Plan::for_selection("codex", &selected, &home, &home).is_none());
        fs::remove_file(&alias).unwrap();
    }
}

#[test]
fn codex_update_requires_the_current_stable_vendor_selection_without_a_pin_or_daemon() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let bin = home.join(".local/bin");
    let profile = home.join(".codex");
    let root = profile.join("packages/standalone");
    let label = "0.180.0-aarch64-apple-darwin";
    let dir = root.join("releases").join(label);
    let entry = dir.join("bin/codex");
    file(&entry, "not executed");
    fs::create_dir_all(&bin).unwrap();
    let manifest = serde_json::json!({"layoutVersion":1,"target":"aarch64-apple-darwin","variant":"codex","entrypoint":"bin/codex","version":"0.180.0"});
    file(&dir.join("codex-package.json"), &manifest.to_string());
    assert_eq!(
        crate::providers::registry::Release::hint("codex", &entry).as_deref(),
        Some("0.180.0")
    );
    let current = root.join("current");
    symlink(&dir, &current).unwrap();
    let alias = bin.join("codex");
    symlink(current.join("bin/codex"), &alias).unwrap();
    let selection = selected(alias, entry.clone(), "0.180.0");
    let plan = || Plan::for_selection("codex", &selection, &home, &home);
    let marker = root.join("auto-update-version");
    assert!(plan().is_none());
    file(&marker, "0.179.0-aarch64-apple-darwin");
    assert!(plan().is_none());
    file(&marker, label);
    let approved = plan().unwrap();
    let cmd = approved
        .command("codex", &home, &approved.expected)
        .unwrap();
    assert_eq!(approved.offer().channel, "codex_native");
    assert_eq!(cmd.get_program(), entry.as_os_str());
    assert_eq!(cmd.get_args().collect::<Vec<_>>(), ["update"]);
    assert_eq!(cmd.get_current_dir(), Some(Path::new("/")));
    let env = cmd.get_envs().collect::<std::collections::HashMap<_, _>>();
    assert!(
        env.keys()
            .all(|key| !key.to_string_lossy().starts_with("CODEX_MANAGED_BY_"))
    );
    let path = env[std::ffi::OsStr::new("PATH")].unwrap();
    assert_eq!(std::env::split_paths(path).last(), Some(bin.clone()));
    let config = profile.join("config.toml");
    for contents in [
        "check_for_update_on_startup = false",
        "[profiles.company]\ncheck_for_update_on_startup = false",
        "not valid",
    ] {
        file(&config, contents);
        assert!(plan().is_none());
    }
    file(&config, "check_for_update_on_startup = true");
    file(&bin.join("codex-code-mode-host"), "other owner");
    assert!(plan().is_none());
    fs::remove_file(bin.join("codex-code-mode-host")).unwrap();
    file(&dir.join("bin/codex-code-mode-host"), "helper");
    symlink(
        current.join("bin/codex-code-mode-host"),
        bin.join("codex-code-mode-host"),
    )
    .unwrap();
    assert!(plan().is_some());
    fs::create_dir(profile.join("app-server-daemon")).unwrap();
    assert!(plan().is_none());
}

#[test]
fn controlled_hosts_never_execute_the_users_real_updater() {
    let tmp = tempfile::tempdir().unwrap();
    let workspace = tmp.path().join("workspace");
    crate::store::private_directory(&workspace).unwrap();
    let registry = Registry::load(&workspace);
    for provider in ["claude", "cursor", "codex"] {
        assert!(registry.cached_update_offer(provider).is_none());
        assert_eq!(
            registry.update_cli(provider, &"a".repeat(64)),
            Err(Error::Unsupported)
        );
    }
}

#[test]
fn fresh_signed_cask_metadata_is_required_and_a_no_op_never_claims_an_upgrade() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let prefix = home.join("brew");
    let bin = prefix.join("bin");
    let brew = bin.join("brew");
    let root = prefix.join("Caskroom/codex");
    let receipt = root.join(".metadata/INSTALL_RECEIPT.json");
    let version = "0.180.0";
    let alias = bin.join("codex");
    let entry = root.join(version).join("bin/codex");
    file(&entry, "never executed");
    fs::create_dir_all(&bin).unwrap();
    symlink(&entry, &alias).unwrap();
    let installation = selected(alias, entry, version);
    let cache_log = home.join("cache");
    let called = home.join("called");
    file(
        &brew,
        r#"#!/bin/sh
set -eu
[ "$HOMEBREW_NO_ANALYTICS" = 1 ]
[ "$HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK" = 1 ]
[ "$HOMEBREW_NO_AUTO_UPDATE" = 1 ]
[ "$HOMEBREW_NO_INSTALL_CLEANUP" = 1 ]
if [ "$*" = "info --json=v2 --cask codex" ]; then
    [ ! -e "$HOMEBREW_CACHE/api" ]
    printf '%s' "$HOMEBREW_CACHE" > "$HOME/cache"
    [ ! -e "$HOME/offline" ] || exit 1
    if [ ! -e "$HOME/no_index" ]; then
        /bin/mkdir -p "$HOMEBREW_CACHE/api/internal"
        printf 'synthetic index marker' > "$HOMEBREW_CACHE/api/internal/packages.arm64_fixture.jws.json"
    fi
    /bin/cat "$HOME/info"
    exit
fi
[ "$*" = "upgrade --cask codex" ]
[ "$HOMEBREW_CACHE" = "$(/bin/cat "$HOME/cache")" ]
printf '%s' "$*" > "$HOME/called"
if [ -e "$HOME/replace" ]; then
    /bin/cp "$HOME/replace" "$HOME/brew/Caskroom/codex/.metadata/INSTALL_RECEIPT.json"
fi
"#,
    );
    file(
        &receipt,
        r#"{"source":{"version":"0.180.0","tap":"homebrew/cask"}}"#,
    );
    let execute = |still_selected: bool| {
        let plan = Plan::for_selection("codex", &installation, &home, &prefix).unwrap();
        let command = plan.command("codex", &home, &plan.expected).unwrap();
        let outcome = plan.upgrade_cask("codex", &home, &prefix, command, || still_selected);
        assert!(!Path::new(&fs::read_to_string(&cache_log).unwrap()).exists());
        outcome
    };
    let info = home.join("info");
    let current = r#"{"casks":[{"token":"codex","tap":"homebrew/cask","version":"0.180.0"}]}"#;
    let update = current.replace("0.180.0", "0.181.0");
    file(&info, &update);
    for flag in ["offline", "no_index"] {
        file(&home.join(flag), "");
        assert_eq!(execute(true), Err(Error::Transport));
        fs::remove_file(home.join(flag)).unwrap();
    }
    for bad in [
        String::new(),
        update.replace("codex", "other"),
        update.replace("homebrew/cask", "foreign/tap"),
        update.replace("0.181.0", "invalid"),
        update.replace("[{", "[{}, {"),
    ] {
        file(&info, &bad);
        assert_eq!(execute(true), Err(Error::Transport));
    }
    file(&info, &update.replace("0.181.0", "0.177.4"));
    assert_eq!(execute(true), Err(Error::Uncertain));
    file(&info, current);
    assert_eq!(execute(true), Ok(()));
    file(&info, &update);
    assert_eq!(execute(false), Err(Error::Stale));
    assert!(!called.exists());
    assert_eq!(execute(true), Err(Error::Uncertain));
    file(
        &home.join("replace"),
        r#"{"source":{"version":"0.181.0","tap":"homebrew/cask"}}"#,
    );
    assert_eq!(execute(true), Ok(()));
    assert_eq!(fs::read_to_string(&called).unwrap(), "upgrade --cask codex");
}
