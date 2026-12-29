//! Shared demand-driven reads. The host authorizes the exact active release
//! and mount on *every* read, including cache hits. Readers renew only while
//! visible. No timers, queued network requests or permanent worker threads.
mod git;
#[cfg(test)]
mod tests;
mod web;

pub(crate) use web::validate_source;

use multplx_domain::project_registry::ProjectBinding;
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::cell::Cell;
use std::sync::{
    Arc, Mutex, Weak,
    atomic::{AtomicBool, Ordering},
};
use std::thread::JoinHandle;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

const MAX_JSON: usize = 64 * 1024;
const MAX_ENTRIES: usize = 32;
const MAX_JOBS: usize = 4;
const MAX_READERS: usize = 128;
const RETAIN: Duration = Duration::from_secs(900);
const BUSY: &str = "Widget reads are busy. Try again shortly.";
const UNAVAILABLE: &str = "This widget source is unavailable.";
const FAILED: &str = "This source could not complete a safe read.";

#[derive(Clone, Copy, Debug)]
struct Failure {
    message: &'static str,
    after: u64,
    stop: bool,
}

impl Failure {
    fn retry(message: &'static str) -> Self {
        Self {
            message,
            after: 0,
            stop: false,
        }
    }

    fn stop(message: &'static str) -> Self {
        Self {
            stop: true,
            ..Self::retry(message)
        }
    }
}

/// The fetcher returns a projected response and the minimum interval in seconds.
type Refresh = Result<(Value, u64), Failure>;

// Submitted starts at the final cancellation check before a GET.
// A disconnect after this point has an uncertain outcome.
#[derive(Clone, Copy)]
enum Dispatch {
    Checking,
    Submitted,
}

#[derive(Clone, Eq, PartialEq)]
enum Source {
    Public(String),
    Git(ProjectBinding),
}

impl Source {
    fn interval(&self) -> u64 {
        match self {
            Self::Git(_) => 15,
            Self::Public(_) => 300,
        }
    }

    fn private(&self) -> bool {
        matches!(self, Self::Git(_))
    }

    /// Every request for a private snapshot renews the source check on a
    /// worker. Existing data never authorizes a new reader by itself.
    fn run(
        &self,
        cached: bool,
        cancelled: &dyn Fn() -> bool,
        dispatch: &Cell<Dispatch>,
    ) -> Outcome {
        if cancelled() {
            return Err(Failure::retry(UNAVAILABLE));
        }
        match self {
            Self::Public(url) => web::fetch(url, cancelled, dispatch).map(Some),
            Self::Git(project) => {
                if !project.at_registered_location() {
                    return Err(Failure::retry(git::UNAVAILABLE));
                }
                if cached {
                    Ok(None)
                } else {
                    git::fetch(project, cancelled).map(Some)
                }
            }
        }
    }
}

// A missing payload is a successful verification of a retained projection.
// The private source check is single-use per requesting mount.
type Outcome = Result<Option<(Value, u64)>, Failure>;

struct Permit {
    issued: Instant,
    readers: Vec<Weak<AtomicBool>>,
}

impl Permit {
    fn take(&mut self, now: Instant, live: &Arc<AtomicBool>) -> bool {
        if now.saturating_duration_since(self.issued) > Duration::from_secs(3) {
            return false;
        }
        if let Some(index) = self
            .readers
            .iter()
            .position(|reader| reader.ptr_eq(&Arc::downgrade(live)))
        {
            self.readers.swap_remove(index);
            return true;
        }
        false
    }
}

// Only host-defined codes and fixed copy can cross the bridge. No connector
// diagnostics, source destinations, session identity or project paths.
fn unavailable(message: &'static str, retry_ms: u64) -> Value {
    let reason = match message {
        git::UNAVAILABLE => "project",
        _ => "unavailable",
    };
    json!({"version":0,"asOf":null,"stale":true,"data":null,
           "error":message,"reason":reason,"retry_after_ms":retry_ms})
}

