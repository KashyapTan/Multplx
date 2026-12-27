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
    Padding,
}

impl Tail {
    // Stop at the first delimiter or completed padding. Never consume prose
    // after a quote, Markdown delimiter, newline or a padded image.
    fn consume(self, bytes: &[u8]) -> (usize, Option<Self>) {
        if bytes.is_empty() {
            return (0, Some(self));
        }
        if matches!(self, Self::Padding) {
            return (usize::from(bytes.starts_with(b"=")), None);
        }
        let count = bytes
            .iter()
            .take_while(|b| b.is_ascii_alphanumeric() || matches!(b, b'+' | b'/'))
            .count();
        match &bytes[count..] {
            [] => (count, Some(Self::Data)),
            [b'='] => (count + 1, Some(Self::Padding)),
            [b'=', b'=', ..] => (count + 2, None),
            [b'=', ..] => (count + 1, None),
            _ => (count, None),
        }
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
            let (count, next) = Tail::Data.consume(&text.as_bytes()[cursor..]);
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
