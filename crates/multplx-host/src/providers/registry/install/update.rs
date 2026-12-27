//! A user action can update the selected, authenticated CLI in place.
//! Do not follow PATH, guess a package manager, or switch release channels.
use super::*;
use crate::{protocol::ProviderUpdate, upgrade::Installation};
use sha2::{Digest, Sha256};
use std::io::Read;
use std::os::unix::fs::OpenOptionsExt;

mod cask_refresh;
mod codex;
#[cfg(test)]
mod tests;

#[derive(Debug, PartialEq)]
enum Owner {
    Homebrew(&'static str),
    Codex,
    Claude,
    Cursor,
}

struct Plan {
    owner: Owner,
    version: String,
    executable: PathBuf,
    expected: String,
}

fn points_at(link: &Path, file: &Path) -> bool {
    link.symlink_metadata().is_ok_and(|m| m.is_symlink())
        && link.canonicalize().as_deref().ok() == Some(file)
}

fn trusted(path: &Path) -> bool {
    path.canonicalize().as_deref().ok() == Some(path)
        && path.metadata().is_ok_and(|meta| {
            meta.is_file()
                && meta.mode() & 0o002 == 0
                && matches!(meta.uid(), id if id == 0 || id == rustix::process::geteuid().as_raw())
        })
}

fn read_bounded(path: &Path, limit: u64) -> Option<Vec<u8>> {
    trusted(path).then_some(())?;
    let mut bytes = Vec::new();
    std::fs::OpenOptions::new()
        .read(true)
        .custom_flags(nix::libc::O_NOFOLLOW | nix::libc::O_NONBLOCK)
        .open(path)
        .ok()?
        .take(limit + 1)
        .read_to_end(&mut bytes)
        .ok()?;
    (bytes.len() as u64 <= limit).then_some(bytes)
}

fn cask_owner(root: &Path, version: &str) -> Option<()> {
    let bytes = read_bounded(&root.join(".metadata/INSTALL_RECEIPT.json"), 65536)?;
    let receipt: serde_json::Value = serde_json::from_slice(&bytes).ok()?;
    let source = &receipt["source"];
    (source["tap"] == "homebrew/cask" && source["version"] == version).then_some(())
}

fn homebrew(provider: &str, installed: &Installation, prefix: &Path) -> Option<(Owner, PathBuf)> {
    let public = destination(&prefix.join("bin"), provider)?;
    if installed.path != public {
        return None;
    }
    let room = prefix.join("Caskroom");
    let name = if provider == "claude"
        && installed
            .resolved
            .starts_with(room.join("claude-code@latest"))
    {
        "claude-code@latest"
    } else {
        cask(provider).ok()?
    };
    let root = room.join(name);
    let directory = root.join(&installed.version);
    let file = directory.join(match provider {
        "codex" => "bin/codex",
        "claude" => "claude",
        "cursor" => "dist-package/node",
        _ => return None,
    });
    let target = if provider == "cursor" {
        file.with_file_name("cursor-agent")
    } else {
        file.clone()
    };
    if file != installed.resolved || !points_at(&public, &target) {
        return None;
    }
    let brew = manager(prefix)?;
    if brew != prefix.join("bin/brew") && brew != prefix.join("Homebrew/bin/brew") {
        return None;
    }
    cask_owner(&root, &installed.version)?;
    Some((Owner::Homebrew(name), brew))
}

fn native(provider: &str, installed: &Installation, home: &Path) -> Option<(Owner, PathBuf)> {
    let bin = home.join(".local/bin");
    if bin.canonicalize().as_deref().ok() != Some(bin.as_path()) {
        return None;
    }
    let path = &installed.path;
    let file = &installed.resolved;
    match provider {
        "codex" => codex::owner(installed, home),
        "claude"
            if *path == bin.join("claude")
                && *file
                    == home
                        .join(".local/share/claude/versions")
                        .join(&installed.version)
                && points_at(path, file) =>
        {
            Some((Owner::Claude, file.clone()))
        }
        "cursor" => {
            let dir = home
                .join(".local/share/cursor-agent/versions")
                .join(&installed.version);
            let aliases = [bin.join("agent"), bin.join("cursor-agent")];
            let target = dir.join("cursor-agent");
            let profile = environment::profile(provider, home).ok()?;
            // The updater owns both names. Never let it displace another CLI,
            // a pending dispatcher switch, or even a broken public alias.
            if *file != dir.join("node")
                || !aliases.contains(path)
                || !points_at(path, &target)
                || !vacant(&profile.join("grok-switch.json"))
                || !aliases.iter().all(|p| vacant(p) || points_at(p, &target))
            {
                return None;
            }
            Some((Owner::Cursor, file.clone()))
        }
        _ => None,
    }
}

impl Plan {
    fn for_selection(
        provider: &str,
        installed: &Installation,
        home: &Path,
        prefix: &Path,
    ) -> Option<Self> {
        // The native environment is allowlisted. Do not erase an explicit
        // Claude prohibition when the launcher supplied it outside settings.
        if provider == "claude"
            && !cfg!(test)
            && std::env::var_os("DISABLE_UPDATES")
                .is_some_and(|value| value != "0" && value != "false")
        {
            return None;
        }
        if !crate::providers::version::supported(provider, &installed.version)
            || !trusted(&installed.resolved)
        {
            return None;
        }
        let (owner, executable) =
            homebrew(provider, installed, prefix).or_else(|| native(provider, installed, home))?;
        let m = executable.metadata().ok()?;
        let bytes = serde_json::to_vec(&(
            provider,
            installed,
            &executable,
            m.dev(),
            m.ino(),
            m.ctime(),
            m.ctime_nsec(),
        ))
        .ok()?;
        Some(Self {
            owner,
            version: installed.version.clone(),
            executable,
            expected: format!("{:x}", Sha256::digest(bytes)),
        })
    }

