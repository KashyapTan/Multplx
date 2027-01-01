//! Per-attempt execution custody. An in-memory Guard is a capability, issued
//! once and never rebuilt from a stored PID, endpoint name, or proof. The
//! host dispatches through identity::Custody after checking durable authority.
//!
//! The host holds the only writer of the lifetime pipe. The guard role owns
//! the only Child handle. Its stderr is reserved for control receipts; stdout
//! carries only provider output. Neither descriptor is passed to the provider.

mod checkout;
mod child;
pub(crate) use checkout::owns_occupants;
pub(crate) mod pipe;

use std::io::{self, ErrorKind};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStderr, ChildStdout, Command, ExitCode, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

use pipe::{Lines, MAX, nonblocking, send};

const LAUNCH: Duration = Duration::from_secs(30);
const COMMAND: Duration = Duration::from_secs(2);
const SHUTDOWN: Duration = Duration::from_secs(4);

#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ProcessProof {
    pub guard_pid: u32,
    pub guard_lifetime: String,
    pub child_pid: u32,
    pub child_lifetime: String,
    pub launch_id: String,
    pub executable: PathBuf,
    pub group: u32,
    pub session: u32,
}

impl ProcessProof {
    /// Never signal a process. Signal-zero probes must report ESRCH for
    /// both processes and both private process groups. Permission errors,
    /// reused PIDs and an unverified launch all leave custody unresolved.
    pub(crate) fn verify_absent(&self) -> Result<(), String> {
        use rustix::process::{Pid, test_kill_process, test_kill_process_group};
        if self.guard_pid == self.child_pid
            || self.group != self.child_pid
            || self.session != self.guard_pid
            || self.launch_id.trim().is_empty()
            || !self.executable.is_absolute()
            || self.guard_lifetime.is_empty()
            || self.child_lifetime.is_empty()
            || self.guard_lifetime == self.child_lifetime
        {
            return Err("The original process receipt is incomplete.".into());
        }
        for raw in [self.guard_pid, self.child_pid] {
            let pid = i32::try_from(raw)
                .ok()
                .filter(|id| *id > 1)
                .and_then(Pid::from_raw)
                .ok_or("Invalid process identity.")?;
            for probe in [test_kill_process, test_kill_process_group] {
                if probe(pid) != Err(rustix::io::Errno::SRCH) {
                    return Err(
                        "The former execution or its process group may still be running.".into(),
                    );
                }
            }
        }
        Ok(())
    }
}

/// Only records the direct child's wait status. Even clean output EOF cannot
/// settle independent descendants, remote actions, or outstanding tools.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
pub struct ExitProof {
    pub process: ProcessProof,
    pub code: Option<i32>,
    pub signal: Option<i32>,
    pub escalated: bool,
    pub output_closed: bool,
}

impl ExitProof {
    fn matches(&self, expected: &ProcessProof) -> bool {
        self.process == *expected
            && matches!(
                (self.code, self.signal),
                (Some(0..=255), None) | (None, Some(1..))
            )
    }
}

#[derive(Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
struct Launch {
    executable: PathBuf,
    cwd: PathBuf,
    args: Vec<String>,
    env: Vec<(String, String)>,
    digest: Option<String>,
    #[serde(default)]
    eof_on_bound: bool,
    launch_id: String,
}

#[derive(Serialize, Deserialize)]
enum Receipt {
    Bound(ProcessProof),
    Accepted,
    Changed,
    Exited(ExitProof),
}

impl Launch {
    fn from_command(cmd: &Command, digest: Option<String>) -> io::Result<Self> {
        let string =
            |s: &std::ffi::OsStr| s.to_str().map(String::from).ok_or(ErrorKind::InvalidInput);
        let launch = Self {
            executable: cmd.get_program().into(),
            cwd: cmd
                .get_current_dir()
                .ok_or(ErrorKind::InvalidInput)?
                .to_owned(),
            args: cmd.get_args().map(string).collect::<Result<_, _>>()?,
            env: cmd
                .get_envs()
                .filter_map(|(k, v)| v.map(|v| (k, v)))
                .map(|(k, v)| Ok((string(k)?, string(v)?)))
                .collect::<io::Result<_>>()?,
            digest,
            eof_on_bound: false,
            launch_id: child::nonce()?,
        };
        launch.validate()?;
        Ok(launch)
    }

