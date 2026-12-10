//! Explicit offline retirement of an exact native submission or uncertain local journal.
use super::*;
use std::collections::BTreeMap;

const RETIRED: &str = ".codex-idle-retired.json";
const RETIRE_GUIDANCE: &str = "close any live Codex session owning this home, then use the exact operator_retirement.token from mx-codex-idle.sh --status with --retire-submission";

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
struct Receipt {
    target: Target,
    submitted: Option<Submitted>,
    uncertain: Option<BTreeSet<String>>,
}

impl Receipt {
    fn keys(&self) -> impl Iterator<Item = &str> {
        let prefix_len = self.target.thread.len() + 1;
        self.submitted
            .iter()
            .flat_map(move |receipt| {
                receipt
                    .wakes
                    .iter()
                    .filter_map(move |key| key.get(prefix_len..))
            })
            .chain(self.uncertain.iter().flatten().map(String::as_str))
    }

    fn valid(&self) -> bool {
        self.submitted
            .as_ref()
            .is_none_or(|receipt| submitted_matches(&self.target, receipt))
            && self.uncertain.as_ref().is_none_or(|keys| {
                !keys.is_empty()
                    && keys.len() <= MAX_GROUP_WAKES
                    && keys.iter().all(|key| valid_wake_key(key))
            })
            && match (&self.submitted, &self.uncertain) {
                (Some(submitted), Some(uncertain)) => {
                    submitted.wakes.len() == uncertain.len()
                        && uncertain.iter().all(|key| {
                            submitted
                                .wakes
                                .contains(&format!("{}:{key}", self.target.thread))
                        })
                }
                (None, None) => false,
                _ => true,
            }
    }

    fn token(&self) -> Result<String, String> {
        match &self.submitted {
            Some(submitted) => Ok(submitted.submission_id.clone()),
            None => {
                let receipt = serde_json::to_string(self).map_err(|error| error.to_string())?;
                Ok(format!(
                    "uncertain-{}",
                    multplx_domain::maintainer_override::sha256_text(&receipt)
                ))
            }
        }
    }
}

type Archive = BTreeMap<String, Receipt>;

fn pending_receipt(state: &Path, target: &Target) -> Result<Option<Receipt>, String> {
    let submitted = read_submitted(state, target)?;
    let uncertain = read_uncertain(state)?;
    if submitted.is_none() && uncertain.is_none() {
        return Ok(None);
    }
    let record = Receipt {
        target: target.clone(),
        submitted,
        uncertain,
    };
    if !record.valid() {
        return Err("the native submission and uncertain wake journal disagree".into());
    }
    Ok(Some(record))
}

pub(super) fn marker_exists(state: &Path, name: &str) -> Result<bool, String> {
    match fs::symlink_metadata(state.join(name)) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(error.to_string()),
    }
}

fn read_uncertain(state: &Path) -> Result<Option<BTreeSet<String>>, String> {
    if !marker_exists(state, UNCERTAIN)? {
        return Ok(None);
    }
    let bytes = multplx_core::filesystem::read_bounded_regular(state.join(UNCERTAIN), 64 * 1024)
        .map_err(|error| error.to_string())?;
    let keys: Vec<String> = serde_json::from_slice(&bytes).map_err(|error| error.to_string())?;
    if keys.is_empty()
        || keys.len() > MAX_GROUP_WAKES
        || !keys.iter().all(|key| valid_wake_key(key))
    {
        return Err("invalid uncertain Codex wake journal".into());
    }
    let count = keys.len();
    let keys = keys.into_iter().collect::<BTreeSet<_>>();
    if keys.len() != count {
        return Err("duplicate keys in uncertain Codex wake journal".into());
    }
    Ok(Some(keys))
}

fn archive(state: &Path) -> Result<Archive, String> {
    if !marker_exists(state, RETIRED)? {
        return Ok(Archive::new());
    }
    let path = state.join(RETIRED);
    if !fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.is_file()) {
        return Err("Codex retirement archive must be a regular file".into());
    }
    let archive: Archive = read_json(&path)?;
    for (token, record) in &archive {
        if !record.valid() || record.token()? != *token {
            return Err("Codex retirement archive contains an invalid receipt".into());
        }
    }
    Ok(archive)
}

pub(super) fn partition(
    state: &Path,
    outstanding: BTreeSet<String>,
) -> Result<(BTreeSet<String>, BTreeSet<String>), String> {
    let retired = archive(state)?;
    let suppressed = retired
        .values()
        .flat_map(Receipt::keys)
        .filter_map(|key| key.split_once(':').map(|(sequence, _)| sequence))
        .collect::<BTreeSet<_>>();
    Ok(outstanding.into_iter().partition(|key| {
        !key.split_once(':')
            .is_some_and(|(sequence, _)| suppressed.contains(sequence))
    }))
}

