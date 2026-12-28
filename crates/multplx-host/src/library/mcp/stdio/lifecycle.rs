//! One workspace owner schedules opted-in programs. Only the bridge can move
//! a session from initialization to tools/list or tools/call. An opaque grant
//! binds that session to one execution, provider, role and checkout.
use super::{Budget, Session, TICK, UNAVAILABLE};
use crate::library::{self, Record, Server, disk, mcp, secrets};
#[cfg(test)]
use serde_json::Value;
use std::{
    collections::{BTreeMap, VecDeque},
    path::{Path, PathBuf},
    sync::{
        Arc, Mutex, MutexGuard, TryLockError,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, SyncSender},
    },
    thread::{self, JoinHandle},
    time::{Duration, Instant},
};

#[cfg(test)]
mod tests;
mod watch;

const STARTING: &str = "Starting…";
const STOPPED: &str = "Stopped. The next approved request will restart this server.";
const CHANGED: &str = "The MCP approval changed. Review this server again.";

// Like session credentials, lookups are limited to the leased host workspace.
// No PID, connection handle or idle authorization survives process exit.
static OWNERS: Mutex<BTreeMap<PathBuf, Arc<Pool>>> = Mutex::new(BTreeMap::new());

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(|e| e.into_inner())
}

struct Pool {
    home: PathBuf,
    slots: Mutex<BTreeMap<String, Arc<Slot>>>,
    stop: AtomicBool,
    wake: SyncSender<()>,
}

struct Slot {
    revision: String,
    generation: u64,
    retired: AtomicBool,
    state: Mutex<State>,
    inputs: std::sync::OnceLock<Mutex<watch::Inputs>>,
}

struct State {
    session: Option<Session>,
    recipient: Option<String>,
    phase: Phase,
}

enum Phase {
    Pending,
    Running,
    Stopped(String),
}

impl State {
    fn stop(&mut self, status: &str) {
        self.session = None;
        self.recipient = None;
        self.phase = Phase::Stopped(status.into());
    }

    fn check(&mut self) {
        if self.session.as_ref().is_some_and(|s| !s.healthy()) {
            self.stop(STOPPED);
        }
    }
}

fn eligible(record: &Record) -> bool {
    record.autostart
        && record.enabled
        && !record.copy.disabled
        && !record.copy.manual
        && record.copy.blocked.is_none()
        && record.project.is_none()
        && !record.copy.project
        && !record.providers.is_empty()
        && !record.roles.is_empty()
        && matches!(record.copy.server(), Some(Server::Stdio { .. }))
}

impl Pool {
    fn slot(&self, id: &str, revision: &str) -> Result<Arc<Slot>, String> {
        let mut slots = lock(&self.slots);
        if self.stop.load(Ordering::Acquire) {
            return Err(UNAVAILABLE.into());
        }
        let generation = secrets::generation(&self.home, id, revision);
        let slot = slots.entry(id.to_owned()).or_insert_with(|| {
            Arc::new(Slot {
                revision: revision.into(),
                generation,
                retired: AtomicBool::new(false),
                inputs: std::sync::OnceLock::new(),
                state: Mutex::new(State {
                    session: None,
                    recipient: None,
                    phase: Phase::Pending,
                }),
            })
        });
        if slot.revision != revision
            || slot.generation != generation
            || slot.retired.load(Ordering::Acquire)
        {
            return Err(CHANGED.into());
        }
        Ok(slot.clone())
    }

    fn warm(&self, id: &str, slot: &Slot) -> Result<Session, String> {
        let revision = &slot.revision;
        let server = library::auth_target(&self.home, id, revision)?;
        mcp::validate(&server)?;
        let values = secrets::credentials(&self.home, id, revision, &server)?;
        let cancelled = || {
            self.stop.load(Ordering::Acquire)
                || slot.retired.load(Ordering::Acquire)
                || secrets::generation(&self.home, id, revision) != slot.generation
        };
        let budget = Budget {
            until: Instant::now() + Duration::from_secs(10),
            cancelled: &cancelled,
        };
        budget.check()?;
        let mut session = Session::connect(&server, &values, &budget)?;
        mcp::initialize(&mut session, &budget, &server)?;
        budget.check()?;
        Ok(session)
    }

