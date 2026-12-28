//! Only a correlated tools/call result gets the larger wire budget. Project
//! complete, bounded fields for the agent and keep image bytes off that path.
use super::{
    Budget, FRAME, INVALID, LIMIT, TICK, TOO_LARGE, catalog, checked, checked_limit, response,
    secret_parts,
};
use crate::media::ImagePayload;
use crate::providers::ToolActivity;
use serde::{
    Deserialize, Deserializer,
    de::{Error as _, SeqAccess, Visitor},
};
use serde_json::{Value, json, value::RawValue};
use std::sync::atomic::{AtomicUsize, Ordering};

// The 32 MiB image batch needs about 43 MiB in base64. Reserve a bounded
// amount across simultaneous jobs before disclosing arguments to the server.
pub(super) const CALL_FRAME: usize = 48 * 1024 * 1024;
const IN_FLIGHT: usize = 192 * 1024 * 1024;
static RESERVED: AtomicUsize = AtomicUsize::new(0);

struct Reservation;

impl Reservation {
    fn acquire(budget: &Budget) -> Result<Self, String> {
        loop {
            budget.check()?;
            if RESERVED
                .try_update(Ordering::Relaxed, Ordering::Relaxed, |used| {
                    (used + CALL_FRAME <= IN_FLIGHT).then_some(used + CALL_FRAME)
                })
                .is_ok()
            {
                return Ok(Self);
            }
            std::thread::sleep(TICK);
        }
    }
}

impl Drop for Reservation {
    fn drop(&mut self) {
        RESERVED.fetch_sub(CALL_FRAME, Ordering::Relaxed);
    }
}

pub(crate) struct Output {
    pub(crate) value: Value,
    pub(crate) images: Vec<ImagePayload>,
    pub(crate) omitted: bool,
}

impl std::fmt::Debug for Output {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("Library output (redacted)")
    }
}

impl From<Value> for Output {
    fn from(value: Value) -> Self {
        Self {
            value,
            images: vec![],
            omitted: false,
        }
    }
}

impl Output {
    pub(super) fn decode(bytes: &[u8], id: u64, frame: usize) -> Result<Self, String> {
        if bytes.len() > frame {
            return Err(TOO_LARGE.into());
        }
        if frame != CALL_FRAME || bytes.len() <= FRAME {
            return catalog::decode(bytes).map(Self::from);
        }
        large_call(bytes, id)
    }

    pub(super) fn response(mut self, id: u64) -> Result<Option<Self>, String> {
        let Some(value) = response(self.value, id)? else {
            return Ok(None);
        };
        self.value = value;
        Ok(Some(self))
    }

    pub(super) fn checked(mut self, secrets: &[&String], limit: usize) -> Result<Self, String> {
        self.value = checked_limit(self.value, secrets, limit)?;
        Ok(self)
    }

    pub(crate) fn warn(&mut self) {
        self.omitted = true;
        self.value["warning"] = json!(
            "Some tool content could not be displayed. Do not repeat the call just to retrieve it."
        );
    }
}

// Borrow the two potentially large data fields. In particular an arbitrarily
// dense dataset must not become millions of heap-allocated JSON nodes. Parse
// the complete UTF-8 envelope and require the exact request ID before accepting
// even a display-only warning as a completion. No oversized control requests.
#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Envelope<'a> {
    jsonrpc: String,
    id: u64,
    #[serde(borrow)]
    result: Call<'a>,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct Call<'a> {
    #[serde(borrow)]
    content: &'a RawValue,
    #[serde(borrow, default, deserialize_with = "present")]
    structured_content: Option<&'a RawValue>,
    #[serde(default)]
    is_error: bool,
    #[serde(default, rename = "error")]
    _no_error: (),
}

// A present null is invalid for structuredContent, unlike an absent field.
fn present<'de, D: serde::Deserializer<'de>>(d: D) -> Result<Option<&'de RawValue>, D::Error> {
    <&RawValue>::deserialize(d).map(Some)
}

// A dense metadata object in one block must not hide an unrelated image.
// The RawValue already validated the complete array. Retry only the local
// projection and charge every retained block to the original aggregate cap.
struct FittingBlocks;

impl<'de> Visitor<'de> for FittingBlocks {
    type Value = Value;

    fn expecting(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.write_str("an array of MCP content blocks")
    }

    fn visit_seq<A: SeqAccess<'de>>(self, mut seq: A) -> Result<Value, A::Error> {
        let mut left = catalog::MAX_NODES;
        let mut blocks = Vec::new();
        while let Some(block) = seq.next_element::<&RawValue>()? {
            let raw = block.get();
            if !raw.starts_with('{') {
                return Err(A::Error::custom(INVALID));
            }
            // Count the opening array bracket or separating comma too.
            let Some(remaining) = left
                .checked_sub(1)
                .and_then(|n| catalog::remaining_nodes(raw.as_bytes(), n))
            else {
                continue;
            };
            left = remaining;
            blocks.push(serde_json::from_str(raw).map_err(A::Error::custom)?);
        }
        Ok(Value::Array(blocks))
    }
}

