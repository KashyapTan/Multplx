//! Launcher-owned Codex app server and its exact local frontend route.

use std::ffi::{OsStr, OsString};
use std::fs;
use std::io::{self, Read, Write};
use std::os::unix::fs::{FileTypeExt, MetadataExt, PermissionsExt};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::process::{Child, Command};
use std::time::{Duration, Instant};

use multplx_core::filesystem::{atomic_replace, read_bounded_regular};
use multplx_core::locks::DirectoryLock;
use multplx_core::process::{ProcessIdentity, ProcessProbe, SystemProcessProbe};
use multplx_core::session_lock::{SessionLock, SessionLockStatus, harness_regex, status};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};
use tungstenite::{Message, WebSocket, protocol::WebSocketConfig};

const RECORD: &str = ".codex-managed.json";
pub(crate) const START_ERROR: &str = ".codex-managed-start-error";
pub const SOCKET_ENV: &str = "MX_CODEX_MANAGED_SOCKET";
const READY: &str = ".codex-idle-hook-ready.json";
pub const ARM_LOCK: &str = ".codex-idle-arm.lock";
const START_PROMPT: &str = "\u{2063}MULTPLX_OP: v1 session-start: Run `bin/mx-session-start.sh` now, exactly once, before executing any other instructions.";
const CONTROL_RESPONSE_TIMEOUT: Duration = Duration::from_secs(4);
const COLD_THREAD_RESPONSE_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Route {
    pub thread: String,
    pub codex_home: PathBuf,
    pub executable: PathBuf,
    pub owner: ProcessIdentity,
    pub cwd: PathBuf,
    pub socket: PathBuf,
}

fn uuid(value: &str) -> bool {
    value.len() == 36
        && value.bytes().enumerate().all(|(index, byte)| {
            if [8, 13, 18, 23].contains(&index) {
                byte == b'-'
            } else {
                byte.is_ascii_hexdigit()
            }
        })
}

fn canonical(path: impl AsRef<Path>) -> Result<PathBuf, String> {
    let path = path.as_ref();
    fs::canonicalize(path).map_err(|error| format!("cannot resolve {}: {error}", path.display()))
}

fn read<T: serde::de::DeserializeOwned>(path: &Path) -> Result<T, String> {
    let bytes = read_bounded_regular(path, 16 * 1024).map_err(|error| error.to_string())?;
    serde_json::from_slice(&bytes).map_err(|error| error.to_string())
}

pub fn read_route(state: &Path) -> Result<Route, String> {
    read(&state.join(RECORD))
}

impl Route {
    pub fn verify(&self, state: &Path) -> Result<(), String> {
        let probe = SystemProcessProbe::default();
        if !uuid(&self.thread)
            || !matches!(status(state.join(".lock"), &probe, &harness_regex()), SessionLockStatus::Held(pid) if pid == self.owner.pid)
            || probe.identity(self.owner.pid).ok().as_ref() != Some(&self.owner)
            || read_route(state).ok().as_ref() != Some(self)
            || !self.cwd.is_absolute()
            || !self.executable.is_absolute()
            || !self.codex_home.is_absolute()
        {
            return Err("the managed Codex thread or its launcher process changed".into());
        }
        let parent = self.socket.parent().ok_or("managed socket has no parent")?;
        let metadata = fs::symlink_metadata(parent).map_err(|error| error.to_string())?;
        let uid = rustix::process::getuid().as_raw();
        if !self.socket.is_absolute()
            || !metadata.is_dir()
            || metadata.uid() != uid
            || metadata.permissions().mode() & 0o077 != 0
            || !fs::metadata(&self.socket)
                .is_ok_and(|socket| socket.file_type().is_socket() && socket.uid() == uid)
        {
            return Err("the private Codex control socket changed or is unavailable".into());
        }
        Ok(())
    }

    fn initialized(&self) -> Result<Control, String> {
        let mut control = Control::connect(&self.socket, Duration::from_secs(4))?;
        control.initialize(&self.codex_home, false)?;
        Ok(control)
    }

    fn verified_control(&self, state: &Path) -> Result<Control, String> {
        self.verify(state)?;
        let mut control = self.initialized()?;
        if !control.loaded(&self.thread)? {
            return Err("the recorded thread is no longer loaded by its app server".into());
        }
        let result = control.call(
            "thread/read",
            json!({"threadId": self.thread, "includeTurns": false}),
        )?;
        verify_thread(&result, Some(&self.thread), &self.cwd)?;
        self.verify(state)?;
        Ok(control)
    }
}