pub(crate) fn unknown_source() -> Value {
    unavailable(UNAVAILABLE, 300_000)
}

pub(crate) fn missing_project() -> Value {
    unavailable(git::UNAVAILABLE, 15_000)
}

struct Snapshot {
    data: Value,
    at: Instant,
    timestamp: u64,
    version: u64,
}

impl Snapshot {
    fn new(data: Value, at: Instant) -> Option<Self> {
        let bytes = serde_json::to_vec(&data).ok()?;
        if bytes.len() > MAX_JSON {
            return None;
        }
        // Stable, JavaScript-safe change token. Refreshing identical data
        // updates asOf without causing every subscribed widget to re-render.
        let digest = Sha256::digest(&bytes);
        let version = digest[..6]
            .iter()
            .fold(0u64, |n, b| (n << 8) | u64::from(*b))
            + 1;
        let timestamp = SystemTime::now()
            .checked_sub(at.elapsed())?
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_millis() as u64;
        Some(Self {
            data,
            at,
            timestamp,
            version,
        })
    }

    fn reply(&self, error: Option<Failure>, retry_ms: u64) -> Value {
        let mut result = json!({
            "data":self.data,"version":self.version,"asOf":self.timestamp,
            "stale":error.is_some(),"retry_after_ms":retry_ms
        });
        if let Some(error) = error {
            result["error"] = json!(error.message);
        }
        result
    }
}

fn summary(input: Option<Value>) -> Option<Value> {
    let input = input?;
    let mut data = json!({});
    for key in ["agents", "pending", "projects", "active"] {
        data[key] = json!(input[key].as_u64()?);
    }
    Some(Snapshot::new(data, Instant::now())?.reply(None, 5000))
}

fn active(reader: &Weak<AtomicBool>) -> bool {
    reader
        .upgrade()
        .is_some_and(|flag| flag.load(Ordering::Acquire))
}

#[derive(Default)]
struct Viewers(Mutex<Vec<Weak<AtomicBool>>>);

impl Viewers {
    fn any(&self) -> bool {
        let mut viewers = self.0.lock().unwrap_or_else(|e| e.into_inner());
        viewers.retain(active);
        !viewers.is_empty()
    }

    fn admit(&self, live: &Arc<AtomicBool>) -> bool {
        let mut viewers = self.0.lock().unwrap_or_else(|e| e.into_inner());
        let reader = Arc::downgrade(live);
        if viewers.iter().any(|other| reader.ptr_eq(other)) {
            return true;
        }
        if viewers.len() >= MAX_READERS || !active(&reader) {
            return false;
        }
        viewers.push(reader);
        true
    }
}

struct Entry {
    source: Source,
    viewers: Arc<Viewers>,
    job: Option<JoinHandle<(Outcome, Instant, Dispatch)>>,
    cancellations: u8,
    permit: Option<Permit>,
    check_after: Instant,
    abandoned: bool,
    snapshot: Option<Snapshot>,
    next: Instant,
    used: Instant,
    error: Option<Failure>,
    failures: u32,
}

impl Entry {
    fn new(source: Source, now: Instant) -> Self {
        Self {
            source,
            viewers: Arc::default(),
            job: None,
            cancellations: 0,
            permit: None,
            check_after: now,
            abandoned: false,
            snapshot: None,
            next: now,
            used: now,
            error: None,
            failures: 0,
        }
    }

    fn finish(&mut self, result: Refresh, now: Instant) {
        let result = result.and_then(|(data, delay)| {
            Snapshot::new(data, now)
                .map(|snapshot| (snapshot, delay))
                .ok_or(Failure::stop(FAILED))
        });
        let delay = match result {
            Ok((snapshot, delay)) => {
                self.snapshot = Some(snapshot);
                self.error = None;
                self.failures = 0;
                delay.max(self.source.interval())
            }
            Err(error) => {
                self.error = Some(error);
                // Only public feeds may emit previously cached data on error.
                if self.source.private() || error.stop {
                    self.snapshot = None;
                }
                self.failures = (self.failures + 1).min(8);
                (self.source.interval() << (self.failures - 1))
                    .min(3600)
                    .max(error.after)
            }
        };
        self.next = now + Duration::from_secs(delay);
    }

