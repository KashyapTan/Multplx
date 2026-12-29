use super::{Cell, Dispatch, Failure, MAX_JSON, Refresh};
use crate::library;
use serde_json::Value;
use std::collections::BTreeSet;
use std::io::Read;
use url::Url;

const BAD_URL: &str = "Use a short public HTTPS JSON URL with a DNS name, plain path and static query. Omit credentials, ports and private data.";
const UNAVAILABLE: &str = "The public JSON feed is unavailable or returned unsupported data.";
const DENIED: &str =
    "The public feed denied this request. Check the source before reopening the widget.";

pub(crate) fn validate_source(input: &str) -> Result<(), String> {
    if input.len() > 256
        || !input.is_ascii()
        || !input.starts_with("https://")
        || input.contains(['@', '%', '#', '\\'])
        || crate::settings::sensitive(input)
    {
        return Err(BAD_URL.into());
    }
    let url = Url::parse(input).map_err(|_| BAD_URL)?;
    let host = url.domain().ok_or(BAD_URL)?;
    let labels = host.split('.').collect::<Vec<_>>();
    if url.as_str() != input
        || url.port().is_some()
        || labels.len() < 2
        || matches!(
            labels.last(),
            Some(&("local" | "localhost" | "internal" | "onion" | "arpa"))
        )
        || labels.iter().any(|s| {
            s.is_empty()
                || s.len() > 63
                || s.starts_with('-')
                || s.ends_with('-')
                || s.starts_with("xn--")
                || !s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'-')
                || !public_part(s)
        })
        || url.path().contains("//")
        || !url
            .path()
            .split('/')
            .filter(|s| !s.is_empty())
            .all(public_part)
    {
        return Err(BAD_URL.into());
    }
    if let Some(query) = url.query() {
        let mut names = BTreeSet::new();
        for pair in query.split('&') {
            let (key, value) = pair.split_once('=').ok_or(BAD_URL)?;
            if !public_part(key)
                || value.is_empty()
                || !value.split(',').all(public_part)
                || !names.insert(key.to_ascii_lowercase())
                || names.len() > 16
            {
                return Err(BAD_URL.into());
            }
        }
    }
    Ok(())
}

fn public_part(part: &str) -> bool {
    let name = part.to_ascii_lowercase().replace(['_', '-', '.'], "");
    !name.is_empty()
        && part.len() <= 64
        && part
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'.' | b'_' | b'-'))
        && !part.split('.').any(|chunk| chunk.len() >= 32)
        && !matches!(
            name.as_str(),
            "key"
                | "sig"
                | "code"
                | "user"
                | "email"
                | "account"
                | "state"
                | "url"
                | "nonce"
                | "callback"
                | "redirect"
        )
        && ![
            "secret",
            "passwd",
            "password",
            "token",
            "auth",
            "apikey",
            "cookie",
            "credential",
            "session",
            "accesskey",
            "signature",
            "bearer",
            "privatekey",
        ]
        .iter()
        .any(|word| name.contains(word))
}

pub(super) fn fetch(
    endpoint: &str,
    cancelled: &dyn Fn() -> bool,
    dispatch: &Cell<Dispatch>,
) -> Refresh {
    if validate_source(endpoint).is_err() {
        return Err(Failure::stop(BAD_URL));
    }
    let request = library::mcp::widget_agent()
        .get(endpoint)
        .header("Accept", "application/json")
        .header("Accept-Encoding", "identity");
    if cancelled() {
        return Err(Failure::retry(UNAVAILABLE));
    }
    dispatch.set(Dispatch::Submitted);
    let response = request.call().map_err(|_| Failure::retry(UNAVAILABLE))?;
    decode(response)
}

fn decode(mut response: ureq::http::Response<ureq::Body>) -> Refresh {
    let error = Failure::retry(UNAVAILABLE);
    match response.status().as_u16() {
        200 => {}
        429 | 503 => {
            let seconds = response
                .headers()
                .get("retry-after")
                .and_then(|s| s.to_str().ok())
                .and_then(|s| s.parse::<u64>().ok())
                .unwrap_or(300)
                .min(86_400);
            return Err(Failure {
                after: seconds,
                ..error
            });
        }
        300..=499 => return Err(Failure::stop(DENIED)),
        _ => return Err(error),
    }
    if !response
        .headers()
        .get("content-type")
        .and_then(|v| v.to_str().ok())
        .and_then(|v| v.split(';').next())
        .is_some_and(|v| v.trim().eq_ignore_ascii_case("application/json"))
    {
        return Err(error);
    }
    let mut bytes = Vec::new();
    response
        .body_mut()
        .as_reader()
        .take(MAX_JSON as u64 + 1)
        .read_to_end(&mut bytes)
        .map_err(|_| error)?;
    if bytes.len() > MAX_JSON {
        return Err(error);
    }
    let body: Value = serde_json::from_slice(&bytes).map_err(|_| error)?;
    if (body.is_object() || body.is_array())
        && bounded(&body, 0, &mut 8192)
        && !library::skills::sensitive_arguments(&body)
    {
        Ok((body, 300))
    } else {
        Err(error)
    }
}

fn bounded(value: &Value, depth: usize, nodes: &mut usize) -> bool {
    if depth > 16 || *nodes == 0 {
        return false;
    }
    *nodes -= 1;
    match value {
        Value::Object(map) => map.values().all(|v| bounded(v, depth + 1, nodes)),
        Value::Array(array) => array.iter().all(|v| bounded(v, depth + 1, nodes)),
        _ => true,
    }
}

#[cfg(test)]
mod tests;