    fn reconcile(&self) -> VecDeque<(String, Arc<Slot>)> {
        let saved = disk::load(&self.home).map(|c| c.saved).unwrap_or_default();
        // Keep the retiring slot visible until the old process group has
        // stopped. A simultaneous approved request cannot open a replacement
        // while its predecessor is still alive.
        let retired = lock(&self.slots)
            .iter()
            .filter(|(id, slot)| {
                slot.retired.load(Ordering::Acquire)
                    || !saved
                        .get(*id)
                        .is_some_and(|r| eligible(r) && r.revision == slot.revision)
            })
            .map(|(id, slot)| (id.clone(), slot.clone()))
            .collect::<Vec<_>>();
        for (id, slot) in retired {
            slot.retired.store(true, Ordering::Release);
            lock(&slot.state).stop(STOPPED);
            lock(&self.slots).remove(&id);
        }
        let mut pending = VecDeque::new();
        for (id, record) in saved {
            if !eligible(&record) || self.stop.load(Ordering::Acquire) {
                continue;
            }
            let Ok(slot) = self.slot(&id, &record.revision) else {
                continue;
            };
            slot.inputs
                .get_or_init(|| Mutex::new(watch::Inputs::new(&self.home, &record.copy)));
            if slot
                .state
                .try_lock()
                .is_ok_and(|s| !matches!(s.phase, Phase::Pending))
            {
                continue;
            }
            if record.providers.iter().any(|p| p == "codex")
                && record.copy.native_conflict(&self.home)
            {
                lock(&slot.state).stop("Check the conflicting private Codex server in Settings.");
                continue;
            }
            pending.push_back((id, slot));
        }
        pending
    }

    fn start_one(&self, id: &str, slot: &Slot) {
        // A simultaneous first request or duplicate wake can win this lock.
        // Only the pending phase permits startup without a bridge request.
        let mut state = lock(&slot.state);
        if slot.retired.load(Ordering::Acquire) || !matches!(state.phase, Phase::Pending) {
            return;
        }
        match self.warm(id, slot) {
            Ok(session) => {
                state.session = Some(session);
                state.phase = Phase::Running;
            }
            Err(reason) => state.stop(&reason),
        }
    }

    fn check_idle(&self) -> usize {
        let slots = lock(&self.slots).clone();
        let mut pass = watch::Pass::default();
        for (id, slot) in slots {
            let Ok(mut state) = slot.state.try_lock() else {
                continue;
            };
            state.check();
            if state.session.is_some()
                && let Some(inputs) = slot.inputs.get()
                && lock(inputs).changed(&mut pass)
                && library::auth_target(&self.home, &id, &slot.revision).is_err()
            {
                state.stop(CHANGED);
            }
        }
        pass.len()
    }

    fn run(&self, rx: mpsc::Receiver<()>) {
        // A hung initialize must never prevent revoking another program.
        // Bound concurrent launches, and join all of them before lease release.
        thread::scope(|scope| {
            let mut pending = self.reconcile();
            let mut jobs = Vec::<thread::ScopedJoinHandle<'_, ()>>::new();
            while !self.stop.load(Ordering::Acquire) {
                jobs.retain(|job| !job.is_finished());
                while jobs.len() < 4
                    && let Some((id, slot)) = pending.pop_front()
                {
                    let target = slot.clone();
                    let start = thread::Builder::new()
                        .name("mcp-initialize".into())
                        .spawn_scoped(scope, move || self.start_one(&id, &target));
                    match start {
                        Ok(job) => jobs.push(job),
                        Err(_) => lock(&slot.state).stop(UNAVAILABLE),
                    }
                }
                let delay = if pending.is_empty() {
                    Duration::from_secs(1)
                } else {
                    TICK
                };
                match rx.recv_timeout(delay) {
                    Ok(()) => pending = self.reconcile(),
                    Err(mpsc::RecvTimeoutError::Disconnected) => break,
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        self.check_idle();
                    }
                }
            }
        });
    }
}

pub(crate) struct LocalServers {
    pool: Arc<Pool>,
    worker: Option<JoinHandle<()>>,
}

impl LocalServers {
    pub(crate) fn start(home: &Path) -> Option<Self> {
        let mut owners = lock(&OWNERS);
        if owners.contains_key(home) {
            return None;
        }
        let (wake, rx) = mpsc::sync_channel(1);
        let pool = Arc::new(Pool {
            home: home.into(),
            slots: Mutex::default(),
            stop: AtomicBool::new(false),
            wake,
        });
        let background = pool.clone();
        let worker = thread::Builder::new()
            .name("local-mcp".into())
            .spawn(move || background.run(rx))
            .ok()?;
        owners.insert(home.into(), pool.clone());
        Some(Self {
            pool,
            worker: Some(worker),
        })
    }
}

