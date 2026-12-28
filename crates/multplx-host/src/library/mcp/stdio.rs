//! A private process group with bounded raw pipes. The lifecycle owner can
//! hold the initialized session between operations for a single recipient.
pub(super) mod lifecycle;

use super::{
    Budget, FRAME, INVALID, Output, TICK, TOO_LARGE, Transport, UNAVAILABLE, catalog, pin,
};
use crate::owner::pipe::{Lines, nonblocking};
use crate::{library::Server, protocol::SessionCredentials};
use rustix::process::{Pid, Signal, WaitId, WaitIdOptions, kill_process_group, waitid};
use serde_json::Value;
use std::collections::BTreeMap;
use std::io::{ErrorKind, Write};
use std::os::unix::process::CommandExt;
use std::process::{Child, ChildStdout, Command, Stdio};
use std::time::{Duration, Instant};
use tempfile::TempDir;

struct Owned(Child);

impl Drop for Owned {
    fn drop(&mut self) {
        // Keep the leader unreaped until its private group has been stopped.
        // This ID comes only from the Child handle, never a saved PID.
        drop(self.0.stdin.take());
        let pid = Pid::from_child(&self.0);
        let flags = WaitIdOptions::NOHANG | WaitIdOptions::NOWAIT | WaitIdOptions::EXITED;
        // Allow ordinary servers to observe EOF and release their resources.
        let until = Instant::now() + Duration::from_millis(150);
        while Instant::now() < until && matches!(waitid(WaitId::Pid(pid), flags), Ok(None)) {
            std::thread::sleep(Duration::from_millis(5));
        }
        let _ = kill_process_group(pid, Signal::KILL);
        let _ = self.0.kill();
        let _ = self.0.wait();
    }
}

pub(super) struct Session {
    child: Owned,
    lines: Lines<ChildStdout>,
    _home: TempDir,
    launch: pin::Launch,
    next_id: u64,
    initialized: bool,
}

impl Session {
    pub(super) fn connect(
        server: &Server,
        values: &SessionCredentials,
        budget: &Budget,
    ) -> Result<Self, String> {
        let Server::Stdio {
            command,
            args,
            sha256,
            cwd,
            env,
            ..
        } = server
        else {
            return Err(INVALID.into());
        };
        let launch = pin::launch_at(command, args, cwd.as_deref())?;
        if launch.digest != *sha256 {
            return Err("The MCP program changed. Scan and review this server again.".into());
        }
        let vars = env
            .iter()
            .map(|(k, v)| Ok((k, values.get(v).ok_or(INVALID)?)))
            .collect::<Result<BTreeMap<_, _>, String>>()?;
        budget.check()?;
        Self::start(launch, &vars)
    }

    fn healthy(&self) -> bool {
        let flags = WaitIdOptions::NOHANG | WaitIdOptions::NOWAIT | WaitIdOptions::EXITED;
        let pid = Pid::from_child(&self.child.0);
        matches!(waitid(WaitId::Pid(pid), flags), Ok(None)) && self.launch.verify().is_ok()
    }

    pub fn start(launch: pin::Launch, vars: &BTreeMap<&String, &String>) -> Result<Self, String> {
        let home = tempfile::tempdir().map_err(|_| UNAVAILABLE)?;
        launch.verify()?;
        let mut child = Owned(
            Command::new(&launch.program)
                .args(&launch.args)
                .env_clear()
                .env("PATH", pin::PATH)
                .env("HOME", home.path())
                .env("TMPDIR", home.path())
                .env("PYTHONDONTWRITEBYTECODE", "1")
                .envs(vars)
                .current_dir(
                    launch
                        .cwd
                        .as_deref()
                        .map(std::path::Path::new)
                        .unwrap_or(home.path()),
                )
                .process_group(0)
                .stdin(Stdio::piped())
                .stdout(Stdio::piped())
                .stderr(Stdio::null())
                .spawn()
                .map_err(|_| UNAVAILABLE)?,
        );
        launch.verify()?;
        nonblocking(child.0.stdin.as_ref().ok_or(UNAVAILABLE)?).map_err(|_| UNAVAILABLE)?;
        let lines = Lines::new(child.0.stdout.take().ok_or(UNAVAILABLE)?, FRAME)
            .map_err(|_| UNAVAILABLE)?;
        Ok(Self {
            child,
            lines,
            _home: home,
            launch,
            next_id: 1,
            initialized: false,
        })
    }

    fn write(&mut self, msg: &Value, budget: &Budget) -> Result<(), String> {
        let input = self.child.0.stdin.as_mut().ok_or(UNAVAILABLE)?;
        let mut bytes = serde_json::to_vec(msg).map_err(|_| INVALID)?;
        bytes.push(b'\n');
        let mut data = bytes.as_slice();
        while !data.is_empty() {
            budget.check()?;
            match input.write(data) {
                Ok(0) => return Err(UNAVAILABLE.into()),
                Ok(n) => data = &data[n..],
                Err(e) if e.kind() == ErrorKind::Interrupted => {}
                Err(e) if e.kind() == ErrorKind::WouldBlock => std::thread::sleep(TICK),
                Err(_) => return Err(UNAVAILABLE.into()),
            }
        }
        Ok(())
    }
}

impl Transport for Session {
    fn ready(&self) -> bool {
        self.initialized
    }

    fn initialized(&mut self, _: &str) {
        self.initialized = true;
    }

    fn exchange(&mut self, mut msg: Value, budget: &Budget) -> Result<Output, String> {
        // Never reuse a JSON-RPC request ID on the same connection.
        if msg.get("id").is_some() {
            msg["id"] = self.next_id.into();
            self.next_id = self.next_id.checked_add(1).ok_or(INVALID)?;
        }
        self.write(&msg, budget)?;
        let Some(id) = msg["id"].as_u64() else {
            return Ok(Value::Null.into());
        };
        let frame = catalog::frame(&msg);
        let mut left = frame;
        let mut control = FRAME;
        loop {
            budget.check()?;
            let until = budget.until.min(Instant::now() + TICK);
            let Some(line) = self
                .lines
                .next_bounded(until, left)
                .map_err(|e| match e.kind() {
                    ErrorKind::FileTooLarge => TOO_LARGE,
                    _ => UNAVAILABLE,
                })?
            else {
                continue;
            };
            left = left.checked_sub(line.len() + 1).ok_or(TOO_LARGE)?;
            let received = Output::decode(&line, id, frame)?;
            let packet = &received.value;
            if frame == super::output::CALL_FRAME && packet.get("method").is_some() {
                control = control.checked_sub(line.len() + 1).ok_or(TOO_LARGE)?;
            }
            if packet["jsonrpc"] == "2.0"
                && packet["method"] == "ping"
                && (packet["id"].is_string() || packet["id"].is_number())
            {
                self.write(
                    &serde_json::json!({"jsonrpc":"2.0","id":packet["id"],"result":{}}),
                    budget,
                )?;
            } else if let Some(result) = received.response(id)? {
                return Ok(result);
            }
        }
    }
}