    fn validate(&self) -> io::Result<()> {
        if (self.eof_on_bound && self.digest.is_none())
            || !self.executable.is_absolute()
            || !self.cwd.is_absolute()
            || self
                .env
                .iter()
                .any(|(key, _)| key.is_empty() || key.contains('='))
            || self.launch_id.len() != 64
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        Ok(())
    }
}

struct Connection {
    guard: Option<Child>,
    receipts: Lines<ChildStderr>,
    output: Lines<ChildStdout>,
}

impl Connection {
    fn connect(executable: &Path) -> io::Result<Self> {
        if !executable.is_absolute() {
            return Err(ErrorKind::InvalidInput.into());
        }
        let mut guard = Command::new(executable)
            .arg("--execution-guard")
            .env_clear()
            .current_dir("/")
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;
        let mut configure = || -> io::Result<_> {
            nonblocking(guard.stdin.as_ref().unwrap())?;
            let receipts = Lines::new(guard.stderr.take().unwrap(), MAX)?;
            let output = Lines::new(guard.stdout.take().unwrap(), MAX)?;
            Ok((receipts, output))
        };
        match configure() {
            Ok((receipts, output)) => Ok(Self {
                guard: Some(guard),
                receipts,
                output,
            }),
            Err(err) => {
                drop(guard.stdin.take());
                reap(guard);
                Err(err)
            }
        }
    }

    fn receipt(&mut self, until: Instant) -> io::Result<Receipt> {
        let bytes = self.receipts.next(until)?.ok_or(ErrorKind::TimedOut)?;
        Ok(serde_json::from_slice(&bytes)?)
    }

    fn acknowledgement(&mut self, until: Instant) -> io::Result<Receipt> {
        loop {
            let next = until.min(Instant::now() + Duration::from_millis(2));
            match self.receipt(next) {
                Err(err) if err.kind() == ErrorKind::TimedOut && next < until => {
                    self.output.prefetch()?
                }
                result => return result,
            }
        }
    }

    fn write(&mut self, bytes: &[u8], until: Instant) -> io::Result<()> {
        let input = self
            .guard
            .as_ref()
            .and_then(|c| c.stdin.as_ref())
            .ok_or(ErrorKind::BrokenPipe)?;
        send(input, bytes, until)?;
        send(input, b"\n", until)
    }

    fn close(&mut self) {
        if let Some(guard) = &mut self.guard {
            drop(guard.stdin.take());
        }
    }
}

// Never kill a potentially wedged custodian that may still be reaping its
// own child. Retain our exact handle for the eventual wait.
fn reap(mut guard: Child) {
    if !matches!(guard.try_wait(), Ok(Some(_))) {
        thread::spawn(move || {
            let _ = guard.wait();
        });
    }
}

impl Drop for Connection {
    fn drop(&mut self) {
        self.close();
        if let Some(child) = self.guard.take() {
            reap(child);
        }
    }
}

pub struct Guard {
    connection: Connection,
    proof: ProcessProof,
    probe_only: bool,
    ready: bool,
    input_closed: bool,
    exit: Option<ExitProof>,
}

impl Guard {
    pub fn spawn(command: Command) -> io::Result<Self> {
        Self::spawn_with(&std::env::current_exe()?, command)
    }

    /// For trusted test peers. Production drivers use spawn_verified.
    pub fn spawn_with(guard_exe: &Path, command: Command) -> io::Result<Self> {
        Self::launch(guard_exe, Launch::from_command(&command, None)?)
    }

    /// Only the explicitly set arguments, environment and cwd cross the
    /// guard boundary. No inherited provider environment, PATH search, or
    /// custom stdio. The launch must contain no prompt or user input.
    pub fn spawn_verified(guard_exe: &Path, command: Command, sha256: &str) -> io::Result<Self> {
        Self::launch(
            guard_exe,
            Launch::from_command(&command, Some(sha256.to_owned()))?,
        )
    }

    /// An input-free command can wait for EOF before reporting its result.
    /// No interactive command is permitted on this execution. Only the
    /// matching exit receipt and drained output can complete the probe.
    pub fn spawn_verified_probe(
        guard_exe: &Path,
        command: Command,
        sha256: &str,
    ) -> io::Result<Self> {
        let mut launch = Launch::from_command(&command, Some(sha256.to_owned()))?;
        launch.eof_on_bound = true;
        Self::launch(guard_exe, launch)
    }

