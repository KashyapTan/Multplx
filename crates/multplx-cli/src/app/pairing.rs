//! The user conveys a one-time key from this terminal to the running app.
//! Authenticate both peers before forwarding actions. Each sealed frame binds
//! both challenges and the direction/order of the request or response.
use ring::aead::{Aad, CHACHA20_POLY1305, LessSafeKey, Nonce, UnboundKey};
use sha2::{Digest, Sha256};
use std::fs::{self, DirBuilder};
use std::io::{self, Read, Write};
use std::os::unix::{
    fs::DirBuilderExt,
    net::{UnixListener, UnixStream},
};
use std::path::PathBuf;
use std::sync::{
    Arc,
    atomic::{AtomicBool, Ordering},
};
use std::time::{Duration, Instant};

const ERROR: &str = "Unable to pair. Start a fresh command and connect in Multplx Settings.";
const ACK: &[u8] = b"mx.app.v1";
const IO_TIMEOUT: Duration = Duration::from_secs(15);

// Let the app's HostOperation deadline fire and return a sealed error before
// abandoning the stream. An external operation name alone never selects this.
fn reply_budget(body: &[u8]) -> Duration {
    let Ok(input) = serde_json::from_slice::<serde_json::Value>(body) else {
        return IO_TIMEOUT;
    };
    if input["action"] != "inspect" {
        return IO_TIMEOUT;
    }
    let seconds = match input["operation"].as_str() {
        Some("detect_provider") => 120,
        Some(
            "mcp"
            | "mcp_page"
            | "library_scan"
            | "library_list"
            | "native_page"
            | "library_preview_local"
            | "library_preview_edit_local",
        ) => 90,
        Some("models" | "skills") => 20, // ordinary background viewer
        _ => return IO_TIMEOUT,
    };
    Duration::from_secs(seconds) + IO_TIMEOUT
}

struct Endpoint(PathBuf);

impl Endpoint {
    fn bind(code: &str) -> io::Result<(Self, UnixListener)> {
        let path = PathBuf::from(format!("/tmp/mx-app-{:x}", Sha256::digest(code.as_bytes())));
        DirBuilder::new().mode(0o700).create(&path)?;
        let endpoint = Self(path);
        let listener = UnixListener::bind(endpoint.0.join("pair"))?;
        listener.set_nonblocking(true)?;
        Ok((endpoint, listener))
    }
}

impl Drop for Endpoint {
    fn drop(&mut self) {
        let _ = fs::remove_file(self.0.join("pair"));
        let _ = fs::remove_dir(&self.0);
    }
}

fn random<const N: usize>() -> Result<[u8; N], &'static str> {
    let mut bytes = [0u8; N];
    getrandom::fill(&mut bytes).map_err(|_| ERROR)?;
    Ok(bytes)
}

pub(super) fn pair() -> Result<Channel, &'static str> {
    use signal_hook::{
        consts::{SIGHUP, SIGINT, SIGTERM},
        flag,
    };
    let cancelled = Arc::new(AtomicBool::new(false));
    for signal in [SIGINT, SIGTERM, SIGHUP] {
        flag::register_conditional_shutdown(signal, 128 + signal, cancelled.clone())
            .map_err(|_| ERROR)?;
        flag::register(signal, cancelled.clone()).map_err(|_| ERROR)?;
    }
    let stream = accept(&cancelled, |code| {
        eprintln!(
            "Enter this one-time code in Multplx Settings within 90 seconds. Keep it private.\n{code}"
        );
    });
    // The endpoint has been unlinked. Subsequent signals can exit immediately.
    cancelled.store(true, Ordering::Relaxed);
    let (stream, code) = stream?;
    let channel = Channel::open(stream, &code)?;
    eprintln!("Paired for up to five minutes. Changes require approval in Multplx.");
    Ok(channel)
}

fn accept(
    cancelled: &AtomicBool,
    announce: impl FnOnce(&str),
) -> Result<(UnixStream, String), &'static str> {
    let code = format!("{:032x}", u128::from_be_bytes(random()?));
    let (_cleanup, listener) = Endpoint::bind(&code).map_err(|_| ERROR)?;
    announce(&code);
    let end = Instant::now() + Duration::from_secs(90);
    let stream = wait_for_peer(cancelled, end, || {
        listener.accept().map(|(stream, _)| stream)
    })?;
    Ok((stream, code))
}

fn wait_for_peer(
    cancelled: &AtomicBool,
    end: Instant,
    mut accept: impl FnMut() -> io::Result<UnixStream>,
) -> Result<UnixStream, &'static str> {
    while Instant::now() < end && !cancelled.load(Ordering::Relaxed) {
        match accept() {
            Ok(stream) => return Ok(stream),
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::WouldBlock | io::ErrorKind::Interrupted
                ) =>
            {
                let remaining = end.saturating_duration_since(Instant::now());
                std::thread::sleep(remaining.min(Duration::from_millis(50)));
            }
            _ => return Err(ERROR),
        }
    }
    Err("Pairing cancelled or expired.")
}

// Never wait for socket data or spin until the session ends. Only an
// actual WouldBlock proves the peer is idle and another send is safe.
fn idle_peer(end: Instant, mut read: impl FnMut() -> io::Result<usize>) -> bool {
    for _ in 0..3 {
        if Instant::now() >= end {
            return false;
        }
        match read() {
            Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
            Err(e) => return e.kind() == io::ErrorKind::WouldBlock,
            Ok(_) => return false,
        }
    }
    false
}

