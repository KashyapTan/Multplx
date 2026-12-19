//! Streamable HTTP. Every response is a bounded JSON document or a bounded
//! SSE stream on its own POST. Never open a side channel or resume a stream.
use super::{
    Budget, EXPIRED, FRAME, INVALID, TICK, TOO_LARGE, Transport, UNAVAILABLE, checked, response,
};
use serde_json::Value;
use std::io::{BufRead, BufReader, Read};
use std::net::IpAddr;
use std::sync::mpsc;
use std::time::Duration;
use ureq::Agent;
use ureq::http::{HeaderValue, Uri};
use ureq::unversioned::resolver::{DefaultResolver, ResolvedSocketAddrs, Resolver};
use ureq::unversioned::transport::{DefaultConnector, NextTimeout};

const SESSION: &str = "mcp-session-id";
const PROTOCOL: &str = "mcp-protocol-version";
const LOGIN: &str =
    "The service requires sign-in or additional access. Reconnect this MCP server in Settings.";

pub(super) fn validate_url(url: &str) -> Result<(), String> {
    if multplx_core::mcp::endpoint(url)
        && (url.starts_with("https://") || url.starts_with("http://"))
        && let Ok(uri) = url.parse::<Uri>()
        && matches!(
            uri.path().trim_end_matches('/'),
            "" | "/mcp" | "/v1/mcp" | "/api/mcp"
        )
        && uri.port_u16() != Some(0)
        && let Some(host) = uri.host()
        && (uri.scheme_str() == Some("http")
            || (!host.eq_ignore_ascii_case("localhost")
                && host
                    .trim_matches(['[', ']'])
                    .parse::<IpAddr>()
                    .ok()
                    .is_none_or(public)))
    {
        return Ok(());
    }
    Err("Choose public HTTPS or loopback HTTP at /, /mcp, /v1/mcp or /api/mcp without embedded credentials or queries.".into())
}

fn public(ip: IpAddr) -> bool {
    match ip {
        IpAddr::V4(v) => {
            let [a, b, c, _] = v.octets();
            !v.is_private()
                && !v.is_link_local()
                && !v.is_loopback()
                && !v.is_documentation()
                && (1..224).contains(&a)
                && !matches!(
                    (a, b, c),
                    (100, 64..=127, _) | (192, 0, 0) | (192, 88, 99) | (198, 18..=19, _)
                )
        }
        IpAddr::V6(v) => {
            let [a, b, ..] = v.segments();
            (0x2000..=0x3fff).contains(&a)
                && !matches!(
                    (a, b),
                    (0x2001, 0..=0x1ff | 0xdb8) | (0x2002, _) | (0x3fff, 0..=0xfff)
                )
        }
    }
}

#[derive(Debug)]
struct Addresses;

impl Resolver for Addresses {
    fn resolve(
        &self,
        uri: &Uri,
        config: &ureq::config::Config,
        timeout: NextTimeout,
    ) -> Result<ResolvedSocketAddrs, ureq::Error> {
        // Validate the addresses actually handed to the connector. A preliminary
        // DNS check followed by a second lookup would permit rebinding.
        let addresses = DefaultResolver::default().resolve(uri, config, timeout)?;
        if addresses.iter().all(|addr| match uri.scheme_str() {
            Some("https") => public(addr.ip()),
            Some("http") => addr.ip().is_loopback(),
            _ => false,
        }) {
            Ok(addresses)
        } else {
            Err(ureq::Error::HostNotFound)
        }
    }
}

pub(crate) fn https_agent() -> Agent {
    agent(true)
}

fn agent(https: bool) -> Agent {
    let config = Agent::config_builder()
        .https_only(https)
        .http_status_as_error(false)
        .max_redirects(0)
        .max_response_header_size(16 * 1024)
        .proxy(None)
        .timeout_resolve(Some(Duration::from_secs(3)))
        .timeout_connect(Some(Duration::from_secs(4)))
        .timeout_global(Some(Duration::from_secs(20)))
        .build();
    Agent::with_parts(config, DefaultConnector::default(), Addresses)
}