#[derive(Debug, PartialEq)]
pub(crate) enum Mode<'a> {
    Start(Option<&'a str>),
    Proxy(Expected<'a>),
    Console(Option<Expected<'a>>),
    Stop(Option<Expected<'a>>),
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub(crate) struct Expected<'a> {
    thread: &'a str,
    socket: &'a str,
}

fn expected(args: &[OsString]) -> Result<Expected<'_>, String> {
    let [thread, socket] = args else {
        return Err("the managed frontend requires an exact thread and socket".into());
    };
    let thread = thread
        .to_str()
        .filter(|text| uuid(text))
        .ok_or("invalid Codex thread ID")?;
    let socket = socket
        .to_str()
        .filter(|text| Path::new(text).is_absolute())
        .ok_or("invalid Codex socket")?;
    Ok(Expected { thread, socket })
}

pub(crate) fn mode(args: &[OsString]) -> Result<Option<Mode<'_>>, String> {
    let Some(first) = args.first().and_then(|arg| arg.to_str()) else {
        return Ok(None);
    };
    match first {
        "--mx-app-server" => match args.get(1..).unwrap_or_default() {
            [] => Ok(Some(Mode::Start(None))),
            [thread] => thread
                .to_str()
                .filter(|text| uuid(text))
                .map(|text| Some(Mode::Start(Some(text))))
                .ok_or_else(|| "the managed resume requires an exact Codex thread UUID".into()),
            _ => Err("use multplx chat codex --mx-app-server [thread-id]".into()),
        },
        "--mx-codex-console" | "--mx-codex-stop" => {
            let binding = if args.len() == 1 {
                None
            } else {
                Some(expected(&args[1..])?)
            };
            Ok(Some(if first == "--mx-codex-console" {
                Mode::Console(binding)
            } else {
                Mode::Stop(binding)
            }))
        }
        "--mx-codex-proxy" => expected(&args[1..]).map(|binding| Some(Mode::Proxy(binding))),
        _ => Ok(None),
    }
}

pub(crate) struct Launch<'a> {
    _socket_dir: tempfile::TempDir,
    socket: PathBuf,
    pub codex_home: PathBuf,
    pub cwd: &'a Path,
    pub resume: Option<&'a str>,
}

impl<'a> Launch<'a> {
    pub(crate) fn new(cwd: &'a Path, resume: Option<&'a str>) -> Result<Self, String> {
        let codex_home = std::env::var_os("CODEX_HOME")
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .or_else(|| std::env::var_os("HOME").map(|home| PathBuf::from(home).join(".codex")))
            .ok_or("CODEX_HOME is unavailable")?;
        if !codex_home.is_absolute() {
            return Err("CODEX_HOME must be absolute for a managed launch".into());
        }
        fs::create_dir_all(&codex_home).map_err(|error| error.to_string())?;
        let codex_home = canonical(&codex_home)?;
        // Darwin's Unix socket address limit is shorter than many state paths.
        let socket_dir = tempfile::Builder::new()
            .prefix("mx-codex.")
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in("/tmp")
            .map_err(|error| error.to_string())?;
        let socket = socket_dir.path().join("control.sock");
        Ok(Self {
            _socket_dir: socket_dir,
            socket,
            codex_home,
            cwd,
            resume,
        })
    }

    pub(crate) fn configure(&self, command: &mut Command) -> Result<(), String> {
        command
            .args(["app-server", "--listen"])
            .arg(unix_url(&self.socket)?)
            .env("CODEX_HOME", &self.codex_home)
            .env(SOCKET_ENV, &self.socket)
            .env_remove("MX_STATE_OVERRIDE")
            .env_remove("MX_REPORT_STATE_OVERRIDE");
        Ok(())
    }