    fn launch(executable: &Path, launch: Launch) -> io::Result<Self> {
        let bytes = serde_json::to_vec(&launch)?;
        if bytes.len() > MAX {
            return Err(ErrorKind::InvalidInput.into());
        }
        let mut connection = Connection::connect(executable)?;
        let until = Instant::now() + LAUNCH;
        connection.write(&bytes, until)?;
        let Receipt::Bound(proof) = connection.receipt(until)? else {
            return Err(ErrorKind::InvalidData.into());
        };
        if proof.launch_id != launch.launch_id
            || proof.executable != launch.executable
            || proof.guard_pid != connection.guard.as_ref().unwrap().id()
            || proof.child_pid == 0
            || proof.child_pid == proof.guard_pid
            || proof.group != proof.child_pid
            || proof.session != proof.guard_pid
            || proof.child_lifetime.is_empty()
            || proof.guard_lifetime.is_empty()
            || proof.child_lifetime == proof.guard_lifetime
        {
            return Err(ErrorKind::InvalidData.into());
        }
        Ok(Self {
            connection,
            proof,
            probe_only: launch.eof_on_bound,
            ready: false,
            input_closed: false,
            exit: None,
        })
    }

    pub fn proof(&self) -> &ProcessProof {
        &self.proof
    }

    fn record(&mut self, proof: ExitProof) -> io::Result<ExitProof> {
        self.connection.close();
        if !proof.matches(&self.proof) {
            return Err(ErrorKind::InvalidData.into());
        }
        if let Some(child) = self.connection.guard.take() {
            reap(child);
        }
        self.exit = Some(proof.clone());
        Ok(proof)
    }

    fn command(&mut self, command: &[u8]) -> io::Result<()> {
        let until = Instant::now() + COMMAND;
        let result = self
            .connection
            .write(command, until)
            .and_then(|()| self.connection.acknowledgement(until));
        match result {
            Ok(Receipt::Accepted) => Ok(()),
            Ok(Receipt::Changed) => Err(ErrorKind::PermissionDenied.into()),
            Ok(Receipt::Exited(proof)) => {
                self.record(proof)?;
                Err(ErrorKind::BrokenPipe.into())
            }
            other => {
                // A partial write or missing acknowledgement poisons this
                // stream. Never reuse the sender or silently replay a frame.
                self.connection.close();
                other.and(Err(ErrorKind::InvalidData.into()))
            }
        }
    }

    /// Called only after the binding was durably recorded and revalidated.
    pub fn ready(&mut self) -> io::Result<()> {
        if self.probe_only {
            return Err(ErrorKind::PermissionDenied.into());
        }
        if self.ready || self.input_closed {
            return Err(ErrorKind::AlreadyExists.into());
        }
        self.command(b"!")?;
        self.ready = true;
        Ok(())
    }

    pub fn send(&mut self, line: &[u8]) -> io::Result<()> {
        self.send_line(b'+', line)
    }

    /// Only for a driver-authorized interrupt of the current exact turn
    /// and its ordered, same-thread stop confirmations. Never for a prompt.
    pub fn send_stop(&mut self, line: &[u8]) -> io::Result<()> {
        self.send_line(b'-', line)
    }

    fn send_line(&mut self, kind: u8, line: &[u8]) -> io::Result<()> {
        if !self.ready || self.input_closed {
            return Err(ErrorKind::PermissionDenied.into());
        }
        if line.len() > MAX || line.contains(&b'\n') || std::str::from_utf8(line).is_err() {
            return Err(ErrorKind::InvalidInput.into());
        }
        let mut command = Vec::with_capacity(line.len() + 1);
        command.push(kind);
        command.extend_from_slice(line);
        self.command(&command)
    }

    pub fn close_stdin(&mut self) -> io::Result<()> {
        if !self.ready || self.input_closed {
            return Err(ErrorKind::PermissionDenied.into());
        }
        self.command(b".")?;
        self.input_closed = true;
        Ok(())
    }

    pub fn recv(&mut self, timeout: Duration) -> io::Result<Option<Vec<u8>>> {
        self.recv_bounded(timeout, MAX)
    }

    pub(crate) fn recv_bounded(
        &mut self,
        timeout: Duration,
        limit: usize,
    ) -> io::Result<Option<Vec<u8>>> {
        self.recv_frame(timeout, limit)
            .map(|frame| frame.map(pipe::Frame::into_bytes))
    }