pub(super) fn candidate_status(
    state: &Path,
    target: Option<&Target>,
) -> Result<Option<serde_json::Value>, String> {
    let Some(target) = target else {
        return Ok(None);
    };
    pending_receipt(state, target)?
        .map(|record| {
            Ok(serde_json::json!({
                "token": record.token()?,
                "thread": record.target.thread,
                "native_submission_id": record.submitted.as_ref().map(|receipt| &receipt.submission_id),
                "wake_keys": record.keys().collect::<BTreeSet<_>>(),
                "recovery": RETIRE_GUIDANCE,
            }))
        })
        .transpose()
}

pub(super) fn retry_replacement_guidance(message: &str) -> String {
    format!("{message}; {RETIRE_GUIDANCE}")
}

fn ensure_no_live_system_owner(state: &Path) -> Result<(), String> {
    match fs::read_to_string(state.join(".lock")) {
        Ok(lock) => {
            let pid = lock
                .trim()
                .parse::<u32>()
                .map_err(|_| "cannot verify a malformed system lock")?;
            if !pid_is_absent(pid) {
                return Err(
                    "close the live system lock owner before retiring a native receipt".into(),
                );
            }
        }
        Err(error) if error.kind() == std::io::ErrorKind::NotFound => {}
        Err(error) => return Err(error.to_string()),
    }
    Ok(())
}

