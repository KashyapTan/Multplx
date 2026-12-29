//! Streamable HTTP by default. Only an explicitly selected legacy SSE
//! transport opens a GET stream. Never reconnect or replay a request.
mod legacy;
mod network;

use super::{
    Budget, EXPIRED, FRAME, INVALID, LIMIT, Output, TICK, TOO_LARGE, Transport, UNAVAILABLE,
    catalog, output::CALL_FRAME,
};
use crate::protocol::SessionCredentials;
use serde_json::Value;
use std::collections::BTreeMap;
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
        && uri.path().split('/').all(public_segment)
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
    Err("Use public HTTPS or loopback HTTP. Remove credentials, private path tokens and fragments from the URL.".into())
}

// Paths are reviewed and saved. Allow nested routes, never a bearer link,
// encoded delimiter, interpolated value or traversal segment.
fn public_segment(part: &str) -> bool {
    part.is_empty()
        || (multplx_core::mcp::visible(part)
            && !matches!(
                part.to_ascii_lowercase().as_str(),
                "." | ".." | "password" | "secret" | "token" | "api-key" | "access_token"
            )
            && !(part.len() >= 32 && part.bytes().all(|b| b.is_ascii_alphanumeric())))
}

pub(super) fn custom_header(name: &str) -> bool {
    multplx_core::mcp::visible(name)
        && !name.bytes().any(|b| b.is_ascii_uppercase())
        && !["proxy-", "mcp-", "x-forwarded-", "sec-", "access-control-"]
            .iter()
            .any(|p| name.starts_with(p))
        && !matches!(
            name,
            "accept"
                | "accept-encoding"
                | "connection"
                | "host"
                | "origin"
                | "cookie"
                | "content-length"
                | "content-type"
                | "content-encoding"
                | "transfer-encoding"
                | "expect"
                | "range"
                | "te"
                | "upgrade"
                | "trailer"
                | "keep-alive"
                | "via"
                | "forwarded"
                | "x-http-method-override"
                | "x-original-url"
                | "x-rewrite-url"
        )
        && ureq::http::HeaderName::from_bytes(name.as_bytes()).is_ok()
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
        // The trusted CONNECT proxy may be on a private network. Only
        // its actual config URI is exempt, never an equal request URL.
        if config
            .proxy()
            .is_some_and(|proxy| std::ptr::eq(proxy.uri(), uri))
        {
            return Ok(addresses);
        }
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

pub(crate) fn https_agent() -> Result<Agent, String> {
    agent(true)
}

fn agent(https: bool) -> Result<Agent, String> {
    let (proxy, tls) = network::settings(https)?;
    Ok(build_agent(https, proxy, tls))
}

/// Widget-defined destinations must always use direct, publicly resolved
/// HTTPS. Do not delegate DNS to a proxy or send any proxy credentials.
pub(crate) fn widget_agent() -> Agent {
    build_agent(true, None, ureq::tls::TlsConfig::default())
}

fn build_agent(https: bool, proxy: Option<ureq::Proxy>, tls: ureq::tls::TlsConfig) -> Agent {
    let config = Agent::config_builder()
        .https_only(https)
        .http_status_as_error(false)
        .max_redirects(0)
        .max_response_header_size(16 * 1024)
        .proxy(proxy)
        .tls_config(tls)
        .timeout_resolve(Some(Duration::from_secs(3)))
        .timeout_connect(Some(Duration::from_secs(4)))
        .timeout_global(Some(Duration::from_secs(20)))
        .build();
    Agent::with_parts(config, DefaultConnector::default(), Addresses)
}

pub(super) struct Session<'a> {
    agent: Agent,
    url: &'a str,
    request_url: String,
    headers: ureq::http::HeaderMap,
    session: Option<String>,
    legacy_sse: bool,
    stream: Option<Box<legacy::Stream>>,
    protocol: Option<String>,
    pub rejected: bool,
    pub challenge: Option<String>,
}