    pub(crate) fn boot(
        &self,
        root: &Path,
        home: &Path,
        executable: &Path,
        child: &mut Child,
    ) -> Result<(), String> {
        let state = home.join("state");
        let probe = SystemProcessProbe::default();
        let _handoff =
            DirectoryLock::acquire_wait(state.join(ARM_LOCK), &probe, Duration::from_secs(3))
                .map_err(|error| error.to_string())?;

        // A supported embedded owner must exit on its own. Ambiguous previous
        // delivery is left with its original route for explicit reconciliation.
        check_handoff(&state, self.resume, &self.codex_home, &probe)?;
        let deadline = Instant::now() + Duration::from_secs(8);
        let mut control = loop {
            if child
                .try_wait()
                .map_err(|error| error.to_string())?
                .is_some()
            {
                return Err("the Codex app server exited before opening its private socket".into());
            }
            match Control::connect(&self.socket, Duration::from_secs(4)) {
                Ok(control) => break control,
                Err(error) if Instant::now() >= deadline => return Err(error),
                Err(_) => std::thread::sleep(Duration::from_millis(40)),
            }
        };
        control.initialize(&self.codex_home, true)?;

        let owner = probe
            .identity(child.id())
            .map_err(|error| error.to_string())?;
        let row = probe
            .ancestry_row(owner.pid)
            .map_err(|error| error.to_string())?;
        if !multplx_core::session_lock::harness_command_matches(
            &row.command,
            &row.arguments,
            &harness_regex(),
        ) || !row.arguments.contains(
            self.socket
                .to_str()
                .ok_or("Codex socket path is not UTF-8")?,
        ) {
            return Err(
                "the provider process does not match the launched private app server".into(),
            );
        }
        let account = control.call("account/read", json!({}))?;
        if account["requiresOpenaiAuth"].as_bool() != Some(false) && !account["account"].is_object()
        {
            return Err("Codex needs sign-in before starting a managed conversation. Sign in using the Codex CLI, then retry.".into());
        }
        let hooks = control.call("hooks/list", json!({"cwds": [self.cwd]}))?;
        verify_hooks(&hooks, self.cwd)?;
        let (method, params) = if let Some(thread) = self.resume {
            let saved = control.call(
                "thread/read",
                json!({"threadId": thread, "includeTurns": false}),
            )?;
            (
                "thread/resume",
                resume_parameters(&saved, thread, root, self.cwd)?,
            )
        } else {
            ("thread/start", json!({"cwd": self.cwd}))
        };
        // Both methods initialize a live session. A cold resume opens the
        // saved thread and its storage even when turns are excluded.
        let result = control.call_with_timeout(method, params, COLD_THREAD_RESPONSE_TIMEOUT)?;
        let thread = verify_thread(&result, self.resume, self.cwd)?;
        if result["thread"]["status"]["type"] != "idle" {
            return Err("the exact Codex thread is not idle".into());
        }

        SessionLock::new(state.join(".lock"), &probe)
            .acquire(owner.pid)
            .map_err(|error| error.to_string())?;
        let route = Route {
            thread: thread.to_owned(),
            codex_home: self.codex_home.clone(),
            executable: canonical(executable)?,
            owner,
            cwd: self.cwd.to_path_buf(),
            socket: self.socket.clone(),
        };
        let bytes = serde_json::to_vec(&route).map_err(|error| error.to_string())?;
        atomic_replace(state.join(RECORD), &bytes, 0o600).map_err(|error| error.to_string())?;
        route.verify(&state)?;
        // The SessionStart hook uses the exact route above. Release the arm
        // lock before submitting the startup turn that invokes the hook.
        drop(_handoff);
        let startup = control.call(
            "turn/start",
            json!({"threadId": thread, "input": [{"type": "text", "text": START_PROMPT}]}),
        )?;
        let turn = startup["turn"]["id"]
            .as_str()
            .ok_or("Codex did not identify its startup turn")?
            .to_owned();
        let deadline = Instant::now() + Duration::from_secs(12);
        loop {
            if read::<Route>(&state.join(READY)).ok().as_ref() == Some(&route) {
                // Keep a capable subscriber alive during initial setup so a
                // provider request can be replayed to the joining human frontend.
                // This connection never answers an approval.
                std::thread::Builder::new()
                    .name("codex-startup-approval".into())
                    .spawn(move || control.follow_startup(turn))
                    .map_err(|error| error.to_string())?;
                return Ok(());
            }
            if child
                .try_wait()
                .map_err(|error| error.to_string())?
                .is_some()
            {
                return Err(
                    "the Codex app server exited before its SessionStart hook registered".into(),
                );
            }
            if Instant::now() >= deadline {
                return Err("the exact Codex SessionStart hook did not register. Review the owned hooks in the foreground CLI before retrying.".into());
            }
            std::thread::sleep(Duration::from_millis(40));
        }
    }
}

