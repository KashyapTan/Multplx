//! Only carry typed display fields to the adapter's normal media decoder.
//! Datasets, tool logs and secondary SDK copies stay with the provider.
use super::{Fields, Map, RawValue, Result, Value, parse};
use crate::media::{MAX_BATCH_BYTES, MAX_IMAGE_BYTES, MAX_IMAGES};
use serde::{Deserialize, Deserializer, de};

// Include JSON quotes, Base64 padding and a short data URI header.
const HEADER: usize = 128;
const ONE: usize = MAX_IMAGE_BYTES.div_ceil(3) * 4 + HEADER;
const ALL: usize = MAX_BATCH_BYTES.div_ceil(3) * 4 + MAX_IMAGES * HEADER;

pub(super) enum Display {
    Result,
    Error,
    Content,
    Image,
    Omit,
}

#[derive(Default)]
pub(super) struct Budget {
    encoded: usize,
    blocks: usize,
    labels: usize,
}

impl Budget {
    pub(super) fn project(&mut self, raw: &RawValue, kind: Display) -> Result<Value> {
        match kind {
            Display::Omit => Ok(Value::Null),
            Display::Error => Ok(non_null_error(raw)),
            Display::Image => Ok(self.binary(raw)),
            Display::Content => Ok(self.update(raw)),
            Display::Result if raw.get().starts_with('{') => {
                // Keep the exact refusal and failure signals consumed by the
                // adapters, even on sparse ACP updates. Do not retain logs.
                let fields: Outcome = parse(raw)?;
                let mut result = if matches!(
                    fields.kind.and_then(|v| parse::<&str>(v).ok()),
                    Some("image" | "resource" | "resource_link")
                ) && let Value::Object(fields) = self.content(raw, 0)
                {
                    fields
                } else {
                    Map::new()
                };
                if let Some(error) = fields.error {
                    result.insert("error".into(), non_null_error(error));
                }
                for (key, raw) in [
                    ("isError", fields.failed),
                    ("rejected", fields.rejected),
                    ("permissionDenied", fields.denied),
                    ("exitCode", fields.exit_code),
                ] {
                    if let Some(marker) = raw {
                        let value = if marker.get().len() <= 64 {
                            parse(marker)?
                        } else {
                            Value::Null // present and not a valid success marker
                        };
                        result.insert(key.into(), value);
                    }
                }
                if let Some(content) = fields.content
                    && !result.contains_key("content")
                {
                    result.insert("content".into(), self.content(content, 0));
                }
                Ok(Value::Object(result))
            }
            Display::Result if raw.get() != "null" && !raw.get().starts_with('[') => {
                // ACP null means "keep the previous output". A discarded
                // scalar must instead clear previous pending images.
                Ok(Value::Object(Map::new()))
            }
            Display::Result => Ok(self.update(raw)),
        }
    }

    fn update(&mut self, raw: &RawValue) -> Value {
        let value = self.content(raw, 0);
        if value.is_null() && raw.get() != "null" {
            // An omitted non-null ACP update must clear any prior content.
            Value::Array(vec![])
        } else {
            value
        }
    }

    fn binary(&mut self, raw: &RawValue) -> Value {
        let bytes = raw.get().len();
        if bytes <= ONE
            && self.encoded + bytes <= ALL
            && raw.get().starts_with('"')
            && let Ok(value) = parse::<String>(raw)
        {
            self.encoded += bytes;
            return Value::String(value);
        }
        // Retain the typed block so the media layer can signal an unavailable
        // image. Never forward a partial Base64 value as a valid image.
        Value::String(String::new())
    }

