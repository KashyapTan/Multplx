//! A single settled quit may authorize its exact Homebrew successor. The
//! regular manual recovery path continues to use the bundle build number.
use super::*;
use std::io::Read;

const ORIGIN: &str = "com.kashyaptan.multplx.brew";
const MACOS: &str = "libexec/Multplx.app/Contents/MacOS";
const MAX_RECEIPT: u64 = 1024 * 1024;

#[derive(Clone, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub(crate) struct BrewHandoff {
    id: String,
    epoch: u64,
    pair: String,
    generations: [u64; 2],
    settled: Option<u64>,
}

fn number(s: &str) -> Option<u64> {
    let n = s.parse::<u64>().ok()?;
    (n > 0 && n.to_string() == s).then_some(n)
}

pub(crate) fn offered(id: &str) -> Option<u64> {
    let (version, nonce) = id.strip_prefix("brew-")?.split_once('-')?;
    (nonce.len() == 36
        && nonce.bytes().enumerate().all(|(i, b)| {
            if matches!(i, 8 | 13 | 18 | 23) {
                b == b'-'
            } else {
                b.is_ascii_hexdigit()
            }
        }))
    .then(|| number(version))
    .flatten()
}

struct Keg {
    prefix: PathBuf,
    version: u64,
}

impl Keg {
    fn pair(app: &Installation, host: &Installation) -> Option<Self> {
        let macos = host.resolved.parent()?;
        let keg = macos.ancestors().nth(4)?;
        let prefix = keg.ancestors().nth(3)?;
        if app.origin != ORIGIN
            || host.origin != ORIGIN
            || app.protocol != host.protocol
            || app.version != host.version
            || build(app)? == 0
            || host.resolved != macos.join("multplx-host")
            || app.resolved != macos.join("Multplx")
            || macos != keg.join(MACOS)
            || !prefix.is_absolute()
            || prefix.parent().is_none()
            || keg.parent()? != prefix.join("Cellar/multplx")
        {
            return None;
        }
        Some(Self {
            prefix: prefix.to_owned(),
            version: number(keg.file_name()?.to_str()?)?,
        })
    }

    // Reconfirm opt and the local source receipt at both ends. The old
    // installation can be physically gone by the time the new owner starts.
    fn linked(&self) -> bool {
        let keg = self
            .prefix
            .join("Cellar/multplx")
            .join(self.version.to_string());
        if self.prefix.join("opt/multplx").canonicalize().ok().as_ref() != Some(&keg) {
            return false;
        }
        let path = keg.join("INSTALL_RECEIPT.json");
        let Ok(meta) = path.symlink_metadata() else {
            return false;
        };
        if !meta.is_file()
            || meta.len() > MAX_RECEIPT
            || path.canonicalize().ok().as_ref() != Some(&path)
        {
            return false;
        }
        let mut bytes = Vec::new();
        if std::fs::File::open(&path)
            .and_then(|f| f.take(MAX_RECEIPT + 1).read_to_end(&mut bytes))
            .is_err()
            || bytes.len() as u64 != meta.len()
        {
            return false;
        }
        let Ok(value) = serde_json::from_slice::<Value>(&bytes) else {
            return false;
        };
        let source = &value["source"];
        source["tap"]
            .as_str()
            .is_some_and(|tap| tap.eq_ignore_ascii_case("kashyaptan/multplx"))
            && source["spec"] == "stable"
            && source["versions"]["stable"].as_str().and_then(number) == Some(self.version)
    }
}

impl BrewHandoff {
    pub(crate) fn settle(&mut self, id: &str, cursor: u64) {
        if self.id == id {
            self.settled = cursor.checked_add(1);
        }
    }

    pub(crate) fn resumes(&self, epoch: u64, cursor: u64) -> bool {
        self.epoch.checked_add(1) == Some(epoch) && self.settled == Some(cursor)
    }
}

impl Upgrades {
    pub(crate) fn prepare_brew(&self, id: &str, epoch: u64) -> Result<Option<BrewHandoff>, String> {
        if !id.starts_with("brew-") {
            return Ok(None);
        }
        let version = offered(id).ok_or(STALE)?;
        if !self.bundle_current() || self.owner_pid != Some(std::process::id()) {
            return Err(STALE.into());
        }
        let pair = BUNDLE.map(|k| self.components[k].active.as_ref().expect("current pair"));
        let old = Keg::pair(pair[0], pair[1]).ok_or(LINEAGE)?;
        if old.version >= version || !old.linked() {
            return Err(STALE.into());
        }
        Ok(Some(BrewHandoff {
            id: id.into(),
            epoch,
            pair: digest(pair),
            generations: BUNDLE.map(|k| self.components[k].generation),
            settled: None,
        }))
    }

    pub(crate) fn confirm_brew(
        &mut self,
        handoff: &BrewHandoff,
        action: &UpdateAction,
        agents: &[Agent],
    ) -> Result<String, String> {
        let UpdateAction::ConfirmHomebrew {
            expected,
            handoff_id,
            app_sha256,
            runtime_sha256,
        } = action
        else {
            return Err(STALE.into());
        };
        let version = offered(handoff_id).ok_or(STALE)?;
        if handoff.id != *handoff_id
            || handoff.settled.is_none()
            || self.expected("app") != *expected
            || self.recovery.is_some()
            || self.owner_pid.is_none_or(|pid| !prior_gone(pid))
        {
            return Err(STALE.into());
        }
        let pair = |key: &str| -> Result<(&Installation, &Installation), String> {
            let c = self.components.get(key).ok_or(STALE)?;
            Ok((
                c.active.as_ref().ok_or(STALE)?,
                c.observed.as_ref().ok_or(STALE)?,
            ))
        };
        let (old_app, app) = pair("app")?;
        let (old_host, host) = pair("runtime")?;
        let old = Keg::pair(old_app, old_host).ok_or(LINEAGE)?;
        let new = Keg::pair(app, host).ok_or(LINEAGE)?;
        if handoff.pair != digest([old_app, old_host])
            || old.prefix != new.prefix
            || new.version != version
            || old.version >= new.version
            || !new.linked()
            || app.sha256 != *app_sha256
            || host.sha256 != *runtime_sha256
            || old_app.protocol != app.protocol
        {
            return Err(STALE.into());
        }
        let mut next = self.clone();
        for (id, generation) in BUNDLE.into_iter().zip(handoff.generations) {
            let c = next.components.get_mut(id).ok_or(STALE)?;
            if Some(c.generation) != generation.checked_add(1) {
                return Err(STALE.into());
            }
            // Bottle build timestamps can precede a local source build.
            // The exact authenticated formula version supplies order here.
            if c.phase == Phase::Blocked && c.reason.as_deref() == Some(BUILD_ORDER) {
                c.phase = Phase::Changed;
                c.reason = None;
            }
            if c.phase != Phase::Changed {
                return Err(STALE.into());
            }
        }
        let recover = UpdateAction::Recover {
            component: "app".into(),
            expected: next.expected("app"),
            approve_codex_hooks: false,
        };
        let result = next.apply(&recover, agents)?;
        *self = next;
        Ok(result)
    }
}

#[cfg(test)]
pub(crate) mod tests;