pub(super) struct Session<'a> {
    agent: Agent,
    url: &'a str,
    bearer: Option<HeaderValue>,
    session: Option<String>,
    protocol: Option<String>,
    pub rejected: bool,
    pub challenge: Option<String>,
}

fn header(value: &str) -> Result<HeaderValue, String> {
    let mut header = HeaderValue::from_str(value).map_err(|_| INVALID)?;
    header.set_sensitive(true);
    Ok(header)
}

// Missing and invalid are different states to OAuth. Only a missing
// challenge permits default discovery. Never pick one of several scopes.
fn challenge(headers: &ureq::http::HeaderMap) -> Option<String> {
    let mut challenges = headers.get_all("www-authenticate").iter();
    let first = challenges.next()?;
    if challenges.next().is_some() {
        return Some(String::new());
    }
    Some(first.to_str().unwrap_or_default().to_owned())
}

impl<'a> Session<'a> {
    pub fn new(url: &'a str, token: Option<&str>) -> Result<Self, String> {
        validate_url(url)?;
        Ok(Self {
            agent: agent(url.starts_with("https://")),
            url,
            bearer: token.map(|t| header(&format!("Bearer {t}"))).transpose()?,
            session: None,
            protocol: None,
            rejected: false,
            challenge: None,
        })
    }

    fn post(&mut self, msg: Value) -> Result<Value, String> {
        let mut req = self
            .agent
            .post(self.url)
            .header("accept", "application/json, text/event-stream")
            .header("content-type", "application/json");
        if let Some(token) = &self.bearer {
            req = req.header("authorization", token);
        }
        if let Some(session) = &self.session {
            req = req.header(SESSION, header(session)?);
        }
        if let Some(version) = &self.protocol {
            req = req.header(PROTOCOL, version);
        }
        let mut reply = req.send(msg.to_string()).map_err(|e| match e {
            ureq::Error::Timeout(_) => EXPIRED,
            _ => UNAVAILABLE,
        })?;
        match reply.status().as_u16() {
            401 | 403 => {
                self.rejected = true;
                self.challenge = challenge(reply.headers());
                if self.challenge.as_deref() == Some("") {
                    return Err(
                        "The service returned an ambiguous or malformed sign-in challenge.".into(),
                    );
                }
                if self.url.starts_with("http://") {
                    return Err("The local service requires sign-in or additional access. Configure the service and retry.".into());
                }
                if self.bearer.is_some() {
                    return Err(
                        "Check the service sign-in or credential in Settings and retry.".into(),
                    );
                }
                return Err(LOGIN.into());
            }
            202 | 204 if msg.get("id").is_none() => return Ok(Value::Null),
            200 => {}
            _ => return Err(UNAVAILABLE.into()),
        }
        if let Some(value) = reply.headers().get(SESSION) {
            let id = value.to_str().map_err(|_| INVALID)?;
            if !(1..=1024).contains(&id.len())
                || !id.bytes().all(|b| b.is_ascii_graphic())
                || (self.protocol.is_some() && self.session.as_deref() != Some(id))
            {
                return Err(INVALID.into());
            }
            self.session = Some(id.into());
        }
        let Some(id) = msg["id"].as_u64() else {
            return Ok(Value::Null);
        };
        let mime = reply
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .ok_or(INVALID)?
            .trim()
            .to_ascii_lowercase();
        let mut body = reply.body_mut().as_reader().take(FRAME as u64 + 1);
        let result = match mime.as_str() {
            "application/json" => {
                let mut bytes = Vec::new();
                body.read_to_end(&mut bytes).map_err(|_| UNAVAILABLE)?;
                if bytes.len() > FRAME {
                    return Err(TOO_LARGE.into());
                }
                response(serde_json::from_slice(&bytes).map_err(|_| INVALID)?, id)?
                    .ok_or(INVALID)?
            }
            "text/event-stream" => sse(BufReader::new(body), id)?,
            _ => return Err(INVALID.into()),
        };
        if let Some(session) = &self.session
            && msg["method"] != "initialize"
        {
            return checked(result, &[session]);
        }
        Ok(result)
    }
}

