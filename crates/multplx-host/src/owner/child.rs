//! Runs inside the dedicated per-execution guard, never in the host.
//! The only signalling code is here. No other waiters or signal handlers
//! reap children: a child exiting between try_wait and signal remains pinned
//! as an unreaped child. Never signal a process group or reconstruct a PID.

use std::ffi::OsString;
use std::fs::{self, File};
use std::io::{self, ErrorKind, Read};
use std::os::unix::fs::MetadataExt;
use std::os::unix::process::{CommandExt, ExitStatusExt};
use std::path::{Path, PathBuf};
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

// Only the driver can select this channel, after authorizing the exact
// active turn. Do not allow arbitrary protocol traffic under stop authority.
#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Control {
    #[serde(rename = "id")]
    _id: u64,
    method: String,
    params: StopTarget,
}

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields, rename_all = "camelCase")]
struct StopTarget {
    thread_id: String,
    turn_id: Option<String>,
}

#[derive(Default)]
struct StopSequence(Option<(String, usize)>);

impl StopSequence {
    fn accept(&mut self, line: &[u8]) -> bool {
        const CHECKS: [&str; 3] = [
            "thread/read",
            "thread/queue/list",
            "thread/backgroundTerminals/list",
        ];
        let Ok(Control { method, params, .. }) = serde_json::from_slice(line) else {
            return false;
        };
        match &mut self.0 {
            None if method == "turn/interrupt"
                && !params.thread_id.is_empty()
                && params.turn_id.as_ref().is_some_and(|turn| !turn.is_empty()) =>
            {
                self.0 = Some((params.thread_id, 0));
            }
            Some((thread, step))
                if method == CHECKS[*step]
                    && *thread == params.thread_id
                    && params.turn_id.is_none() =>
            {
                *step += 1;
                if *step == CHECKS.len() {
                    self.0 = None;
                }
            }
            _ => return false,
        }
        true
    }
}

// On macOS proc_pidpath follows a renamed executable. Only an interrupt
// may tolerate that path change. Both kernel birth and the observed image
// must still agree with the original held file. Never execute or signal by
// this path. A missing or ambiguous observation leaves the request fenced.
#[cfg(target_os = "macos")]
fn moved_image(expected: &str, current: &str, pinned: &fs::Metadata) -> bool {
    fn split(marker: &str) -> Option<(&str, &str)> {
        marker
            .strip_prefix("launch-executable-v1=macos:")?
            .split_once(':')
    }
    let (Some((before, _)), Some((now, path))) = (split(expected), split(current)) else {
        return false;
    };
    before == now
        && path.starts_with('/')
        && fs::metadata(path)
            .is_ok_and(|image| image.dev() == pinned.dev() && image.ino() == pinned.ino())
}

// The image inode alone cannot distinguish two aliases of a multicall
// executable. Conversely the final symlink alone cannot detect a package
// directory replaced by an alias to the same binary.
#[derive(Eq, PartialEq)]
struct InstallationPath {
    resolved: PathBuf,
    link: Option<(u64, u64, OsString)>,
}

impl InstallationPath {
    fn capture(path: &Path) -> io::Result<Self> {
        let entry = fs::symlink_metadata(path)?;
        let link = if entry.is_symlink() {
            Some((
                entry.dev(),
                entry.ino(),
                fs::read_link(path)?.into_os_string(),
            ))
        } else {
            None
        };
        Ok(Self {
            resolved: path.canonicalize()?,
            link,
        })
    }

    fn unchanged(&self, path: &Path, image: &fs::Metadata) -> bool {
        Self::capture(path).is_ok_and(|now| now == *self)
            && fs::metadata(path).is_ok_and(|now| same_file(image, &now))
    }
}

struct Pinned {
    child: Child,
    installation: InstallationPath,
    image: fs::Metadata,
    image_handle: File,
}

