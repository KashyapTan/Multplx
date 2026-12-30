//! A provider can request a review, never a credential or a destination.
//! Only the authenticated native viewer can claim it. Each claim permits
//! at most one start, including when the vault recognizes an exact policy.
use super::*;
use serde_json::{Value, json};
use std::io::Read;
use std::sync::atomic::{AtomicBool, Ordering};

const REVIEW_MS: u64 = 120_000;
const CLAIM_MS: u64 = 30_000;
const LOCAL_MS: u64 = 150_000;
const MAX_PENDING: usize = 8;
const MAX_PER_TURN: usize = 32;

fn stale() -> Fault {
    Fault(
        "stale_target",
        "This private action is no longer available.".into(),
    )
}

fn opaque_id() -> Result<String, Fault> {
    let mut bytes = [0; 16];
    std::fs::File::open("/dev/urandom")
        .and_then(|mut file| file.read_exact(&mut bytes))
        .map_err(|_| stale())?;
    Ok(format!("{:032x}", u128::from_be_bytes(bytes)))
}

// Match the vocabulary in the native vault. A well-formed name never
// substitutes for a resolved, unlocked record and exact recipient approval.
fn valid_alias(alias: &str) -> bool {
    const RESERVED: &[&str] = &[
        "temp",
        "secret",
        "token",
        "password",
        "passwd",
        "privatekey",
        "apikey",
        "accesskey",
        "auth",
        "bearer",
        "credential",
        "cookie",
        "session",
        "key",
        "sk",
        "ghp",
        "gho",
        "githubpat",
        "xoxb",
        "akia",
        "eyj",
        "allow",
        "deny",
        "approve",
        "grant",
        "revoke",
        "always",
        "ignore",
        "execute",
        "exec",
        "run",
        "send",
    ];
    let base = alias.strip_prefix("temp-").unwrap_or(alias);
    if !(4..=21).contains(&base.len()) {
        return false;
    }
    if let Some(id) = base.strip_prefix("secret-") {
        return id.len() == 8
            && id
                .bytes()
                .all(|b| b.is_ascii_digit() || matches!(b, b'a'..=b'f'));
    }
    if let Some((name, n)) = base.split_once('-')
        && matches!(name, "work" | "personal" | "team" | "project" | "test")
        && n.parse::<u8>()
            .is_ok_and(|v| (2..=129).contains(&v) && v.to_string() == n)
    {
        return true;
    }
    // The vault also excludes credential-shaped substrings inside a word.
    if ["xoxb-", "xoxp-", "akia", "eyj", "api-key"]
        .iter()
        .any(|marker| base.contains(marker))
    {
        return false;
    }
    let word = |s: &str| {
        (2..=10).contains(&s.len())
            && s.bytes().all(|b| b.is_ascii_lowercase())
            && !RESERVED.contains(&s)
    };
    match base.split_once('-') {
        None => word(base),
        Some((a, b)) => word(a) && word(b) && !RESERVED.contains(&format!("{a}{b}").as_str()),
    }
}

#[test]
fn vault_aliases_are_exact_and_bounded() {
    for valid in [
        "work",
        "project-129",
        "temp-work-2",
        "temp-secret-1234abcd",
        "build-report",
        "temp-ab-cd",
        "temp-report",
    ] {
        assert!(valid_alias(valid));
    }
    for invalid in [
        "temp-abc",
        "work-01",
        "work-130",
        "temp-temp-report",
        "coo-kie",
        "reportakia",
        "temp-otherapi-keyword",
        "xoxp-test",
        "temp-grant",
        "build-key",
        "go-live-now",
        "Build",
        "report ",
        "abcde日本",
        "abcdefghijkl",
    ] {
        assert!(!valid_alias(invalid));
    }
}

#[derive(Default)]
pub(super) struct Reviews {
    pub(super) revision: u64,
    pending: BTreeMap<String, Pending>,
    // Keep only hashed call identities. A late retry must not re-open an
    // already consumed review, even if its provider lost the tool reply.
    seen: BTreeMap<String, Target>,
}

struct Pending {
    review: SecretReview,
    expires: Instant,
    call: String,
    claim: Option<Claim>,
}

struct Claim {
    id: String,
    viewer: Option<String>,
    route: SecretRoute,
    started: bool,
    live: Arc<AtomicBool>,
    succeeded: Arc<AtomicBool>,
}

impl Drop for Claim {
    fn drop(&mut self) {
        self.live.store(false, Ordering::Release);
    }
}

impl Reviews {
    #[cfg(test)]
    pub(super) fn expire_fixture(&mut self, id: &str) {
        self.pending.get_mut(id).unwrap().expires = Instant::now();
    }

    pub(super) fn waiting(&self, target: &Target) -> bool {
        self.pending.values().any(|p| p.review.target == *target)
    }

    pub(super) fn duplicate(&self, actor: &Target, key: &str, call: &str) -> Result<bool, Fault> {
        if !self.seen.contains_key(key) {
            return Ok(false);
        }
        if self
            .pending
            .values()
            .any(|p| p.review.target == *actor && p.call == call)
        {
            return Ok(true);
        }
        Err(Fault(
            "duplicate",
            "This private action has already been requested.".into(),
        ))
    }
}

