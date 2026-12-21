//! Only the explicit installation operation may change the user's Homebrew
//! prefix. Never upgrade, force-link or replace a detected installation.
use super::{Error, Registry, detect, standard_home};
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

pub(super) fn brew(provider: &str) -> Option<PathBuf> {
    standard_home().ok()?;
    let prefix = Path::new("/opt/homebrew");
    if !vacant(&destination(&prefix.join("bin"), provider)?) {
        return None;
    }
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
        .args(["install", "--cask", cask(provider)?])
        .process_group(0)
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .stderr(Stdio::null());
    Ok(command)
}

impl Registry {
    pub(crate) fn install_with_homebrew(
        &self,
        provider: &str,
        allow_replacement: bool,
        allow_downgrade: bool,
    ) -> Result<(), Error> {
        let home = standard_home()?;
        let program = brew(provider).ok_or(Error::Unsupported)?;
        let installed =
            destination(Path::new("/opt/homebrew/bin"), provider).ok_or(Error::Unsupported)?;
        let mut command = installation(&program, provider, &home)?;
        {
            let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
            if !self.root.is_absolute()
                || detect(provider).active().is_some()
                || !vacant(&installed)
            {
                return Err(Error::Stale);
            }
            let mut child = command.spawn().map_err(|_| Error::Transport)?;
            let until = Instant::now() + Duration::from_secs(600);
            loop {
                match child.try_wait() {
                    Ok(Some(status)) if status.success() => break,
                    Ok(Some(_)) => return Err(Error::Transport),
                    Ok(None) if Instant::now() < until => {
                        std::thread::sleep(Duration::from_millis(200))
                    }
                    _ => {
                        if let Some(group) = rustix::process::Pid::from_raw(child.id() as i32) {
                            rustix::process::kill_process_group(
                                group,
                                rustix::process::Signal::TERM,
                            )
                            .ok();
                        }
                        let _ = child.kill();
                        let _ = child.wait();
                        return Err(Error::Uncertain);
                    }
                }
            }
        }
        let found = detect(provider);
        let (path, version) = found.active().ok_or(Error::Unsupported)?;
        if installed.canonicalize().as_deref().ok() != Some(path) {
            return Err(Error::Stale);
        }
        self.adopt_checked(
            provider,
            path,
            Some(version),
            allow_replacement,
            allow_downgrade,
        )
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
}