impl Drop for LocalServers {
    fn drop(&mut self) {
        self.pool.stop.store(true, Ordering::Release);
        lock(&OWNERS).remove(&self.pool.home);
        let _ = self.pool.wake.try_send(());
        if let Some(worker) = self.worker.take() {
            let _ = worker.join();
        }
        let slots = std::mem::take(&mut *lock(&self.pool.slots));
        // Signal EOF to all children before waiting on any one of them.
        for slot in slots.values() {
            if let Some(session) = &mut lock(&slot.state).session {
                drop(session.child.0.stdin.take());
            }
        }
        for slot in slots.values() {
            lock(&slot.state).stop(STOPPED);
        }
    }
}

/// Only retire an obsolete slot. Startup may already have observed the
/// committed revision or credential generation before its wake arrived.
pub(crate) fn catalog_changed(home: &Path, id: &str, revision: Option<&str>) {
    invalidate(home, id, |slot| Some(slot.revision.as_str()) != revision);
}

pub(crate) fn refresh(home: &Path, id: &str) {
    invalidate(home, id, |slot| {
        secrets::generation(home, id, &slot.revision) != slot.generation
    });
}

fn invalidate(home: &Path, id: &str, stale: impl FnOnce(&Slot) -> bool) {
    if let Some(pool) = lock(&OWNERS).get(home).cloned() {
        if let Some(slot) = lock(&pool.slots).get(id)
            && stale(slot)
        {
            slot.retired.store(true, Ordering::Release);
        }
        let _ = pool.wake.try_send(());
    }
}

pub(crate) fn startup_status(home: &Path, id: &str, revision: &str) -> String {
    let Some(pool) = lock(&OWNERS).get(home).cloned() else {
        return "Start Multplx to run this server.".into();
    };
    let slot = lock(&pool.slots).get(id).cloned();
    if let Some(slot) = slot
        && slot.revision == revision
        && !slot.retired.load(Ordering::Acquire)
        && let Ok(state) = slot.state.try_lock()
    {
        return match &state.phase {
            Phase::Running => "Running".into(),
            Phase::Pending => STARTING.into(),
            Phase::Stopped(reason) => reason.clone(),
        };
    }
    STARTING.into()
}

pub(in crate::library::mcp) fn invoke(
    home: &Path,
    (id, revision, recipient): (&str, &str, &str),
    original: &Budget,
    revalidate: &dyn Fn() -> Result<(), String>,
    connect: impl FnOnce(&Budget) -> Result<Session, String>,
    operation: impl FnOnce(&mut Session, &Budget) -> Result<mcp::Output, String>,
) -> Result<mcp::Output, String> {
    let pool = lock(&OWNERS).get(home).cloned().ok_or(UNAVAILABLE)?;
    let slot = pool.slot(id, revision)?;
    let cancelled = || {
        (original.cancelled)()
            || pool.stop.load(Ordering::Acquire)
            || slot.retired.load(Ordering::Acquire)
    };
    let budget = Budget {
        cancelled: &cancelled,
        until: original.until,
    };
    let mut state = loop {
        budget.check()?;
        match slot.state.try_lock() {
            Ok(state) => break state,
            Err(TryLockError::WouldBlock) => thread::sleep(TICK),
            Err(TryLockError::Poisoned(_)) => return Err(UNAVAILABLE.into()),
        }
    };
    state.check();
    if state.recipient.as_deref().is_some_and(|r| r != recipient) {
        state.stop(STOPPED);
    }
    // Waiting on another recipient or a slow handshake may outlive a grant.
    let result = (|| {
        revalidate()?;
        budget.check()?;
        if state.session.is_none() {
            state.session = Some(connect(&budget)?);
        }
        let session = state.session.as_mut().ok_or(UNAVAILABLE)?;
        operation(session, &budget)
    })();
    if result.is_ok() && budget.check().is_ok() {
        state.recipient = Some(recipient.into());
        state.phase = Phase::Running;
    } else {
        state.stop(STOPPED);
    }
    result
}