impl Pinned {
    fn spawn(launch: &Launch) -> io::Result<Self> {
        let installation = InstallationPath::capture(&launch.executable)?;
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
            || !installation.unchanged(&launch.executable, &before)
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
            installation,
            image: before,
            image_handle: file,
        };
        if !result
            .installation
            .unchanged(&launch.executable, &result.image)
        {
            return Err(ErrorKind::PermissionDenied.into());
        }
        nonblocking(result.child.stdin.as_ref().unwrap())?;
        Ok(result)
    }

    fn bind_lifetime(&mut self) -> io::Result<String> {
        let marker = lifetime(self.child.id())?;
        self.verify(&marker, false)?;
        Ok(marker)
    }

    fn verify(&mut self, expected: &str, stopping_moved: bool) -> io::Result<()> {
        let pid = Pid::from_child(&self.child);
        if self.child.try_wait()?.is_some()
            || getpgid(Some(pid))? != pid
            || getsid(Some(pid))? != rustix::process::getpid()
        {
            return Err(ErrorKind::NotConnected.into());
        }
        let current = lifetime(self.child.id())?;
        if stopping_moved {
            let pinned = self.image_handle.metadata()?;
            // Renaming changes ctime, but must not change file contents.
            if self.image.len() != pinned.len()
                || self.image.mtime() != pinned.mtime()
                || self.image.mtime_nsec() != pinned.mtime_nsec()
            {
                return Err(ErrorKind::NotConnected.into());
            }
            #[cfg(target_os = "macos")]
            if moved_image(expected, &current, &pinned) {
                return Ok(());
            }
            #[cfg(target_os = "macos")]
            return Err(ErrorKind::NotConnected.into());
        }
        // Linux markers include both the start tick and image dev/inode.
        if current != expected {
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
        let mut stopping = StopSequence::default();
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
            // Restoring the path cannot reauthorize this execution. Recovery
            // needs a new, explicitly verified launch from the owner.
            changed = changed || !self.installation.unchanged(&proof.executable, &self.image);
            let stop = request.starts_with(b"-");
            if (changed && !stop)
                || self.verify(&proof.child_lifetime, changed && stop).is_err()
                || (stop && !stopping.accept(&request[1..]))
            {
                receipt(Receipt::Changed)?;
                continue;
            }
            match request.as_slice() {
                b"!" if !ready && self.child.stdin.is_some() => ready = true,
                b"." if ready && self.child.stdin.is_some() => drop(self.child.stdin.take()),
                [b'+' | b'-', line @ ..] if ready && line.len() <= MAX => {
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
    let child_lifetime = pinned.bind_lifetime()?;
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
    if launch.eof_on_bound {
        // Close only the provider's input. The guard's lifetime pipe stays
        // open for owner loss and cancellation while stdout drains.
        drop(pinned.child.stdin.take());
    }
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

#[cfg(all(test, target_os = "macos"))]
#[test]
fn moved_image_requires_original_kernel_birth_and_pinned_inode() {
    let dir = tempfile::tempdir().unwrap();
    let original = dir.path().join("old");
    let moved = dir.path().join("moved:name");
    fs::write(&original, b"peer").unwrap();
    let pinned = File::open(&original).unwrap();
    let marker = |birth: &str, path: &std::path::Path| {
        format!("launch-executable-v1=macos:{birth}:{}", path.display())
    };
    let expected = marker("1.000001", &original);
    fs::rename(&original, &moved).unwrap();
    fs::write(&original, b"peer").unwrap();
    let metadata = pinned.metadata().unwrap();
    assert!(moved_image(
        &expected,
        &marker("1.000001", &moved),
        &metadata
    ));
    assert!(!moved_image(
        &expected,
        &marker("2.000001", &moved),
        &metadata
    ));
    assert!(!moved_image(&expected, &expected, &metadata));
    assert!(!moved_image(&expected, "unknown", &metadata));
    fs::remove_file(&moved).unwrap();
    assert!(!moved_image(
        &expected,
        &marker("1.000001", &moved),
        &metadata
    ));
}

#[cfg(test)]
#[test]
fn completed_probe_cannot_acquire_a_live_binding_from_its_report() {
    use rustix::process::{WaitId, WaitIdOptions, waitid};

    let mut command = Command::new("/bin/sh");
    command
        .current_dir("/")
        .env_clear()
        .args(["-c", "printf '{}'"]);
    let digest = format!("{:x}", Sha256::digest(fs::read("/bin/sh").unwrap()));
    let mut launch = Launch::from_command(&command, Some(digest)).unwrap();
    launch.eof_on_bound = true;
    let mut pinned = Pinned::spawn(&launch).unwrap();
    // Observe the exact child without reaping it. Even its successful exit
    // and a complete JSON report cannot replace live identity verification.
    let exited = waitid(
        WaitId::Pid(Pid::from_child(&pinned.child)),
        WaitIdOptions::EXITED | WaitIdOptions::NOWAIT,
    )
    .unwrap()
    .unwrap();
    assert_eq!(exited.exit_status(), Some(0));
    let mut report = String::new();
    pinned
        .child
        .stdout
        .take()
        .unwrap()
        .read_to_string(&mut report)
        .unwrap();
    assert_eq!(report, "{}");
    assert!(pinned.bind_lifetime().is_err());
    assert!(pinned.child.wait().unwrap().success());
}
