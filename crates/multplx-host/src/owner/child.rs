//! Runs inside the dedicated per-execution guard, never in the host.
//! The only signalling code is here. No other waiters or signal handlers
//! reap children: a child exiting between try_wait and signal remains pinned
//! as an unreaped child. Never signal a process group or reconstruct a PID.

use std::fs::{self, File};
use std::io::{self, ErrorKind, Read};
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::process::{self, Child, Command, ExitStatus, Stdio};
use std::sync::{Arc, atomic::AtomicBool, mpsc};
use std::thread;
use std::time::{Duration, Instant};

use multplx_core::process::SystemProcessProbe;

use rustix::fs::{FileType, fstat};
use rustix::process::{Pid, Signal, getpgid, getsid, kill_process, setsid};
use sha2::{Digest, Sha256};

use super::pipe::{Lines, MAX, nonblocking, send};
use super::{COMMAND, ExitProof, LAUNCH, Launch, ProcessProof, Receipt};

const TICK: Duration = Duration::from_millis(50);
const GRACE: Duration = Duration::from_millis(250);

pub(super) fn nonce() -> io::Result<String> {
    let mut bytes = [0; 32];
    File::open("/dev/urandom")?.read_exact(&mut bytes)?;
    Ok(format!("{:x}", Sha256::digest(bytes)))
}

// Kernel start and executable (no mutable argv or process-list command).
// Observations never substitute for the owned handle.
fn lifetime(pid: u32) -> io::Result<String> {
    SystemProcessProbe::default()
        .launch_identity(pid)
        .map(|id| id.marker)
        .map_err(|_| ErrorKind::NotConnected.into())
}

fn receipt(value: Receipt) -> io::Result<()> {
    let mut bytes = serde_json::to_vec(&value)?;
    bytes.push(b'\n');
    send(&io::stderr(), &bytes, Instant::now() + COMMAND)
}

fn same_file(before: &fs::Metadata, after: &fs::Metadata) -> bool {
    before.dev() == after.dev()
        && before.ino() == after.ino()
        && before.ctime() == after.ctime()
        && before.ctime_nsec() == after.ctime_nsec()
        && before.len() == after.len()
}

struct Pinned {
    child: Child,
    image: fs::Metadata,
}

impl Pinned {
    fn spawn(launch: &Launch) -> io::Result<Self> {
        let before = fs::metadata(&launch.executable)?;
        if !before.is_file() {
            return Err(ErrorKind::InvalidInput.into());
        }
        let mut file = File::open(&launch.executable)?;
        if let Some(digest) = &launch.digest {
            let mut hash = Sha256::new();
            io::copy(&mut file, &mut hash)?;
            if !format!("{:x}", hash.finalize()).eq_ignore_ascii_case(digest) {
                return Err(ErrorKind::PermissionDenied.into());
            }
        }
        if !same_file(&before, &file.metadata()?)
            || !same_file(&before, &fs::metadata(&launch.executable)?)
        {
            return Err(ErrorKind::PermissionDenied.into());
        }

        let child = Command::new(&launch.executable)
            .args(&launch.args)
            .env_clear()
            .envs(launch.env.iter().map(|(k, v)| (k, v)))
            .current_dir(&launch.cwd)
            .process_group(0)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::null())
            .spawn()?;
        let result = Self {
            child,
            image: before,
        };
        if !same_file(&result.image, &fs::metadata(&launch.executable)?) {
            return Err(ErrorKind::PermissionDenied.into());
        }
        nonblocking(result.child.stdin.as_ref().unwrap())?;
        Ok(result)
    }

    fn verify(&mut self, expected: &str) -> io::Result<()> {
        let pid = Pid::from_child(&self.child);
        if self.child.try_wait()?.is_some()
            || lifetime(self.child.id())? != expected
            || getpgid(Some(pid))? != pid
            || getsid(Some(pid))? != rustix::process::getpid()
        {
            return Err(ErrorKind::NotConnected.into());
        }
        Ok(())
    }

    fn wait_for_grace(&mut self) -> io::Result<Option<ExitStatus>> {
        let deadline = Instant::now() + GRACE;
        loop {
            if let Some(status) = self.child.try_wait()? {
                return Ok(Some(status));
            }
            if Instant::now() >= deadline {
                return Ok(None);
            }
            thread::sleep(Duration::from_millis(10));
        }
    }

    fn stop(&mut self) -> io::Result<(ExitStatus, bool)> {
        drop(self.child.stdin.take());
        if let Some(status) = self.wait_for_grace()? {
            return Ok((status, false));
        }
        let term = kill_process(Pid::from_child(&self.child), Signal::TERM);
        if let Some(status) = self.wait_for_grace()? {
            return Ok((status, false));
        }
        term?;
        self.child.kill()?;
        // Host wait is bounded independently. Only a successful wait here
        // can produce a final receipt, even if the kernel delays the reap.
        Ok((self.child.wait()?, true))
    }

    fn run(
        &mut self,
        input: &mut Lines<io::Stdin>,
        proof: &ProcessProof,
    ) -> io::Result<(ExitStatus, bool)> {
        let mut ready = false;
        let mut changed = false;
        loop {
            if let Some(status) = self.child.try_wait()? {
                return Ok((status, false));
            }
            let request = match input.next(Instant::now() + TICK) {
                Ok(Some(request)) => request,
                Ok(None) => continue,
                Err(err) if err.kind() == ErrorKind::UnexpectedEof => return self.stop(),
                Err(err) => return Err(err),
            };
            // A moved or upgraded binary never inherits the prior route.
            // Keep observing the existing child, and allow explicit EOF stop,
            // but fence new submissions until the host reconciles the update.
            if changed
                || !fs::metadata(&proof.executable).is_ok_and(|now| same_file(&self.image, &now))
            {
                changed = true;
                receipt(Receipt::Changed)?;
                continue;
            }
            self.verify(&proof.child_lifetime)?;
            match request.as_slice() {
                b"!" if !ready => ready = true,
                b"." if ready && self.child.stdin.is_some() => drop(self.child.stdin.take()),
                [b'+', line @ ..] if ready && line.len() <= MAX => {
                    let stdin = self.child.stdin.as_ref().ok_or(ErrorKind::BrokenPipe)?;
                    let deadline = Instant::now() + COMMAND / 2;
                    send(stdin, line, deadline)?;
                    send(stdin, b"\n", deadline)?;
                }
                _ => return Err(ErrorKind::PermissionDenied.into()),
            }
            receipt(Receipt::Accepted)?;
        }
    }
}

