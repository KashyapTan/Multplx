//! Fresh installation and explicit upgrades are separate operations. An
//! install must never replace a command. Discovery never runs either.
mod update;
use super::{Error, Registry, detect, package::discovery::Detection, standard_home};
use crate::providers::driver::environment;
use std::{
    os::unix::{fs::MetadataExt, process::CommandExt},
    path::{Path, PathBuf},
    process::{Command, Stdio},
    time::{Duration, Instant},
};

fn cask(provider: &str) -> Result<&'static str, Error> {
    match provider {
        "codex" => Ok("codex"),
        "claude" => Ok("claude-code"),
        "cursor" => Ok("cursor-cli"),
        _ => Err(Error::Unsupported),
    }
}

fn destination(bin: &Path, provider: &str) -> Option<PathBuf> {
    let name = match provider {
        "codex" => "codex",
        "claude" => "claude",
        "cursor" => "cursor-agent",
        _ => return None,
    };
    Some(bin.join(name))
}

// Never let an installer take ownership of a pre-existing command, even
// when a vendor launcher currently points at another provider or is broken.
fn vacant(path: &Path) -> bool {
    path.symlink_metadata()
        .is_err_and(|e| e.kind() == std::io::ErrorKind::NotFound)
}

const PREFIX: &str = "/opt/homebrew";

pub(super) fn brew(provider: &str) -> Option<PathBuf> {
    standard_home().ok()?;
    brew_at(Path::new(PREFIX), provider)
}

fn brew_at(prefix: &Path, provider: &str) -> Option<PathBuf> {
    if !vacant(&destination(&prefix.join("bin"), provider)?) {
        return None;
    }
    manager(prefix)
}

fn manager(prefix: &Path) -> Option<PathBuf> {
    let brew = prefix.join("bin/brew").canonicalize().ok()?;
    let meta = brew.metadata().ok()?;
    (brew.starts_with(prefix)
        && meta.is_file()
        && meta.mode() & 0o111 != 0
        && meta.mode() & 0o002 == 0
        && matches!(meta.uid(), id if id == 0 || id == rustix::process::geteuid().as_raw()))
    .then_some(brew)
}

fn installation(program: &Path, provider: &str, home: &Path) -> Result<Command, Error> {
    let mut command = package_command(program, provider, home)?;
    command.args(["install", "--cask", cask(provider)?]);
    Ok(command)
}

fn package_command(program: &Path, provider: &str, home: &Path) -> Result<Command, Error> {
    let mut command = Command::new(program);
    environment::configure_native(&mut command, provider, home)?;
    // Never pass provider credentials or custom config to a package manager.
    let keep = [
        "HOME",
        "USER",
        "LOGNAME",
        "TMPDIR",
        "SSL_CERT_FILE",
        "SSL_CERT_DIR",
        "HTTPS_PROXY",
        "HTTP_PROXY",
        "NO_PROXY",
        "https_proxy",
        "http_proxy",
        "no_proxy",
    ];
    let vars: Vec<_> = command
        .get_envs()
        .filter_map(|(k, v)| {
            keep.contains(&k.to_str()?)
                .then_some((k.to_owned(), v?.to_owned()))
        })
        .collect();
    command
        .env_clear()
        .envs(vars)
        .env("PATH", "/opt/homebrew/bin:/usr/bin:/bin:/usr/sbin:/sbin")
        .env("HOMEBREW_NO_INSTALL_CLEANUP", "1")
        .env("HOMEBREW_NO_AUTO_UPDATE", "1")
        .env("HOMEBREW_NO_ENV_HINTS", "1")
        .current_dir("/")
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    Ok(command)
}

