//! Session-only OAuth for approved HTTPS services. Only the app's inherited
//! settings pipe can initiate a flow. Discovery, passive status and tool calls
//! cannot register a client, launch a browser, refresh or exchange a code.
use super::{Server, auth_target, disk, mcp};
use crate::protocol::ServiceSignIn;
use serde_json::{Value, json};
use std::{
    collections::BTreeMap,
    path::{Path, PathBuf},
    sync::{Mutex, MutexGuard},
    time::{Duration, Instant},
};

mod callback;
mod oauth;
#[cfg(test)]
mod tests;
use oauth::{Challenge, Grant, Metadata};

const REQUIRED: &str = "Sign in to this service in the tools library, then retry.";
const CHANGED: &str = "Service sign-in changed or expired. Review it again.";
const UNSUPPORTED: &str = "This service needs a different sign-in method. Multplx supports same-site HTTPS OAuth with PKCE and a public desktop client.";
const FAILED: &str = "Couldn’t complete service sign-in. Check the connection and try again.";

#[derive(Clone, Eq, PartialEq, Ord, PartialOrd)]
struct Binding {
    home: PathBuf,
    id: String,
    revision: String,
    url: String,
}
impl Binding {
    fn new(home: &Path, id: &str, revision: &str, url: &str) -> Self {
        Self {
            home: home.into(),
            id: id.into(),
            revision: revision.into(),
            url: url.into(),
        }
    }
    fn current(&self) -> bool {
        auth_target(&self.home, &self.id, &self.revision)
            .is_ok_and(|s| endpoint(&s) == Some(&self.url))
    }
}

pub(super) fn endpoint(server: &Server) -> Option<&str> {
    match server {
        // Never turn endpoint query options into OAuth resource or
        // issuer parameters. Explicit Authorization owns its transport.
        Server::Http {
            url,
            query_digest: None,
            query: None,
            bearer_env: None,
            headers,
            ..
        } if url.starts_with("https://") && !headers.contains_key("authorization") => Some(url),
        _ => None,
    }
}

enum Phase {
    Required,
    Busy,
    Review(Box<Metadata>),
    Browser(Option<String>),
    Failed(&'static str),
    Issued(Grant),
    Connected(Grant),
}

struct Session {
    attempt: String,
    challenge: Challenge,
    required: bool,
    phase: Phase,
    deadline: Instant,
}

impl Session {
    fn expire(&mut self) {
        if Instant::now() >= self.deadline {
            self.phase = Phase::Required;
        }
    }
    fn status(&mut self) -> &'static str {
        self.expire();
        match self.phase {
            Phase::Connected(_) => "connected",
            _ if self.required => "required",
            _ => "available",
        }
    }
}

type Sessions = BTreeMap<Binding, Session>;
static SESSIONS: Mutex<Sessions> = Mutex::new(BTreeMap::new());
fn sessions() -> MutexGuard<'static, Sessions> {
    SESSIONS.lock().unwrap_or_else(|e| e.into_inner())
}

pub(crate) fn status(home: &Path, id: &str, revision: &str, server: &Server) -> Option<String> {
    let key = Binding::new(home, id, revision, endpoint(server)?);
    Some(
        sessions()
            .get_mut(&key)
            .map_or("available", Session::status)
            .into(),
    )
}

/// Non-secret process-local identity for the approval shown to the user.
/// A fresh grant invalidates even a pending call with the same schema.
pub(crate) fn generation(home: &Path, id: &str, revision: &str) -> u64 {
    let mut entries = sessions();
    let Some((_, entry)) = entries
        .iter_mut()
        .find(|(k, _)| k.home == home && k.id == id && k.revision == revision)
    else {
        return 0;
    };
    entry.expire();
    match &entry.phase {
        Phase::Connected(grant) => grant.generation,
        _ => 0,
    }
}

pub(crate) fn bearer(
    home: &Path,
    id: &str,
    revision: &str,
    url: &str,
) -> Result<Option<String>, String> {
    let key = Binding::new(home, id, revision, url);
    let mut entries = sessions();
    let Some(entry) = entries.get_mut(&key) else {
        return Ok(None);
    };
    entry.expire();
    match &entry.phase {
        Phase::Connected(grant) => Ok(Some(grant.access.clone())),
        Phase::Failed(_) | Phase::Required if !entry.required => Ok(None),
        _ => Err(REQUIRED.into()),
    }
}

