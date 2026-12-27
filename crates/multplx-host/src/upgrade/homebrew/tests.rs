use super::*;
use std::{
    fs,
    os::unix::fs::symlink,
    path::Path,
    process::{Command, Stdio},
};

pub(crate) const ID: &str = "brew-42-11223344-1234-4234-A234-123456789ABC";

pub(crate) fn install(prefix: &Path, version: u64, build: u64) -> Runtime {
    let keg = prefix.join(format!("Cellar/multplx/{version}"));
    fs::create_dir_all(keg.join("libexec")).unwrap();
    fs::create_dir_all(prefix.join("opt")).unwrap();
    let opt = prefix.join("opt/multplx");
    if opt.is_symlink() {
        fs::remove_file(&opt).unwrap();
    }
    symlink(&keg, &opt).unwrap();
    fs::write(keg.join("INSTALL_RECEIPT.json"),json!({"source":{"tap":"KashyapTan/multplx","spec":"stable","versions":{"stable":version.to_string()}}}).to_string()).unwrap();
    Runtime::test_brew(&keg.join("libexec"), build)
}

fn prior_pid() -> u32 {
    let mut child = Command::new("/bin/cat")
        .env_clear()
        .stdin(Stdio::null())
        .stdout(Stdio::null())
        .spawn()
        .unwrap();
    assert!(child.wait().unwrap().success());
    child.id()
}

fn prior(prefix: &Path) -> (Upgrades, BrewHandoff) {
    let mut state = Upgrades::default();
    state.inspect(install(prefix, 41, 300).observe(), |_| None, &[]);
    assert!(state.prepare_brew("not-an-update", 3).unwrap().is_none());
    for id in [
        "brew-42-",
        "brew-42-fake",
        "brew-042-11223344-1234-4234-A234-123456789ABC",
        "brew-41-11223344-1234-4234-A234-123456789ABC",
        "brew-40-11223344-1234-4234-A234-123456789ABC",
    ] {
        assert!(state.prepare_brew(id, 3).is_err());
    }
    let mut handoff = state.prepare_brew(ID, 3).unwrap().unwrap();
    handoff.settle("other", 15);
    assert!(!handoff.resumes(4, 16));
    handoff.settle(ID, 15);
    assert!(handoff.resumes(4, 16));
    assert!(!handoff.resumes(5, 16));
    assert!(!handoff.resumes(4, 17));
    state.owner_pid = Some(prior_pid());
    (state, handoff)
}

pub(crate) fn command(state: &Upgrades) -> UpdateAction {
    UpdateAction::ConfirmHomebrew {
        expected: state.expected("app"),
        handoff_id: ID.into(),
        app_sha256: state.components["app"]
            .observed
            .as_ref()
            .unwrap()
            .sha256
            .clone(),
        runtime_sha256: state.components["runtime"]
            .observed
            .as_ref()
            .unwrap()
            .sha256
            .clone(),
    }
}

#[test]
fn approved_keg_orders_both_images_once_even_if_bottle_was_built_earlier() {
    for build in [200, 301] {
        let temp = tempfile::tempdir().unwrap();
        let (mut state, handoff) = prior(temp.path());
        let new = install(temp.path(), 42, build);
        state.inspect(new.observe(), |_| None, &[]);
        if build == 200 {
            let manual = UpdateAction::Recover {
                component: "runtime".into(),
                expected: state.expected("app"),
                approve_codex_hooks: false,
            };
            assert!(state.apply(&manual, &[]).is_err());
        }
        let confirm = command(&state);
        state.confirm_brew(&handoff, &confirm, &[]).unwrap();
        assert!(state.bundle_current());
        assert!(state.confirm_brew(&handoff, &confirm, &[]).is_err());
        for _ in 0..2 {
            state = serde_json::from_slice(&serde_json::to_vec(&state).unwrap()).unwrap();
            state.inspect(new.observe(), |_| None, &[]);
            assert!(state.bundle_current());
            assert_eq!(
                state.components["app"].active.as_ref().unwrap().version,
                format!("1.2.3 ({build})")
            );
        }
    }
}

#[test]
fn handoff_refuses_substitution_replay_downgrade_wrong_tap_or_prior_owner() {
    let temp = tempfile::tempdir().unwrap();
    let other = tempfile::tempdir().unwrap();
    let (state, handoff) = prior(temp.path());
    for (root, version) in [
        (temp.path(), 40),
        (temp.path(), 41),
        (temp.path(), 43),
        (other.path(), 42),
    ] {
        let mut candidate = state.clone();
        candidate.inspect(install(root, version, 301).observe(), |_| None, &[]);
        assert!(
            candidate
                .confirm_brew(&handoff, &command(&candidate), &[])
                .is_err()
        );
    }
    let mut candidate = state.clone();
    let new = install(temp.path(), 42, 301);
    candidate.inspect(new.observe(), |_| None, &[]);
    let action = command(&candidate);
    for i in 0..7 {
        let mut next = candidate.clone();
        let mut request = action.clone();
        let UpdateAction::ConfirmHomebrew {
            expected,
            handoff_id,
            app_sha256,
            runtime_sha256,
        } = &mut request
        else {
            unreachable!()
        };
        match i {
            0 => expected.push('a'),
            1 => handoff_id.replace_range(8..9, "0"),
            2 => app_sha256.clear(),
            3 => runtime_sha256.clear(),
            4 => next.owner_pid = Some(std::process::id()),
            5 => {
                next.components
                    .get_mut("runtime")
                    .unwrap()
                    .observed
                    .as_mut()
                    .unwrap()
                    .origin = "unbundled".into()
            }
            _ => next.components.get_mut("app").unwrap().generation += 1,
        }
        if i >= 5 {
            *expected = next.expected("app");
        }
        let before = next.clone();
        assert!(next.confirm_brew(&handoff, &request, &[]).is_err());
        assert_eq!(next, before);
    }
    let receipt = temp.path().join("Cellar/multplx/42/INSTALL_RECEIPT.json");
    fs::write(
        &receipt,
        br#"{"source":{"tap":"elsewhere/multplx","spec":"stable","versions":{"stable":"42"}}}"#,
    )
    .unwrap();
    assert!(candidate.confirm_brew(&handoff, &action, &[]).is_err());
    fs::remove_file(receipt).unwrap();
    assert!(candidate.confirm_brew(&handoff, &action, &[]).is_err());
}

impl Upgrades {
    pub(crate) fn simulate_previous_owner_exit(&mut self) {
        self.owner_pid = Some(prior_pid());
    }
}
