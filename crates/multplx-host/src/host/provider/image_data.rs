//! Keep small embedded examples intact, but never let a large Base64 image
//! become transcript storage. No image decoding or promotion happens here.
use regex::bytes::Regex;
use std::{collections::BTreeMap, sync::LazyLock};

const INLINE_LIMIT: usize = 64 * 1024;
const OMITTED: &str = "[Large embedded image omitted]";

// Cover the MIME subtype and optional parameters, bounded to fit the lookback
// used below. A byte regex can search a window beginning inside a UTF-8 scalar.
static HEADER: LazyLock<Regex> = LazyLock::new(|| {
    Regex::new(r"(?i-u)data:image/[a-z0-9.+_-]{1,64}(?:;[a-z0-9.+_;=-]{1,128})?;base64,")
        .expect("image data URI")
});

#[derive(Clone, Copy)]
enum Tail {
    Data,
    Wrapped,
    Indent,
    Padding,
}

fn symbol(byte: u8) -> bool {
    byte.is_ascii_alphanumeric() || matches!(byte, b'+' | b'/')
}

impl Tail {
    // Quoted HTML and Markdown destinations can fold Base64 onto multiple
    // lines. Never infer wrapping just because prose follows an ordinary URI.
    fn payload(before: &[u8], bytes: &[u8]) -> (usize, Option<Self>) {
        if !matches!(before.last(), Some(b'"' | b'\'' | b'(' | b'<')) {
            return Self::Data.consume(bytes);
        }
        let leading = bytes
            .iter()
            .take(256)
            .take_while(|b| b.is_ascii_whitespace())
            .count();
        let body = &bytes[leading..];
        let first_line = body.iter().take(257).take_while(|&&b| symbol(b)).count();
        let mode = if first_line > 0 && matches!(body.get(first_line), Some(b'\n' | b'\r')) {
            Self::Wrapped
        } else {
            Self::Data
        };
        let (count, tail) = mode.consume(body);
        (leading + count, tail)
    }

    // Delimiters and complete padding end a payload, even across chunks.
    fn consume(mut self, bytes: &[u8]) -> (usize, Option<Self>) {
        for (index, &byte) in bytes.iter().enumerate() {
            self = match (self, byte) {
                (Self::Padding, _) => return (index + usize::from(byte == b'='), None),
                (_, b'=') => Self::Padding,
                (Self::Wrapped | Self::Indent, b'\n' | b'\r') => Self::Indent,
                (Self::Indent, b' ' | b'\t') => Self::Indent,
                (Self::Indent, b) if symbol(b) => Self::Wrapped,
                (_, b) if symbol(b) => self,
                _ => return (index, None),
            };
        }
        (bytes.len(), Some(self))
    }
}

#[derive(Clone, Default)]
pub(in crate::host) struct Streams {
    // Only rows currently dropping a split payload need any stream state.
    tails: BTreeMap<usize, Tail>,
}