fn transport_error(error: ureq::Error) -> &'static str {
    match error {
        ureq::Error::Timeout(_) => EXPIRED,
        ureq::Error::ConnectProxyFailed(_) | ureq::Error::InvalidProxyUrl => {
            "Check the HTTPS proxy, its credentials and NO_PROXY settings."
        }
        ureq::Error::Rustls(_) | ureq::Error::Tls(_) | ureq::Error::TlsRequired => {
            "TLS verification failed. Check the server certificate, hostname and enterprise CA bundle."
        }
        _ => UNAVAILABLE,
    }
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
    pub fn new(
        url: &'a str,
        token: Option<&str>,
        bindings: &BTreeMap<String, String>,
        values: &SessionCredentials,
    ) -> Result<Self, String> {
        validate_url(url)?;
        let mut headers = ureq::http::HeaderMap::new();
        if let Some(token) = token {
            headers.insert("authorization", header(&format!("Bearer {token}"))?);
        }
        for (key, reference) in bindings {
            let name = ureq::http::HeaderName::from_bytes(key.as_bytes()).map_err(|_| INVALID)?;
            let value = values.get(reference).ok_or(INVALID)?;
            if !custom_header(key) || headers.insert(name, header(value)?).is_some() {
                return Err(INVALID.into());
            }
        }
        if !headers.is_empty() && !url.starts_with("https://") {
            return Err(INVALID.into());
        }
        Ok(Self {
            agent: agent(url.starts_with("https://"))?,
            url,
            request_url: url.into(),
            headers,
            session: None,
            legacy_sse: false,
            stream: None,
            protocol: None,
            rejected: false,
            challenge: None,
        })
    }

    // The caller validates the reviewed options. Keep the unadorned URL
    // for origin comparisons and access handling. Never copy options onto
    // a server-supplied POST target.
    pub fn with_options(mut self, query: Option<&str>) -> Result<Self, String> {
        if let Some(query) = query {
            if query.is_empty()
                || self.url.len() + 1 + query.len() > 2048
                || !query.bytes().all(|b| b.is_ascii_graphic())
                || query.contains(['#', '?', '\\'])
            {
                return Err(INVALID.into());
            }
            self.request_url = format!("{}?{query}", self.url);
            if self
                .request_url
                .parse::<Uri>()
                .map_err(|_| INVALID)?
                .query()
                != Some(query)
            {
                return Err(INVALID.into());
            }
        }
        Ok(self)
    }

    pub fn use_legacy_sse(&mut self) {
        self.legacy_sse = true;
    }

    fn check_access(&mut self, reply: &ureq::http::Response<ureq::Body>) -> Result<(), String> {
        if !matches!(reply.status().as_u16(), 401 | 403) {
            return Ok(());
        }
        self.rejected = true;
        self.challenge = challenge(reply.headers());
        if let (Some(stream), Some(challenge)) = (&self.stream, &mut self.challenge)
            && stream.contains_secret(challenge)
        {
            challenge.clear();
        }
        if self.challenge.as_deref() == Some("") {
            return Err("The service returned an ambiguous or malformed sign-in challenge.".into());
        }
        if self.url.starts_with("http://") {
            return Err("The local service requires sign-in or additional access. Configure the service and retry.".into());
        }
        if self.headers.contains_key("authorization") {
            return Err("Check the service sign-in or credential in Settings and retry.".into());
        }
        Err(LOGIN.into())
    }

    fn post(&mut self, msg: Value) -> Result<Output, String> {
        let frame = catalog::frame(&msg);
        let target = self
            .stream
            .as_ref()
            .map_or(self.request_url.as_str(), |s| s.endpoint.as_str());
        let mut req = self
            .agent
            .post(target)
            .header("accept", "application/json, text/event-stream")
            .header("content-type", "application/json");
        for (name, value) in &self.headers {
            req = req.header(name, value);
        }
        if let Some(session) = &self.session {
            req = req.header(SESSION, header(session)?);
        }
        if let Some(version) = &self.protocol {
            req = req.header(PROTOCOL, version);
        }
        let mut reply = req.send(msg.to_string()).map_err(transport_error)?;
        self.check_access(&reply)?;
        if let Some(stream) = &mut self.stream {
            if !matches!(reply.status().as_u16(), 200 | 202 | 204) {
                return Err(UNAVAILABLE.into());
            }
            drop(reply);
            return stream.receive(msg["id"].as_u64(), frame);
        }
        match reply.status().as_u16() {
            202 | 204 if msg.get("id").is_none() => return Ok(Value::Null.into()),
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
            return Ok(Value::Null.into());
        };
        let mime = reply
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .ok_or(INVALID)?
            .trim()
            .to_ascii_lowercase();
        let mut body = reply.body_mut().as_reader().take(frame as u64 + 1);
        let result = match mime.as_str() {
            "application/json" => {
                let mut bytes = Vec::new();
                body.read_to_end(&mut bytes).map_err(|_| UNAVAILABLE)?;
                if bytes.len() > frame {
                    return Err(TOO_LARGE.into());
                }
                Output::decode(&bytes, id, frame)?
                    .response(id)?
                    .ok_or(INVALID)?
            }
            "text/event-stream" => sse(BufReader::new(body), id, frame)?,
            _ => return Err(INVALID.into()),
        };
        if let Some(session) = &self.session
            && msg["method"] != "initialize"
            && frame != CALL_FRAME
        {
            return result.checked(&[session], if frame == FRAME { LIMIT } else { frame });
        }
        Ok(result)
    }
}