impl Transport for Session<'_> {
    fn initialized(&mut self, version: &str) {
        self.protocol = Some(version.into());
    }

    fn exchange(&mut self, msg: Value, budget: &Budget) -> Result<Value, String> {
        budget.check()?;
        let interrupt = self.agent.clone();
        std::thread::scope(|scope| {
            let (tx, rx) = mpsc::sync_channel(1);
            std::thread::Builder::new()
                .spawn_scoped(scope, move || {
                    let _ = tx.send(self.post(msg));
                })
                .map_err(|_| UNAVAILABLE)?;
            loop {
                match rx.recv_timeout(TICK) {
                    Ok(result) => return result,
                    Err(mpsc::RecvTimeoutError::Disconnected) => return Err(UNAVAILABLE.into()),
                    Err(mpsc::RecvTimeoutError::Timeout) => {
                        if let Err(err) = budget.check() {
                            interrupt.shutdown();
                            return Err(err);
                        }
                    }
                }
            }
        })
    }
}

impl Session<'_> {
    pub fn close(&mut self) {
        // Best effort session termination. No retry or reconnect on expiry.
        if !self.rejected
            && let (Some(id), Some(version)) = (&self.session, &self.protocol)
            && let Ok(session) = header(id)
        {
            let mut req = self
                .agent
                .delete(self.url)
                .header(SESSION, session)
                .header(PROTOCOL, version);
            if let Some(token) = &self.bearer {
                req = req.header("authorization", token);
            }
            let _ = req
                .config()
                .timeout_global(Some(Duration::from_secs(1)))
                .build()
                .call();
        }
    }
}

fn sse(mut reader: impl BufRead, id: u64) -> Result<Value, String> {
    let mut line = String::new();
    let mut data = String::new();
    let mut left = FRAME;
    loop {
        line.clear();
        let count = reader.read_line(&mut line).map_err(|_| INVALID)?;
        left = left.checked_sub(count).ok_or(TOO_LARGE)?;
        if count == 0 {
            return Err(INVALID.into());
        }
        let field = line.trim_end_matches(['\r', '\n']);
        if field.is_empty() && !data.trim().is_empty() {
            if let Some(result) = response(serde_json::from_str(&data).map_err(|_| INVALID)?, id)? {
                return Ok(result);
            }
            data.clear();
        } else if let Some(value) = field.strip_prefix("data:") {
            data.push_str(value);
            data.push('\n');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn malformed_challenges_are_distinct_from_missing_headers() {
        let mut fields = ureq::http::HeaderMap::new();
        assert_eq!(challenge(&fields), None);
        fields.insert("www-authenticate", HeaderValue::from_static("Bearer"));
        assert_eq!(challenge(&fields).as_deref(), Some("Bearer"));
        fields.insert(
            "www-authenticate",
            HeaderValue::from_bytes(b"Bearer \xff").unwrap(),
        );
        assert_eq!(challenge(&fields).as_deref(), Some(""));
    }

    #[test]
    fn https_never_uses_private_or_mapped_destinations() {
        for ip in [
            "127.0.0.1",
            "0.1.2.3",
            "10.0.0.4",
            "100.64.0.1",
            "169.254.169.254",
            "192.168.1.5",
            "198.19.1.1",
            "224.0.0.1",
            "::",
            "::1",
            "::ffff:127.0.0.1",
            "fc00::1",
            "fe80::2",
            "2002:7f00:1::1",
            "2001:db8::1",
            "3fff:1::1",
        ] {
            assert!(!public(ip.parse().unwrap()));
        }
        for ip in ["8.8.8.8", "2606:4700:4700::1111"] {
            assert!(public(ip.parse().unwrap()));
        }
        let agent = https_agent();
        assert!(agent.config().https_only());
        assert!(agent.config().proxy().is_none());
        assert_eq!(agent.config().max_redirects(), 0);
        assert!(agent.get("https://127.0.0.1:1").call().is_err());
    }

    #[test]
    fn stream_refuses_uncorrelated_or_malformed_events() {
        for body in [
            "data: malformed\n\n",
            "data: {\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n\n",
            "data: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/tools/list_changed\"}\n\n",
        ] {
            assert!(sse(body.as_bytes(), 1).is_err());
        }
    }
}
