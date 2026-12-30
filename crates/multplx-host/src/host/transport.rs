use super::*;
use std::{
    collections::{BTreeSet, VecDeque},
    io::{self, BufRead, Read},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, SyncSender, TrySendError},
    },
    thread,
    time::Duration,
};

// Stable machine-readable process statuses for both foreground and service
// clients. Neither stderr nor exit metadata includes paths or request data.
#[derive(Debug, PartialEq, Eq, thiserror::Error)]
pub enum HostFailure {
    #[error("Another writer owns this workspace. Reconnect to it.")]
    Busy,
    #[error("The host requires a separate, private workspace directory.")]
    Unsafe,
    #[error("The workspace format is incompatible with this host.")]
    Incompatible,
    #[error("Incomplete or damaged workspace. Preserve the original for recovery.")]
    Corrupt,
    #[error("The workspace could not be restored. Preserve it for recovery.")]
    Recovery,
    #[error("The private host connection received an invalid frame.")]
    Framing,
    #[error("The private host could not read or write the workspace or connection.")]
    Io,
}

impl HostFailure {
    pub fn exit_status(&self) -> u8 {
        match self {
            Self::Corrupt => 65,
            Self::Recovery => 70,
            Self::Io => 74,
            Self::Busy => 75,
            Self::Framing => 76,
            Self::Unsafe => 77,
            Self::Incompatible => 78,
        }
    }
}

impl From<StoreError> for HostFailure {
    fn from(error: StoreError) -> Self {
        match error {
            StoreError::Busy => Self::Busy,
            StoreError::Unsafe => Self::Unsafe,
            StoreError::Incompatible => Self::Incompatible,
            StoreError::Corrupt => Self::Corrupt,
            _ => Self::Io,
        }
    }
}

impl From<Fault> for HostFailure {
    fn from(Fault(code, _): Fault) -> Self {
        if code == "storage" {
            Self::Io
        } else {
            Self::Recovery
        }
    }
}

// A snapshot can withhold Handoff, recovery or preferences during inspection.
// Readers are transient. Invalidate only conversations actually projected while
// busy, once their last reader settles, even after viewer cancellation or timeout.
#[derive(Default)]
struct ProjectedReads(BTreeSet<String>);

impl ProjectedReads {
    fn observe(&mut self, host: &Host, reply: &Reply) {
        if let Reply::Snapshot { snapshot, .. } = reply {
            for reader in host.readers.values() {
                if snapshot
                    .agents
                    .iter()
                    .any(|agent| agent.target.conversation_id == reader.conversation_id)
                {
                    self.0.insert(reader.conversation_id.clone());
                }
            }
        }
    }

    fn settled(&mut self, host: &Host) -> bool {
        let before = self.0.len();
        self.0.retain(|cid| {
            host.readers
                .values()
                .any(|reader| &reader.conversation_id == cid)
        });
        self.0.len() != before
    }
}