    pub(crate) fn recv_frame(
        &mut self,
        timeout: Duration,
        limit: usize,
    ) -> io::Result<Option<pipe::Frame>> {
        if !self.ready {
            return Err(ErrorKind::PermissionDenied.into());
        }
        let result = self
            .connection
            .output
            .next_frame(Instant::now() + timeout.min(COMMAND), limit);
        match result {
            Ok(Some(ref line)) if std::str::from_utf8(line).is_err() => {
                self.connection.close();
                Err(ErrorKind::InvalidData.into())
            }
            Err(ref err) if err.kind() != ErrorKind::UnexpectedEof => {
                self.connection.close();
                result
            }
            _ => result,
        }
    }

    /// Consume an unopened, input-free local CLI probe. Never exchange
    /// protocol frames with this child. Short commands can exit before an
    /// interactive handshake, and their final JSON line may omit the LF.
    pub fn finish_probe(
        &mut self,
        timeout: Duration,
        mut cancel: impl FnMut() -> bool,
    ) -> io::Result<(ExitProof, Vec<u8>)> {
        if self.ready
            || self.input_closed
            || self.exit.is_some()
            || timeout > Duration::from_secs(600)
        {
            return Err(ErrorKind::InvalidInput.into());
        }
        self.input_closed = true;
        let deadline = Instant::now() + timeout;
        let mut output = Vec::new();
        let result = (|| {
            while Instant::now() < deadline {
                if cancel() {
                    return Err(ErrorKind::Interrupted.into());
                }
                if self.connection.output.report(
                    &mut output,
                    deadline.min(Instant::now() + Duration::from_millis(25)),
                )? {
                    let Receipt::Exited(exit) = self.connection.receipt(deadline)? else {
                        return Err(ErrorKind::InvalidData.into());
                    };
                    let proof = self.record(exit)?;
                    if proof.escalated || !proof.output_closed || proof.code.is_none() {
                        return Err(ErrorKind::InvalidData.into());
                    }
                    return Ok((proof, output));
                }
            }
            Err(ErrorKind::TimedOut.into())
        })();
        if result.is_err() && self.exit.is_none() {
            self.stop()?;
        }
        result
    }

    pub fn try_exit(&mut self) -> io::Result<Option<ExitProof>> {
        if let Some(proof) = &self.exit {
            return Ok(Some(proof.clone()));
        }
        match self.connection.receipt(Instant::now()) {
            Ok(Receipt::Exited(proof)) => self.record(proof).map(Some),
            Err(err) if err.kind() == ErrorKind::TimedOut => Ok(None),
            Err(err) => Err(err),
            _ => Err(ErrorKind::InvalidData.into()),
        }
    }

    pub fn stop(&mut self) -> io::Result<ExitProof> {
        if let Some(proof) = &self.exit {
            return Ok(proof.clone());
        }
        self.connection.close();
        let until = Instant::now() + SHUTDOWN;
        // A provider can push its entire directory *after* the last reply.
        // Waiting on stderr alone leaves the guard's stdout relay blocked
        // and prevents it from attesting EOF. Drain at most one catalog's
        // worth of trailing bytes within the original shutdown deadline.
        let mut remaining = 96 * MAX;
        loop {
            let now = Instant::now();
            let receipt = if remaining != 0 && now < until {
                match self.connection.receipt(now) {
                    Err(e) if e.kind() == ErrorKind::TimedOut => {
                        let slice = until.min(now + Duration::from_millis(10));
                        self.connection
                            .output
                            .discard_until(slice, &mut remaining)?;
                        continue;
                    }
                    other => other?,
                }
            } else {
                self.connection.receipt(until)?
            };
            match receipt {
                Receipt::Exited(proof) => return self.record(proof),
                // A previous write may have timed out before its ack arrived.
                Receipt::Accepted | Receipt::Changed => continue,
                Receipt::Bound(_) => return Err(ErrorKind::InvalidData.into()),
            }
        }
    }

    /// Parking ends this process only. Standing identity and history remain
    /// with the durable owner; this cannot issue another provider prompt.
    pub fn park(&mut self) -> io::Result<ExitProof> {
        self.stop()
    }
}