    // A mount disappearing is distinct from an unavailable service. Until
    // dispatch, there is no upstream refresh to charge. Preserve the original
    // deadline when the cancelled work was only checking a retained value.
    fn cancel(&mut self, completed: Instant, dispatch: Dispatch) {
        self.permit = None;
        match dispatch {
            Dispatch::Checking => {
                // Allow three short retries, then limit repeated hide/show
                // cycles to one check every 30 seconds for this source.
                self.cancellations = (self.cancellations + 1).min(4);
                let delay = [500, 1000, 2000, 30_000][usize::from(self.cancellations - 1)];
                self.check_after = completed + Duration::from_millis(delay);
            }
            Dispatch::Submitted => {
                self.next = completed + Duration::from_secs(self.source.interval());
                self.snapshot = None;
                self.error = Some(Failure::retry(
                    "The previous request was interrupted. The next refresh is delayed.",
                ));
            }
        }
    }

    // Production callers only join a completed job. Tests can join a local
    // fixture directly, without sleeping or retrying the broker.
    fn complete(&mut self, now: Instant) {
        let (result, completed, dispatch) = self
            .job
            .take()
            .expect("finished job")
            .join()
            .unwrap_or((Err(Failure::stop(FAILED)), now, Dispatch::Submitted));
        if self.viewers.any() && !self.abandoned {
            self.cancellations = 0;
            match result {
                Err(error) => self.finish(Err(error), completed),
                Ok(payload) => {
                    if let Some(payload) = payload {
                        self.finish(Ok(payload), completed);
                    }
                    if self.source.private() {
                        self.permit = Some(Permit {
                            issued: completed,
                            readers: self
                                .viewers
                                .0
                                .lock()
                                .unwrap_or_else(|e| e.into_inner())
                                .clone(),
                        });
                    }
                }
            }
        } else {
            self.cancel(completed, dispatch);
        }
        self.abandoned = false;
    }

    fn keep(&mut self, now: Instant) -> bool {
        if self.job.as_ref().is_some_and(|job| job.is_finished()) {
            self.complete(now);
        }
        let visible = self.viewers.any();
        if !visible {
            // A later viewer cannot revive an operation orphaned by revocation.
            if self.job.is_some() && !self.abandoned {
                self.abandoned = true;
                self.viewers = Arc::default();
            }
            // Retain data only until its normal deadline. A remount needs
            // a fresh worker check, even if the network value is still fresh.
            self.permit = None;
            if self.error.is_some_and(|error| error.stop) {
                self.error = None;
            }
        }
        if self
            .snapshot
            .as_ref()
            .is_some_and(|snapshot| now.duration_since(snapshot.at) >= RETAIN)
        {
            self.snapshot = None;
        }
        self.job.is_some()
            || self.next > now
            || (self.cancellations > 0 && now.duration_since(self.used) < Duration::from_secs(60))
            || (visible && now.duration_since(self.used) < RETAIN)
    }