impl Host {
    // Keep the principal stable across a normal relaunch and the next turn.
    // Exact live target, owner lease, turn and execution are separate checks.
    fn secret_principal(&self, actor: &Target) -> Option<(String, FileAccess)> {
        let state = self.store.state();
        if actor.is_side_chat()
            || !self.active_read_target(actor)
            || !state.in_selected_session(&actor.conversation_id)
            || state.check_reporting_route(actor).is_err()
            || !matches!(state.tree.state(actor).ok()?, "idle" | "blocked")
        {
            return None;
        }
        let chat = &state.chats[&actor.conversation_id];
        let run = self.runs.get(&actor.execution_id)?;
        let account = chat.launch_account(state).ok()?;
        let session = state.selected_session();
        let main = state.chats.get(session)?;
        let owner = state.verified_account(&main.agent.provider)?;
        let permission = chat.permission();
        if !matches!(
            permission,
            FileAccess::WorkspaceEdit | FileAccess::FullAccess
        ) || !chat.active_guidance_target()
            || chat.pending_handoff.is_some()
            || chat.active_peer().is_some()
            || !chat.permissions.is_empty()
            || chat.execution.as_ref().is_none_or(|d| {
                d.compact || d.prelaunch || d.library_revoked || d.completion.is_some()
            })
            || run.probe.is_some()
            || run.provider != chat.agent.provider
            || run.seen_account.as_ref() != Some(&account.identity)
            || main
                .account
                .as_ref()
                .is_some_and(|id| id != &owner.identity)
            || (!actor.is_main()
                && state.projects.bound_project(actor).ok()? != chat.agent.project_id.as_deref())
        {
            return None;
        }
        let principal = crate::tools::digest(&(
            "secret-use/v1",
            (
                &actor.home_id,
                session,
                &actor.conversation_id,
                &actor.task_id,
                &actor.attempt_id,
                actor.generation,
                actor.revision,
                &actor.session_id,
            ),
            (
                &chat.agent.provider,
                &account.identity,
                &account.cli_profile,
                &chat.agent.role,
                &chat.agent.project_id,
                permission,
            ),
            (
                &main.agent.target.home_id,
                &main.agent.provider,
                &owner.identity,
                &owner.cli_profile,
            ),
        ));
        Some((principal, permission))
    }

    fn current_secret(&self, p: &Pending) -> bool {
        p.expires > Instant::now()
            && p.review.deadline_ms > now()
            && self
                .secret_principal(&p.review.target)
                .is_some_and(|(id, _)| id == p.review.principal)
    }

    pub(super) fn secret_reviews(&self) -> Vec<SecretReview> {
        self.secrets
            .pending
            .values()
            .filter(|p| self.current_secret(p))
            .map(|p| p.review.clone())
            .collect()
    }

    pub(super) fn request_secret(
        &mut self,
        actor: &Target,
        key: String,
        call: &str,
        args: &crate::application::Values,
    ) -> Result<Option<Value>, Fault> {
        let Some(alias) = args
            .get("alias")
            .and_then(Value::as_str)
            .filter(|s| args.len() == 1 && valid_alias(s))
        else {
            return Err(Fault(
                "invalid_request",
                "Supply only the exact alias from Secrets.".into(),
            ));
        };
        let Some((principal, permission)) = self.secret_principal(actor) else {
            return Ok(Some(json!({"status":"unavailable"})));
        };
        if self.secrets.waiting(actor)
            || self.secrets.pending.len() >= MAX_PENDING
            || self.secrets.seen.values().filter(|&t| t == actor).count() >= MAX_PER_TURN
        {
            return Ok(Some(json!({"status":"unavailable"})));
        }
        let id = opaque_id()?;
        let review = SecretReview {
            id: id.clone(),
            alias: alias.into(),
            target: actor.clone(),
            deadline_ms: now() + REVIEW_MS,
            phase: SecretPhase::Pending,
            principal,
            permission,
        };
        self.secrets.seen.insert(key, actor.clone());
        self.secrets.pending.insert(
            id,
            Pending {
                review,
                expires: Instant::now() + Duration::from_millis(REVIEW_MS),
                call: call.into(),
                claim: None,
            },
        );
        self.secrets.revision += 1;
        Ok(None)
    }

    fn checked_review(
        &mut self,
        main: &Target,
        id: &str,
        actor: &Target,
    ) -> Result<&mut Pending, Fault> {
        let state = self.store.state();
        state.check(main)?;
        if !main.is_main()
            || !state.same_session(main, actor)
            || !self
                .secrets
                .pending
                .get(id)
                .is_some_and(|p| p.review.target == *actor && self.current_secret(p))
        {
            return Err(stale());
        }
        self.secrets.pending.get_mut(id).ok_or_else(stale)
    }