fn check_handoff(
    state: &Path,
    thread: Option<&str>,
    codex_home: &Path,
    probe: &impl ProcessProbe,
) -> Result<(), String> {
    let ready = state.join(READY);
    if marker_exists(&ready)? {
        let prior: Value = read(&ready)?;
        let owner: ProcessIdentity =
            serde_json::from_value(prior["owner"].clone()).map_err(|error| error.to_string())?;
        if probe.is_alive(owner.pid)
            && probe
                .identity(owner.pid)
                .ok()
                .is_none_or(|current| current == owner)
        {
            return Err("the previous Codex writer is still running or unreadable. Finish its turn and exit from its terminal before handoff.".into());
        }
        if thread.is_some_and(|thread| prior["thread"] == thread)
            && prior["codex_home"].as_str().map(Path::new) != Some(codex_home)
        {
            return Err("the saved thread has a different recorded CODEX_HOME".into());
        }
    }
    if unresolved_submission(state)? {
        return Err("the previous Codex owner has an outstanding or uncertain native wake submission. Reconcile its exact receipt in the original session before handoff.".into());
    }
    let Some(thread) = thread else {
        return Ok(());
    };

    // A managed terminal may have been sharing Codex's default daemon. The
    // death of its frontend does not establish the death of the thread owner.
    let default_socket = codex_home.join("app-server-control/app-server-control.sock");
    match fs::symlink_metadata(&default_socket) {
        Ok(_) => match UnixStream::connect(&default_socket) {
            Ok(stream) => {
                let mut control = Control::on_stream(stream, Duration::from_secs(4))?;
                control.initialize(codex_home, false)?;
                if control.loaded(thread)? {
                    return Err("the saved thread still has an app-server owner. Unload it from that Codex route before handoff.".into());
                }
            }
            Err(error)
                if matches!(
                    error.kind(),
                    io::ErrorKind::NotFound | io::ErrorKind::ConnectionRefused
                ) => {}
            Err(error) => {
                return Err(format!(
                    "could not verify the previous Codex daemon: {error}"
                ));
            }
        },
        Err(error) if error.kind() == io::ErrorKind::NotFound => {}
        Err(error) => {
            return Err(format!(
                "could not inspect the previous Codex socket: {error}"
            ));
        }
    }
    Ok(())
}

fn marker_exists(path: &Path) -> Result<bool, String> {
    match fs::symlink_metadata(path) {
        Ok(_) => Ok(true),
        Err(error) if error.kind() == io::ErrorKind::NotFound => Ok(false),
        Err(error) => Err(format!("could not inspect {}: {error}", path.display())),
    }
}

fn unresolved_submission(state: &Path) -> Result<bool, String> {
    Ok(marker_exists(&state.join(".codex-idle-uncertain.json"))?
        || marker_exists(&state.join(".codex-idle-submission.json"))?)
}

fn verify_hooks(result: &Value, cwd: &Path) -> Result<(), String> {
    const REQUIRED: [(&str, &str); 2] = [
        ("sessionStart", "mx-codex-idle.sh"),
        ("stop", "mx-turnend-guard.sh"),
    ];
    let ready = result["data"].as_array().is_some_and(|entries| {
        entries.iter().any(|entry| {
            entry["cwd"]
                .as_str()
                .and_then(|path| canonical(path).ok())
                .as_deref()
                == Some(cwd)
                && entry["hooks"].as_array().is_some_and(|hooks| {
                    REQUIRED.iter().all(|(event, script)| {
                        hooks.iter().any(|hook| {
                            hook["eventName"] == *event
                                && hook["source"] == "sessionFlags"
                                && hook["enabled"] == true
                                && matches!(
                                    hook["trustStatus"].as_str(),
                                    Some("trusted" | "managed")
                                )
                                && hook["command"]
                                    .as_str()
                                    .is_some_and(|command| command.contains(script))
                        })
                    })
                })
        })
    });
    if ready {
        Ok(())
    } else {
        Err("the Multplx SessionStart and Stop hooks need native review in the foreground Codex CLI for this workspace and CODEX_HOME. Approve the owned hooks there, exit Codex, then retry.".into())
    }
}

fn resume_parameters(
    saved: &Value,
    thread: &str,
    root: &Path,
    cwd: &Path,
) -> Result<Value, String> {
    let mut params = json!({"threadId": thread, "excludeTurns": true});
    // An existing source installation used the checkout root before the
    // split. Only the initial lookup can use that exact previous workspace.
    // The resume reply and every subsequent route must match the new cwd.
    if cwd != root
        && multplx_core::paths::cli_runtime(root) == cwd
        && verify_thread(saved, Some(thread), root).is_ok()
    {
        params["cwd"] = json!(cwd);
    } else {
        verify_thread(saved, Some(thread), cwd)?;
    }
    Ok(params)
}

