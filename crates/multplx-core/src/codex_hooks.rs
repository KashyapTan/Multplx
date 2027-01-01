//! One native-consent identity for the owned Codex worker hook bundle.
use std::ffi::OsString;
use std::fs;
use std::io::Read;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

const SCRIPTS: [&str; 4] = [
    "bin/mx-native-observe.sh",
    "bin/mx-subagent-pretool-check.sh",
    "bin/mx-codex-idle.sh",
    "bin/mx-turnend-guard.sh",
];
// The Stop hook owns the watcher, which can dispatch these adapters.
const WATCHER_SCRIPTS: [&str; 6] = [
    "bin/mx-watch.sh",
    "bin/mx-rust-runtime.sh",
    "bin/mx-actor-state.sh",
    "bin/mx-pr-check-migrate.sh",
    "bin/mx-pr-poll.sh",
    "bin/mx-headroom.sh",
];
const RUNTIME_SOURCE_ID: &str = env!("MX_CODEX_HOOK_RUNTIME_SOURCE");

/// Resolve the executable that the compatibility scripts actually execute.
pub fn runtime_binary() -> Result<PathBuf, String> {
    let path = std::env::var_os("MX_RUST_BIN")
        .filter(|value| !value.is_empty())
        .or_else(|| std::env::var_os("MX_LAUNCH_BIN_PATH").filter(|value| !value.is_empty()))
        .map(PathBuf::from)
        .map_or_else(std::env::current_exe, Ok)
        .map_err(|error| format!("cannot resolve runtime binary: {error}"))?;
    if !path.is_absolute() {
        return Err("runtime binary is not absolute".into());
    }
    fs::canonicalize(&path).map_err(|error| format!("cannot resolve {}: {error}", path.display()))
}

fn shell_word(value: &str) -> String {
    format!("'{}'", value.replace('\'', "'\\''"))
}

fn path_word(path: &Path) -> Result<String, String> {
    path.to_str()
        .map(shell_word)
        .ok_or_else(|| format!("hook path is not valid UTF-8: {}", path.display()))
}

// Public `multplx` and packaged `mx` may be separate copies of the same release.
// Prefer the stable package executable only when its actual bytes match the
// selected runtime; genuine explicit overrides retain their own identity.
fn same_contents(left: &Path, right: &Path) -> Result<bool, String> {
    if left == right {
        return Ok(true);
    }
    let mut left = fs::File::open(left).map_err(|error| error.to_string())?;
    let mut right = fs::File::open(right).map_err(|error| error.to_string())?;
    if left.metadata().map_err(|error| error.to_string())?.len()
        != right.metadata().map_err(|error| error.to_string())?.len()
    {
        return Ok(false);
    }
    let mut left_buffer = [0_u8; 65536];
    let mut right_buffer = [0_u8; 65536];
    loop {
        let left_count = left
            .read(&mut left_buffer)
            .map_err(|error| error.to_string())?;
        let right_count = right
            .read(&mut right_buffer)
            .map_err(|error| error.to_string())?;
        if left_count != right_count || left_buffer[..left_count] != right_buffer[..right_count] {
            return Ok(false);
        }
        if left_count == 0 {
            return Ok(true);
        }
    }
}

fn hash_file(hash: &mut Sha256, name: &str, path: &Path, required: bool) -> Result<(), String> {
    hash.update((name.len() as u64).to_le_bytes());
    hash.update(name.as_bytes());
    let mut file = match fs::File::open(path) {
        Ok(file) => file,
        Err(error) if !required && error.kind() == std::io::ErrorKind::NotFound => {
            hash.update([0]);
            return Ok(());
        }
        Err(error) => {
            return Err(format!(
                "cannot fingerprint owned Codex hook {}: {error}",
                path.display()
            ));
        }
    };
    hash.update([1]);
    hash.update(
        file.metadata()
            .map_err(|error| error.to_string())?
            .len()
            .to_le_bytes(),
    );
    let mut buffer = [0_u8; 65536];
    loop {
        let count = file.read(&mut buffer).map_err(|error| error.to_string())?;
        if count == 0 {
            return Ok(());
        }
        hash.update(&buffer[..count]);
    }
}

/// Fingerprint the owned scripts and selected runtime implementation.
/// Dynamic task routing never enters the definition or its native trust hash.
pub fn arguments(root: &Path, binary: &Path) -> Result<Vec<OsString>, String> {
    let running = std::env::current_exe().and_then(fs::canonicalize).ok();
    arguments_for(root, binary, running.as_deref(), RUNTIME_SOURCE_ID)
}