/// Open exactly one owner, serving bounded NDJSON over inherited private pipes.
/// A prospective owner cannot substitute a second writer on lock refusal.
pub fn serve(home: &Path) -> Result<(), HostFailure> {
    use rustix::fs::{FileType, fstat};
    for mode in [fstat(io::stdin()), fstat(io::stdout())] {
        if !mode.is_ok_and(|m| FileType::from_raw_mode(m.st_mode) == FileType::Fifo) {
            return Err(HostFailure::Framing);
        }
    }
    let mut host = Host::open(home)?;
    let stop = Arc::new(AtomicBool::new(false));
    for signal in [
        signal_hook::consts::SIGINT,
        signal_hook::consts::SIGTERM,
        signal_hook::consts::SIGHUP,
    ] {
        signal_hook::flag::register(signal, stop.clone()).map_err(|_| HostFailure::Io)?;
    }
    let (tx, rx) = mpsc::sync_channel(16);
    thread::spawn(move || read_requests(io::stdin().lock(), tx));
    let (out, output) = mpsc::sync_channel::<Vec<u8>>(16);
    let (done, wait) = mpsc::channel();
    let disconnected = stop.clone();
    thread::spawn(move || {
        let written = output.into_iter().try_for_each(|bytes| write_frame(&bytes));
        if written.is_err() {
            disconnected.store(true, Ordering::Release);
        }
        let _ = done.send(written);
    });
    let mut cursor = host.store.cursor();
    let revisions = |host: &Host| {
        (
            host.widgets.revision,
            host.widgets.error,
            host.secrets.revision,
        )
    };
    let mut ephemeral_status = revisions(&host);
    let mut projected_reads = ProjectedReads::default();
    let mut label_reads = setup::model_labels::Pending::default();
    let mut quit = None;
    let mut pending = Outbox::default();
    let mut outcome = Ok(());
    while !host.quitting && !stop.load(Ordering::Acquire) {
        // Backpressure applies only to admission. While a full pipe drains,
        // keep consuming provider updates and settling existing requests.
        if let Err(error) = pending.flush(&out) {
            outcome = Err(error);
            break;
        }
        if !pending.frames.is_empty() {
            thread::sleep(Duration::from_millis(5));
        } else {
            let idle = host.runs.is_empty()
                && host.readers.is_empty()
                && host.deferred.is_empty()
                && !host.schedule;
            match rx.recv_timeout(Duration::from_millis(if idle { 100 } else { 10 })) {
                Ok(Ok(bytes)) => {
                    if let Some(reply) = process(&mut host, &bytes.0) {
                        if host.quitting {
                            quit = Some(reply);
                            break;
                        }
                        projected_reads.observe(&host, &reply);
                        pending.push(reply)?;
                        // Return health, local results and committed receipts
                        // before scheduling any follow-up provider work.
                        if let Err(error) = pending.flush(&out) {
                            outcome = Err(error);
                            break;
                        }
                    }
                }
                Ok(Err(error)) => {
                    outcome = Err(error);
                    break;
                }
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
                Err(mpsc::RecvTimeoutError::Timeout) if idle && host.connected => {
                    label_reads.refresh_one(&mut host)?;
                }
                Err(mpsc::RecvTimeoutError::Timeout) => {}
            }
        }
        host.pump()?;
        // A viewer can disappear before collecting a private response. Reap
        // it on the existing transport tick, even without another widget call.
        host.widgets.expire_private_reads();
        for reply in host.results.drain(..) {
            pending.push(reply)?;
        }
        let settled: Vec<_> = host
            .deferred
            .keys()
            .filter(|id| {
                host.store
                    .state()
                    .operations
                    .get(*id)
                    .is_some_and(|op| op.completed)
            })
            .cloned()
            .collect();
        for id in settled {
            let req = host.deferred.remove(&id).unwrap();
            let reply = host
                .handle(&req)
                .unwrap_or_else(|Fault(code, message)| Reply::Error {
                    id,
                    code: code.into(),
                    message,
                    retryable: false,
                });
            pending.push(reply)?;
        }
        // Changed invalidates the projection, never an operation receipt.
        // Settling an inspection can change eligibility at the same cursor.
        // Coalesce it while blocked so the pending bound is one admission
        // plus already admitted readers, setups and one invalidation.
        if host.connected
            && !host.quitting
            && pending.blocked_since.is_none()
            && (projected_reads.settled(&host)
                || cursor != host.store.cursor()
                || ephemeral_status != revisions(&host))
        {
            cursor = host.store.cursor();
            ephemeral_status = revisions(&host);
            let event = Reply::Event {
                cursor,
                owner_id: host.store.lease().owner_id.clone(),
                kind: "changed".into(),
            };
            pending.push(event)?;
        }
    }
    host.drain()?;
    drop(host.local_servers.take());
    if let Some(mut reply) = quit {
        if let Reply::Receipt {
            id,
            status,
            message,
            ..
        } = &mut reply
            && host.settle_quit(id)?
        {
            *status = "saved".into();
            *message = "Stopped".into();
        }
        pending.push(reply)?;
    }
    let deadline = Instant::now() + Duration::from_secs(1);
    while !pending.frames.is_empty() && Instant::now() < deadline {
        pending.flush(&out)?;
        if !pending.frames.is_empty() {
            thread::sleep(Duration::from_millis(5));
        }
    }
    if !pending.frames.is_empty() {
        return Err(HostFailure::Io);
    }
    drop(out);
    wait.recv_timeout(deadline.saturating_duration_since(Instant::now()))
        .map_err(|_| HostFailure::Io)??;
    outcome
}

// Do not hold Rust's global stdout lock during a blocking pipe write. A
// terminated viewer must not prevent the process exiting after a drain.
fn write_frame(mut bytes: &[u8]) -> Result<(), HostFailure> {
    while !bytes.is_empty() {
        match rustix::io::write(io::stdout(), bytes) {
            Ok(0) => return Err(HostFailure::Io),
            Ok(n) => bytes = &bytes[n..],
            Err(rustix::io::Errno::INTR) => continue,
            Err(_) => return Err(HostFailure::Io),
        }
    }
    Ok(())
}