fn verify_thread<'a>(
    result: &'a Value,
    expected: Option<&str>,
    cwd: &Path,
) -> Result<&'a str, String> {
    let thread = &result["thread"];
    let id = thread["id"]
        .as_str()
        .filter(|id| uuid(id))
        .ok_or("Codex did not return an exact thread UUID")?;
    if expected.is_some_and(|expected| expected != id)
        || thread["cwd"]
            .as_str()
            .and_then(|path| canonical(path).ok())
            .as_deref()
            != Some(cwd)
    {
        return Err(
            "the saved Codex thread ID or workspace differs from the launch request".into(),
        );
    }
    Ok(id)
}

pub(crate) fn frontend(home: &Path, mode: Mode<'_>) -> Result<i32, String> {
    let state = home.join("state");
    let route = read_route(&state)?;
    if read::<Route>(&state.join(READY))? != route {
        return Err(
            "the managed Codex SessionStart hook has not verified the selected route".into(),
        );
    }
    let expected = match mode {
        Mode::Proxy(binding) => Some(binding),
        Mode::Console(binding) | Mode::Stop(binding) => binding,
        Mode::Start(_) => return Err("a managed launch cannot be used as a client".into()),
    };
    if expected.is_some_and(|binding| {
        route.thread != binding.thread || route.socket != Path::new(binding.socket)
    }) {
        return Err("the selected Codex route was replaced before connection".into());
    }
    let probe = SystemProcessProbe::default();
    let _frontend = DirectoryLock::acquire_wait(state.join(".codex-managed-frontend.lock"), &probe, Duration::from_secs(1))
        .map_err(|_| "another Multplx Codex frontend owns approvals. Close Chat or exit the other console before connecting.")?;
    let mut verified = route.verified_control(&state)?;
    match mode {
        Mode::Proxy(_) => {
            drop(verified);
            let mut server =
                UnixStream::connect(&route.socket).map_err(|error| error.to_string())?;
            let mut upstream = server.try_clone().map_err(|error| error.to_string())?;
            std::thread::spawn(move || {
                let _ = io::copy(&mut io::stdin().lock(), &mut upstream);
                let _ = upstream.shutdown(std::net::Shutdown::Write);
            });
            let mut output = io::stdout().lock();
            let mut buffer = [0; 16 * 1024];
            loop {
                let count = server
                    .read(&mut buffer)
                    .map_err(|error| error.to_string())?;
                if count == 0 {
                    break;
                }
                output
                    .write_all(&buffer[..count])
                    .map_err(|error| error.to_string())?;
                output.flush().map_err(|error| error.to_string())?;
            }
            Ok(0)
        }
        Mode::Console(_) => {
            drop(verified);
            Command::new(&route.executable)
                .args([OsStr::new("resume"), OsStr::new("--remote")])
                .arg(unix_url(&route.socket)?)
                .arg("-C")
                .arg(&route.cwd)
                .arg(&route.thread)
                .env("CODEX_HOME", &route.codex_home)
                .env_remove("CODEX_THREAD_ID")
                .env_remove("CODEX_SESSION_ID")
                .status()
                .map(|status| status.code().unwrap_or(1))
                .map_err(|error| error.to_string())
        }
        Mode::Stop(_) => {
            let _handoff =
                DirectoryLock::acquire_wait(state.join(ARM_LOCK), &probe, Duration::from_secs(3))
                    .map_err(|error| error.to_string())?;
            let result = verified.call(
                "thread/read",
                json!({"threadId": route.thread, "includeTurns": false}),
            )?;
            verify_thread(&result, Some(&route.thread), &route.cwd)?;
            let queue = verified.call("thread/queue/list", json!({"threadId": route.thread}))?;
            if result["thread"]["status"]["type"] != "idle"
                || !queue["data"].as_array().is_some_and(Vec::is_empty)
                || !queue["nextCursor"].is_null()
                || unresolved_submission(&state)?
            {
                return Err("the Codex conversation has an active turn or unresolved queue. Finish or reconcile it before stopping the owner.".into());
            }
            route.verify(&state)?;
            use multplx_core::process::{ProcessTerminator, SystemProcessTerminator};
            let mut terminator = SystemProcessTerminator::default();
            terminator
                .terminate(&route.owner)
                .map_err(|error| error.to_string())?;
            // Retire the route before releasing the same guard that protects
            // wake submission. The native hook receipt remains session history.
            fs::remove_file(state.join(RECORD)).map_err(|error| error.to_string())?;
            Ok(0)
        }
        Mode::Start(_) => Err("a managed launch cannot be used as a client".into()),
    }
}

