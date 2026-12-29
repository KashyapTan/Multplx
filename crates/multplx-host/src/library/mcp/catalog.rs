//! The provider cursor is private to one MCP connection. A bridge cursor
//! binds a position to the same ordered catalog and name filter, even for
//! stateless servers. Re-read to reject duplicates and stale continuations
//! without retaining credentials, descriptions or schemas between requests.
use super::{
    Budget, CHANGED, FRAME, INVALID, LIMIT, Request, Server, TOO_LARGE, Transport, allowed,
    checked, schema, valid_name,
};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::collections::BTreeSet;

const WIRE_PAGE: usize = 8 * 1024 * 1024;
const SCAN_BYTES: usize = 64 * 1024 * 1024;
const SCAN_TOOLS: usize = 16_384;
const SCAN_PAGES: u64 = 2048;
const PAGE_ROWS: usize = 256;
const PAGE_BYTES: usize = LIMIT - 512; // Leave room for counts and both digests.

pub(super) fn frame(request: &Value) -> usize {
    if request["method"] == "tools/list" {
        WIRE_PAGE
    } else if request["method"] == "tools/call" && request["id"].is_u64() {
        super::output::CALL_FRAME
    } else {
        FRAME
    }
}

// Large schema descriptions and media need wire space. Bound structural
// expansion before building a Value tree from untrusted arrays and maps.
pub(super) const MAX_NODES: usize = 256 * 1024;

pub(super) fn remaining_nodes(bytes: &[u8], mut left: usize) -> Option<usize> {
    let mut quoted = false;
    let mut escaped = false;
    for &b in bytes {
        if escaped {
            escaped = false;
        } else if b == b'"' {
            quoted = !quoted;
        } else if quoted {
            escaped = b == b'\\';
        } else if matches!(b, b':' | b',' | b'[' | b'{') {
            left = left.checked_sub(1)?;
        }
    }
    Some(left)
}

pub(super) fn decode(bytes: &[u8]) -> Result<Value, String> {
    if bytes.len() > FRAME && remaining_nodes(bytes, MAX_NODES).is_none() {
        return Err(TOO_LARGE.into());
    }
    serde_json::from_slice(bytes).map_err(|_| INVALID.into())
}

#[derive(Default)]
struct Page {
    tools: Vec<Value>,
    unavailable: Vec<Value>,
    matched: usize,
    bytes: usize,
    full: bool,
}

impl Page {
    fn push(&mut self, tool: &Value, name: &str, digest: String) {
        let input = &tool["inputSchema"];
        let reason = if tool["execution"]["taskSupport"] == "required" {
            Some("Requires asynchronous MCP tasks.")
        } else if !schema::supported(input) {
            Some("Unsupported input schema.")
        } else {
            None
        };
        let mut row = match reason {
            Some(reason) => json!({"name":name, "reason":reason}),
            None => {
                json!({"name":name,"description":tool["description"].as_str().unwrap_or_default(),
                "inputSchema":input,"schema_digest":digest})
            }
        };
        let mut size = row.to_string().len() + 1;
        if size > PAGE_BYTES {
            row = json!({"name":name,"reason":"Tool definition exceeds the supported size."});
            size = row.to_string().len() + 1;
        }
        if self.bytes + size > PAGE_BYTES || self.tools.len() + self.unavailable.len() >= PAGE_ROWS
        {
            self.full = true;
            return;
        }
        self.bytes += size;
        if row.get("reason").is_some() {
            self.unavailable.push(row);
        } else {
            self.tools.push(row);
        }
    }

    fn finish(
        self,
        query: &str,
        cursor: Option<&str>,
        start: usize,
        catalog: String,
    ) -> Result<Value, String> {
        let token = |offset| {
            let hash = Sha256::digest(format!("{catalog}:{offset}:{query}"));
            format!("{offset}.{hash:x}")
        };
        if let Some(cursor) = cursor
            && (start >= self.matched || cursor != token(start))
        {
            return Err(CHANGED.into());
        }
        let end = start + self.tools.len() + self.unavailable.len();
        Ok(json!({
            "tools":self.tools,"unavailable":self.unavailable,
            "catalog_digest":catalog,"total":self.matched,
            "next_cursor":self.full.then(||token(end)),
            "status":if self.full { "partial" } else { "complete" }
        }))
    }
}

pub(super) fn read(
    session: &mut dyn Transport,
    server: &Server,
    request: Request<'_>,
    budget: &Budget,
    secrets: &[&String],
) -> Result<(Value, u64), String> {
    let (query, cursor) = match request {
        Request::List { query, cursor } => (query.unwrap_or_default().to_ascii_lowercase(), cursor),
        Request::Call(..) | Request::ReadOnlyList(..) => (String::new(), None),
    };
    let start = match cursor {
        None => 0,
        Some(token) => token
            .split_once('.')
            .and_then(|(n, _)| n.parse::<usize>().ok())
            .filter(|n| (1..SCAN_TOOLS).contains(n))
            .ok_or(CHANGED)?,
    };
    let mut params = json!({});
    let mut names = BTreeSet::new();
    let mut cursors = BTreeSet::new();
    let mut bytes = SCAN_BYTES;
    let mut catalog = Sha256::new();
    let mut view = Page::default();
    for id in 2..2 + SCAN_PAGES {
        budget.check()?;
        let mut page = session
            .exchange(
                json!({"jsonrpc":"2.0","id":id,"method":"tools/list","params":params}),
                budget,
            )?
            .value;
        bytes = bytes.checked_sub(page.to_string().len()).ok_or(TOO_LARGE)?;
        for mut tool in page["tools"].as_array_mut().ok_or(INVALID)?.drain(..) {
            if names.len() >= SCAN_TOOLS {
                return Err(TOO_LARGE.into());
            }
            if names.len().is_multiple_of(64) {
                budget.check()?;
            }
            let name = tool["name"]
                .as_str()
                .filter(|s| valid_name(s))
                .ok_or(INVALID)?
                .to_owned();
            if !names.insert(name.clone()) {
                return Err("The MCP server returned duplicate tool names.".into());
            }
            if !allowed(server, &name) {
                continue;
            }
            // Calls need only one definition, but must still check every
            // page for a duplicate name before disclosing any arguments.
            if let Request::Call(target, ..) | Request::ReadOnlyList(target) = request
                && target != name
            {
                continue;
            }
            // The annotation can narrow an existing grant, never confer
            // one. The digest below binds the second listing to these hints.
            if matches!(request, Request::ReadOnlyList(_))
                && (tool["annotations"]["readOnlyHint"] != true
                    || crate::providers::policy::McpPolicy::reports_write(&tool))
            {
                return Err(CHANGED.into());
            }
            tool.sort_all_objects();
            let digest = Sha256::digest(tool.to_string());
            catalog.update(digest);
            if !query.is_empty() && !name.to_ascii_lowercase().contains(&query) {
                continue;
            }
            view.matched += 1;
            if view.matched > start && !view.full {
                view.push(&tool, &name, format!("{digest:x}"));
            }
        }
        if page["nextCursor"].is_null() {
            budget.check()?;
            let view = view.finish(&query, cursor, start, format!("{:x}", catalog.finalize()))?;
            return Ok((checked(view, secrets)?, id + 1));
        }
        let next = page["nextCursor"].as_str().ok_or(INVALID)?;
        if next.len() > 4096 || next.is_empty() || !cursors.insert(next.to_owned()) {
            return Err(TOO_LARGE.into());
        }
        params = json!({"cursor":next});
    }
    Err(TOO_LARGE.into())
}
