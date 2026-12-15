use multplx_backend::tmux::TmuxInputScreen;
use multplx_core::composer::{strip_ansi, strip_ghost};

// A larger paste can replace the visible draft with a provider placeholder.
const MAX_VISIBLE_BYTES: usize = 512;
const MAX_INPUT_ROWS: usize = 8;

pub(super) struct Screen {
    capture: Vec<u8>,
    cursor: Option<(usize, usize)>,
    columns: Option<usize>,
}

impl From<TmuxInputScreen> for Screen {
    fn from(screen: TmuxInputScreen) -> Self {
        Self {
            capture: screen.capture,
            cursor: Some((screen.x, screen.y)),
            columns: Some(screen.columns),
        }
    }
}

impl Screen {
    #[cfg(test)]
    fn without_cursor(capture: Vec<u8>) -> Self {
        Self {
            capture,
            cursor: None,
            columns: None,
        }
    }

    pub(super) fn verifies(&self, harness: &str, message: &str, staged: bool) -> bool {
        self.verify(harness, message, staged, false)
    }

    pub(super) fn primary(&self, harness: &str, message: &str, staged: bool) -> bool {
        self.verify(harness, message, staged, true)
    }

    // Count exact, completed user echoes above the editor. The input row
    // itself must never count as evidence of a successful submission.
    pub(super) fn echoes(&self, harness: &str, message: &str) -> usize {
        let expected = if harness == "claude" {
            format!("❯ {message}")
        } else {
            message.to_owned()
        };
        let end = self.cursor.map_or(0, |(_, y)| y);
        self.capture
            .split(|byte| *byte == b'\n')
            .take(end)
            .filter(|row| {
                std::str::from_utf8(&strip_ansi(row)).is_ok_and(|text| text.trim() == expected)
            })
            .count()
    }

    fn verify(&self, harness: &str, message: &str, staged: bool, primary: bool) -> bool {
        let styled: Vec<_> = self.capture.split(|byte| *byte == b'\n').collect();
        let Ok(plain) = styled
            .iter()
            .map(|row| String::from_utf8(strip_ansi(row)))
            .collect::<Result<Vec<_>, _>>()
        else {
            return false;
        };
        let Some(last) = plain.iter().rposition(|row| !row.trim().is_empty()) else {
            return false;
        };
        let boundary = |index: usize| {
            let row = plain[index].trim();
            if harness == "cursor" {
                row.is_empty() && cursor_background(styled[index])
            } else {
                row.chars().count() >= 8 && row.chars().all(|char| "─━═╌".contains(char))
            }
        };
        let Some(close) = (last.saturating_sub(4)..last)
            .rev()
            .find(|&row| boundary(row))
        else {
            return false;
        };
        let Some(open) = (close.saturating_sub(MAX_INPUT_ROWS + 1)..close.saturating_sub(1))
            .rev()
            .find(|&row| boundary(row))
        else {
            return false;
        };
        let input = open + 1..close;
        let marker = match harness {
            "codex" => "›",
            "claude" => "❯",
            "cursor" => "→",
            "pi" => "",
            _ => return false,
        };
        if !plain[input.start].trim().starts_with(marker)
            || !footer_matches(harness, &plain[close + 1..=last], staged)
            || !self.cursor_matches(harness, &input, last, staged, &styled)
            || plain[open.saturating_sub(5)..=last].iter().any(|row| {
                [
                    "Enter to confirm",
                    "Esc to cancel",
                    "Run this command?",
                    "Workspace Trust Required",
                ]
                .iter()
                .any(|hint| row.trim().starts_with(hint))
            })
        {
            return false;
        }
        if primary {
            // A normal editor can still be visible while the provider is
            // working. A paste must fit in one fully visible, unwrapped row.
            if input.len() != 1
                || self
                    .columns
                    .is_none_or(|width| width < 40 || message.len() > width.saturating_sub(8))
                || plain[open.saturating_sub(5)..=last].iter().any(|row| {
                    let lower = row.to_ascii_lowercase();
                    lower.trim_start().starts_with("working…")
                        || [
                            "esc to interrupt",
                            "esc interrupt",
                            "ctrl+c to stop",
                            "reconnecting",
                            "retrying in",
                            "esc to cancel",
                            "enter to confirm",
                        ]
                        .iter()
                        .any(|hint| lower.contains(hint))
                })
            {
                return false;
            }
            let row = styled[input.start];
            let Some(caret) = row
                .windows(4)
                .position(|part| part == b"\x1b[7m")
                .or_else(|| row.windows(6).position(|part| part == b"\x1b[0;7m"))
            else {
                return false;
            };
            let left = strip_ansi(&row[..caret]);
            let right = strip_ansi(&row[caret..]);
            let Ok(left) = std::str::from_utf8(&left) else {
                return false;
            };
            let expected = if staged { message } else { "" };
            let exact = left
                .trim_start()
                .strip_prefix(marker)
                .and_then(|text| text.strip_prefix([' ', '\u{a0}']))
                == Some(expected);
            if !exact {
                return false;
            }
            if harness == "claude" {
                return right == b" ";
            }
            if staged {
                return !right.is_empty() && right.iter().all(|b| *b == b' ');
            }
            // A whitespace draft is not a ghost hint.
            if plain[input.start].trim() != "→ Plan, search, build anything" {
                return false;
            }
        }
        if staged {
            return matches_rendered_text(&plain[input], marker, message);
        }

        let columns = self.columns.unwrap_or_else(|| plain[close].chars().count());
        if input.len() != 1
            || columns < 40
            || message.len() > MAX_VISIBLE_BYTES
            || message.chars().any(char::is_control)
            || message.chars().count() > columns.saturating_sub(8) * 5
        {
            return false;
        }
        let row = input.start;
        let visible = strip_ghost(styled[row], 128);
        let Ok(visible) = std::str::from_utf8(&visible) else {
            return false;
        };
        let actual = plain[row].trim().trim_start_matches(marker).trim();
        actual.is_empty()
            || match (harness, actual) {
                ("codex", "Ask Codex to do anything") => {
                    visible.trim().trim_start_matches(marker).trim().is_empty()
                }
                ("cursor", "Plan, search, build anything") => visible.trim() == "P",
                _ => false,
            }
    }

