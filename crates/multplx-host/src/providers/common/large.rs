//! Inbound projection for oversized results. Preserve the native structure
//! so only the ordinary adapter can validate identity, policy and settlement.
//! No partial frame can issue an event or answer a provider request.
use super::{Error, projection::Rows};
use crate::protocol::MAX_FRAME_BYTES;
use serde::{Deserialize, Deserializer, de};
use serde_json::{Map, Value, value::RawValue};

mod display;
use display::Display;

// A result can contain several images plus copies in provider metadata.
// This is a transport ceiling, independent of the IPC and image limits.
pub(crate) const LIMIT: usize = 96 * 1024 * 1024;

type Result<T> = std::result::Result<T, Error>;

fn parse<'a, T: Deserialize<'a>>(raw: &'a RawValue) -> Result<T> {
    serde_json::from_str(raw.get()).map_err(|_| Error::Oversize)
}

// Borrow unknown fields until their size is accounted for. Reject duplicate
// keys along every edited path. Only the projected envelope is decoded.
#[derive(Default)]
struct Fields<'a> {
    raw: Vec<(&'a str, &'a RawValue)>,
    edits: Map<String, Value>,
}

impl<'de> Deserialize<'de> for Fields<'de> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Object;
        impl<'de> de::Visitor<'de> for Object {
            type Value = Fields<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a bounded protocol object")
            }
            fn visit_map<A: de::MapAccess<'de>>(
                self,
                mut map: A,
            ) -> std::result::Result<Self::Value, A::Error> {
                let mut fields = Fields::default();
                while let Some((name, raw)) = map.next_entry::<&str, &RawValue>()? {
                    if fields.raw.len() == 128 || name.len() > 256 || fields.get(name).is_some() {
                        return Err(de::Error::custom("unexpected protocol field"));
                    }
                    fields.raw.push((name, raw));
                }
                Ok(fields)
            }
        }
        d.deserialize_map(Object)
    }
}

impl<'a> Fields<'a> {
    fn root(bytes: &'a [u8]) -> Result<Self> {
        if bytes.len() > LIMIT {
            return Err(Error::Oversize);
        }
        serde_json::from_slice(bytes).map_err(|_| Error::Oversize)
    }

    fn get(&self, name: &str) -> Option<&'a RawValue> {
        self.raw.iter().find(|(k, _)| *k == name).map(|(_, v)| *v)
    }

    fn required<T: Deserialize<'a>>(&self, name: &str) -> Result<T> {
        parse(self.get(name).ok_or(Error::Oversize)?)
    }

    fn set(&mut self, name: &str, value: Value) {
        self.edits.insert(name.into(), value);
    }

    fn payload(&mut self, budget: &mut Budget, name: &str, kind: Display) -> Result<()> {
        if let Some(raw) = self.get(name) {
            budget.removed += raw.get().len();
            let value = if budget.purpose != Purpose::Live {
                Value::Null
            } else {
                budget.display.project(raw, kind)?
            };
            self.set(name, value);
        }
        Ok(())
    }

    fn finish(mut self, budget: &mut Budget) -> Result<Value> {
        let mut fields = Map::new();
        for (name, raw) in self.raw {
            let value = if let Some(value) = self.edits.remove(name) {
                value
            } else {
                budget.metadata += raw.get().len();
                if budget.metadata > MAX_FRAME_BYTES {
                    return Err(budget.overflow());
                }
                parse(raw)?
            };
            fields.insert(name.into(), value);
        }
        Ok(Value::Object(fields))
    }
}

#[derive(Default, PartialEq)]
enum Purpose {
    #[default]
    Live,
    Echo,
    Replay,
}

#[derive(Default)]
struct Budget {
    metadata: usize,
    removed: usize,
    purpose: Purpose,
    display: display::Budget,
}

impl Budget {
    // Only a read of the matching saved session can offer replacement.
    // A repeated live turn completion must keep its usual failure semantics.
    fn overflow(&self) -> Error {
        if self.purpose == Purpose::Replay {
            Error::ResumeOversize
        } else {
            Error::Oversize
        }
    }

