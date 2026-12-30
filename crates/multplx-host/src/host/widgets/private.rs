//! One native vault grant allows a single HTTPS GET. Only the authenticated
//! viewer can collect the projected result, once, on the same live mount.
//! No public broker entry, persisted grant or response cache is involved.
use super::*;
use crate::widgets::private_feed;
use sha2::{Digest, Sha256};
use std::{
    sync::Weak,
    thread::JoinHandle,
    time::{SystemTime, UNIX_EPOCH},
};

const MAX_PENDING: usize = 4;
const READS_PER_GRANT: usize = 4;
const EXPIRY: Duration = Duration::from_secs(25);
const INTERVAL: Duration = Duration::from_secs(60);
const UNAVAILABLE: &str = "Private data unavailable.";

type Connector = fn(&str, &[String], &str, &dyn Fn() -> bool) -> Result<Value, ()>;

struct Pending {
    receipt: String,
    revision: String,
    name: String,
    fields: Vec<String>,
    live: Arc<AtomicBool>,
    cancelled: Arc<AtomicBool>,
    started: Instant,
    job: JoinHandle<Result<Value, ()>>,
}

impl Pending {
    fn current(&self) -> bool {
        self.live.load(Ordering::Acquire)
            && !self.cancelled.load(Ordering::Acquire)
            && self.started.elapsed() < EXPIRY
    }
}

// Separate mounts need independent deliveries. Give each one a refresh
// interval and also cap repeated remounts under the same vault revision.
// Keep only opaque revision and lease identities, never the endpoint or data.
struct Admission {
    revision: String,
    mount: Weak<AtomicBool>,
    until: Instant,
}

pub(super) struct Reads {
    pending: Vec<Pending>,
    admissions: Vec<Admission>,
    connector: Connector,
}

impl Default for Reads {
    fn default() -> Self {
        Self {
            pending: Vec::new(),
            admissions: Vec::new(),
            connector: private_feed::read,
        }
    }
}

impl Reads {
    pub(super) fn prune(&mut self) {
        // Cancelled workers still count against capacity until they exit.
        self.pending.retain(|p| p.current() || !p.job.is_finished());
        if !self.admissions.is_empty() {
            let now = Instant::now();
            self.admissions.retain(|read| read.until > now);
        }
    }

    pub(super) fn start(
        &mut self,
        mount: &Mount,
        store: &mut WidgetStore,
        read: &WidgetPrivateRead,
    ) -> ResultValue {
        if !read.valid()
            || !mount.ready
            || mount.preview
            || read.id != mount.id
            || read.version != mount.version
            || read.generation != mount.generation
            || mount.release_digest.as_deref() != Some(&read.release_digest)
        {
            return Err(DENIED.into());
        }
        self.prune();
        let revision = read.credential_revision.to_ascii_lowercase();
        let lease = Arc::downgrade(&mount.live);
        let mut recent = self
            .admissions
            .iter()
            .filter(|read| read.revision == revision);
        if self.admissions.len() >= LIMIT
            || recent.clone().count() >= READS_PER_GRANT
            || recent.any(|read| read.mount.ptr_eq(&lease))
        {
            return Ok(unavailable());
        }
        authorize(mount, store, &read.name, &read.fields)?;
        // A newer grant on this mount supersedes any in-flight operation
        // for the same logical source. Normally native also drops the lease.
        for prior in &self.pending {
            if Arc::ptr_eq(&prior.live, &mount.live)
                && prior.name == read.name
                && prior.revision != revision
            {
                prior.cancelled.store(true, Ordering::Release);
            }
        }
        self.prune();
        if self.pending.len() >= MAX_PENDING {
            return Ok(unavailable());
        }
        let receipt = opaque_token()?;
        let live = mount.live.clone();
        let cancelled = Arc::new(AtomicBool::new(false));
        let revoked = cancelled.clone();
        let started = Instant::now();
        let connector = self.connector;
        let url = read.url.clone();
        let fields = read.fields.clone();
        let bearer = read.bearer.clone();
        let job = std::thread::Builder::new()
            .name("widget-private-read".into())
            .spawn(move || {
                let cancelled = || {
                    !live.load(Ordering::Acquire)
                        || revoked.load(Ordering::Acquire)
                        || started.elapsed() >= EXPIRY
                };
                if cancelled() {
                    return Err(());
                }
                let data = connector(&url, &fields, &bearer.0, &cancelled)?;
                if cancelled() || !projected(&data, &fields) || data.to_string().contains(&bearer.0)
                {
                    return Err(());
                }
                Ok(data)
            })
            .map_err(|_| UNAVAILABLE)?;
        self.admissions.push(Admission {
            revision: revision.clone(),
            mount: lease,
            until: started + INTERVAL,
        });
        self.pending.push(Pending {
            receipt: receipt.clone(),
            revision,
            name: read.name.clone(),
            fields: read.fields.clone(),
            live: mount.live.clone(),
            cancelled,
            started,
            job,
        });
        Ok(waiting(&receipt))
    }