impl Transport for Session<'_> {
    fn initialized(&mut self, version: &str) {
        if !self.legacy_sse {
            self.protocol = Some(version.into());
        }
    }

    fn private_values(&self) -> &[String] {
        self.stream
            .as_ref()
            .map_or(self.session.as_slice(), |s| &s.secrets)
    }

    fn exchange(&mut self, msg: Value, budget: &Budget) -> Result<Output, String> {
        if self.legacy_sse && self.stream.is_none() {
            self.interruptible(budget, Self::open_stream)?;
        }
        self.interruptible(budget, |s| s.post(msg))
    }
}

impl Session<'_> {
    fn interruptible<T: Send>(
        &mut self,
        budget: &Budget,
        operation: impl FnOnce(&mut Self) -> Result<T, String> + Send,
    ) -> Result<T, String> {
        budget.check()?;
        let interrupt = self.agent.clone();
        std::thread::scope(|scope| {
            let (tx, rx) = mpsc::sync_channel(1);
            std::thread::Builder::new()
                .spawn_scoped(scope, move || {
                    let _ = tx.send(operation(self));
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

    pub fn close(&mut self) {
        if self.legacy_sse {
            self.stream = None;
            return;
        }
        // Best effort session termination. No retry or reconnect on expiry.
        if !self.rejected
            && let (Some(id), Some(version)) = (&self.session, &self.protocol)
            && let Ok(session) = header(id)
        {
            let mut req = self
                .agent
                .delete(self.request_url.as_str())
                .header(SESSION, session)
                .header(PROTOCOL, version);
            for (name, value) in &self.headers {
                req = req.header(name, value);
            }
            let _ = req
                .config()
                .timeout_global(Some(Duration::from_secs(1)))
                .build()
                .call();
        }
    }
}

fn sse(mut reader: impl BufRead, id: u64, frame: usize) -> Result<Output, String> {
    let mut left = frame;
    loop {
        let (_, data) = event(&mut reader, &mut left)?;
        if let Some(result) = Output::decode(data.as_bytes(), id, frame)?.response(id)? {
            return Ok(result);
        }
        if frame == CALL_FRAME && frame - left > FRAME {
            return Err(TOO_LARGE.into());
        }
    }
}

// A legacy reader survives multiple requests. Bound each read before
// allocating and count comments and ignored events against the same limit.
fn event(reader: &mut impl BufRead, left: &mut usize) -> Result<(String, String), String> {
    let mut line = String::new();
    let mut kind = String::new();
    let mut data = String::new();
    loop {
        line.clear();
        let count = reader
            .take(*left as u64 + 1)
            .read_line(&mut line)
            .map_err(|_| INVALID)?;
        *left = left.checked_sub(count).ok_or(TOO_LARGE)?;
        if count == 0 {
            return Err(INVALID.into());
        }
        let field = line.trim_end_matches(['\r', '\n']);
        if field.is_empty() {
            if !data.trim().is_empty() {
                data.pop();
                return Ok((kind, data));
            }
            kind.clear();
            data.clear();
        } else if let Some(value) = field.strip_prefix("event:") {
            kind.clear();
            kind.push_str(value.strip_prefix(' ').unwrap_or(value));
        } else if let Some(value) = field.strip_prefix("data:") {
            data.push_str(value.strip_prefix(' ').unwrap_or(value));
            data.push('\n');
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn service_headers_require_https_approved_values_and_safe_names() {
        let url = "https://service.example/events";
        let bindings = BTreeMap::from([("x-client-key".into(), "@x-client-key".into())]);
        let values = SessionCredentials(BTreeMap::from([(
            "@x-client-key".into(),
            "private-value".into(),
        )]));
        let session = Session::new(url, Some("private-token"), &bindings, &values).unwrap();
        assert_eq!(session.headers["x-client-key"], "private-value");
        assert_eq!(session.headers["authorization"], "Bearer private-token");
        assert!(session.headers.values().all(HeaderValue::is_sensitive));
        assert!(!format!("{:?}", session.headers).contains("private"));
        assert!(Session::new("http://localhost/sse", None, &bindings, &values).is_err());
        assert!(Session::new(url, None, &bindings, &SessionCredentials(BTreeMap::new())).is_err());
        for name in [
            "authorization",
            "mcp-session-id",
            "host",
            "proxy-authorization",
            "x-forwarded-host",
            "origin",
            "connection",
            "content-length",
            "cookie",
        ] {
            let invalid = BTreeMap::from([(name.into(), "@x-client-key".into())]);
            assert!(Session::new(url, Some("token"), &invalid, &values).is_err());
        }
        let invalid = SessionCredentials(BTreeMap::from([(
            "@x-client-key".into(),
            "one\r\nHost: two".into(),
        )]));
        assert!(Session::new(url, None, &bindings, &invalid).is_err());
    }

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
        let agent = https_agent().unwrap();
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
            assert!(sse(body.as_bytes(), 1, FRAME).is_err());
        }
    }
}