    fn content(&mut self, raw: &RawValue, depth: u8) -> Value {
        if depth > 5 || self.blocks >= 512 {
            return Value::Null;
        }
        self.blocks += 1;
        if raw.get().starts_with('[') {
            let Ok(Prefix(parts)) = parse(raw) else {
                return Value::Null;
            };
            let mut content = vec![];
            for part in parts {
                if self.blocks >= 512 {
                    break;
                }
                content.push(self.content(part, depth + 1));
            }
            return Value::Array(content);
        }
        if !raw.get().starts_with('{') {
            return Value::Null;
        }
        let Ok(fields) = parse::<Fields>(raw) else {
            return Value::Null;
        };
        let mut out = Map::new();
        for (name, value) in fields.raw {
            let field = match name {
                "data" | "blob" | "imageUrl" => self.binary(value),
                "annotations" => annotations(value),
                "content" | "source" | "resource" => self.content(value, depth + 1),
                "type" | "mimeType" | "media_type" | "mime_type"
                    if value.get().len() <= 256 && self.labels + value.get().len() <= 64 * 1024 =>
                {
                    self.labels += value.get().len();
                    parse::<String>(value).map_or(Value::Null, Value::String)
                }
                _ => continue,
            };
            out.insert(name.into(), field);
        }
        Value::Object(out)
    }
}

// An unreadable audience is restrictive, never equivalent to an absent one.
fn annotations(raw: &RawValue) -> Value {
    let mut out = Map::new();
    let audience = match parse::<Fields>(raw) {
        Ok(fields) => {
            let Some(value) = fields.get("audience") else {
                return Value::Object(out);
            };
            if value.get().len() <= 128 {
                parse(value).unwrap_or(Value::Null)
            } else {
                Value::Null
            }
        }
        Err(_) => Value::Null,
    };
    out.insert("audience".into(), audience);
    Value::Object(out)
}

fn non_null_error(raw: &RawValue) -> Value {
    if raw.get() == "null" {
        Value::Null
    } else {
        Value::Bool(true)
    }
}

fn present<'de, D: Deserializer<'de>>(
    d: D,
) -> std::result::Result<Option<&'de RawValue>, D::Error> {
    <&RawValue>::deserialize(d).map(Some)
}

#[derive(Deserialize)]
struct Outcome<'a> {
    #[serde(borrow, default, deserialize_with = "present", rename = "isError")]
    failed: Option<&'a RawValue>,
    #[serde(borrow, default, deserialize_with = "present")]
    rejected: Option<&'a RawValue>,
    #[serde(
        borrow,
        default,
        deserialize_with = "present",
        rename = "permissionDenied"
    )]
    denied: Option<&'a RawValue>,
    #[serde(borrow, default, deserialize_with = "present", rename = "exitCode")]
    exit_code: Option<&'a RawValue>,
    #[serde(borrow, default, rename = "type")]
    kind: Option<&'a RawValue>,
    #[serde(borrow, default, deserialize_with = "present")]
    error: Option<&'a RawValue>,
    #[serde(borrow, default)]
    content: Option<&'a RawValue>,
}

// Inspect a bounded prefix and drain arbitrary additional tool data without
// allocating its strings, rows, nested arrays or object maps.
struct Prefix<'a>(Vec<&'a RawValue>);
impl<'de> Deserialize<'de> for Prefix<'de> {
    fn deserialize<D: Deserializer<'de>>(d: D) -> std::result::Result<Self, D::Error> {
        struct Blocks;
        impl<'de> de::Visitor<'de> for Blocks {
            type Value = Prefix<'de>;
            fn expecting(&self, f: &mut std::fmt::Formatter) -> std::fmt::Result {
                f.write_str("a content array")
            }
            fn visit_seq<A: de::SeqAccess<'de>>(
                self,
                mut seq: A,
            ) -> std::result::Result<Self::Value, A::Error> {
                let mut rows = vec![];
                while rows.len() < 512 {
                    let Some(row) = seq.next_element::<&RawValue>()? else {
                        return Ok(Prefix(rows));
                    };
                    rows.push(row);
                }
                while seq.next_element::<de::IgnoredAny>()?.is_some() {}
                Ok(Prefix(rows))
            }
        }
        d.deserialize_seq(Blocks)
    }
}
