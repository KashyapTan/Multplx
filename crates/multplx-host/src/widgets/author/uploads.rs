//! Temporary, content-addressed pieces. Nothing here is executable or
//! durable. A single checked stage installs the assembled document.
use crate::tools::digest;
use serde::Deserialize;
use serde_json::{Value, json};
use std::collections::VecDeque;

const MAX_CHUNKS: usize = 128;
const CACHE_BYTES: usize = 4 * 1024 * 1024;

#[derive(Default)]
pub(crate) struct Uploads {
    pieces: VecDeque<(String, String, String)>,
    bytes: usize,
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
pub(super) enum Text {
    Inline(String),
    Parts { chunks: Vec<String> },
}

impl Uploads {
    pub(super) fn add(&mut self, turn: &str, text: String) -> Result<Value, String> {
        if text.is_empty() || text.contains('\0') {
            return Err("Send a nonempty text chunk without null characters.".into());
        }
        let key = digest(&("widget-chunk/v1", turn, &text));
        if !self.pieces.iter().any(|(_, id, _)| id == &key) {
            while self.pieces.len() >= 4 * MAX_CHUNKS || self.bytes + text.len() > CACHE_BYTES {
                let Some((_, _, evicted)) = self.pieces.pop_front() else {
                    return Err("Chunk too large.".into());
                };
                self.bytes -= evicted.len();
            }
            self.bytes += text.len();
            self.pieces.push_back((turn.to_owned(), key.clone(), text));
        }
        Ok(json!({"chunk":key}))
    }

    pub(super) fn join(&self, turn: &str, text: Text) -> Result<String, String> {
        let chunks = match text {
            Text::Inline(text) => return Ok(text),
            Text::Parts { chunks } => chunks,
        };
        if chunks.is_empty() || chunks.len() > MAX_CHUNKS {
            return Err("Supply 1–128 chunk IDs in order.".into());
        }
        let mut result = String::new();
        for part in chunks {
            let (_, _, content) = self
                .pieces
                .iter()
                .find(|(owner, key, _)| owner == turn && *key == part)
                .ok_or("Missing widget chunk. Upload the pieces again in this turn.")?;
            if result.len() + content.len() > super::FIELD_BYTES {
                return Err(super::LIMIT.into());
            }
            result.push_str(content);
        }
        Ok(result)
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn duplicate_uploads_do_not_displace_pieces_and_full_cache_evicts_oldest() {
        let mut uploads = Uploads::default();
        const PIECE_BYTES: usize = 16 * 1024;
        let piece = |i: usize| format!("{i:0PIECE_BYTES$}");
        let add = |uploads: &mut Uploads, index| {
            uploads.add("turn", piece(index)).unwrap()["chunk"]
                .as_str()
                .unwrap()
                .to_owned()
        };
        let read = |uploads: &Uploads, key: &str| {
            uploads.join(
                "turn",
                Text::Parts {
                    chunks: vec![key.to_owned()],
                },
            )
        };
        let count = CACHE_BYTES / PIECE_BYTES;
        let first = add(&mut uploads, 0);
        let second = add(&mut uploads, 1);
        for i in 2..count {
            add(&mut uploads, i);
        }
        assert_eq!(add(&mut uploads, 1), second);
        assert_eq!(read(&uploads, &first).unwrap(), piece(0));
        let newest = add(&mut uploads, count);
        assert!(read(&uploads, &first).is_err());
        assert_eq!(read(&uploads, &second).unwrap(), piece(1));
        assert_eq!(read(&uploads, &newest).unwrap(), piece(count));
        assert_eq!(add(&mut uploads, 0), first);
        assert_eq!(read(&uploads, &first).unwrap(), piece(0));
    }
}