    fn finish(mut self, frame: Fields<'_>, len: usize) -> Result<Value> {
        // Padding, unrelated metadata and controls still face the IPC limit.
        if self.removed == 0 || len.saturating_sub(self.removed) > MAX_FRAME_BYTES {
            return Err(self.overflow());
        }
        frame.finish(&mut self)
    }
}

pub(crate) fn claude(bytes: &[u8]) -> Result<Value> {
    let mut root = Fields::root(bytes)?;
    let mut budget = Budget::default();
    let kind: &str = root.required("type")?;
    if !matches!(kind, "user" | "assistant")
        || ["request_id", "request", "response", "id", "method"]
            .iter()
            .any(|k| root.get(k).is_some())
    {
        return Err(Error::Oversize);
    }
    let mut message: Fields = root.required("message")?;
    let parts: Rows<128> = message.required("content")?;
    let mut blocks = Vec::new();
    let mut result = false;
    for raw in parts.0 {
        let mut block: Fields = parse(raw)?;
        match (kind, block.required::<&str>("type")?) {
            ("user", "tool_result") => {
                result = true;
                block.payload(&mut budget, "content", Display::Content)?;
            }
            ("assistant", "image") => {
                block.payload(&mut budget, "source", Display::Content)?;
            }
            _ => {}
        }
        blocks.push(block.finish(&mut budget)?);
    }
    if result {
        // The SDK can include a duplicate, provider-specific representation.
        root.payload(&mut budget, "tool_use_result", Display::Omit)?;
    }
    message.set("content", Value::Array(blocks));
    root.set("message", message.finish(&mut budget)?);
    budget.finish(root, bytes.len())
}