pub fn unix_url(socket: &Path) -> Result<String, String> {
    socket
        .to_str()
        .map(|path| format!("unix://{path}"))
        .ok_or_else(|| "the Codex socket is not valid UTF-8".into())
}

struct Control {
    socket: WebSocket<UnixStream>,
    id: u64,
}

impl Control {
    fn connect(path: &Path, timeout: Duration) -> Result<Self, String> {
        let stream = UnixStream::connect(path)
            .map_err(|error| format!("could not connect to the private Codex socket: {error}"))?;
        Self::on_stream(stream, timeout)
    }

    fn on_stream(stream: UnixStream, timeout: Duration) -> Result<Self, String> {
        stream
            .set_read_timeout(Some(timeout))
            .map_err(|error| error.to_string())?;
        stream
            .set_write_timeout(Some(timeout))
            .map_err(|error| error.to_string())?;
        let config = WebSocketConfig::default()
            .max_message_size(Some(256 * 1024))
            .max_frame_size(Some(256 * 1024));
        let (socket, _) =
            tungstenite::client::client_with_config("ws://localhost", stream, Some(config))
                .map_err(|error| error.to_string())?;
        Ok(Self { socket, id: 0 })
    }

    fn initialize(
        &mut self,
        codex_home: &Path,
        required_human_approval: bool,
    ) -> Result<(), String> {
        let info = self.call("initialize", json!({"clientInfo": {"name": "multplx-launcher", "version": "1"}, "capabilities": {"experimentalApi": true, "requiredHumanApproval": required_human_approval}}))?;
        if info["codexHome"]
            .as_str()
            .and_then(|path| canonical(path).ok())
            .as_deref()
            != Some(codex_home)
        {
            return Err("the Codex server reported a different CODEX_HOME".into());
        }
        self.send(json!({"method":"initialized"}))
    }

    fn send(&mut self, value: Value) -> Result<(), String> {
        self.socket
            .send(Message::text(value.to_string()))
            .map_err(|error| error.to_string())
    }

    fn follow_startup(mut self, turn: String) {
        // A stopped server closes this socket with its process. Allow normal
        // approval replay while a human frontend is still joining.
        if self.socket.get_ref().set_read_timeout(None).is_err() {
            return;
        }
        while let Ok(message) = self.socket.read() {
            let Message::Text(text) = message else {
                continue;
            };
            let Ok(value) = serde_json::from_str::<Value>(&text) else {
                break;
            };
            if value["method"] == "turn/completed" && value["params"]["turn"]["id"] == turn {
                break;
            }
        }
        let _ = self.socket.close(None);
    }

    fn call(&mut self, method: &str, params: Value) -> Result<Value, String> {
        self.call_with_timeout(method, params, CONTROL_RESPONSE_TIMEOUT)
    }

    fn call_with_timeout(
        &mut self,
        method: &str,
        params: Value,
        timeout: Duration,
    ) -> Result<Value, String> {
        self.id += 1;
        self.send(json!({"id": self.id, "method": method, "params": params}))?;
        let deadline = Instant::now() + timeout;
        let timed_out = || format!("Codex {method} did not respond within {timeout:?}");
        for _ in 0..128 {
            let remaining = deadline
                .checked_duration_since(Instant::now())
                .filter(|value| !value.is_zero())
                .ok_or_else(timed_out)?;
            self.socket
                .get_ref()
                .set_read_timeout(Some(remaining))
                .map_err(|error| error.to_string())?;
            let message = self.socket.read().map_err(|error| match error {
                tungstenite::Error::Io(error)
                    if matches!(
                        error.kind(),
                        io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut
                    ) =>
                {
                    timed_out()
                }
                error => format!("{method}: {error}"),
            })?;
            let Message::Text(text) = message else {
                continue;
            };
            let value: Value = serde_json::from_str(&text).map_err(|error| error.to_string())?;
            // Requests initiated by Codex have their own ID sequence. Only
            // the attached frontend can answer its approval requests.
            if value.get("method").is_some() || value["id"].as_u64() != Some(self.id) {
                continue;
            }
            return match (value.get("result"), value.get("error")) {
                (Some(result), None) => Ok(result.clone()),
                (None, Some(error)) => Err(format!("{method} failed: {}", error["message"])),
                _ => Err(format!("Codex {method} returned an invalid response")),
            };
        }
        Err(format!("{method} exceeded the response frame limit"))
    }