fn arguments_for(
    root: &Path,
    binary: &Path,
    running: Option<&Path>,
    runtime_source_id: &str,
) -> Result<Vec<OsString>, String> {
    let root =
        fs::canonicalize(root).map_err(|error| format!("cannot resolve hook runtime: {error}"))?;
    let binary = fs::canonicalize(binary)
        .map_err(|error| format!("cannot resolve hook executable: {error}"))?;
    let packaged = root.join("target/release/mx");
    let packaged = fs::canonicalize(packaged)
        .ok()
        .filter(|path| path.is_file());
    let binary = match packaged.as_deref() {
        Some(packaged) if same_contents(&binary, packaged)? => packaged.to_owned(),
        _ => binary,
    };
    let mut hash = Sha256::new();
    for name in SCRIPTS {
        hash_file(&mut hash, name, &root.join(name), true)?;
    }
    for name in WATCHER_SCRIPTS {
        hash_file(&mut hash, name, &root.join(name), false)?;
    }
    // Only use a build's source identity for the package executable that
    // matches the running launcher. A different binary has no such provenance.
    if packaged.as_ref() == Some(&binary)
        && crate::filesystem::read_bounded_regular(root.join(".multplx-release"), 4096)
            .is_ok_and(|marker| marker.trim_ascii() == env!("CARGO_PKG_VERSION").as_bytes())
        && let Some(running) = running
        && same_contents(running, &binary)?
    {
        hash.update(b"packaged-runtime-source-v1\0");
        hash.update(runtime_source_id.as_bytes());
    } else {
        hash_file(&mut hash, "runtime-executable", &binary, true)?;
    }
    let fingerprint = format!("{:x}", hash.finalize());
    let prefix = format!(
        "export MX_CODEX_HOOK_BUNDLE={fingerprint} MX_RUST_BIN={} MX_RUST_SOURCE_ROOT={}; ",
        path_word(&binary)?,
        path_word(&root)?
    );
    let observer = path_word(&root.join(SCRIPTS[0]))?;
    let merge = path_word(&root.join(SCRIPTS[1]))?;
    let idle = path_word(&root.join(SCRIPTS[2]))?;
    let stop = path_word(&root.join(SCRIPTS[3]))?;
    let worker = "[ -n \"${MX_TASK_ID:-}\" ] || exit 0; ";
    let mut args = Vec::new();
    for (event, handler, matcher, timeout) in [
        (
            "SessionStart",
            format!(
                "payload=$(cat); printf '%s' \"$payload\" | {idle} --register; {worker}printf '%s' \"$payload\" | {observer} --provider codex --event reconcile || true"
            ),
            None,
            5,
        ),
        (
            "SubagentStart",
            format!("{worker}{observer} --provider codex --event start || true"),
            None,
            5,
        ),
        (
            "SubagentStop",
            format!("{worker}{observer} --provider codex --event result || true"),
            None,
            5,
        ),
        ("PreToolUse", format!("{worker}{merge}"), Some("Bash"), 10),
        ("Stop", stop, None, 30),
        ("SessionEnd", format!("{idle} --end"), None, 3),
    ] {
        let command = format!("{prefix}{handler}");
        let matcher = matcher.map_or(String::new(), |value| format!("matcher=\"{value}\","));
        let value = format!(
            "hooks.{event}=[{{{matcher}hooks=[{{type=\"command\",command={},timeout={timeout}}}]}}]",
            serde_json::to_string(&command).map_err(|error| error.to_string())?
        );
        args.extend([OsString::from("-c"), OsString::from(value)]);
    }
    Ok(args)
}