impl Drop for Pinned {
    fn drop(&mut self) {
        if matches!(self.child.try_wait(), Ok(None)) {
            let _ = self.stop();
        }
    }
}

pub(super) fn serve() -> io::Result<()> {
    // Reject accidental interactive or file-based invocation. The host
    // creates all three anonymous pipes, and no listener exists to reopen.
    for mode in [
        fstat(io::stdin())?.st_mode,
        fstat(io::stdout())?.st_mode,
        fstat(io::stderr())?.st_mode,
    ] {
        if FileType::from_raw_mode(mode) != FileType::Fifo {
            return Err(ErrorKind::InvalidInput.into());
        }
    }
    // Even if the launcher inherited SIG_IGN for SIGCHLD, an explicit
    // handler ensures that kernel wait status is retained until our wait.
    signal_hook::flag::register(
        signal_hook::consts::SIGCHLD,
        Arc::new(AtomicBool::new(false)),
    )?;
    let guard_lifetime = lifetime(process::id())?;
    let session = setsid()?;
    nonblocking(&io::stderr())?;
    let mut input = Lines::new(io::stdin(), MAX + 1)?;
    let config = input
        .next(Instant::now() + LAUNCH)?
        .ok_or(ErrorKind::TimedOut)?;
    let launch: Launch = serde_json::from_slice(&config)?;
    launch.validate()?;
    let mut pinned = Pinned::spawn(&launch)?;
    let child_lifetime = lifetime(pinned.child.id())?;
    pinned.verify(&child_lifetime)?;
    let proof = ProcessProof {
        guard_pid: process::id(),
        guard_lifetime,
        child_pid: pinned.child.id(),
        child_lifetime,
        launch_id: launch.launch_id,
        executable: launch.executable,
        group: pinned.child.id(),
        session: session.as_raw_nonzero().get() as u32,
    };

    // The provider never inherits a guard channel. Relay in fixed chunks,
    // independently of control. A flooded stream or an escaped grandchild
    // holding stdout cannot delay owner-loss detection or prevent shutdown.
    let mut stdout = pinned.child.stdout.take().unwrap();
    let mut relay = File::from(rustix::io::dup(io::stdout())?);
    let (done, drain) = mpsc::sync_channel(1);
    thread::Builder::new().spawn(move || {
        let closed = io::copy(&mut stdout, &mut relay).is_ok();
        let _ = done.send(closed);
    })?;
    receipt(Receipt::Bound(proof.clone()))?;
    let (status, escalated) = pinned.run(&mut input, &proof).or_else(|_| pinned.stop())?;
    let output_closed = drain.recv_timeout(GRACE).unwrap_or(false);
    receipt(Receipt::Exited(ExitProof {
        process: proof,
        code: status.code(),
        signal: status.signal(),
        escalated,
        output_closed,
    }))
}