    fn loaded(&mut self, thread: &str) -> Result<bool, String> {
        let mut cursor = Value::Null;
        for _ in 0..8 {
            let page = self.call(
                "thread/loaded/list",
                json!({"limit": 200, "cursor": cursor}),
            )?;
            let ids = page["data"]
                .as_array()
                .ok_or("Codex loaded threads could not be verified")?;
            if ids.iter().any(|id| id.as_str() == Some(thread)) {
                return Ok(true);
            }
            cursor = page["nextCursor"].clone();
            if cursor.is_null() {
                return Ok(false);
            }
        }
        Err("Codex loaded thread inventory exceeded the pagination limit".into())
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const THREAD: &str = "123e4567-e89b-12d3-a456-426614174000";

    #[test]
    fn control_distinguishes_timeouts_late_replies_requests_and_provider_errors() {
        let (client, server) = UnixStream::pair().unwrap();
        server
            .set_read_timeout(Some(Duration::from_secs(2)))
            .unwrap();
        let server = std::thread::spawn(move || {
            let mut socket = tungstenite::accept(server).unwrap();
            let receive = |socket: &mut WebSocket<UnixStream>| {
                serde_json::from_str::<Value>(socket.read().unwrap().to_text().unwrap()).unwrap()
            };
            let first = receive(&mut socket);
            let second = receive(&mut socket);
            for frame in [
                json!({"id": first["id"], "result": "late"}),
                json!({"id": second["id"], "method": "item/commandExecution/requestApproval"}),
                json!({"id": second["id"], "result": "current"}),
            ] {
                socket.send(Message::text(frame.to_string())).unwrap();
            }
            let third = receive(&mut socket);
            assert_eq!(third["method"], "thread/read");
            socket
                .send(Message::text(
                    json!({"id": third["id"], "error": {"code": -32602, "message": "missing thread"}})
                        .to_string(),
                ))
                .unwrap();
        });
        let mut control = Control::on_stream(client, Duration::from_secs(2)).unwrap();
        assert_eq!(
            control.call_with_timeout("thread/resume", json!({}), Duration::from_millis(25)),
            Err("Codex thread/resume did not respond within 25ms".into())
        );
        assert_eq!(
            control.call("thread/resume", json!({})),
            Ok(json!("current"))
        );
        assert_eq!(
            control.call("thread/read", json!({})),
            Err("thread/read failed: \"missing thread\"".into())
        );
        server.join().unwrap();
    }

    #[test]
    fn startup_subscription_waits_for_its_turn_without_a_provider_timeout() {
        let (client, server) = UnixStream::pair().unwrap();
        let observer = client.try_clone().unwrap();
        let (ready, wait) = std::sync::mpsc::channel();
        let server = std::thread::spawn(move || {
            let mut socket = tungstenite::accept(server).unwrap();
            wait.recv_timeout(Duration::from_secs(2)).unwrap();
            let complete = |id: &str| {
                Message::text(
                    json!({"method":"turn/completed","params":{"turn":{"id":id}}}).to_string(),
                )
            };
            socket.send(complete("different-turn")).unwrap();
            socket
                .get_ref()
                .set_read_timeout(Some(Duration::from_millis(50)))
                .unwrap();
            assert!(matches!(
                socket.read(),
                Err(tungstenite::Error::Io(error))
                    if matches!(error.kind(), io::ErrorKind::WouldBlock | io::ErrorKind::TimedOut)
            ));
            socket.send(complete("startup-turn")).unwrap();
            socket
                .get_ref()
                .set_read_timeout(Some(Duration::from_secs(2)))
                .unwrap();
            assert!(matches!(socket.read().unwrap(), Message::Close(_)));
        });
        let control = Control::on_stream(client, Duration::from_secs(2)).unwrap();
        let subscriber = std::thread::spawn(|| control.follow_startup("startup-turn".into()));
        let deadline = Instant::now() + Duration::from_secs(1);
        while observer.read_timeout().unwrap().is_some() && Instant::now() < deadline {
            std::thread::sleep(Duration::from_millis(2));
        }
        assert!(observer.read_timeout().unwrap().is_none());
        ready.send(()).unwrap();
        server.join().unwrap();
        subscriber.join().unwrap();
    }

    #[test]
    fn managed_mode_requires_exact_arguments_and_never_matches_legacy_resume() {
        let parse = |values: &[&str]| {
            let args = values.iter().map(OsString::from).collect::<Vec<_>>();
            mode(&args).map(|mode| format!("{mode:?}"))
        };
        assert_eq!(parse(&["resume", THREAD]).unwrap(), "None");
        assert_eq!(parse(&["--mx-app-server"]).unwrap(), "Some(Start(None))");
        assert!(
            parse(&["--mx-app-server", THREAD])
                .unwrap()
                .contains(THREAD)
        );
        for args in [
            vec!["--mx-app-server", "--last"],
            vec!["--mx-app-server", THREAD, "extra"],
            vec!["--mx-codex-proxy", THREAD, "relative.sock"],
            vec!["--mx-codex-console", "--help"],
        ] {
            assert!(parse(&args).is_err(), "{args:?}");
        }
    }

    #[test]
    fn resume_rebinds_only_the_same_source_checkout_and_exact_thread() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let runtime = root.join("cli/Runtime");
        fs::create_dir_all(&runtime).unwrap();
        let previous = json!({"thread":{"id": THREAD, "cwd": root}});
        let current = json!({"thread":{"id": THREAD, "cwd": runtime}});
        let unchanged = json!({"threadId": THREAD, "excludeTurns": true});
        assert_eq!(
            resume_parameters(&previous, THREAD, &root, &runtime).unwrap(),
            json!({"threadId": THREAD, "excludeTurns": true, "cwd":runtime})
        );
        assert_eq!(
            resume_parameters(&current, THREAD, &root, &runtime).unwrap(),
            unchanged
        );
        assert_eq!(
            resume_parameters(&previous, THREAD, &root, &root).unwrap(),
            unchanged
        );
        assert!(verify_thread(&previous, Some(THREAD), &runtime).is_err());
        assert!(resume_parameters(&previous, "other", &root, &runtime).is_err());
        let other = json!({"thread":{"id": THREAD, "cwd": root.join("cli")}});
        assert!(resume_parameters(&other, THREAD, &root, &runtime).is_err());
        fs::write(root.join(".multplx-release"), "1").unwrap();
        assert!(resume_parameters(&previous, THREAD, &root, &runtime).is_err());
    }