fn notification(root: &Fields<'_>) -> Result<()> {
    if ["id", "error", "result"]
        .iter()
        .any(|k| root.get(k).is_some())
        || root
            .get("jsonrpc")
            .is_some_and(|raw| raw.get() != r#""2.0""#)
    {
        return Err(Error::Oversize);
    }
    Ok(())
}

pub(crate) fn cursor(bytes: &[u8], replay: Option<&str>) -> Result<Value> {
    let mut root = Fields::root(bytes)?;
    notification(&root)?;
    if root.required::<&str>("method")? != "session/update"
        || root.required::<&str>("jsonrpc")? != "2.0"
    {
        return Err(Error::Oversize);
    }
    let mut budget = Budget::default();
    let mut params: Fields = root.required("params")?;
    let mut update: Fields = params.required("update")?;
    if let Some(session) = replay {
        if params.required::<&str>("sessionId")? != session {
            return Err(Error::Stale);
        }
        budget.purpose = Purpose::Replay;
    }
    match update.required::<&str>("sessionUpdate")? {
        "tool_call" | "tool_call_update" => {
            update.payload(&mut budget, "content", Display::Content)?;
            update.payload(&mut budget, "rawOutput", Display::Result)?;
        }
        "agent_message_chunk" | "user_message_chunk" | "agent_thought_chunk"
            if budget.purpose == Purpose::Replay =>
        {
            update.payload(&mut budget, "content", Display::Omit)?;
        }
        "agent_message_chunk" => {
            let block: Fields = update.required("content")?;
            if !matches!(
                block.required::<&str>("type")?,
                "image" | "resource" | "resource_link"
            ) {
                return Err(Error::Oversize);
            }
            update.payload(&mut budget, "content", Display::Content)?;
        }
        _ => return Err(Error::Oversize),
    }
    params.set("update", update.finish(&mut budget)?);
    root.set("params", params.finish(&mut budget)?);
    budget.finish(root, bytes.len())
}

fn codex_item(budget: &mut Budget, raw: &RawValue) -> Result<Value> {
    let mut item: Fields = parse(raw)?;
    match item.required::<&str>("type")? {
        "mcpToolCall" => {
            item.payload(budget, "result", Display::Result)?;
            item.payload(budget, "error", Display::Error)?;
        }
        "imageGeneration" => item.payload(budget, "result", Display::Image)?,
        "dynamicToolCall" => item.payload(budget, "contentItems", Display::Content)?,
        "userMessage" if budget.purpose != Purpose::Live => {
            let parts: Rows<128> = item.required("content")?;
            let mut content = Vec::new();
            for part in parts.0 {
                let mut input: Fields = parse(part)?;
                if input.required::<&str>("type")? == "image" {
                    input.payload(budget, "url", Display::Omit)?;
                }
                content.push(input.finish(budget)?);
            }
            item.set("content", Value::Array(content));
        }
        "functionCallOutput" => item.payload(budget, "output", Display::Omit)?,
        "commandExecution" => item.payload(budget, "aggregatedOutput", Display::Omit)?,
        _ => {}
    }
    item.finish(budget)
}

fn codex_turn(budget: &mut Budget, mut turn: Fields<'_>) -> Result<Value> {
    let items: Rows<4096> = turn.required("items")?;
    let projected = items
        .0
        .into_iter()
        .map(|item| codex_item(budget, item))
        .collect::<Result<_>>()?;
    turn.set("items", Value::Array(projected));
    turn.finish(budget)
}

pub(crate) fn codex(bytes: &[u8]) -> Result<Value> {
    let mut root = Fields::root(bytes)?;
    notification(&root)?;
    let mut budget = Budget::default();
    let mut params: Fields = root.required("params")?;
    match root.required::<&str>("method")? {
        "item/completed" => {
            let item = params.get("item").ok_or(Error::Oversize)?;
            params.set("item", codex_item(&mut budget, item)?);
        }
        "turn/completed" => {
            // These repeat already settled items, never deliver them twice.
            budget.purpose = Purpose::Echo;
            params.set("turn", codex_turn(&mut budget, params.required("turn")?)?);
        }
        "rawResponseItem/completed" => {
            // Optional echo of a raw Responses item. It cannot settle tools.
            let mut item: Fields = params.required("item")?;
            match item.required::<&str>("type")? {
                "function_call_output" | "custom_tool_call_output" => {
                    item.payload(&mut budget, "output", Display::Omit)?
                }
                "image_generation_call" => item.payload(&mut budget, "result", Display::Omit)?,
                _ => return Err(Error::Oversize),
            }
            params.set("item", item.finish(&mut budget)?);
        }
        "item/commandExecution/outputDelta" | "item/fileChange/outputDelta" => {
            params.payload(&mut budget, "delta", Display::Omit)?;
        }
        "item/mcpToolCall/progress" => params.payload(&mut budget, "message", Display::Omit)?,
        "turn/diff/updated" => params.payload(&mut budget, "diff", Display::Omit)?,
        _ => return Err(Error::Oversize),
    }
    root.set("params", params.finish(&mut budget)?);
    budget.finish(root, bytes.len())
}

// The caller checks the outstanding RPC ID and binds the original data to
// the before/after resume digest. Never emit display images from replay.
pub(crate) fn history(bytes: &[u8], expected: u64) -> Result<(Value, &str)> {
    let mut root = Fields::root(bytes)?;
    if root.required::<u64>("id")? != expected
        || ["method", "params", "error"]
            .iter()
            .any(|k| root.get(k).is_some())
        || root
            .get("jsonrpc")
            .is_some_and(|raw| raw.get() != r#""2.0""#)
    {
        return Err(Error::Oversize);
    }
    let mut budget = Budget {
        purpose: Purpose::Replay,
        ..Budget::default()
    };
    let mut result: Fields = root.required("result")?;
    let data = result.get("data").ok_or(Error::Oversize)?;
    let turns: Rows<8> = parse(data)?;
    let projected = turns
        .0
        .into_iter()
        .map(|turn| codex_turn(&mut budget, parse(turn)?))
        .collect::<Result<_>>()
        .map_err(|_| Error::ResumeOversize)?;
    result.set("data", Value::Array(projected));
    root.set("result", result.finish(&mut budget)?);
    let frame = budget.finish(root, bytes.len())?;
    Ok((frame, data.get()))
}

#[cfg(test)]
mod tests;