/// Private, non-interactive binary role. Never include launch details,
/// credentials or provider reports in errors on the control channel.
pub fn guard_main() -> ExitCode {
    match child::serve() {
        Ok(()) => ExitCode::SUCCESS,
        Err(_) => ExitCode::FAILURE,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::io::Write;

    #[test]
    fn pid_reuse_or_an_ambiguous_wait_status_cannot_authorize_release() {
        let expected = ProcessProof {
            guard_pid: 123,
            guard_lifetime: "guard".into(),
            child_pid: 420,
            child_lifetime: "P2".into(),
            launch_id: "new".into(),
            executable: "/bin/cat".into(),
            group: 420,
            session: 123,
        };
        let mut receipt = ExitProof {
            process: expected.clone(),
            code: Some(0),
            signal: None,
            escalated: false,
            output_closed: true,
        };
        assert!(receipt.matches(&expected));
        receipt.process.child_lifetime = "P1".into();
        assert!(!receipt.matches(&expected));
        receipt.process = expected.clone();
        receipt.process.launch_id = "previous".into();
        assert!(!receipt.matches(&expected));
        receipt.process = expected.clone();
        receipt.signal = Some(15);
        assert!(!receipt.matches(&expected));
        receipt.code = None;
        assert!(receipt.matches(&expected));
        receipt.signal = None;
        assert!(!receipt.matches(&expected));
    }

    #[test]
    fn refuse_relative_launches_and_undeclared_env() {
        let mut relative = Command::new("cat");
        relative.current_dir("/");
        assert!(Launch::from_command(&relative, None).is_err());
        let mut cmd = Command::new("/bin/cat");
        assert!(Launch::from_command(&cmd, None).is_err());
        cmd.current_dir("/").env("HOME", "/").env_remove("PATH");
        let launch = Launch::from_command(&cmd, None).unwrap();
        assert_eq!(launch.env, vec![("HOME".into(), "/".into())]);
        cmd.env("BAD=KEY", "x");
        assert!(Launch::from_command(&cmd, None).is_err());
    }

    #[test]
    fn catalog_pipe_uses_a_per_frame_limit_and_preserves_following_input() {
        let (input, mut output) = io::pipe().unwrap();
        let writer = std::thread::spawn(move || {
            output.write_all(b"one\n").unwrap();
            output.write_all(&vec![b'x'; MAX + 1]).unwrap();
            output.write_all(b"\ntwo\n12345\n").unwrap();
        });
        let mut lines = Lines::new(input, 4).unwrap();
        let end = Instant::now() + Duration::from_secs(5);
        assert_eq!(lines.next(end).unwrap().unwrap(), b"one");
        assert_eq!(
            lines.next_bounded(end, MAX + 1).unwrap().unwrap().len(),
            MAX + 1
        );
        assert_eq!(lines.next(end).unwrap().unwrap(), b"two");
        assert_eq!(lines.next(end).unwrap_err().kind(), ErrorKind::FileTooLarge);
        writer.join().unwrap();
    }

    #[test]
    fn shutdown_discard_counts_buffered_bytes_and_stops_at_the_budget() {
        let (input, mut output) = io::pipe().unwrap();
        let mut lines = Lines::new(input, 32).unwrap();
        output.write_all(b"done\nold").unwrap();
        let end = Instant::now() + Duration::from_secs(1);
        assert_eq!(lines.next(end).unwrap().unwrap(), b"done");
        output.write_all(b"moreleft\n").unwrap();
        let mut remaining = 7;
        lines.discard_until(end, &mut remaining).unwrap();
        assert_eq!(remaining, 0);
        assert_eq!(lines.next(end).unwrap().unwrap(), b"left");
    }

    #[test]
    fn preserve_exact_line_boundaries_and_refuse_a_truncated_report() {
        let (input, mut output) = io::pipe().unwrap();
        let mut lines = Lines::new(input, 5).unwrap();
        output.write_all(b"A\nB\n12").unwrap();
        for expected in [b"A", b"B"] {
            assert_eq!(lines.next(Instant::now()).unwrap().unwrap(), expected);
        }
        assert_eq!(lines.next(Instant::now()).unwrap(), None);
        output.write_all(b"345\nx").unwrap();
        drop(output);
        assert_eq!(lines.next(Instant::now()).unwrap().unwrap(), b"12345");
        assert_eq!(
            lines.next(Instant::now()).unwrap_err().kind(),
            ErrorKind::InvalidData
        );
    }
}