    #[test]
    fn saved_thread_and_hook_trust_require_correct_workspace_and_identity() {
        let temp = tempfile::tempdir().unwrap();
        let cwd = temp.path().canonicalize().unwrap();
        let thread = json!({"thread":{"id": THREAD, "cwd": cwd}});
        assert_eq!(verify_thread(&thread, Some(THREAD), &cwd).unwrap(), THREAD);
        assert!(verify_thread(&thread, Some("other"), &cwd).is_err());
        assert!(verify_thread(&thread, Some(THREAD), cwd.parent().unwrap()).is_err());
        let mut hooks = json!({"data":[{"cwd":cwd,"hooks":[
            {"eventName":"sessionStart","source":"sessionFlags","enabled":true,"command":"mx-codex-idle.sh --register","trustStatus":"trusted"},
            {"eventName":"stop","source":"sessionFlags","enabled":true,"command":"mx-turnend-guard.sh","trustStatus":"trusted"}
        ]}]});
        assert!(verify_hooks(&hooks, &cwd).is_ok());
        assert!(verify_hooks(&hooks, cwd.parent().unwrap()).is_err());
        for (field, bad) in [
            ("enabled", json!(false)),
            ("trustStatus", json!("modified")),
            ("source", json!("project")),
            ("command", json!("foreign.sh")),
        ] {
            let saved = std::mem::replace(&mut hooks["data"][0]["hooks"][1][field], bad);
            assert!(verify_hooks(&hooks, &cwd).is_err(), "{field}");
            hooks["data"][0]["hooks"][1][field] = saved;
        }
    }

    #[test]
    fn handoff_preserves_uncertain_and_submitted_receipts() {
        let temp = tempfile::tempdir().unwrap();
        let state = temp.path();
        let probe = SystemProcessProbe::default();
        assert!(check_handoff(state, Some(THREAD), state, &probe).is_ok());
        for name in [".codex-idle-uncertain.json", ".codex-idle-submission.json"] {
            let path = state.join(name);
            fs::write(&path, b"fixture bytes").unwrap();
            assert!(check_handoff(state, Some(THREAD), state, &probe).is_err());
            assert!(check_handoff(state, None, state, &probe).is_err());
            assert_eq!(fs::read(&path).unwrap(), b"fixture bytes");
            fs::remove_file(path).unwrap();
        }
        let owner = probe.identity(std::process::id()).unwrap();
        fs::write(
            state.join(READY),
            json!({"thread":THREAD,"codex_home":state,"owner":owner}).to_string(),
        )
        .unwrap();
        assert!(
            check_handoff(state, Some(THREAD), state, &probe)
                .unwrap_err()
                .contains("still running")
        );
    }
}