fn large_call(bytes: &[u8], id: u64) -> Result<Output, String> {
    let raw = std::str::from_utf8(bytes).map_err(|_| INVALID)?;
    let rpc: Envelope = serde_json::from_str(raw).map_err(|_| INVALID)?;
    let result = rpc.result;
    if rpc.jsonrpc != "2.0" || rpc.id != id || !result.content.get().starts_with('[') {
        return Err(INVALID.into());
    }
    let mut packet =
        Output::from(json!({"jsonrpc":"2.0","id":id,"result":{"isError":result.is_error}}));
    let body = &mut packet.value["result"];
    body["content"] = match catalog::decode(result.content.get().as_bytes()) {
        Ok(blocks) => blocks,
        Err(e) if e == TOO_LARGE => {
            packet.omitted = true;
            serde_json::Deserializer::from_str(result.content.get())
                .deserialize_seq(FittingBlocks)
                .map_err(|_| INVALID)?
        }
        Err(e) => return Err(e),
    };
    if let Some(structured) = result.structured_content {
        if !structured.get().starts_with('{') {
            return Err(INVALID.into());
        }
        if structured.get().len() > LIMIT {
            packet.omitted = true;
        } else {
            body["structuredContent"] = catalog::decode(structured.get().as_bytes())?;
        }
    }
    Ok(packet)
}

pub(super) fn invoke(
    session: &mut dyn super::Transport,
    msg: Value,
    budget: &Budget,
    secrets: &[&String],
    revalidate: &dyn Fn() -> Result<(), String>,
) -> Result<Output, String> {
    let _slot = Reservation::acquire(budget)?;
    // Admission can wait behind another job. A stale grant must not send
    // arguments even after a successful listing and schema check.
    revalidate()?;
    budget.check()?;
    session
        .exchange(msg, budget)
        .and_then(|result| {
            budget.check()?;
            let mut private = secrets.to_vec();
            private.extend(session.private_values());
            private.sort_unstable();
            private.dedup();
            let output = tool_result(result, &private, budget)?;
            // A private original outlives this call. Confirm its source is
            // still approved after a potentially slow service response.
            if !output.images.is_empty() {
                revalidate()?;
            }
            budget.check()?;
            Ok(output)
        })
        .map_err(|e| format!("{e} The call may have run. Check the service before retrying."))
}

pub(super) fn tool_result(
    mut result: Output,
    secrets: &[&String],
    budget: &Budget,
) -> Result<Output, String> {
    if !secrets.is_empty() {
        result = result.checked(secrets, CALL_FRAME)?;
    }
    let value = &mut result.value;
    if !value["error"].is_null() {
        return Err(INVALID.into());
    }
    let is_error = value
        .get("isError")
        .map_or(Some(false), Value::as_bool)
        .ok_or(INVALID)?;
    let (images, skipped) = ToolActivity::mcp_images(value);
    for image in &images {
        for secret in secrets.iter().flat_map(|s| secret_parts(s)) {
            budget.check()?;
            if image.contains(secret.as_bytes()) {
                return Err(super::WITHHELD.into());
            }
        }
    }
    // Reserve space for host-authenticated image handles, guidance and a
    // warning. Never clip a string, JSON document, or binary protocol field.
    let mut left = LIMIT - 512 - images.len() * 192;
    let mut text = Vec::new();
    let mut omitted = result.omitted || skipped;
    let content = value["content"].as_array_mut().ok_or(INVALID)?;
    for mut block in content.drain(..) {
        match block["type"].as_str() {
            Some("text") => {
                let bytes = block["text"].as_str().ok_or(INVALID)?.len();
                if bytes > left {
                    omitted = true;
                    continue;
                }
                let mut clean = json!({"type":"text"});
                clean["text"] = block["text"].take();
                let len = clean.to_string().len() + 1;
                if len <= left {
                    left -= len;
                    text.push(clean);
                } else {
                    omitted = true;
                }
            }
            Some("image") if !is_error => {}
            Some("resource")
                if !is_error
                    && block["resource"]["mimeType"]
                        .as_str()
                        .is_some_and(|s| s.starts_with("image/")) => {}
            Some(_) => omitted = true,
            None => return Err(INVALID.into()),
        }
    }
    let mut output = Output::from(json!({"isError":is_error}));
    output.value["content"] = Value::Array(text);
    if let Some(structured) = value.get_mut("structuredContent") {
        if !structured.is_object() {
            return Err(INVALID.into());
        }
        if structured.to_string().len() <= left {
            output.value["structuredContent"] = structured.take();
        } else {
            omitted = true;
        }
    }
    output.images = images;
    if omitted {
        output.warn();
    }
    output.value = checked(output.value, secrets)?;
    Ok(output)
}
