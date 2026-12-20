//! Safe mode does not suppress managed hooks or mandatory plugins. Check
//! local policy before starting even a status child. The adapter also
//! checks the actual effective settings and hook listing before use.
use super::*;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct Managed {
    #[serde(default)]
    spinner_tips_enabled: bool,
    #[serde(default)]
    show_turn_duration: bool,
    #[serde(default)]
    auto_memory_enabled: bool,
    #[serde(default = "disabled")]
    disable_claude_ai_connectors: bool,
    #[serde(default = "disabled")]
    disable_all_hooks: bool,
}

fn disabled() -> bool {
    true
}

impl Managed {
    fn validate(self) -> Result<(), Error> {
        // Display options can take either boolean value. The other keys
        // may only agree with the host's restrictive launch settings.
        let _ = (self.spinner_tips_enabled, self.show_turn_duration);
        if self.auto_memory_enabled || !self.disable_claude_ai_connectors || !self.disable_all_hooks
        {
            return Err(Error::ClaudePolicy);
        }
        Ok(())
    }
}

pub(in crate::providers::claude) fn effective(
    response: &Value,
    mut expected: Value,
) -> Result<(), Error> {
    let flags = json!({"source":"flagSettings","settings":expected});
    let sources = response["sources"].as_array().ok_or(Error::Policy)?;
    match sources.as_slice() {
        [source] if source == &flags => (),
        [source, policy] if source == &flags && policy["source"] == "policySettings" => {
            let settings = &policy["settings"];
            serde_json::from_value::<Managed>(settings.clone())
                .map_err(|_| Error::ClaudePolicy)?
                .validate()?;
            for (k, v) in settings.as_object().ok_or(Error::ClaudePolicy)? {
                expected[k] = v.clone();
            }
        }
        _ if sources.iter().any(|s| s["source"] == "policySettings") => {
            return Err(Error::ClaudePolicy);
        }
        _ => return Err(Error::Policy),
    }
    if response["effective"] != expected {
        return Err(Error::Policy);
    }
    Ok(())
}

#[cfg(any(test, target_os = "macos"))]
mod local {
    use super::*;
    use rustix::fs::{Mode, OFlags, open};
    use std::{fs::File, io::Read};

    pub(super) const LIMIT: u64 = 64 * 1024;

    fn trusted(path: &Path, meta: &fs::Metadata, owner: u32) -> bool {
        meta.uid() == owner
            && meta.mode() & 0o022 == 0
            && path.canonicalize().as_deref().ok() == Some(path)
    }

    fn check_file(path: &Path, owner: u32) -> Result<(), Error> {
        if !path.symlink_metadata().is_ok_and(|m| m.is_file()) {
            return Err(Error::ClaudePolicy);
        }
        let flags = OFlags::CLOEXEC | OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK;
        let file = File::from(open(path, flags, Mode::empty()).map_err(|_| Error::ClaudePolicy)?);
        let meta = file.metadata().map_err(|_| Error::ClaudePolicy)?;
        if !meta.is_file()
            || meta.nlink() != 1
            || !trusted(path, &meta, owner)
            || meta.len() > LIMIT
        {
            return Err(Error::ClaudePolicy);
        }
        let mut bytes = Vec::new();
        file.take(LIMIT + 1)
            .read_to_end(&mut bytes)
            .map_err(|_| Error::ClaudePolicy)?;
        if bytes.len() as u64 != meta.len() || bytes.trim_ascii_start().first() != Some(&b'{') {
            return Err(Error::ClaudePolicy);
        }
        serde_json::from_slice::<Managed>(&bytes)
            .map_err(|_| Error::ClaudePolicy)?
            .validate()
    }

    // A cache is not a policy waiver. Only a plain settings object with
    // the same inert keys may proceed to the independent in-process checks.
    // Unknown envelopes, stale account credentials and redirected files
    // cannot stand in for the vendor's effective settings.
    pub(in crate::providers::claude::profile) fn check_cached(profile: &Path) -> Result<(), Error> {
        let cache = profile.join("remote-settings.json");
        if exists(&cache)? {
            check_file(&cache, rustix::process::geteuid().as_raw())?;
        }
        Ok(())
    }

