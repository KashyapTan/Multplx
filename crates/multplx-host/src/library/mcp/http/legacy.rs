//! The 2024-11-05 transport uses one GET for inbound messages, including
//! a server-selected destination for outbound POSTs. Both live for one
//! authorized operation, without redirects, retries or resumption.
use super::{
    CALL_FRAME, FRAME, INVALID, LIMIT, Output, Session, TOO_LARGE, UNAVAILABLE, event,
    transport_error, validate_url,
};
use serde_json::Value;
use std::io::BufReader;
use url::Url;

pub(super) struct Stream {
    reader: BufReader<ureq::BodyReader<'static>>,
    pub(super) endpoint: Url,
    pub(super) secrets: Vec<String>,
}

impl Session<'_> {
    pub(super) fn open_stream(&mut self) -> Result<(), String> {
        let mut req = self
            .agent
            .get(self.request_url.as_str())
            .header("accept", "text/event-stream");
        for (name, value) in &self.headers {
            req = req.header(name, value);
        }
        let reply = req.call().map_err(transport_error)?;
        self.check_access(&reply)?;
        if reply.status().as_u16() != 200 {
            return Err(UNAVAILABLE.into());
        }
        if !reply
            .headers()
            .get("content-type")
            .and_then(|v| v.to_str().ok())
            .and_then(|s| s.split(';').next())
            .is_some_and(|mime| mime.trim().eq_ignore_ascii_case("text/event-stream"))
        {
            return Err(INVALID.into());
        }
        let mut reader = BufReader::new(reply.into_body().into_reader());
        let mut left = 8192;
        let (kind, data) = event(&mut reader, &mut left)?;
        if kind != "endpoint" {
            return Err(INVALID.into());
        }
        let (endpoint, secrets) = destination(self.url, &data)?;
        self.stream = Some(Box::new(Stream {
            reader,
            endpoint,
            secrets,
        }));
        Ok(())
    }
}

// The ephemeral session query is never saved or displayed. Validate the
// route before URL normalization can erase a traversal segment.
fn destination(base: &str, data: &str) -> Result<(Url, Vec<String>), String> {
    let path = data.split('?').next().ok_or(INVALID)?;
    if !(1..=2048).contains(&data.len())
        || !data.bytes().all(|b| b.is_ascii_graphic())
        || data.contains(['#', '\\'])
        || path.contains(['@', '%'])
        || path.split('/').any(|p| matches!(p, "." | ".."))
    {
        return Err(INVALID.into());
    }
    let reviewed = base.parse::<ureq::http::Uri>().map_err(|_| INVALID)?;
    let base = Url::parse(base).map_err(|_| INVALID)?;
    let url = base.join(data).map_err(|_| INVALID)?;
    // URL parsing can normalize unusual numeric DNS names into a different
    // HTTP authority. Require the actual outbound host to match as well.
    if url.as_str().len() > 2048
        || url.origin() != base.origin()
        || !reviewed
            .host()
            .ok_or(INVALID)?
            .eq_ignore_ascii_case(url.host_str().ok_or(INVALID)?)
    {
        return Err(INVALID.into());
    }
    validate_url(&url[..url::Position::AfterPath]).map_err(|_| INVALID)?;
    let mut secrets = vec![];
    for (index, (part, (_, decoded))) in url
        .query()
        .unwrap_or_default()
        .split('&')
        .filter(|s| !s.is_empty())
        .zip(url.query_pairs())
        .enumerate()
    {
        if index >= 32 {
            return Err(INVALID.into());
        }
        let raw = part.split_once('=').map_or(part, |(_, v)| v);
        if !raw.is_empty() {
            secrets.push(raw.to_owned());
        }
        if !decoded.is_empty() && decoded != raw {
            secrets.push(decoded.into_owned());
        }
    }
    Ok((url, secrets))
}

impl Stream {
    pub(super) fn contains_secret(&self, text: &str) -> bool {
        self.secrets.iter().any(|s| text.contains(s))
    }

    pub(super) fn receive(&mut self, id: Option<u64>, frame: usize) -> Result<Output, String> {
        let Some(id) = id else {
            return Ok(Value::Null.into());
        };
        let mut left = frame;
        loop {
            let (kind, data) = event(&mut self.reader, &mut left)?;
            if !matches!(kind.as_str(), "" | "message") {
                return Err(INVALID.into());
            }
            if let Some(result) = Output::decode(data.as_bytes(), id, frame)?.response(id)? {
                if frame == CALL_FRAME {
                    // The call projection checks the session values against
                    // both the response and the decoded image originals.
                    return Ok(result);
                }
                return result.checked(
                    &self.secrets.iter().collect::<Vec<_>>(),
                    if frame == FRAME { LIMIT } else { frame },
                );
            }
            if frame == CALL_FRAME && frame - left > FRAME {
                return Err(TOO_LARGE.into());
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn post_target_preserves_origin_and_keeps_session_values_private() {
        let base = "https://service.example/team/events";
        for target in [
            "http://service.example/messages",
            "https://other.example/messages",
            "//service.example:81/messages",
            "https://user:pass@service.example/messages",
            "/path/../messages",
            "/%2e%2e/messages",
            "/%2F/messages",
            "//127.0.0.1/",
            "/messages#fragment",
            "/messages\r\nHeader:value",
            "/messages\\path",
            "/messages/secret",
            "",
        ] {
            assert!(destination(base, target).is_err(), "{target}");
        }
        let (target, secrets) = destination(base, "messages?session_id=hello%2Fworld").unwrap();
        assert_eq!(
            target.as_str(),
            "https://service.example/team/messages?session_id=hello%2Fworld"
        );
        assert_eq!(secrets, ["hello%2Fworld", "hello/world"]);
        assert!(destination(base, "https://service.example:443/other/messages").is_ok());
        assert!(destination("https://1.2.3/events", "/messages").is_err());
        assert!(destination(base, &format!("/messages?{}", "x=1&".repeat(33))).is_err());
        assert!(destination("http://[::1]:8080/events", "/messages").is_ok());
    }
}