pub(super) struct Channel {
    stream: UnixStream,
    key: LessSafeKey,
    binding: Vec<u8>,
    sequence: u64,
}

impl Channel {
    fn open(stream: UnixStream, code: &str) -> Result<Self, &'static str> {
        // BSD sockets can inherit O_NONBLOCK from the listening socket.
        stream.set_nonblocking(false).map_err(|_| ERROR)?;
        let mut channel = Self {
            stream,
            key: LessSafeKey::new(
                UnboundKey::new(&CHACHA20_POLY1305, code.as_bytes()).map_err(|_| ERROR)?,
            ),
            binding: random::<16>()?.to_vec(),
            sequence: 0,
        };
        channel
            .stream
            .set_write_timeout(Some(IO_TIMEOUT))
            .map_err(|_| ERROR)?;
        channel
            .stream
            .write_all(&channel.binding)
            .map_err(|_| ERROR)?;
        let challenge = channel.receive_before(16, Instant::now() + IO_TIMEOUT)?;
        if challenge.len() != 16 {
            return Err(ERROR);
        }
        channel.binding.extend(challenge);
        channel.send(ACK)?;
        Ok(channel)
    }

    fn aad(&mut self) -> Aad<Vec<u8>> {
        let mut aad = self.binding.clone();
        aad.extend(self.sequence.to_be_bytes());
        self.sequence += 1;
        Aad::from(aad)
    }

    fn send(&mut self, bytes: &[u8]) -> Result<(), &'static str> {
        let nonce = random::<12>()?;
        let mut body = bytes.to_vec();
        let aad = self.aad();
        self.key
            .seal_in_place_append_tag(Nonce::assume_unique_for_key(nonce), aad, &mut body)
            .map_err(|_| ERROR)?;
        let size = (nonce.len() + body.len()) as u32;
        self.stream
            .write_all(&size.to_be_bytes())
            .and_then(|_| self.stream.write_all(&nonce))
            .and_then(|_| self.stream.write_all(&body))
            .map_err(|_| ERROR)
    }

    fn read_once(&mut self, bytes: &mut [u8], timeout: Duration) -> io::Result<usize> {
        if timeout.is_zero() {
            return Err(io::ErrorKind::TimedOut.into());
        }
        match self.stream.set_read_timeout(Some(timeout)) {
            Ok(()) => self.stream.read(bytes),
            // Darwin rejects SO_RCVTIMEO after the peer closes, even with
            // unread bytes. Read once without blocking to distinguish a
            // buffered frame from EOF. Never assume the error means EOF.
            Err(e) if e.kind() == io::ErrorKind::InvalidInput => {
                self.stream.set_nonblocking(true)?;
                let result = self.stream.read(bytes);
                // A failed restore after consuming bytes must not trigger
                // an EINTR retry of that same read.
                self.stream
                    .set_nonblocking(false)
                    .map_err(|_| io::Error::other("failed to restore blocking mode"))?;
                result
            }
            Err(e) => Err(e),
        }
    }

    // A socket timeout alone restarts on each partial read. Bound the entire
    // frame, including its length and nonce, by the same absolute deadline.
    fn read_before(&mut self, mut bytes: &mut [u8], end: Instant) -> Result<(), &'static str> {
        while !bytes.is_empty() {
            let remaining = end.checked_duration_since(Instant::now()).ok_or(ERROR)?;
            match self.read_once(bytes, remaining) {
                Ok(0) => return Err(ERROR),
                Ok(n) => bytes = &mut bytes[n..],
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                Err(_) => return Err(ERROR),
            }
        }
        Ok(())
    }

    fn receive_before(&mut self, max: usize, end: Instant) -> Result<Vec<u8>, &'static str> {
        let mut len = [0u8; 4];
        self.read_before(&mut len, end)?;
        let size = u32::from_be_bytes(len) as usize;
        if !(28..=max + 28).contains(&size) {
            return Err(ERROR);
        }
        let mut nonce = [0u8; 12];
        let mut body = vec![0u8; size - 12];
        self.read_before(&mut nonce, end)?;
        self.read_before(&mut body, end)?;
        let aad = self.aad();
        let plain = self
            .key
            .open_in_place(Nonce::assume_unique_for_key(nonce), aad, &mut body)
            .map_err(|_| ERROR)?;
        Ok(plain.to_vec())
    }

    pub(super) fn exchange(
        &mut self,
        body: &[u8],
        end: Instant,
    ) -> Result<serde_json::Value, &'static str> {
        let remaining = end.checked_duration_since(Instant::now()).ok_or(ERROR)?;
        self.stream
            .set_write_timeout(Some(remaining.min(IO_TIMEOUT)))
            .map_err(|_| ERROR)?;
        self.send(body)?;
        let deadline = end.min(Instant::now() + reply_budget(body));
        // Only a whole authenticated reply (including an error object) allows
        // another turn. The caller drops this channel on any framing failure.
        let value: serde_json::Value =
            serde_json::from_slice(&self.receive_before(1_048_576, deadline)?)
                .map_err(|_| ERROR)?;
        value.is_object().then_some(value).ok_or(ERROR)
    }

    pub(super) fn closed(&mut self, end: Instant) -> bool {
        // A reply without an outstanding request is a protocol error too.
        if self.stream.set_nonblocking(true).is_err() {
            return true;
        }
        let idle = idle_peer(end, || self.stream.read(&mut [0]));
        self.stream.set_nonblocking(false).is_err() || !idle
    }
}

#[cfg(test)]
mod tests;