fn run(command: &mut Command, timeout: Duration) -> Result<(), Error> {
    let mut child = command.spawn().map_err(|_| Error::Transport)?;
    let until = Instant::now() + timeout;
    loop {
        match child.try_wait() {
            Ok(Some(status)) if status.success() => return Ok(()),
            Ok(Some(_)) => return Err(Error::Transport),
            Ok(None) if Instant::now() < until => std::thread::sleep(Duration::from_millis(200)),
            _ => {
                if let Some(group) = rustix::process::Pid::from_raw(child.id() as i32) {
                    rustix::process::kill_process_group(group, rustix::process::Signal::TERM).ok();
                }
                let _ = child.kill();
                let _ = child.wait();
                return Err(Error::Uncertain);
            }
        }
    }
}

impl Registry {
    pub(crate) fn install_with_homebrew(
        &self,
        provider: &str,
        allow_replacement: bool,
        allow_downgrade: bool,
    ) -> Result<(), Error> {
        let home = standard_home()?;
        let (path, version) = self.install_candidate(
            provider,
            &home,
            Path::new(PREFIX),
            || detect(provider),
            Duration::from_secs(600),
        )?;
        self.adopt_checked(
            provider,
            &path,
            Some(&version),
            allow_replacement,
            allow_downgrade,
        )
    }