    pub(super) fn poll(
        &mut self,
        mount: &Mount,
        store: &mut WidgetStore,
        receipt: &str,
        revision: &str,
    ) -> ResultValue {
        self.prune();
        let index = self
            .pending
            .iter()
            .position(|p| {
                p.receipt == receipt
                    && p.revision.eq_ignore_ascii_case(revision)
                    && Arc::ptr_eq(&p.live, &mount.live)
                    && p.current()
            })
            .ok_or(EXPIRED)?;
        if !self.pending[index].job.is_finished() {
            return Ok(waiting(receipt));
        }
        let pending = self.pending.swap_remove(index);
        authorize(mount, store, &pending.name, &pending.fields)?;
        if !pending.current() {
            return Err(EXPIRED.into());
        }
        let Ok(Ok(data)) = pending.job.join() else {
            return Ok(unavailable());
        };
        let digest = Sha256::digest(data.to_string().as_bytes());
        let version = digest[..6]
            .iter()
            .fold(0u64, |n, b| (n << 8) | u64::from(*b))
            + 1;
        let timestamp = SystemTime::now()
            .duration_since(UNIX_EPOCH)
            .map_err(|_| UNAVAILABLE)?
            .as_millis() as u64;
        Ok(result(
            json!({"data":data,"version":version,"asOf":timestamp,
            "stale":false,"retry_after_ms":60000}),
        ))
    }
}

fn authorize(
    mount: &Mount,
    store: &mut WidgetStore,
    name: &str,
    fields: &[String],
) -> Result<(), String> {
    if !mount.ready || mount.preview || !mount.live.load(Ordering::Acquire) {
        return Err(DENIED.into());
    }
    store.authorize_private(
        &mount.id,
        mount.version,
        mount.generation,
        mount.release_digest.as_deref().ok_or(DENIED)?,
        name,
        fields,
    )
}

fn projected(data: &Value, fields: &[String]) -> bool {
    data.as_object().is_some_and(|map| {
        map.len() == fields.len()
            && fields.iter().all(|name| {
                map.get(name).is_some_and(|v| {
                    v.is_boolean() || v.as_i64().is_some_and(|n| n.unsigned_abs() < 1 << 53)
                })
            })
    })
}

fn waiting(receipt: &str) -> Value {
    json!({"receipt":receipt,"retry_after_ms":500})
}

fn result(value: Value) -> Value {
    json!({"result_json":value.to_string()})
}

fn unavailable() -> Value {
    result(json!({"data":null,"version":0,"asOf":null,"stale":true,
        "error":UNAVAILABLE,"reason":"unavailable","retry_after_ms":60000}))
}

#[cfg(test)]
impl Reads {
    pub(super) fn fixture(&mut self, connector: Connector) {
        self.connector = connector;
    }

    pub(super) fn settle(&self) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while self.pending.iter().any(|read| !read.job.is_finished()) {
            assert!(Instant::now() < deadline, "private fixture did not finish");
            std::thread::yield_now();
        }
    }

    pub(super) fn expire(&mut self) {
        self.settle();
        for pending in &mut self.pending {
            pending.started -= EXPIRY;
        }
        self.prune();
        assert!(self.pending.is_empty());
    }
}