pub(crate) fn reject(home: &Path, id: &str, revision: &str, url: &str, challenge: Option<&str>) {
    let key = Binding::new(home, id, revision, url);
    let mut entries = sessions();
    if entries
        .get(&key)
        .is_some_and(|e| matches!(e.phase, Phase::Busy | Phase::Review(_) | Phase::Browser(_)))
    {
        return;
    }
    // A malicious resource may echo the submitted bearer in its challenge.
    // Never retain such a hint or include it in a subsequent consent sheet.
    let challenge = match entries.get(&key).map(|entry| &entry.phase) {
        Some(Phase::Connected(grant)) => Challenge::for_rejection(challenge, &grant.access),
        _ => Challenge::parse(challenge),
    };
    entries.insert(
        key,
        Session {
            attempt: String::new(),
            challenge,
            required: true,
            phase: Phase::Required,
            deadline: Instant::now(),
        },
    );
}

/// Cancel outstanding callbacks as well as forgetting issued tokens. No network
/// on catalog edits. Only an explicit disconnect requests server revocation.
pub(crate) fn forget(home: &Path, id: &str) {
    sessions().retain(|k, _| k.home != home || k.id != id);
}

// Count the worker until its outstanding network request actually returns,
// including after cancellation or replacement of the session record.
struct Slot;
static WORKERS: std::sync::atomic::AtomicUsize = std::sync::atomic::AtomicUsize::new(0);
impl Slot {
    fn reserve() -> Result<Self, String> {
        use std::sync::atomic::Ordering::Relaxed;
        WORKERS
            .try_update(Relaxed, Relaxed, |n| (n < 4).then_some(n + 1))
            .map(|_| Self)
            .map_err(|_| "Finish a pending sign-in before starting another.".into())
    }
}
impl Drop for Slot {
    fn drop(&mut self) {
        WORKERS.fetch_sub(1, std::sync::atomic::Ordering::Relaxed);
    }
}

struct Job {
    key: Binding,
    attempt: String,
}

impl Job {
    fn pending<'a>(&self, entries: &'a mut Sessions) -> Result<&'a mut Session, &'static str> {
        entries
            .get_mut(&self.key)
            .filter(|e| {
                e.attempt == self.attempt
                    && Instant::now() < e.deadline
                    && matches!(e.phase, Phase::Busy | Phase::Browser(_) | Phase::Review(_))
            })
            .ok_or(CHANGED)
    }

    fn publish(&self, phase: Phase) -> Result<(), &'static str> {
        let mut entries = sessions();
        let entry = self.pending(&mut entries)?;
        if let Phase::Issued(grant) = &phase {
            entry.deadline = entry.deadline.min(grant.expires);
        }
        entry.phase = phase;
        Ok(())
    }

    fn spawn(
        self,
        slot: Slot,
        work: impl FnOnce(&Self) -> Result<Phase, &'static str> + Send + 'static,
    ) -> Result<Value, String> {
        let attempt = self.attempt.clone();
        std::thread::Builder::new()
            .name("service-sign-in".into())
            .spawn(move || {
                let _slot = slot;
                let result = work(&self).unwrap_or_else(Phase::Failed);
                let _ = self.publish(result);
            })
            .map_err(|_| FAILED)?;
        Ok(json!({"status":"busy","attempt":attempt}))
    }

    fn poll(&self) -> Result<Value, String> {
        let mut entries = sessions();
        let entry = entries
            .get_mut(&self.key)
            .filter(|e| !self.attempt.is_empty() && e.attempt == self.attempt)
            .ok_or(CHANGED)?;
        entry.expire();
        Ok(match &mut entry.phase {
            Phase::Review(metadata) => {
                json!({"status":"review","resource":self.key.url,"issuer":metadata.issuer,
                "scopes":metadata.scopes,"registration":metadata.registration.is_some()})
            }
            Phase::Browser(url) => json!({"status":"browser","url":url.take()}),
            Phase::Busy => json!({"status":"busy"}),
            Phase::Issued(_) => json!({"status":"ready"}),
            Phase::Connected(_) => return Err(CHANGED.into()),
            Phase::Failed(message) => json!({"status":"failed","message":message}),
            Phase::Required => return Err(CHANGED.into()),
        })
    }
}

pub(crate) fn request(
    home: &Path,
    id: &str,
    revision: &str,
    step: &ServiceSignIn,
) -> Result<Value, String> {
    run(home, id, revision, step, mcp::https_agent())
}

