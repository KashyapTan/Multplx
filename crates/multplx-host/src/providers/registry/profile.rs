//! A capability belongs to the verified adapter, never a CLI found on PATH.
//! Production cannot currently isolate Codex sessions and configuration while
//! borrowing the active CLI login. The controlled peer simulates that contract
//! with its own empty directory. Never inspect or link a user's credentials.

use super::{Config, Error, Registry, location};
use crate::store::private_directory_handle;
use sha2::{Digest, Sha256};
use std::os::unix::fs::MetadataExt;

impl Registry {
    pub(crate) fn supports_cli_login(provider: &str) -> bool {
        cfg!(all(feature = "host-fixtures", debug_assertions))
            && provider == "codex"
            && option_env!("MULTPLX_TEST_CLI_PROFILE") == Some("1")
            && option_env!("MULTPLX_TEST_CODEX_SHA256").is_some_and(|s| s.len() == 64)
    }

    pub(crate) fn use_cli_profile(
        &self,
        config: &mut Config,
        expected: Option<&str>,
    ) -> Result<(), Error> {
        if !Self::supports_cli_login(&config.provider)
            || config.logout
            || (expected.is_none() && (!config.probe || config.usage_only))
        {
            return Err(Error::Unsupported);
        }
        let id = &config.provider;
        let installed = self.selected(id)?.ok_or(Error::Unsupported)?;
        if installed.release.order != 0
            || installed.release.sha256 != config.sha256
            || installed.executable() != config.executable
            || installed.profile() != config.home
        {
            return Err(Error::Stale);
        }
        let profile = location(&self.root, id).join("cli-profile");
        if profile.starts_with(&config.cwd) || config.cwd.starts_with(&profile) {
            return Err(Error::Policy);
        }
        let directory =
            private_directory_handle(&profile, expected.is_none()).map_err(|_| Error::Auth)?;
        let meta = directory.metadata().map_err(|_| Error::Auth)?;
        let mut digest = Sha256::new();
        digest.update(profile.as_os_str().as_encoded_bytes());
        digest.update(meta.dev().to_le_bytes());
        digest.update(meta.ino().to_le_bytes());
        let binding = format!("{:x}", digest.finalize());
        if expected.is_some_and(|previous| previous != binding) {
            return Err(Error::Auth);
        }
        config.home = profile;
        config.existing_codex = Some(binding);
        Ok(())
    }
}
