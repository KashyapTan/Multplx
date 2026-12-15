//! The bundled helper only relays bounded LF frames. It neither opens a
//! Multplx home nor interprets actions. No socket location or authorization
//! data is in process arguments, shell config, or the vendor launch env.
use crate::owner::{
    ProcessProof,
    pipe::{Lines, nonblocking, send},
};
use crate::protocol::MAX_FRAME_BYTES;
use multplx_core::process::SystemProcessProbe;
use rustix::process::{Pid, geteuid, getpgid, getsid};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::{
    env, fs,
    io::{self, ErrorKind, Read},
    net::Shutdown,
    os::unix::{
        fs::{FileTypeExt, MetadataExt, PermissionsExt},
        net::{UnixListener, UnixStream},
    },
    path::Path,
    process::{self, ExitCode},
    time::{Duration, Instant},
};
use tempfile::TempDir;

const ENDPOINT: &str = "MX_CURSOR_SOCKET";
const TOKEN: &str = "MX_CURSOR_TOKEN";
const OWNER: &str = "MX_CURSOR_OWNER";
const WRITE: Duration = Duration::from_secs(2);

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn peer(socket: &UnixStream) -> io::Result<u32> {
    use nix::sys::socket::{getsockopt, sockopt};
    #[cfg(target_os = "macos")]
    let id = getsockopt(socket, sockopt::LocalPeerPid)?;
    #[cfg(target_os = "linux")]
    let id = getsockopt(socket, sockopt::PeerCredentials)?.pid();
    u32::try_from(id).map_err(|_| ErrorKind::PermissionDenied.into())
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn peer(_: &UnixStream) -> io::Result<u32> {
    Err(ErrorKind::Unsupported.into())
}

// Compare kernel launch images, never a command line or process title.
// The private MCP executable must be the same image as the guard even if
// a different vendor descendant receives a copy of the launch token.
fn image(marker: &str) -> Option<&str> {
    let marker = marker.strip_prefix("launch-executable-v1=")?;
    let marker = marker
        .strip_prefix("macos:")
        .or_else(|| marker.strip_prefix("linux:"))?;
    marker.split_once(':').map(|(_, executable)| executable)
}

fn authorized(socket: &UnixStream, proof: &ProcessProof) -> io::Result<bool> {
    let pid = peer(socket)?;
    let process = Pid::from_raw(pid as i32).ok_or(ErrorKind::PermissionDenied)?;
    let probe = SystemProcessProbe::default();
    let guard_image = image(&proof.guard_lifetime).ok_or(ErrorKind::PermissionDenied)?;
    Ok(pid != proof.child_pid
        && getpgid(Some(process))?.as_raw_pid() as u32 == proof.group
        && getsid(Some(process))?.as_raw_pid() as u32 == proof.session
        && probe
            .launch_identity(pid)
            .is_ok_and(|id| image(&id.marker) == Some(guard_image))
        && probe
            .launch_identity(proof.child_pid)
            .is_ok_and(|id| id.marker == proof.child_lifetime))
}

struct Connection {
    read: Lines<UnixStream>,
    write: UnixStream,
}

pub(super) struct Channel {
    listener: Option<(UnixListener, TempDir)>,
    connection: Option<Connection>,
    token: Option<String>,
}

impl Channel {
    pub(super) fn bind(helper: &Path) -> io::Result<(Self, Value)> {
        // Keep the sockaddr short even for long macOS profile paths.
        let dir = tempfile::Builder::new()
            .prefix(".mx-acp-")
            .rand_bytes(20)
            .permissions(fs::Permissions::from_mode(0o700))
            .tempdir_in("/tmp")?;
        let path = dir.path().join("mcp");
        let listener = UnixListener::bind(&path)?;
        listener.set_nonblocking(true)?;
        let mut key = [0; 32];
        fs::File::open("/dev/urandom")?.read_exact(&mut key)?;
        let token = format!("{:x}", Sha256::digest(key));
        let server = json!({
            "name":"multplx", "command":helper, "args":["--cursor-mcp"],
            "env":[
                {"name":ENDPOINT,"value":path},
                {"name":TOKEN,"value":token},
                {"name":OWNER,"value":process::id().to_string()}
            ]
        });
        Ok((
            Self {
                listener: Some((listener, dir)),
                connection: None,
                token: Some(token),
            },
            server,
        ))
    }

    pub(super) fn receive(&mut self, proof: &ProcessProof) -> io::Result<Option<Vec<u8>>> {
        if let Some((listener, _)) = &self.listener {
            let socket = match listener.accept() {
                Ok((socket, _)) => socket,
                Err(err) if err.kind() == ErrorKind::WouldBlock => return Ok(None),
                Err(err) => return Err(err),
            };
            if !authorized(&socket, proof).unwrap_or(false) {
                return Ok(None);
            }
            self.connection = Some(Connection {
                read: Lines::new(socket.try_clone()?, MAX_FRAME_BYTES)?,
                write: socket,
            });
            // Only this live connection can ever carry actions or replies.
            self.listener = None;
        }
        let client = self.connection.as_mut().ok_or(ErrorKind::NotConnected)?;
        if let Some(token) = &self.token {
            let Some(line) = client.read.next(Instant::now())? else {
                return Ok(None);
            };
            if line != token.as_bytes() {
                return Err(ErrorKind::PermissionDenied.into());
            }
            self.token = None;
        }
        client.read.next(Instant::now())
    }

    pub(super) fn respond(&self, response: Value) -> io::Result<()> {
        let client = self.connection.as_ref().ok_or(ErrorKind::NotConnected)?;
        let mut data = serde_json::to_vec(&response)?;
        if data.len() > MAX_FRAME_BYTES {
            return Err(ErrorKind::InvalidData.into());
        }
        data.push(b'\n');
        send(&client.write, &data, Instant::now() + WRITE)
    }
}

fn relay() -> io::Result<()> {
    let get = |key| env::var(key).map_err(|_| ErrorKind::PermissionDenied);
    let path = get(ENDPOINT)?;
    let token = get(TOKEN)?;
    let owner = get(OWNER)?;
    if !path
        .strip_prefix("/tmp/.mx-acp-")
        .and_then(|p| p.strip_suffix("/mcp"))
        .is_some_and(|suffix| {
            suffix.len() == 20 && suffix.bytes().all(|b| b.is_ascii_alphanumeric())
        })
        || token.len() != 64
        || !token.bytes().all(|b| b.is_ascii_hexdigit())
    {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let info = fs::symlink_metadata(&path)?;
    if !info.file_type().is_socket() || info.uid() != geteuid().as_raw() {
        return Err(ErrorKind::PermissionDenied.into());
    }
    let socket = UnixStream::connect(path)?;
    if peer(&socket)?.to_string() != owner {
        return Err(ErrorKind::PermissionDenied.into());
    }
    socket.set_nonblocking(true)?;
    send(
        &socket,
        format!("{token}\n").as_bytes(),
        Instant::now() + WRITE,
    )?;
    let upstream = socket.try_clone()?;
    // Either an MCP stdin close or owner disconnect terminates this helper.
    // The foreground loop remains interruptible while vendor stdin is idle.
    std::thread::Builder::new().spawn(move || {
        let _ = forward(io::stdin(), &upstream);
        let _ = upstream.shutdown(Shutdown::Both);
    })?;
    forward(socket, &io::stdout())
}

fn forward(input: impl std::os::fd::AsFd, output: &impl std::os::fd::AsFd) -> io::Result<()> {
    nonblocking(output)?;
    let mut lines = Lines::new(input, MAX_FRAME_BYTES)?;
    loop {
        match lines.next(Instant::now() + Duration::from_secs(60)) {
            Ok(Some(mut line)) => {
                line.push(b'\n');
                send(output, &line, Instant::now() + WRITE)?;
            }
            Ok(None) => (),
            Err(err) if err.kind() == ErrorKind::UnexpectedEof => return Ok(()),
            Err(err) => return Err(err),
        }
    }
}

pub fn stdio_main() -> ExitCode {
    if relay().is_ok() {
        ExitCode::SUCCESS
    } else {
        ExitCode::FAILURE
    }
}