impl Streams {
    pub(super) fn bound(
        &mut self,
        row: usize,
        text: &mut String,
        mut start: usize,
        final_text: bool,
    ) -> usize {
        if let Some(tail) = self.tails.remove(&row)
            && !final_text
        {
            let (skip, next) = tail.consume(&text.as_bytes()[start..]);
            text.drain(start..start + skip);
            if let Some(next) = next {
                self.tails.insert(row, next);
                return start;
            }
        }

        // Search only headers whose payload could cross the limit in this
        // append. The lookback is constant even for one-character deltas.
        let mut earliest = start.saturating_sub(INLINE_LIMIT);
        let mut cursor = earliest.saturating_sub(256);
        while cursor < text.len().saturating_sub(INLINE_LIMIT) {
            let possible = &text.as_bytes()[..text.len() - INLINE_LIMIT - 1];
            let Some(header) = HEADER.find_at(possible, cursor) else {
                break;
            };
            cursor = header.end();
            if cursor < earliest {
                continue;
            }
            let (count, next) = Tail::payload(
                &text.as_bytes()[..header.start()],
                &text.as_bytes()[cursor..],
            );
            if count <= INLINE_LIMIT {
                continue;
            }
            let first = header.start();
            text.replace_range(first..cursor + count, OMITTED);
            cursor = first + OMITTED.len();
            earliest = cursor;
            start = start.min(cursor);
            if let Some(next) = next
                && !final_text
            {
                self.tails.insert(row, next);
                break;
            }
        }
        start
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn retain_code_and_html_examples_and_non_image_prose() {
        let mut text = format!(
            "```html-preview\n<img src=\"data:image/png;base64,AA==\">\n```\n\
            `data:image/svg+xml;base64,{}`\n\
            data:text/plain;base64,{}\n\
            data:image/jpeg,{}",
            "a".repeat(INLINE_LIMIT),
            "b".repeat(INLINE_LIMIT + 1),
            "c".repeat(INLINE_LIMIT + 1)
        );
        let before = text.clone();
        Streams::default().bound(0, &mut text, 0, true);
        assert_eq!(text, before);
    }

    #[test]
    fn omit_only_oversized_images_across_delta_boundaries() {
        let header = "data:IMAGE/svg+xml;charset=utf-8;BASE64,";
        let payload = "A+/b".repeat(INLINE_LIMIT / 4 + 4);
        let prefix = "图 ![first](";
        let input = format!(
            "{prefix}{header}{payload}==) then <img src=\"data:image/png;base64,{payload}\"> after ✓"
        );
        let expected = format!("{prefix}{OMITTED}) then <img src=\"{OMITTED}\"> after ✓");
        let data = prefix.len() + header.len();
        for split in
            (prefix.len()..=data + 1).chain((data + INLINE_LIMIT - 1)..=(data + payload.len() + 3))
        {
            let mut streams = Streams::default();
            let mut text = input[..split].to_owned();
            streams.bound(0, &mut text, 0, false);
            let start = text.len();
            text.push_str(&input[split..]);
            streams.bound(0, &mut text, start, false);
            assert_eq!(text, expected, "split {split}");
            assert!(streams.tails.is_empty());
        }
    }

    #[test]
    fn quoted_html_and_markdown_can_fold_a_large_payload_across_lines() {
        let line = "A+/b".repeat(19);
        for (prefix, payload, suffix) in [
            (
                "<img src=\"",
                "\n".to_owned() + &"A".repeat(70_000),
                "\"> Visible",
            ),
            (
                "<img src='",
                format!("{line}\r\n    ").repeat(900),
                "' alt='kept'>",
            ),
            ("![image](", format!("{line}\n").repeat(900), ") and more"),
        ] {
            let input = format!("{prefix}data:image/png;base64,{payload}{suffix}");
            let expected = format!("{prefix}{OMITTED}{suffix}");
            for chunk in [76, 77, 78, 1024, input.len()] {
                let mut streams = Streams::default();
                let mut text = String::new();
                for bytes in input.as_bytes().chunks(chunk) {
                    let start = text.len();
                    text.push_str(std::str::from_utf8(bytes).unwrap());
                    streams.bound(0, &mut text, start, chunk == input.len());
                }
                assert_eq!(text, expected);
            }
        }
        for prefix in ["", "\"", "![sample]("] {
            let mut text = format!(
                "{prefix}data:image/png;base64,{}\nFollow up below.",
                "A".repeat(70_000)
            );
            Streams::default().bound(0, &mut text, 0, true);
            assert_eq!(text, format!("{prefix}{OMITTED}\nFollow up below."));
        }
    }

    #[test]
    fn interleaved_rows_and_replacements_do_not_consume_later_text() {
        let mut streams = Streams::default();
        let mut text = "data:image/webp;base64,".to_string() + &"A".repeat(INLINE_LIMIT + 1);
        streams.bound(0, &mut text, 0, false);
        assert_eq!(text, OMITTED);
        let mut other = "Visible in another message".to_string();
        streams.bound(1, &mut other, 0, false);
        assert_eq!(other, "Visible in another message");
        for part in ["A+/9", "=", "", "=Next sentence."] {
            let start = text.len();
            text.push_str(part);
            streams.bound(0, &mut text, start, false);
        }
        assert_eq!(text, format!("{OMITTED}Next sentence."));
        text = "data:image/gif;base64,".to_string() + &"x".repeat(INLINE_LIMIT + 1);
        streams.bound(0, &mut text, 0, false);
        text = "Authoritative final".into();
        streams.bound(0, &mut text, 0, true);
        assert_eq!(text, "Authoritative final");
        assert!(streams.tails.is_empty());
    }
}