    fn cursor_matches(
        &self,
        harness: &str,
        input: &std::ops::Range<usize>,
        last: usize,
        staged: bool,
        styled: &[&[u8]],
    ) -> bool {
        if harness == "cursor" {
            // Cursor paints its active caret and parks the device cursor below
            // its status rows. A current prompt therefore needs the styled band.
            return self
                .cursor
                .is_none_or(|(x, y)| input.contains(&y) || (x == 0 && y == last + 1))
                && styled[input.clone()].iter().any(|row| {
                    row.windows(4).any(|part| part == b"\x1b[7m")
                        || row.windows(6).any(|part| part == b"\x1b[0;7m")
                });
        }
        self.cursor.is_none_or(|(x, y)| {
            input.contains(&y) && (staged || x == if harness == "pi" { 0 } else { 2 })
        })
    }
}

fn cursor_background(row: &[u8]) -> bool {
    row.windows(5)
        .any(|part| matches!(part, b"\x1b[48;" | b"\x1b[48:"))
}

fn footer_matches(harness: &str, rows: &[String], staged: bool) -> bool {
    let footer = rows.last().map(|row| row.trim()).unwrap_or_default();
    match harness {
        "codex" => {
            footer.contains("? for shortcuts")
                || (staged
                    && rows[0]
                        .split_once(" · ")
                        .is_some_and(|(model, cwd)| !model.trim().is_empty() && path_label(cwd)))
        }
        "claude" => footer.contains("shift+tab to cycle") || footer.contains("? for shortcuts"),
        "pi" => footer.contains("%/"),
        "cursor" => {
            (2..=4).contains(&rows.iter().filter(|row| !row.trim().is_empty()).count())
                && rows.iter().any(|row| path_label(row.trim()))
        }
        _ => false,
    }
}

fn path_label(value: &str) -> bool {
    ["/", "~/", "./", "…/"]
        .iter()
        .any(|prefix| value.starts_with(prefix))
}

fn matches_rendered_text(rows: &[String], marker: &str, message: &str) -> bool {
    // Terminal renderers differ in whether they retain the invisible
    // correlation separator. Soft wraps can consume the space at the split.
    let unstyled = message.replace('\u{2063}', "");
    let mut remaining = unstyled.as_str();
    for (index, row) in rows.iter().enumerate() {
        let row = row.trim();
        let row = if index == 0 {
            row.strip_prefix(marker).unwrap_or_default().trim_start()
        } else {
            row
        };
        let row = row.replace('\u{2063}', "");
        if row.is_empty() {
            return false;
        }
        let Some(rest) = remaining.trim_start_matches(' ').strip_prefix(&row) else {
            return false;
        };
        remaining = rest;
    }
    remaining.trim_end_matches(' ').is_empty()
}

#[cfg(test)]
mod tests {
    use super::Screen;

    fn divided(prompt: &str, footer: &str, cursor: Option<(usize, usize)>) -> Screen {
        let rule = "─".repeat(80);
        Screen {
            capture: format!("{rule}\n{prompt}\n{rule}\n{footer}").into_bytes(),
            cursor,
            columns: cursor.map(|_| 80),
        }
    }