    // Installation and discovery can complete independently. Only the
    // canonical link published by this installation may be selected.
    fn install_candidate(
        &self,
        provider: &str,
        home: &Path,
        prefix: &Path,
        discover: impl Fn() -> Detection,
        timeout: Duration,
    ) -> Result<(PathBuf, String), Error> {
        let program = brew_at(prefix, provider).ok_or(Error::Unsupported)?;
        let installed = destination(&prefix.join("bin"), provider).ok_or(Error::Unsupported)?;
        let mut command = installation(&program, provider, home)?;
        {
            let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
            if !self.root.is_absolute() || discover().active().is_some() || !vacant(&installed) {
                return Err(Error::Stale);
            }
            run(&mut command, timeout)?;
        }
        let found = discover();
        let (path, version) = found.active().ok_or(Error::Unsupported)?;
        if installed.canonicalize().as_deref().ok() != Some(path) {
            return Err(Error::Stale);
        }
        Ok((path.to_owned(), version.to_owned()))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn fixed_installation_commands_never_run_during_discovery() {
        let dir = tempfile::tempdir().unwrap();
        let home = dir.path().canonicalize().unwrap();
        for (provider, name) in [
            ("codex", "codex"),
            ("claude", "claude-code"),
            ("cursor", "cursor-cli"),
        ] {
            let cmd = installation(&home.join("missing"), provider, &home).unwrap();
            assert_eq!(
                cmd.get_args().collect::<Vec<_>>(),
                ["install", "--cask", name]
            );
            assert!(
                !cmd.get_envs()
                    .any(|(k, _)| k.to_string_lossy().contains("TOKEN"))
            );
        }
        assert!(cask("--force").is_err());
        assert!(brew("codex").is_none());
    }

    #[test]
    fn cursor_install_preserves_other_dispatchers_and_broken_links() {
        let tmp = tempfile::tempdir().unwrap();
        let target = destination(tmp.path(), "cursor").unwrap();
        assert_eq!(target, tmp.path().join("cursor-agent"));
        assert!(vacant(&target));
        let grok = tmp.path().join("agent-host");
        std::os::unix::fs::symlink(&grok, &target).unwrap();
        assert!(!vacant(&target));
        std::fs::write(&grok, b"dispatcher").unwrap();
        assert!(!vacant(&target));
        assert_eq!(std::fs::read_link(&target).unwrap(), grok);
        assert!(destination(tmp.path(), "agent").is_none());
    }

    use crate::providers::registry::package::discovery::discover;
    use std::{
        fs,
        os::unix::fs::{PermissionsExt, symlink},
    };

    #[test]
    fn only_an_executable_inside_the_expected_prefix_is_considered() {
        let temp = tempfile::tempdir().unwrap();
        let home = temp.path().canonicalize().unwrap();
        let prefix = home.join("prefix");
        let bin = prefix.join("bin");
        fs::create_dir_all(&bin).unwrap();
        let tool = bin.join("brew");
        let external = home.join("other");
        fs::write(&external, b"never executed").unwrap();
        fs::set_permissions(&external, fs::Permissions::from_mode(0o755)).unwrap();
        symlink(&external, &tool).unwrap();
        assert_eq!(brew_at(&prefix, "claude"), None);
        fs::remove_file(&tool).unwrap();
        fs::write(&tool, b"never executed").unwrap();
        for (mode, available) in [(0o644, false), (0o777, false), (0o755, true)] {
            fs::set_permissions(&tool, fs::Permissions::from_mode(mode)).unwrap();
            assert_eq!(brew_at(&prefix, "claude").is_some(), available);
        }
        symlink("broken", bin.join("claude")).unwrap();
        assert_eq!(brew_at(&prefix, "claude"), None);
    }

    #[test]
    fn installation_detects_its_own_new_cli_and_never_adopts_a_racing_alternative() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let workspace = root.join("workspace");
        crate::store::private_directory(&workspace).unwrap();
        let registry = Registry::load(&workspace);
        let bin = root.join("bin");
        fs::create_dir(&bin).unwrap();
        let program = bin.join("brew");
        let run = |body: &str, timeout: Duration| {
            // Only cp opens the executable for writing. Concurrent test
            // forks inheriting a writable descriptor can cause ETXTBSY on Linux.
            let source = program.with_extension("source");
            fs::write(
                &source,
                format!("#!/bin/sh\nset -eu\n[ \"$*\" = 'install --cask claude-code' ]\n{body}\n"),
            )
            .unwrap();
            let copy = Command::new("/bin/cp")
                .env_clear()
                .arg(source)
                .arg(&program)
                .output()
                .unwrap();
            assert!(copy.status.success(), "{copy:?}");
            fs::set_permissions(&program, fs::Permissions::from_mode(0o755)).unwrap();
            registry.install_candidate(
                "claude",
                &root,
                &root,
                || {
                    discover(
                        "claude",
                        None,
                        &[&root],
                        [root.join("preferred"), bin.clone()].into_iter(),
                        None,
                    )
                },
                timeout,
            )
        };
        let limit = Duration::from_secs(5);
        // A concurrent installation prevents even starting the new command.
        let lock = registry.importing.lock().unwrap();
        assert_eq!(run("exit 77", limit), Err(Error::Busy));
        drop(lock);
        assert_eq!(run("exit 77", limit), Err(Error::Transport));
        assert_eq!(
            run("exec /bin/sleep 10", Duration::ZERO),
            Err(Error::Uncertain)
        );
        assert_eq!(run("exit 0", limit), Err(Error::Unsupported));

        // Inert executables outside the search path. The test program
        // installs only symlinks beneath its disposable prefix.
        let first = root.join("2.1.353/claude");
        let other = root.join("3.0.0/claude");
        for file in [&first, &other] {
            fs::create_dir(file.parent().unwrap()).unwrap();
            fs::write(file, b"inert").unwrap();
            fs::set_permissions(file, fs::Permissions::from_mode(0o755)).unwrap();
        }
        fs::create_dir(root.join("preferred")).unwrap();
        let publish = r#"/bin/ln -s ../2.1.353/claude "$HOME/bin/claude""#;
        assert_eq!(run(publish, limit), Ok((first, "2.1.353".into())));
        fs::remove_file(bin.join("claude")).unwrap();
        let shadow = format!("{publish}\n/bin/ln -s ../3.0.0/claude \"$HOME/preferred/claude\"");
        assert_eq!(run(&shadow, limit), Err(Error::Stale));
        fs::remove_file(bin.join("claude")).unwrap();
        assert_eq!(run("exit 77", limit), Err(Error::Stale));
        assert!(registry.installation("claude").is_none());
        assert!(!workspace.join("artifacts").exists());
    }
}