fn run(
    home: &Path,
    id: &str,
    revision: &str,
    step: &ServiceSignIn,
    http: impl oauth::Http + Send + 'static,
) -> Result<Value, String> {
    let key = match step {
        ServiceSignIn::Review | ServiceSignIn::Authorize { .. } | ServiceSignIn::Confirm { .. } => {
            let server = auth_target(home, id, revision)?;
            Binding::new(home, id, revision, endpoint(&server).ok_or(UNSUPPORTED)?)
        }
        // Poll and cancel reference the original approval. A modified source
        // must never supply the destination for revoking an existing token.
        _ => sessions()
            .keys()
            .find(|k| k.home == home && k.id == id && k.revision == revision)
            .cloned()
            .ok_or(CHANGED)?,
    };
    match step {
        ServiceSignIn::Review => {
            let slot = Slot::reserve()?;
            let attempt = disk::nonce()?;
            let mut entries = sessions();
            for entry in entries.values_mut() {
                entry.expire();
            }
            if entries
                .get(&key)
                .is_some_and(|e| matches!(e.phase, Phase::Connected(_)))
            {
                return Err("Disconnect this service before signing in again.".into());
            }
            if entries
                .values()
                .filter(|e| matches!(e.phase, Phase::Busy | Phase::Browser(_)))
                .count()
                >= 4
            {
                return Err("Finish a pending sign-in before starting another.".into());
            }
            let challenge = entries
                .get(&key)
                .map(|e| e.challenge.clone())
                .unwrap_or_default();
            let required = entries.get(&key).is_some_and(|entry| entry.required);
            entries.insert(
                key.clone(),
                Session {
                    attempt: attempt.clone(),
                    challenge: challenge.clone(),
                    required,
                    phase: Phase::Busy,
                    deadline: Instant::now() + Duration::from_secs(300),
                },
            );
            drop(entries);
            Job { key, attempt }.spawn(slot, move |job| {
                if !job.key.current() {
                    return Err(CHANGED);
                }
                oauth::discover(&http, &job.key.url, &challenge, || {
                    job.pending(&mut sessions()).is_ok()
                })
                .map(Box::new)
                .map(Phase::Review)
            })
        }
        ServiceSignIn::Authorize { attempt, client_id } => {
            let job = Job {
                key,
                attempt: attempt.clone(),
            };
            let mut entries = sessions();
            let entry = job.pending(&mut entries)?;
            let Phase::Review(metadata) = &entry.phase else {
                return Err(CHANGED.into());
            };
            let slot = Slot::reserve()?;
            let metadata = metadata.clone();
            entry.phase = Phase::Busy;
            drop(entries);
            let client = client_id.clone();
            job.spawn(slot, move |job| {
                oauth::authorize(job, &http, &metadata, client)
            })
        }
        ServiceSignIn::Poll { attempt } => Job {
            key,
            attempt: attempt.clone(),
        }
        .poll(),
        ServiceSignIn::Confirm { attempt } => {
            // A browser callback alone never enables tool access. The native
            // app confirms only after receiving the current attempt's reply
            // with no intervening Skip, dismissal or target change.
            let mut entries = sessions();
            let entry = entries
                .get_mut(&key)
                .filter(|e| {
                    e.attempt == *attempt
                        && Instant::now() < e.deadline
                        && matches!(e.phase, Phase::Issued(_))
                })
                .ok_or(CHANGED)?;
            let Phase::Issued(grant) = std::mem::replace(&mut entry.phase, Phase::Required) else {
                return Err(CHANGED.into());
            };
            entry.attempt.clear();
            entry.deadline = grant.expires;
            entry.required = true;
            entry.phase = Phase::Connected(grant);
            Ok(json!({"status":"connected"}))
        }
        ServiceSignIn::Cancel { attempt } => cancel(home, id, revision, attempt),
        ServiceSignIn::Disconnect => {
            let phase = sessions().remove(&key).map(|e| e.phase);
            let revoked =
                matches!(phase,Some(Phase::Connected(grant)) if oauth::revoke(&http,&grant));
            Ok(json!({"status":"disconnected","revoked":revoked}))
        }
    }
}

/// Drop a matching unconfirmed grant synchronously even when all readers are
/// occupied. Never redirect cancellation to a new revision or a new attempt.
pub(crate) fn cancel(
    home: &Path,
    id: &str,
    revision: &str,
    attempt: &str,
) -> Result<Value, String> {
    let mut entries = sessions();
    let entry = entries
        .iter_mut()
        .find(|(k, e)| {
            k.home == home
                && k.id == id
                && k.revision == revision
                && !attempt.is_empty()
                && e.attempt == attempt
        })
        .map(|(_, e)| e)
        .ok_or(CHANGED)?;
    entry.phase = Phase::Required;
    entry.attempt.clear();
    Ok(json!({"status":entry.status()}))
}

/// Represent a reviewed, pending sign-in without opening a browser or socket.
#[cfg(test)]
pub(crate) fn pending_fixture(home: &Path, id: &str, revision: &str, attempt: &str) {
    let server = auth_target(home, id, revision).unwrap();
    let key = Binding::new(home, id, revision, endpoint(&server).unwrap());
    sessions().insert(
        key,
        Session {
            attempt: attempt.into(),
            challenge: Challenge::default(),
            required: true,
            phase: Phase::Browser(None),
            deadline: Instant::now() + Duration::from_secs(60),
        },
    );
}