    #[test]
    fn a_current_empty_prompt_requires_the_right_caret_and_footer() {
        let codex = divided(
            "› \x1b[2mAsk Codex to do anything\x1b[0m",
            "? for shortcuts",
            Some((2, 1)),
        );
        assert!(codex.verifies("codex", "a bounded answer", false));
        let typed = divided(
            "› Ask Codex to do anything",
            "? for shortcuts",
            Some((2, 1)),
        );
        assert!(!typed.verifies("codex", "a bounded answer", false));
        assert!(!divided("›", "? for shortcuts", Some((2, 0))).verifies(
            "codex",
            "a bounded answer",
            false
        ));
        assert!(!divided("›", "Enter to confirm", Some((2, 1))).verifies(
            "codex",
            "a bounded answer",
            false
        ));
        assert!(
            divided("❯", "shift+tab to cycle", Some((2, 1))).verifies("claude", "answer", false)
        );
        assert!(divided("", "1.2%/128k (auto)", Some((0, 1))).verifies("pi", "answer", false));
        assert!(!codex.verifies("unrecognized", "answer", false));
        assert!(!codex.verifies("codex", &"l".repeat(700), false));
        assert!(!codex.verifies("codex", "first line\nsecond line", false));
        assert!(!Screen::without_cursor(vec![0xff]).verifies("codex", "answer", false));
    }

    #[test]
    fn staged_content_must_match_across_soft_wraps_without_a_placeholder_or_extra_text() {
        let answer = "[mx-from-parent]\u{2063}corr=1234 Accepted decision: Markdown";
        let staged = divided(
            "› [mx-from-parent]corr=1234 Accepted\ndecision: Markdown",
            "? for shortcuts",
            Some((19, 2)),
        );
        assert!(staged.verifies("codex", answer, true));
        assert!(!staged.verifies("codex", answer, false));
        assert!(!staged.verifies("codex", "a different answer", true));
        for input in [
            "› [Pasted text #1]",
            "› [mx-from-parent]corr=1234 Accepted decision: Markdown + human changes",
        ] {
            assert!(!divided(input, "? for shortcuts", None).verifies("codex", answer, true));
        }
        assert!(
            divided(
                "❯ [mx-from-parent]corr=1234 Accepted decision: Mark\ndown",
                "shift+tab to cycle",
                None
            )
            .verifies("claude", answer, true)
        );
    }

    #[test]
    fn primary_requires_visible_complete_draft_and_idle_prompt() {
        let claude = |prompt, footer| divided(prompt, footer, Some((2, 1)));
        let idle = "? for shortcuts";
        assert!(claude("❯ \x1b[7m ", idle).primary("claude", "Hello", false));
        assert!(
            !claude("❯ \x1b[7m ", "? for shortcuts · esc to interrupt")
                .primary("claude", "Hello", false)
        );
        for row in [
            "❯ Hello",
            "❯  Hello\x1b[7m ",
            "❯ Hello\x1b[7m X",
            "❯ \x1b[7m Hello",
            "❯ [Pasted text #1]\x1b[7m ",
        ] {
            assert!(!claude(row, idle).primary("claude", "Hello", true), "{row}");
        }
        assert!(claude("❯ Hello\x1b[7m ", idle).primary("claude", "Hello", true));
    }

    #[test]
    fn cursor_requires_its_live_colored_band_and_caret() {
        let fill = "\x1b[48;2;21;21;21m                                                                                \x1b[49m";
        let ghost = "\x1b[2m→ \x1b[0;7mP\x1b[0;2mlan, search, build anything\x1b[0m";
        let render = |row| Screen {
            capture: format!("{fill}\n{row}\n{fill}\nGPT-5\n~/work\n").into_bytes(),
            cursor: Some((0, 5)),
            columns: Some(80),
        };
        assert!(render(ghost).verifies("cursor", "Markdown", false));
        assert!(render(ghost).primary("cursor", "Markdown", false));
        assert!(!render("→ \x1b[7m   ").primary("cursor", "Markdown", false));
        assert!(
            !render("→ \x1b[7mP\x1b[0;2mlan, search, build anything  ctrl+c to stop")
                .primary("cursor", "Markdown", false)
        );
        assert!(
            !render("→ Plan, search, build anything\x1b[7m ").verifies("cursor", "Markdown", false)
        );
        assert!(render("→ Markdown\x1b[7m ").verifies("cursor", "Markdown", true));
        assert!(!render("→ Markdown").verifies("cursor", "Markdown", true));
    }
}