    fn read(&mut self, now: Instant, live: &Arc<AtomicBool>, capacity: bool) -> Value {
        if !self.viewers.admit(live) {
            return unavailable(BUSY, 5000);
        }
        self.used = now;
        if self.job.is_some() {
            return json!({"retry_after_ms":500});
        }
        let refresh = self.next <= now && !self.error.is_some_and(|error| error.stop);
        let check = self.source.private()
            && self.snapshot.is_some()
            && !self
                .permit
                .as_mut()
                .is_some_and(|permit| permit.take(now, live));
        if refresh || check {
            if !capacity {
                return unavailable(BUSY, 2000);
            }
            if self.check_after > now {
                let delay = (self.check_after - now).as_millis().max(500);
                if self.cancellations >= 4 {
                    return unavailable(BUSY, delay as u64);
                }
                return json!({"retry_after_ms":delay});
            }
            let source = self.source.clone();
            // Cancellation is scoped to the readers of this operation,
            // independently of any earlier reads on another visible mount.
            self.viewers = Arc::default();
            if !self.viewers.admit(live) {
                return unavailable(UNAVAILABLE, 300_000);
            }
            self.permit = None;
            let viewers = self.viewers.clone();
            let spawn = std::thread::Builder::new()
                .name("widget-read".into())
                .spawn(move || {
                    let dispatch = Cell::new(Dispatch::Checking);
                    let result = source.run(!refresh, &|| !viewers.any(), &dispatch);
                    let result = if viewers.any() {
                        result
                    } else {
                        Err(Failure::retry(UNAVAILABLE))
                    };
                    (result, Instant::now(), dispatch.get())
                });
            match spawn {
                Ok(job) => {
                    self.job = Some(job);
                    // Keep expensive source validation bounded independently
                    // of the upstream refresh budget.
                    self.check_after = now + Duration::from_millis(400);
                    return json!({"retry_after_ms":500});
                }
                Err(_) => self.finish(Err(Failure::retry(BUSY)), now),
            }
        }
        let retry = self.next.saturating_duration_since(now).as_millis() as u64;
        let retry = if self.error.is_some_and(|error| error.stop) {
            300_000
        } else {
            retry.max(500)
        };
        match &self.snapshot {
            Some(snapshot) => snapshot.reply(self.error, retry),
            None => unavailable(self.error.map_or(UNAVAILABLE, |error| error.message), retry),
        }
    }
}

#[derive(Default)]
pub(crate) struct Broker {
    entries: Vec<Entry>,
}

impl Broker {
    /// Called on native unmount, expiry and revocation too. There is no
    /// periodic work when the board is absent.
    pub(crate) fn prune(&mut self) {
        let now = Instant::now();
        self.entries.retain_mut(|entry| entry.keep(now));
    }

    fn capacity(&self) -> bool {
        self.entries
            .iter()
            .filter(|entry| entry.job.is_some())
            .count()
            < MAX_JOBS
    }

    // Project, summary, URL and live are trusted inputs supplied by the host.
    // A frame can only choose a name declared and authorized for this release.
    pub(crate) fn read(
        &mut self,
        widget_id: &str,
        name: &str,
        project: Option<&ProjectBinding>,
        counts: Option<Value>,
        source_url: Option<&str>,
        live: &Arc<AtomicBool>,
    ) -> Value {
        if widget_id.is_empty() || !live.load(Ordering::Acquire) {
            return unavailable(UNAVAILABLE, 300_000);
        }
        self.prune();
        let source = match (name, source_url) {
            ("workspace.summary", None) => {
                return summary(counts).unwrap_or_else(|| unavailable(UNAVAILABLE, 5000));
            }
            ("git.changes", None) => {
                let Some(project) = project else {
                    return missing_project();
                };
                Source::Git(project.clone())
            }
            (name, Some(url)) if public_name(name) && validate_source(url).is_ok() => {
                Source::Public(url.to_owned())
            }
            _ => return unknown_source(),
        };
        self.schedule(source, live)
    }

    fn schedule(&mut self, source: Source, live: &Arc<AtomicBool>) -> Value {
        let now = Instant::now();
        let capacity = self.capacity();
        let index = match self.entries.iter().position(|entry| entry.source == source) {
            Some(index) => index,
            None if self.entries.len() >= MAX_ENTRIES => return unavailable(BUSY, 15_000),
            None => {
                self.entries.push(Entry::new(source, now));
                self.entries.len() - 1
            }
        };
        let reply = self.entries[index].read(now, live, capacity);
        if live.load(Ordering::Acquire) {
            reply
        } else {
            unavailable(UNAVAILABLE, 300_000)
        }
    }
}

fn public_name(name: &str) -> bool {
    name.strip_prefix("public.").is_some_and(|suffix| {
        (1..=32).contains(&suffix.len())
            && suffix.as_bytes()[0].is_ascii_lowercase()
            && suffix
                .bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
    })
}