// A complete or rejected frame may carry a private input. Erase our owned
// copy on every exit, including receiver disconnect and oversized messages.
struct InputLine(zeroize::Zeroizing<Vec<u8>>);

fn read_requests(mut stream: impl BufRead, tx: SyncSender<Result<InputLine, HostFailure>>) {
    loop {
        let mut line = InputLine(zeroize::Zeroizing::new(Vec::new()));
        let mut bounded = stream.by_ref().take(MAX_FRAME_BYTES as u64 + 2);
        match bounded.read_until(b'\n', &mut line.0) {
            Ok(0) => break,
            Err(_) => {
                let _ = tx.send(Err(HostFailure::Io));
                break;
            }
            Ok(_) if line.0.pop() != Some(b'\n') || line.0.len() > MAX_FRAME_BYTES => {
                let _ = tx.send(Err(HostFailure::Framing));
                break;
            }
            Ok(_) => {}
        }
        if tx.send(Ok(line)).is_err() {
            break;
        }
    }
}

fn process(host: &mut Host, bytes: &[u8]) -> Option<Reply> {
    // A single correlation has one terminal reply. Never let an in-flight
    // ID authorize a second action or overtake its original response.
    let waiting = |id: &str| {
        host.deferred.contains_key(id)
            || (host.readers.contains_key(id) && host.change_deadlines.get(id) != Some(&None))
    };
    let reply = match Request::decode(bytes) {
        Ok(req) if waiting(&req.id) => return None,
        Ok(req) => host
            .handle(&req)
            .unwrap_or_else(|Fault(code, message)| Reply::Error {
                id: req.id,
                code: code.into(),
                message,
                retryable: matches!(code, "storage" | "busy" | "stale_target"),
            }),
        Err(message) => {
            // Parse only the routing field. Do not copy a malformed secret
            // request into a generic JSON value to recover its correlation.
            #[derive(serde::Deserialize)]
            struct Correlation {
                id: String,
            }
            let id = serde_json::from_slice::<Correlation>(bytes)
                .ok()
                .map(|request| request.id)
                .filter(|id| id.len() <= 512)
                .unwrap_or_default();
            if waiting(&id) {
                return None;
            }
            Reply::Error {
                id,
                code: "invalid_request".into(),
                message,
                retryable: false,
            }
        }
    };
    match &reply {
        Reply::Receipt { id, status, .. }
            if status == "pending"
                && (host.deferred.contains_key(id) || host.readers.contains_key(id)) =>
        {
            None
        }
        _ => Some(reply),
    }
}

#[derive(Default)]
struct Outbox {
    frames: VecDeque<Vec<u8>>,
    blocked_since: Option<Instant>,
}

impl Outbox {
    fn flush(&mut self, out: &SyncSender<Vec<u8>>) -> Result<(), HostFailure> {
        while let Some(frame) = self.frames.pop_front() {
            match out.try_send(frame) {
                Ok(()) => self.blocked_since = None,
                Err(TrySendError::Disconnected(_)) => return Err(HostFailure::Io),
                Err(TrySendError::Full(frame)) => {
                    self.frames.push_front(frame);
                    let start = self.blocked_since.get_or_insert_with(Instant::now);
                    if start.elapsed() >= Duration::from_secs(30) {
                        return Err(HostFailure::Io);
                    }
                    break;
                }
            }
        }
        Ok(())
    }

    fn push(&mut self, reply: Reply) -> Result<(), HostFailure> {
        let frame = Frame::new(reply);
        let mut bytes = match frame.encode() {
            Ok(bytes) => bytes,
            Err(message) => {
                let id = match frame.body {
                    Reply::Performance { id, .. }
                    | Reply::Settings { id, .. }
                    | Reply::Dependencies { id, .. }
                    | Reply::Decisions { id, .. }
                    | Reply::Events { id, .. }
                    | Reply::Snapshot { id, .. }
                    | Reply::ChatImage { id, .. }
                    | Reply::SentAttachment { id, .. }
                    | Reply::Artifact { id, .. }
                    | Reply::Changes { id, .. }
                    | Reply::Receipt { id, .. }
                    | Reply::Error { id, .. } => id,
                    Reply::Event { .. } => return Err(HostFailure::Framing),
                };
                let Ok(bytes) = Frame::new(Reply::Error {
                    id,
                    code: "frame_limit".into(),
                    message,
                    retryable: false,
                })
                .encode() else {
                    return Err(HostFailure::Framing);
                };
                bytes
            }
        };
        bytes.push(b'\n');
        self.frames.push_back(bytes);
        Ok(())
    }
}

#[cfg(test)]
mod tests;
