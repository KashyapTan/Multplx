//! Markdown signals display intent only. The same host owner as mx_images
//! authorizes and reads every output at the active turn's completion.
use crate::{media::MAX_IMAGES, protocol::Message};
use pulldown_cmark::{Event, LinkType, Parser, Tag, TagEnd};
use std::path::{Component, Path, PathBuf};

const MAX_MARKDOWN_BYTES: usize = 256 * 1024;

#[derive(Default)]
pub(in crate::host) struct Pending {
    // Indices into the live transcript, never serialized or rebuilt from history.
    // A chunked answer may reuse a row across tools. Keep its first new byte.
    rows: Vec<(usize, usize)>,
    // Never an answer receipt. Only eligible as the last message on success.
    pub(super) unphased: Option<usize>,
}

impl Pending {
    pub(super) fn clear(&mut self) {
        self.rows.clear();
        self.unphased = None;
    }

    pub(super) fn revoke(&mut self, row: usize) {
        self.rows.retain(|(index, _)| *index != row);
    }

    pub(super) fn note(&mut self, row: usize, start: usize) {
        if let Some((_, from)) = self.rows.iter_mut().find(|(index, _)| *index == row) {
            *from = (*from).min(start);
        } else if self.rows.len() < MAX_IMAGES {
            self.rows.push((row, start));
        }
    }

    pub(super) fn paths(&self, messages: &[Message], execution: &str) -> Vec<PathBuf> {
        let mut paths = Vec::new();
        let mut remaining = MAX_MARKDOWN_BYTES;
        let last = self
            .unphased
            .filter(|_| self.rows.is_empty())
            .map(|row| (row, 0));
        for (index, from) in self.rows.iter().copied().chain(last) {
            let Some(row) = messages.get(index) else {
                continue;
            };
            if row.role != "assistant"
                || row.status != "sent"
                || !row
                    .id
                    .strip_prefix(execution)
                    .is_some_and(|s| s.starts_with(':'))
                || row.text.len() > remaining
                || !row.text.contains("![")
            {
                continue;
            }
            // Parse complete blocks, including any earlier code fence, without
            // promoting links from the portion before the last tool or steer.
            remaining -= row.text.len();
            collect(&row.text, from, &mut paths);
            if paths.len() == MAX_IMAGES {
                break;
            }
        }
        paths
    }
}

fn collect(text: &str, from: usize, paths: &mut Vec<PathBuf>) {
    let mut nested = 0;
    let mut html = false;
    for (event, range) in Parser::new(text).into_offset_iter() {
        match event {
            Event::Start(Tag::Image {
                link_type,
                dest_url,
                ..
            }) => {
                if nested == 0
                    && !html
                    && range.start >= from
                    && link_type == LinkType::Inline
                    && local(&dest_url)
                    && !paths.iter().any(|p| p == Path::new(dest_url.as_ref()))
                {
                    paths.push(PathBuf::from(dest_url.as_ref()));
                    if paths.len() == MAX_IMAGES {
                        return;
                    }
                }
                nested += 1;
            }
            // Exclude quotes, nested alt text, linked badges and HTML examples.
            // CommonMark already keeps code spans, blocks and escaped syntax inert.
            Event::Start(Tag::BlockQuote(_) | Tag::Link { .. }) => nested += 1,
            Event::End(TagEnd::BlockQuote(_) | TagEnd::Link | TagEnd::Image) => nested -= 1,
            Event::InlineHtml(_) => html = true,
            Event::End(TagEnd::Paragraph | TagEnd::Heading(_) | TagEnd::Item) => html = false,
            _ => {}
        }
    }
}

fn local(destination: &str) -> bool {
    // No URL resolution, percent decoding, shell or home expansion. Reject
    // ambiguous destinations before the shared filesystem checks.
    !destination.is_empty()
        && destination.len() <= 4096
        && destination.trim() == destination
        && !destination.starts_with('~')
        && !destination.starts_with("//")
        && !destination.contains([':', '?', '#', '%', '\\'])
        && !destination.chars().any(char::is_control)
        && !Path::new(destination)
            .components()
            .any(|part| part == Component::ParentDir)
}

#[cfg(test)]
mod tests {
    use super::*;

    fn paths(text: &str) -> Vec<PathBuf> {
        let mut paths = Vec::new();
        collect(text, 0, &mut paths);
        paths
    }

    #[test]
    fn only_direct_inline_images_keep_their_original_order() {
        let answer = r#"Two views ![first](figures/main.png) and ![again](figures/main.png "caption").

- ![next](<renders/new view.JPEG>)
- ![chart](/work/グラフ(2).webp)
- ![](./updated.gif)
"#;
        assert_eq!(
            paths(answer),
            [
                "figures/main.png",
                "renders/new view.JPEG",
                "/work/グラフ(2).webp",
                "./updated.gif"
            ]
            .map(PathBuf::from)
        );
        let many = (0..MAX_IMAGES * 2)
            .map(|i| format!("![plot](p{i}.png)"))
            .collect::<Vec<_>>()
            .join(" ");
        assert_eq!(paths(&many).len(), MAX_IMAGES);
    }

    #[test]
    fn code_quotes_escaped_syntax_html_and_indirect_links_stay_inert() {
        for example in [
            r"\![escaped](ignored.png)",
            "[link](ignored.png) ![reference][file]\n\n[file]: ignored.png",
            "> ![quoted](ignored.png)",
            "[![badge](ignored.png)](https://example.test)",
            "<code>![sample](ignored.png)</code>",
            "<!-- ![not visible](ignored.png) -->",
            "<div>\n![sample](ignored.png)\n</div>",
            "    ![indented](ignored.png)",
            "``![example](ignored.png)``",
            "````md\n```\n![sample](ignored.png)\n`````",
            "~~~html-preview\n![example](ignored.png)\n~~~~",
            "before\n\n```unclosed\n![sample](ignored.png)",
            "![unfinished](ignored.png",
        ] {
            assert!(paths(example).is_empty(), "{example}");
        }
    }

    #[test]
    fn never_interpret_urls_or_paths_that_need_expansion() {
        for destination in [
            "https://example.test/a.png",
            "//example.test/a.png",
            "file:///work/a.png",
            "data:image/png;base64,AA==",
            "sandbox:/work/a.gif",
            "a.png?token=x",
            "a#fragment.png",
            "~/a.png",
            "../a.png",
            "a/../b.png",
            "%2e%2e/a.png",
            "x%2Fy.png",
            "a&#58;b.png",
            "a&#9;b.png",
        ] {
            assert!(
                paths(&format!("![test]({destination})")).is_empty(),
                "{destination}"
            );
        }
        assert!(!local(""));
        assert!(!local(&"x".repeat(4097)));
    }

    #[test]
    fn a_tool_boundary_cannot_turn_an_earlier_fence_into_a_delivery() {
        let before = "![earlier](internal.png)\n\n```markdown\n";
        let text = format!("{before}![sample](ignored.png)\n```\n\n![shown](deliver.png)");
        let mut found = Vec::new();
        collect(&text, before.len(), &mut found);
        assert_eq!(found, [PathBuf::from("deliver.png")]);
    }
}
