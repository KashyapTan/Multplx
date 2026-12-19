//! RFC 8252. Open one ephemeral IPv4 loopback listener before registration.
//! The callback response and authorization code stay off the host pipe.
use super::*;
use std::io::{Read, Write};
use std::net::{TcpListener, TcpStream};
use url::form_urlencoded;

pub(super) struct Listener(TcpListener, String);

impl Listener {
    pub(super) fn open() -> Result<Self, &'static str> {
        let socket = TcpListener::bind(("127.0.0.1", 0)).map_err(|_| FAILED)?;
        socket.set_nonblocking(true).map_err(|_| FAILED)?;
        let host = socket.local_addr().map_err(|_| FAILED)?.to_string();
        Ok(Self(socket, host))
    }
    pub(super) fn redirect(&self) -> String {
        format!("http://{}/callback", self.1)
    }
    pub(super) fn wait(
        self,
        state: &str,
        issuer: &str,
        required: bool,
        active: impl Fn() -> bool,
    ) -> Result<String, &'static str> {
        while active() {
            let mut stream = match self.0.accept() {
                Ok((s, _)) => s,
                Err(e) if e.kind() == std::io::ErrorKind::WouldBlock => {
                    std::thread::sleep(Duration::from_millis(100));
                    continue;
                }
                Err(_) => return Err(FAILED),
            };
            let code =
                request(&mut stream).and_then(|r| parse(&r, &self.1, state, issuer, required));
            let _=stream.write_all(b"HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nConnection: close\r\nCache-Control: no-store\r\nReferrer-Policy: no-referrer\r\n\r\nReturn to Multplx to check sign-in.");
            if let Some(code) = code {
                return code.ok_or("Service sign-in was declined. Try again when ready.");
            }
        }
        Err(CHANGED)
    }
}

fn request(stream: &mut TcpStream) -> Option<String> {
    let until = Instant::now() + Duration::from_secs(2);
    stream.set_read_timeout(Some(Duration::from_secs(1))).ok()?;
    stream
        .set_write_timeout(Some(Duration::from_secs(1)))
        .ok()?;
    let mut bytes = Vec::new();
    while bytes.len() < 16384 && Instant::now() < until {
        let mut buf = [0u8; 1024];
        let n = stream.read(&mut buf).ok()?;
        if n == 0 {
            break;
        }
        bytes.extend_from_slice(&buf[..n]);
        if bytes.ends_with(b"\r\n\r\n") {
            return String::from_utf8(bytes).ok();
        }
    }
    None
}

// Ignore unrelated loopback requests. Reject ambiguous, stale or mixed-issuer responses.
pub(super) fn parse(
    request: &str,
    host: &str,
    state: &str,
    issuer: &str,
    required: bool,
) -> Option<Option<String>> {
    let mut lines = request.split("\r\n");
    let query = lines
        .next()?
        .strip_prefix("GET /callback?")?
        .strip_suffix(" HTTP/1.1")?;
    let mut hosts = lines
        .filter_map(|s| s.split_once(':'))
        .filter(|(k, _)| k.eq_ignore_ascii_case("host"));
    if hosts.next()?.1.trim() != host || hosts.next().is_some() || !query.is_ascii() {
        return None;
    }
    let mut params = BTreeMap::new();
    for (k, v) in form_urlencoded::parse(query.as_bytes()) {
        if params.insert(k, v).is_some() {
            return None;
        }
    }
    if params.get("state")? != state {
        return None;
    }
    if params.get("iss").map_or(required, |s| s != issuer) || params.contains_key("error") {
        return Some(None);
    }
    Some(
        params
            .remove("code")
            .filter(|v| !v.is_empty() && v.len() <= 4096 && v.bytes().all(|b| b.is_ascii_graphic()))
            .map(|v| v.into_owned()),
    )
}