/// Session hook arrays occupy a shared native event/index namespace.
/// Refuse collisions instead of silently replacing a caller's definitions.
pub fn validate_cli_overrides(args: &[OsString]) -> Result<(), String> {
    for (index, argument) in args.iter().enumerate() {
        let argument = argument
            .to_str()
            .ok_or("Codex argument is not valid UTF-8")?;
        let value = if matches!(argument, "-c" | "--config") {
            args.get(index + 1).and_then(|value| value.to_str())
        } else {
            argument.strip_prefix("--config=").or_else(|| {
                argument
                    .strip_prefix("-c")
                    .filter(|value| !value.is_empty())
            })
        };
        if let Some(value) = value {
            let key = value
                .split('=')
                .next()
                .unwrap_or("")
                .trim()
                .replace(['"', '\''], "");
            if key == "hooks"
                || [
                    "SessionStart",
                    "SubagentStart",
                    "SubagentStop",
                    "PreToolUse",
                    "Stop",
                    "SessionEnd",
                ]
                .iter()
                .any(|event| {
                    key == format!("hooks.{event}") || key.starts_with(&format!("hooks.{event}."))
                })
            {
                return Err(format!(
                    "Codex CLI override '{key}' conflicts with the shared Multplx worker hook bundle; remove that CLI override or launch Codex directly to review your custom bundle. Project and user hook files remain under native review."
                ));
            }
        }
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn stable_identity_canonicalizes_root_and_invalidates_owned_bytes() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path();
        fs::create_dir(root.join("bin")).unwrap();
        for path in SCRIPTS {
            fs::write(root.join(path), "#!/bin/sh\nexit 0\n").unwrap();
        }
        let binary = root.join("mx");
        fs::write(&binary, "binary-v1").unwrap();
        let first = arguments(root, &binary).unwrap();
        let alias = root.join("alias");
        std::os::unix::fs::symlink(root, &alias).unwrap();
        assert_eq!(first, arguments(&alias, &binary).unwrap());
        for script in SCRIPTS {
            fs::write(root.join(script), "changed").unwrap();
            assert_ne!(first, arguments(root, &binary).unwrap());
            fs::write(root.join(script), "#!/bin/sh\nexit 0\n").unwrap();
        }
        fs::write(&binary, "binary-v2").unwrap();
        assert_ne!(first, arguments(root, &binary).unwrap());
        for definition in first.iter().skip(1).step_by(2) {
            assert!(definition.to_str().unwrap().contains("MX_RUST_SOURCE_ROOT"));
            assert!(
                definition
                    .to_str()
                    .unwrap()
                    .contains("MX_CODEX_HOOK_BUNDLE=")
            );
        }
    }
    #[test]
    fn public_launcher_and_packaged_worker_have_one_identity_without_inherited_environment() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("runtime");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::create_dir_all(root.join("target/release")).unwrap();
        for script in SCRIPTS {
            fs::write(root.join(script), "#!/bin/sh\nexit 0\n").unwrap();
        }
        let public = temp.path().join("multplx");
        let packaged = root.join("target/release/mx");
        fs::write(&public, "same-release-bytes").unwrap();
        fs::write(&packaged, "same-release-bytes").unwrap();
        assert_eq!(
            arguments(&root, &public).unwrap(),
            arguments(&root, &packaged).unwrap()
        );
        fs::write(&public, "explicit-different-runtime").unwrap();
        assert_ne!(
            arguments(&root, &public).unwrap(),
            arguments(&root, &packaged).unwrap()
        );
    }
    #[test]
    fn packaged_review_tracks_hook_sources_not_executable_rebuilds() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("runtime");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::create_dir_all(root.join("target/release")).unwrap();
        for script in SCRIPTS {
            fs::write(root.join(script), "#!/bin/sh\nexit 0\n").unwrap();
        }
        fs::write(root.join(".multplx-release"), env!("CARGO_PKG_VERSION")).unwrap();
        let launcher = temp.path().join("multplx");
        let packaged = root.join("target/release/mx");
        fs::write(&launcher, "release-one").unwrap();
        fs::copy(&launcher, &packaged).unwrap();
        let primary = |source| arguments_for(&root, &launcher, Some(&launcher), source).unwrap();
        let worker = |source| arguments_for(&root, &packaged, Some(&packaged), source).unwrap();
        let first = primary("same-hook-source");
        assert_eq!(first, worker("same-hook-source"));

        fs::write(&launcher, "other bytes from unrelated release change").unwrap();
        fs::copy(&launcher, &packaged).unwrap();
        assert_eq!(first, primary("same-hook-source"));
        assert_eq!(first, worker("same-hook-source"));
        assert_ne!(first, primary("changed-rust-hook-source"));

        let watcher = root.join(WATCHER_SCRIPTS[0]);
        fs::write(&watcher, "changed executable watcher adapter").unwrap();
        assert_ne!(first, primary("same-hook-source"));
        fs::remove_file(watcher).unwrap();

        fs::write(
            &packaged,
            "different executable selected from the same package path",
        )
        .unwrap();
        let custom = |source| arguments_for(&root, &packaged, Some(&launcher), source).unwrap();
        assert_ne!(first, custom("same-hook-source"));
        assert_eq!(custom("same-hook-source"), custom("unused-source-id"));
        let prior = custom("same-hook-source");
        fs::write(&packaged, "changed custom executable").unwrap();
        assert_ne!(prior, custom("same-hook-source"));
    }
    #[test]
    fn shared_primary_and_worker_handlers_are_anchored_and_execute_once() {
        use std::os::unix::fs::PermissionsExt;
        use std::process::{Command, Stdio};
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().join("runtime with spaces");
        let cwd = temp.path().join("unrelated cwd");
        fs::create_dir_all(root.join("bin")).unwrap();
        fs::create_dir(&cwd).unwrap();
        fs::write(root.join("AGENTS.md"), "fixture").unwrap();
        for script in SCRIPTS {
            let path = root.join(script);
            fs::write(
                &path,
                format!(
                    "#!/bin/sh\ncat >/dev/null\nprintf '%s\\n' '{script}' >> \"$MX_TEST_CALLS\"\n"
                ),
            )
            .unwrap();
            fs::set_permissions(path, fs::Permissions::from_mode(0o755)).unwrap();
        }
        let binary = root.join("mx");
        fs::write(&binary, "fixture executable").unwrap();
        let marker = temp.path().join("calls");
        let input = temp.path().join("hook-input.json");
        fs::write(&input, b"{}").unwrap();
        let project: serde_json::Value =
            serde_json::from_str(include_str!("../../../cli/Runtime/.codex/hooks.json")).unwrap();
        for definition in arguments(&root, &binary).unwrap().iter().skip(1).step_by(2) {
            let definition = definition.to_str().unwrap();
            let event = definition
                .strip_prefix("hooks.")
                .unwrap()
                .split('=')
                .next()
                .unwrap();
            let encoded = definition
                .split_once("command=")
                .unwrap()
                .1
                .rsplit_once(",timeout=")
                .unwrap()
                .0;
            let command: String = serde_json::from_str(encoded).unwrap();
            for worker in [false, true] {
                let handlers = std::iter::once(command.as_str()).chain(
                    project["hooks"][event]
                        .as_array()
                        .unwrap()
                        .iter()
                        .flat_map(|group| group["hooks"].as_array().unwrap())
                        .filter_map(|hook| hook["command"].as_str()),
                );
                for handler in handlers {
                    let mut process = Command::new("/bin/sh");
                    process
                        .args(["-c", handler])
                        .current_dir(&cwd)
                        .env("MX_RUST_SOURCE_ROOT", &root)
                        .env("MX_TEST_CALLS", &marker)
                        .env("MX_CODEX_SHARED_WORKER_HOOKS", "1")
                        .env_remove("MX_TASK_ID")
                        .stdin(Stdio::from(fs::File::open(&input).unwrap()));
                    if worker {
                        process.env("MX_TASK_ID", "owned-fixture-worker");
                    }
                    assert!(
                        process.status().unwrap().success(),
                        "{event} worker={worker}"
                    );
                }
                let actual = fs::read_to_string(&marker).unwrap_or_default();
                let expected = match event {
                    "SessionStart" if worker => "bin/mx-codex-idle.sh\nbin/mx-native-observe.sh\n",
                    "SessionStart" => "bin/mx-codex-idle.sh\nbin/mx-native-observe.sh\n",
                    "SessionEnd" => "bin/mx-codex-idle.sh\n",
                    "Stop" => "bin/mx-turnend-guard.sh\n",
                    "SubagentStart" | "SubagentStop" => "bin/mx-native-observe.sh\n",
                    "PreToolUse" => "bin/mx-subagent-pretool-check.sh\n",
                    _ => "",
                };
                assert_eq!(actual, expected, "{event} worker={worker}");
                let _ = fs::remove_file(&marker);
            }
        }
    }
    #[test]
    fn preserves_native_disable_controls_and_refuses_custom_array_collisions() {
        for value in ["hooks.enabled=false", "model=\"custom-model\""] {
            validate_cli_overrides(&["-c".into(), value.into()]).unwrap();
        }
        for args in [
            vec!["-c", "hooks.SessionStart=[]"],
            vec!["-c", "hooks.Stop=[]"],
            vec!["-c", "hooks.SessionEnd=[]"],
            vec!["--config=hooks.PreToolUse=[]"],
            vec!["-chooks={}"],
            vec!["--config", "hooks.SubagentStart.0={}"],
        ] {
            assert!(
                validate_cli_overrides(&args.into_iter().map(OsString::from).collect::<Vec<_>>())
                    .is_err()
            );
        }
    }
}
