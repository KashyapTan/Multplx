//! Signed UI tests opt in per workspace. Never search the machine or PATH.
//! Use the same compile-time pin and adoption checks as the host tests.
use super::super::{Release, checked_file, digest, private};
use super::{Candidate, Detection};
use std::path::PathBuf;

pub(super) fn detect(provider: &str) -> Option<Detection> {
    if provider != "codex" || option_env!("MULTPLX_TEST_CLI_PROFILE") != Some("1") {
        return None;
    }
    let profile = PathBuf::from(std::env::var_os("MULTPLX_LIBRARY_FIXTURE_HOME")?);
    let root = profile.parent()?;
    if !profile.ends_with("user") || !root.file_name()?.to_str()?.starts_with("mx-ui-") {
        return None;
    }
    let controls = root.join(".host-e2e");
    for dir in [root, &profile, &controls] {
        private(dir).ok()?;
    }
    checked_file(&controls.join("discover-codex")).ok()?;
    let path = controls.join("codex");
    let release = Release::identify(provider, &path).ok()?;
    let hash = digest(&mut checked_file(&path).ok()?).ok()?;
    if release.sha256 != hash || Some(hash.as_str()) != option_env!("MULTPLX_TEST_CODEX_SHA256") {
        return None;
    }
    Some(Detection {
        candidate: Some(Candidate {
            alias: path.clone(),
            requires_download: false,
            path,
            version: release.version.to_owned(),
            origin: "path",
        }),
        cli_profile: Some(true),
        ..Detection::default()
    })
}