pub(super) fn retire_offline(
    state: &Path,
    token: &str,
    probe: &impl ProcessProbe,
) -> Result<(), String> {
    ensure_no_live_system_owner(state)?;
    let arm = state.join(multplx_backend::codex_managed::ARM_LOCK);
    let _arm = DirectoryLock::acquire_wait(&arm, probe, Duration::from_secs(2))
        .map_err(|e| e.to_string())?;
    let target: Target = read_json(&state.join(TARGET))?;
    verify_prior_owner_exited(&target.owner, probe)?;
    // The bridge can briefly hold its lock while waiting for ARM. Do not wait
    // on it with ARM held; the exact command can be retried after it exits.
    let _bridge = DirectoryLock::try_acquire(state.join(BRIDGE_LOCK), probe)
        .map_err(|error| format!("retry after the prior Codex bridge exits: {error}"))?;
    ensure_no_live_system_owner(state)?;
    let mut archive = archive(state)?;
    let Some(receipt) = pending_receipt(state, &target)? else {
        return if archive.contains_key(token) {
            Ok(())
        } else {
            Err("no exact native or uncertain submission receipt matches that token".into())
        };
    };
    if receipt.token()? != token {
        return Err("retirement token does not match the current retained submission".into());
    }
    if let Some(previous) = archive.get(token) {
        // An interruption can leave the submitted marker after removing its
        // matching uncertainty marker. Finish only that exact retirement.
        if previous.target != receipt.target
            || previous.submitted != receipt.submitted
            || receipt.uncertain.is_some() && previous.uncertain != receipt.uncertain
        {
            return Err("retirement conflicts with an existing archived receipt".into());
        }
    } else {
        archive.insert(token.to_owned(), receipt);
        write_json(&state.join(RETIRED), &archive)?;
    }
    if marker_exists(state, UNCERTAIN)? {
        fs::remove_file(state.join(UNCERTAIN)).map_err(|error| error.to_string())?;
    }
    if marker_exists(state, SUBMITTED)? {
        fs::remove_file(state.join(SUBMITTED)).map_err(|error| error.to_string())?;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_offline_retirement_preserves_the_ledger_and_gates_only_its_wakes() {
        use multplx_core::wake::WakeKind;
        let exact = Some("123e4567-e89b-12d3-a456-426614174001");
        for (native_id, uncertain) in [(None, true), (exact, false), (exact, true)] {
            let temporary = tempfile::tempdir().unwrap();
            let state = temporary.path();
            let probe = SystemProcessProbe::default();
            let owner = super::super::tests::target(state);
            let lock = state.join(".lock");
            let target_path = state.join(TARGET);
            fs::write(&lock, owner.owner.pid.to_string()).unwrap();
            write_json(&target_path, &owner).unwrap();
            if uncertain {
                write_json(&state.join(UNCERTAIN), &["1:0"]).unwrap();
            }
            let keys = BTreeSet::from([format!("{}:1:0", owner.thread)]);
            if let Some(submission_id) = native_id {
                write_json(
                    &state.join(SUBMITTED),
                    &Submitted {
                        thread: owner.thread.clone(),
                        codex_home: owner.codex_home.clone(),
                        submission_id: submission_id.into(),
                        wakes: keys.clone(),
                        evidence: None,
                    },
                )
                .unwrap();
            }
            write_json(&state.join(RECEIPTS), &keys).unwrap();
            let token = pending_receipt(state, &owner)
                .unwrap()
                .unwrap()
                .token()
                .unwrap();
            assert!(
                retire_offline(state, &token, &probe)
                    .unwrap_err()
                    .contains("live system lock")
            );
            assert_eq!(
                fs::read_to_string(&lock).unwrap(),
                owner.owner.pid.to_string()
            );
            fs::remove_file(&lock).unwrap();
            assert!(
                retire_offline(state, &token, &probe)
                    .unwrap_err()
                    .contains("live Codex owner")
            );

            // A new observer identity for the same PID proves that the old
            // process lifetime ended even when its PID has been reused.
            let mut exited = owner.clone();
            exited.owner.marker.push_str("-departed");
            write_json(&target_path, &exited).unwrap();
            let token = pending_receipt(state, &exited)
                .unwrap()
                .unwrap()
                .token()
                .unwrap();
            if let Some(native_id) = native_id {
                assert_eq!(token, native_id);
            } else {
                assert!(token.starts_with("uncertain-"));
            }
            assert!(
                bind(state, &owner, &probe)
                    .unwrap_err()
                    .contains("--retire-submission")
            );
            assert_eq!(read_json::<Target>(&target_path).unwrap(), exited);
            assert!(retire_offline(state, "wrong-token", &probe).is_err());
            assert_eq!(state.join(UNCERTAIN).exists(), uncertain);
            assert_eq!(state.join(SUBMITTED).exists(), native_id.is_some());

            let queue = WakeQueue::new(state);
            for key in ["old", "unrelated"] {
                queue
                    .append(WakeKind::Signal, key, key, SystemTime::now(), &probe)
                    .unwrap();
            }
            let before = fs::read(state.join(".wake-queue")).unwrap();
            retire_offline(state, &token, &probe).unwrap();
            retire_offline(state, &token, &probe).unwrap();
            assert_eq!(fs::read(state.join(".wake-queue")).unwrap(), before);
            assert_eq!(read_json::<Target>(&target_path).unwrap(), exited);
            assert!(!state.join(SUBMITTED).exists() && !state.join(UNCERTAIN).exists());
            assert!(archive(state).unwrap().contains_key(&token));

            bind(state, &owner, &probe).unwrap();
            notify_group(
                state,
                &owner,
                None,
                |_, body| {
                    assert!(body.contains("sequence:revision keys 2:0 require"));
                    BoundedCommandResult::Completed {
                        success: true,
                        output: "fixture".into(),
                    }
                },
                |_, _| panic!("must not delete an archived native item"),
            )
            .unwrap();
            let claims = queue
                .claim_available(&owner.owner, SystemTime::now(), 10, &probe)
                .unwrap();
            assert_eq!(
                claims
                    .iter()
                    .map(|item| item.record.key.as_str())
                    .collect::<Vec<_>>(),
                vec!["old", "unrelated"],
            );
        }
    }

    #[test]
    fn resume_retirement_after_the_archive_is_written_checks_the_exact_receipt() {
        let temporary = tempfile::tempdir().unwrap();
        let state = temporary.path();
        let probe = SystemProcessProbe::default();
        let mut target = super::super::tests::target(state);
        target.owner.marker.push_str("-departed");
        write_json(&state.join(TARGET), &target).unwrap();
        let token = "123e4567-e89b-12d3-a456-426614174001";
        let mut submitted = Submitted {
            thread: target.thread.clone(),
            codex_home: target.codex_home.clone(),
            submission_id: token.into(),
            wakes: BTreeSet::from([format!("{}:1:0", target.thread)]),
            evidence: None,
        };
        write_json(&state.join(SUBMITTED), &submitted).unwrap();
        write_json(&state.join(UNCERTAIN), &["2:0"]).unwrap();
        assert!(pending_receipt(state, &target).is_err());
        write_json(&state.join(UNCERTAIN), &["1:0"]).unwrap();
        let receipt = pending_receipt(state, &target).unwrap().unwrap();
        write_json(
            &state.join(RETIRED),
            &Archive::from([(token.into(), receipt)]),
        )
        .unwrap();
        fs::remove_file(state.join(UNCERTAIN)).unwrap();

        let original = submitted.wakes.clone();
        submitted.wakes = BTreeSet::from([format!("{}:2:0", target.thread)]);
        write_json(&state.join(SUBMITTED), &submitted).unwrap();
        assert!(
            retire_offline(state, token, &probe)
                .unwrap_err()
                .contains("archived receipt")
        );
        assert!(state.join(SUBMITTED).exists());
        submitted.wakes = original;
        write_json(&state.join(SUBMITTED), &submitted).unwrap();
        retire_offline(state, token, &probe).unwrap();
        assert!(!state.join(SUBMITTED).exists());
    }
}