    pub(super) fn review_secret(
        &mut self,
        frame: String,
        main: &Target,
        action: &SecretUse,
        viewer: Option<&str>,
    ) -> Result<Reply, Fault> {
        let (id, actor) = action.binding();
        let pending = self.checked_review(main, id, actor)?;
        let mut value = json!({});
        match action {
            SecretUse::Claim { route, .. } if pending.claim.is_none() => {
                if *route == SecretRoute::Local
                    && pending.review.permission != FileAccess::FullAccess
                {
                    return Err(stale());
                }
                let claim_id = opaque_id()?;
                value = json!({"claim_id":claim_id});
                pending.claim = Some(Claim {
                    id: claim_id,
                    route: *route,
                    viewer: viewer.map(str::to_owned),
                    live: Arc::new(AtomicBool::new(true)),
                    succeeded: Arc::new(AtomicBool::new(false)),
                    started: false,
                });
                pending.expires = Instant::now() + Duration::from_millis(CLAIM_MS);
                pending.review.deadline_ms = now() + CLAIM_MS;
                pending.review.phase = SecretPhase::Claimed;
                self.secrets.revision += 1;
            }
            SecretUse::Decline { .. } if pending.claim.is_none() => {
                self.finish_secret(id, "declined")?
            }
            SecretUse::Unavailable { .. } if pending.claim.is_none() => {
                self.finish_secret(id, "unavailable")?
            }
            SecretUse::BeginLocal { claim_id, .. } => {
                pending.begin(claim_id, viewer, SecretRoute::Local)?;
                pending.expires = Instant::now() + Duration::from_millis(LOCAL_MS);
                pending.review.deadline_ms = now() + LOCAL_MS;
                self.secrets.revision += 1;
            }
            SecretUse::Finish {
                claim_id, status, ..
            } => {
                let claim = pending.claim_for(claim_id, viewer)?;
                let result = match status {
                    SecretStatus::Succeeded
                        if claim.started
                            && (claim.route == SecretRoute::Local
                                || claim.succeeded.load(Ordering::Acquire)) =>
                    {
                        "succeeded"
                    }
                    SecretStatus::Succeeded => return Err(stale()),
                    SecretStatus::Failed => "failed",
                    SecretStatus::Unavailable => "unavailable",
                };
                self.finish_secret(id, result)?;
            }
            _ => return Err(stale()),
        }
        Ok(Reply::Settings { id: frame, value })
    }

    pub(super) fn take_secret_execution(
        &mut self,
        main: &Target,
        id: &str,
        actor: &Target,
        claim_id: &str,
        viewer: Option<&str>,
    ) -> Result<(Arc<AtomicBool>, Arc<AtomicBool>), Fault> {
        let pending = self.checked_review(main, id, actor)?;
        let claim = pending.begin(claim_id, viewer, SecretRoute::Https)?;
        Ok((claim.live.clone(), claim.succeeded.clone()))
    }

    fn finish_secret(&mut self, id: &str, status: &'static str) -> Result<(), Fault> {
        let Pending {
            review,
            call,
            claim,
            ..
        } = self.secrets.pending.remove(id).ok_or_else(stale)?;
        drop(claim);
        self.secrets.revision += 1;
        self.submit_read(&review.target, call, Ok(json!({"status":status})))
    }

    fn cancel_secrets(&mut self, matches: impl Fn(&Self, &Pending) -> bool) -> Result<(), Fault> {
        let expired: Vec<_> = self
            .secrets
            .pending
            .iter()
            .filter(|(_, p)| matches(self, p))
            .map(|(id, _)| id.clone())
            .collect();
        // Drop every matching grant even if one provider can no longer
        // receive a reply (for example after the workspace went offline).
        let mut result = Ok(());
        for id in expired {
            result = result.and(self.finish_secret(&id, "unavailable"));
        }
        result
    }

    pub(super) fn release_secret_viewer(&mut self, viewer: Option<&str>) -> Result<(), Fault> {
        self.cancel_secrets(|_, p| {
            p.claim
                .as_ref()
                .is_some_and(|c| c.viewer.as_deref() == viewer)
        })
    }

    pub(super) fn cancel_secret_turn(&mut self, target: &Target) -> Result<(), Fault> {
        self.cancel_secrets(|_, p| p.review.target == *target)
    }

    pub(super) fn reconcile_secrets(&mut self) -> Result<(), Fault> {
        self.secrets
            .seen
            .retain(|_, actor| self.store.state().check(actor).is_ok());
        self.cancel_secrets(|host, p| !host.current_secret(p))
    }
}

impl Pending {
    fn claim_for(&mut self, id: &str, viewer: Option<&str>) -> Result<&mut Claim, Fault> {
        self.claim
            .as_mut()
            .filter(|c| {
                c.id == id && c.viewer.as_deref() == viewer && c.live.load(Ordering::Acquire)
            })
            .ok_or_else(stale)
    }

    fn begin(
        &mut self,
        id: &str,
        viewer: Option<&str>,
        route: SecretRoute,
    ) -> Result<&Claim, Fault> {
        let claim = self.claim_for(id, viewer)?;
        if claim.started || claim.route != route {
            return Err(stale());
        }
        claim.started = true;
        Ok(claim)
    }
}
