//! Direct HTTPS for authorized native reads. The widget projection and the
//! app's one-shot status check share only a fixed GET, never grants or data.
mod projection;

use crate::library;
use memchr::memmem;
use serde_json::Value;
use std::{io::Read, time::Duration};
use ureq::http::{HeaderValue, Request, Response, StatusCode};
use zeroize::Zeroizing;

const MAX_BODY: usize = 64 * 1024;

pub(crate) fn validate(url: &str, fields: &[String]) -> bool {
    valid_url(url) && valid_fields(fields)
}

fn valid_url(url: &str) -> bool {
    !url.contains('?') && super::broker::validate_source(url).is_ok()
}

pub(crate) fn valid_recipient(url: &str, bearer: &str) -> bool {
    valid_bearer(bearer) && !url.contains(bearer) && valid_url(url)
}

pub(crate) fn valid_fields(fields: &[String]) -> bool {
    (1..=8).contains(&fields.len())
        && fields.iter().enumerate().all(|(i, name)| {
            (1..=32).contains(&name.len())
                && name.as_bytes()[0].is_ascii_alphabetic()
                && name.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_')
                && !fields[..i].contains(name)
        })
}

pub(crate) fn valid_bearer(bearer: &str) -> bool {
    if !(16..=4096).contains(&bearer.len()) {
        return false;
    }
    let token = bearer.trim_end_matches('=');
    !token.is_empty()
        && token
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"-._~+/".contains(&b))
}

type ResponseResult = Result<Response<ureq::Body>, ()>;

fn direct(request: Request<()>, cancelled: &dyn Fn() -> bool, timeout: Duration) -> ResponseResult {
    // A fresh agent checks the addresses handed directly to the connector.
    // Never follow redirects or inherit proxy credentials or custom CAs.
    let agent = library::mcp::widget_agent();
    let config = agent.config();
    if !config.https_only() || config.max_redirects() != 0 || config.proxy().is_some() {
        return Err(());
    }
    let request = agent
        .configure_request(request)
        .timeout_global(Some(timeout))
        .build();
    if cancelled() {
        return Err(());
    }
    agent.run(request).map_err(drop)
}

fn get(
    url: &str,
    bearer: &str,
    cancelled: &dyn Fn() -> bool,
    send: impl FnOnce(Request<()>) -> ResponseResult,
) -> ResponseResult {
    if !valid_recipient(url, bearer) || cancelled() {
        return Err(());
    }
    let mut header = HeaderValue::from_bytes(Zeroizing::new(format!("Bearer {bearer}")).as_bytes())
        .map_err(drop)?;
    header.set_sensitive(true);
    let request = Request::get(url)
        .header("accept", "application/json")
        .header("accept-encoding", "identity")
        .header("cache-control", "no-store")
        .header("authorization", header)
        .body(())
        .map_err(drop)?;
    let response = send(request)?;
    if cancelled()
        || response
            .headers()
            .values()
            .any(|value| memmem::find(value.as_bytes(), bearer.as_bytes()).is_some())
    {
        return Err(());
    }
    Ok(response)
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub(crate) enum Status {
    Succeeded,
    Failed,
    Unavailable,
}

/// An app action returns only HTTP success or failure. No response body,
/// headers, server text or transport errors enter its reply.
pub(crate) fn status(url: &str, bearer: &str, cancelled: &dyn Fn() -> bool) -> Status {
    #[cfg(not(test))]
    let send = |request| direct(request, cancelled, Duration::from_secs(8));
    // Even malformed unit-test inputs can never fall through to a socket.
    #[cfg(test)]
    let send = tests::private_https_response;
    status_with(url, bearer, cancelled, send)
}

fn status_with(
    url: &str,
    bearer: &str,
    cancelled: &dyn Fn() -> bool,
    send: impl FnOnce(Request<()>) -> ResponseResult,
) -> Status {
    let Ok(reply) = get(url, bearer, cancelled, send) else {
        return Status::Unavailable;
    };
    if reply.status().is_success()
        && reply.status() != StatusCode::PARTIAL_CONTENT
        && !reply.headers().contains_key("content-range")
    {
        Status::Succeeded
    } else {
        Status::Failed
    }
}

pub(crate) fn read(
    url: &str,
    fields: &[String],
    bearer: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value, ()> {
    read_with(url, fields, bearer, cancelled, |request| {
        direct(request, cancelled, Duration::from_secs(10))
    })
}

fn read_with(
    url: &str,
    fields: &[String],
    bearer: &str,
    cancelled: &dyn Fn() -> bool,
    send: impl FnOnce(Request<()>) -> ResponseResult,
) -> Result<Value, ()> {
    if !valid_fields(fields) || fields.iter().any(|name| name.contains(bearer)) {
        return Err(());
    }
    let mut response = get(url, bearer, cancelled, send)?;
    let headers = response.headers();
    if response.status() != StatusCode::OK
        || headers.get_all("content-type").iter().count() != 1
        || !headers["content-type"]
            .to_str()
            .ok()
            .and_then(|mime| mime.split(';').next())
            .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("application/json"))
        || headers.contains_key("content-range")
        || headers
            .get_all("content-encoding")
            .iter()
            .any(|encoding| !encoding.as_bytes().eq_ignore_ascii_case(b"identity"))
    {
        return Err(());
    }

    // One fixed allocation, wiped even on an interrupted or oversized body.
    let mut bytes = Zeroizing::new(vec![0; MAX_BODY + 1]);
    let mut reader = response.body_mut().as_reader();
    let mut used = 0;
    loop {
        if cancelled() {
            return Err(());
        }
        let n = reader.read(&mut bytes[used..]).map_err(drop)?;
        if n == 0 {
            break;
        }
        used += n;
        if used > MAX_BODY {
            return Err(());
        }
    }
    let data = &bytes[..used];
    if memmem::find(data, bearer.as_bytes()).is_some() {
        return Err(());
    }
    let value = projection::select(data, fields, bearer)?;
    if cancelled() {
        return Err(());
    }
    Ok(value)
}

#[cfg(test)]
mod tests;
