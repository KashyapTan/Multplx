use super::*;
use std::{
    io::{self, BufRead, Read, Write},
    sync::{
        Arc,
        atomic::{AtomicBool, Ordering},
        mpsc::{self, SyncSender},
    },
    thread,
    time::Duration,
};

/// Open exactly one owner, serving bounded NDJSON over inherited private pipes.
/// A prospective owner cannot substitute a second writer on lock refusal.
pub fn serve(home: &Path) -> Result<(), String> {
    use rustix::fs::{FileType, fstat};
    for mode in [fstat(io::stdin()), fstat(io::stdout())] {
        if !mode.is_ok_and(|m| FileType::from_raw_mode(m.st_mode) == FileType::Fifo) {
            return Err("The private host requires inherited application pipes.".into());
        }
    }
    let mut host = Host::open(home)?;
    let stop = Arc::new(AtomicBool::new(false));
    for signal in [
        signal_hook::consts::SIGINT,
        signal_hook::consts::SIGTERM,
        signal_hook::consts::SIGHUP,
    ] {
        signal_hook::flag::register(signal, stop.clone()).map_err(|e| e.to_string())?;
    }
    let (tx, rx) = mpsc::sync_channel(16);
    thread::spawn(move || read_requests(io::stdin().lock(), tx));
    let (out, output) = mpsc::sync_channel::<Vec<u8>>(16);
    let (done, wait) = mpsc::channel();
    let disconnected = stop.clone();
    thread::spawn(move || {
        let mut stream = io::stdout().lock();
        for bytes in output {
            if stream
                .write_all(&bytes)
                .and_then(|_| stream.flush())
                .is_err()
            {
                disconnected.store(true, Ordering::Release);
                break;
            }
        }
        let _ = done.send(());
    });
    let mut cursor = host.store.cursor();
    let mut quit = None;
    while !host.quitting && !stop.load(Ordering::Acquire) {
        match rx.recv_timeout(Duration::from_millis(
            if host.runs.is_empty()
                && host.readers.is_empty()
                && host.deferred.is_empty()
                && !host.schedule
            {
                100
            } else {
                10
            },
        )) {
            Ok(bytes) => {
                let reply = process(&mut host, &bytes);
                if host.quitting {
                    quit = Some(reply);
                    break;
                }
                let pending = matches!(&reply,Reply::Receipt{id,status,..} if status=="pending" && (host.deferred.contains_key(id)||host.readers.contains_key(id)));
                if !pending && !send(&out, reply) {
                    break;
                }
            }
            Err(mpsc::RecvTimeoutError::Disconnected) => break,
            Err(mpsc::RecvTimeoutError::Timeout) => {}
        }
        host.pump().map_err(|e| e.1)?;
        for reply in host.results.drain(..) {
            if !send(&out, reply) {
                stop.store(true, Ordering::Release);
                break;
            }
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
            if !send(&out, reply) {
                stop.store(true, Ordering::Release);
                break;
            }
        }
        if host.connected && !host.quitting && cursor != host.store.cursor() {
            cursor = host.store.cursor();
            let event = Reply::Event {
                cursor,
                owner_id: host.store.lease().owner_id.clone(),
                kind: "changed".into(),
            };
            if !send(&out, event) {
                break;
            }
        }
    }
    host.drain().map_err(|e| e.1)?;
    drop(host.local_servers.take());
    if let Some(mut reply) = quit {
        if let Reply::Receipt {
            id,
            status,
            message,
            ..
        } = &mut reply
            && host.settle_quit(id).map_err(|e| e.1)?
        {
            *status = "saved".into();
            *message = "Stopped".into();
        }
        send(&out, reply);
    }
    drop(out);
    let _ = wait.recv_timeout(Duration::from_secs(1));
    Ok(())
}

fn read_requests(mut stream: impl BufRead, tx: SyncSender<Vec<u8>>) {
    loop {
        let mut line = Vec::new();
        let mut bounded = stream.by_ref().take(MAX_FRAME_BYTES as u64 + 2);
        if bounded.read_until(b'\n', &mut line).is_err() {
            break;
        }
        if line.pop() != Some(b'\n') {
            break;
        }
        if tx.send(line).is_err() {
            break;
        }
    }
}

fn process(host: &mut Host, bytes: &[u8]) -> Reply {
    match Request::decode(bytes) {
        Ok(req) => host
            .handle(&req)
            .unwrap_or_else(|Fault(code, message)| Reply::Error {
                id: req.id,
                code: code.into(),
                message,
                retryable: code == "storage",
            }),
        Err(message) => {
            let id = serde_json::from_slice::<serde_json::Value>(bytes)
                .ok()
                .and_then(|v| {
                    v.get("id")?
                        .as_str()
                        .filter(|id| id.len() <= 512)
                        .map(str::to_owned)
                })
                .unwrap_or_default();
            Reply::Error {
                id,
                code: "invalid_request".into(),
                message,
                retryable: false,
            }
        }
    }
}

fn send(out: &SyncSender<Vec<u8>>, reply: Reply) -> bool {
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
                | Reply::Artifact { id, .. }
                | Reply::Changes { id, .. }
                | Reply::Receipt { id, .. }
                | Reply::Error { id, .. } => id,
                _ => return false,
            };
            let Ok(bytes) = Frame::new(Reply::Error {
                id,
                code: "frame_limit".into(),
                message,
                retryable: false,
            })
            .encode() else {
                return false;
            };
            bytes
        }
    };
    bytes.push(b'\n');
    out.try_send(bytes).is_ok()
}