    fn offer(self) -> ProviderUpdate {
        let channel = match self.owner {
            Owner::Homebrew(_) => "homebrew",
            Owner::Codex => "codex_native",
            Owner::Claude => "claude_native",
            Owner::Cursor => "cursor_native",
        };
        ProviderUpdate {
            channel: channel.into(),
            expected: self.expected,
        }
    }

    fn command(&self, provider: &str, home: &Path, expected: &str) -> Result<Command, Error> {
        if expected != self.expected {
            return Err(Error::Stale);
        }
        if let Owner::Homebrew(name) = self.owner {
            let mut cmd = package_command(&self.executable, provider, home)?;
            cmd.env("HOMEBREW_NO_INSTALLED_DEPENDENTS_CHECK", "1")
                .args(["upgrade", "--cask", name]);
            return Ok(cmd);
        }
        let mut cmd = Command::new(&self.executable);
        environment::configure_native(&mut cmd, provider, home)?;
        cmd.env("PATH", "/usr/bin:/bin:/usr/sbin:/sbin")
            .current_dir("/")
            .process_group(0)
            .stdin(Stdio::null())
            .stdout(Stdio::null())
            .stderr(Stdio::null());
        // An explicit data root can give Claude's updater a different
        // versions directory. Never install over a second native selection.
        if self.owner == Owner::Claude
            && cmd.get_envs().any(|(key, value)| {
                key == "XDG_DATA_HOME"
                    && value.is_some_and(|p| Path::new(p) != home.join(".local/share"))
            })
        {
            return Err(Error::Unsupported);
        }
        if self.owner == Owner::Codex {
            codex::configure(&mut cmd, home)?;
        } else if self.owner == Owner::Cursor {
            cmd.env("CURSOR_INVOKED_AS", "cursor-agent")
                .arg(self.executable.with_file_name("index.js"));
        }
        cmd.arg("update");
        Ok(cmd)
    }
}

impl Registry {
    fn update_plan(&self, provider: &str, home: &Path) -> Option<Plan> {
        let installed = self.installation(provider)?;
        Plan::for_selection(provider, &installed, home, Path::new(PREFIX))
    }

    // Display only. The enclosing snapshot already verified the installed
    // release. Do not rescan the Cursor tree or reread a receipt per frame.
    pub(crate) fn cached_update_offer(&self, provider: &str) -> Option<ProviderUpdate> {
        let home = self.profile_home.as_deref()?;
        let installed = {
            let slots = self.slots.read().ok()?;
            super::super::identity(provider, slots.get(provider)?.as_ref().ok()?.as_ref()?)
        };
        let mut cache = self.update_offers.lock().ok()?;
        if let Some((selected, offer)) = cache.get(provider)
            && installed == *selected
        {
            return offer.clone();
        }
        let offer =
            Plan::for_selection(provider, &installed, home, Path::new(PREFIX)).map(Plan::offer);
        cache.insert(provider.into(), (installed, offer.clone()));
        offer
    }

    pub(crate) fn update_offer(&self, provider: &str) -> Option<ProviderUpdate> {
        self.update_offers.lock().ok()?.remove(provider);
        self.update_plan(provider, self.profile_home.as_deref()?)
            .map(Plan::offer)
    }

    pub(crate) fn update_cli(&self, provider: &str, expected: &str) -> Result<(), Error> {
        let home = standard_home()?;
        let _guard = self.importing.try_lock().map_err(|_| Error::Busy)?;
        let plan = self.update_plan(provider, &home).ok_or(Error::Stale)?;
        let command = plan.command(provider, &home, expected)?;
        let timeout = Duration::from_secs(600);
        if matches!(plan.owner, Owner::Homebrew(_)) {
            return plan.upgrade_cask(provider, &home, Path::new(PREFIX), command, || {
                self.update_plan(provider, &home)
                    .is_some_and(|p| p.expected == expected)
            });
        }
        // Native launches use the same verified process owner as version
        // probes. An installation digest can name the entire tree, so pass
        // the executable hash to the guard and recheck the linked selection.
        let selected = self.selected(provider)?.ok_or(Error::Stale)?;
        if selected.executable() != plan.executable {
            return Err(Error::Stale);
        }
        let guard = std::env::current_exe().map_err(|_| Error::Transport)?;
        let (exit, _) =
            crate::owner::Guard::spawn_verified_probe(&guard, command, &selected.release.sha256)
                .and_then(|mut child| child.finish_probe(timeout, || false))
                .map_err(|_| Error::Uncertain)?;
        if exit.code == Some(0) {
            Ok(())
        } else {
            Err(Error::Transport)
        }
    }
}