    pub(in crate::providers::claude::profile) fn check(dir: &Path) -> Result<(), Error> {
        let owner = if cfg!(test) {
            rustix::process::geteuid().as_raw()
        } else {
            0
        };
        let file = dir.join("managed-settings.json");
        if exists(&file)? {
            check_file(&file, owner)?;
        }
        let dropins = dir.join("managed-settings.d");
        if exists(&dropins)? {
            let meta = dropins
                .symlink_metadata()
                .map_err(|_| Error::ClaudePolicy)?;
            if !meta.is_dir() || !trusted(&dropins, &meta, owner) {
                return Err(Error::ClaudePolicy);
            }
            for (count, entry) in fs::read_dir(dropins)
                .map_err(|_| Error::ClaudePolicy)?
                .enumerate()
            {
                let path = entry.map_err(|_| Error::ClaudePolicy)?.path();
                if count >= 32 || path.extension().is_none_or(|ext| ext != "json") {
                    return Err(Error::ClaudePolicy);
                }
                check_file(&path, owner)?;
            }
        }
        Ok(())
    }
}
#[cfg(any(test, target_os = "macos"))]
pub(super) use local::{check, check_cached};

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn cached_policy_keeps_the_same_limits_and_refuses_unrecognized_envelopes() {
        let temp = tempfile::tempdir().unwrap();
        let profile = temp.path().canonicalize().unwrap();
        let path = profile.join("remote-settings.json");
        for valid in [
            "{}",
            r#"{"spinnerTipsEnabled":true,"autoMemoryEnabled":false}"#,
            r#"{"disableAllHooks":true,"disableClaudeAiConnectors":true}"#,
        ] {
            fs::write(&path, valid).unwrap();
            assert_eq!(check_cached(&profile), Ok(()));
        }
        for invalid in [
            r#"{"disableAllHooks":false}"#,
            r#"{"settings":{}}"#,
            r#"{"hooks":{}}"#,
            r#"{"policyHelper":{}}"#,
        ] {
            fs::write(&path, invalid).unwrap();
            assert_eq!(check_cached(&profile), Err(Error::ClaudePolicy));
        }
        fs::remove_file(&path).unwrap();
        std::os::unix::fs::symlink("/dev/null", &path).unwrap();
        assert_eq!(check_cached(&profile), Err(Error::ClaudePolicy));
    }

    #[test]
    fn effective_policy_must_match_approved_inputs_and_host_flags() {
        let host = json!({"autoMemoryEnabled":false,"disableAllHooks":true});
        let mut reply = json!({"sources":[{"source":"flagSettings","settings":host},
            {"source":"policySettings","settings":{"spinnerTipsEnabled":false,"disableAllHooks":true}}],
            "effective":{"autoMemoryEnabled":false,"disableAllHooks":true,"spinnerTipsEnabled":false}});
        assert_eq!(effective(&reply, host.clone()), Ok(()));
        reply["effective"]["disableAllHooks"] = json!(false);
        assert_eq!(effective(&reply, host.clone()), Err(Error::Policy));
        reply["sources"][1]["settings"] = json!({"hooks":{}});
        assert_eq!(effective(&reply, host), Err(Error::ClaudePolicy));
    }

    #[test]
    fn benign_documents_allowed_but_ambiguous_or_active_sources_block_launch() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        let folder = dir.join("managed-settings.d");
        let main = dir.join("managed-settings.json");
        fs::create_dir(&folder).unwrap();
        fs::write(&main, b"{}").unwrap();
        assert_eq!(check(&dir), Ok(()));
        fs::write(
            &main,
            br#"{"autoMemoryEnabled":false,"disableClaudeAiConnectors":true}"#,
        )
        .unwrap();
        let extra = folder.join("settings.json");
        fs::write(
            &extra,
            br#"{"spinnerTipsEnabled":false,"showTurnDuration":true}"#,
        )
        .unwrap();
        assert_eq!(check(&dir), Ok(()));
        for input in [
            r#"{"hooks":{}}"#,
            r#"{"env":{}}"#,
            r#"{"enabledPlugins":{}}"#,
            r#"{"permissions":{}}"#,
            r#"{"autoMemoryEnabled":true}"#,
            r#"{"autoMemoryEnabled":true,"autoMemoryEnabled":false}"#,
            r#"{"spinnerTipsEnabled":null}"#,
            "[]",
            "{",
        ] {
            fs::write(&extra, input).unwrap();
            assert_eq!(check(&dir), Err(Error::ClaudePolicy));
        }
        fs::write(&extra, vec![b' '; local::LIMIT as usize + 1]).unwrap();
        assert_eq!(check(&dir), Err(Error::ClaudePolicy));
        fs::remove_file(&extra).unwrap();
        std::os::unix::fs::symlink(&main, &extra).unwrap();
        assert_eq!(check(&dir), Err(Error::ClaudePolicy));
    }
}
