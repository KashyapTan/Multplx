//! Index literal catalog mentions, never natural-language intent. The
//! orchestrator links a user instruction to an assignment explicitly.
//! A mention on its own (e.g. a quote or comparison) authorizes nothing.
use super::*;

fn words(text: &str) -> Vec<String> {
    let mut out = Vec::<String>::new();
    let mut previous = None;
    let mut chars = text.chars().flat_map(char::to_lowercase).peekable();
    while let Some(c) = chars.next() {
        if !c.is_alphanumeric() {
            // Preserve sentence and list boundaries, including a version's
            // decimal point only when both neighboring characters are digits.
            let decimal = previous == Some(true) && chars.peek().is_some_and(char::is_ascii_digit);
            if matches!(c, '\n' | '\r' | ';' | '!' | '?' | '。' | '；' | '？' | '！')
                || c == '.' && !decimal
            {
                out.push(String::new());
            }
            previous = None;
            continue;
        }
        let digit = c.is_ascii_digit();
        if previous != Some(digit) {
            out.push(String::new());
        }
        out.last_mut().unwrap().push(c);
        previous = Some(digit);
    }
    out
}

fn aliases(name: &str) -> Vec<Vec<String>> {
    let all = words(name);
    let mut result = vec![all.clone()];
    // Preserve version boundaries (5.6 and 56 are different). A family
    // label without a version is only usable if it resolves uniquely.
    if all.len() >= 3 {
        let family: Vec<_> = all
            .iter()
            .filter(|s| !s.chars().all(|c| c.is_ascii_digit()))
            .cloned()
            .collect();
        if family.len() >= 2 && family != all {
            result.push(family);
        }
        if all[0] == "claude" {
            result.push(all[1..].to_vec());
            if all[1].chars().all(|c| c.is_alphabetic()) {
                result.push(vec![all[1].clone()]);
            }
        }
    }
    result.retain(|tokens| !tokens.is_empty());
    result
}

pub(super) fn parse(source: &str, text: &str, catalog: &[ModelOption]) -> Vec<Grant> {
    let tokens = words(text);
    let mut names: BTreeMap<Vec<String>, Vec<&ModelOption>> = BTreeMap::new();
    for option in catalog {
        for name in aliases(&option.model) {
            let list = names.entry(name).or_default();
            if !list.contains(&option) {
                list.push(option);
            }
        }
    }
    let limit = names.keys().map(Vec::len).max().unwrap_or_default().min(32);
    let mut spans = Vec::new();
    let mut i = 0;
    while i < tokens.len() && spans.len() < 64 {
        let longest = (1..=limit.min(tokens.len() - i)).rev().find_map(|length| {
            names
                .get(&tokens[i..i + length])
                .map(|options| (length, options))
        });
        if let Some((length, options)) = longest {
            spans.push((i, i + length, options));
            i += length;
        } else {
            i += 1;
        }
    }
    // Effort is a typed per-task choice. Index only vocabulary actually
    // present in this input. Never infer effort from surrounding prose.
    let efforts: std::collections::BTreeSet<_> = catalog
        .iter()
        .flat_map(|o| &o.efforts)
        .filter(|e| tokens.contains(&e.to_lowercase()))
        .cloned()
        .collect();
    let mut grants = Vec::new();
    let mut boundary = 0;
    for (index, &(start, end, options)) in spans.iter().enumerate() {
        let previous = if index > 0 { spans[index - 1].1 } else { 0 };
        let next = spans.get(index + 1).map_or(tokens.len(), |s| s.0);
        if let Some(separator) = tokens[previous..start].iter().rposition(String::is_empty) {
            boundary = previous + separator + 1;
        }
        let left = previous.max(boundary);
        let right = tokens[end..next]
            .iter()
            .position(String::is_empty)
            .map_or(next, |p| end + p);
        let around = &tokens[left.max(start.saturating_sub(12))..right.min(end + 12)];
        let span = around.join(" ");
        let label = tokens[start..end].join(" ");
        let provider = |s: &String| matches!(s.as_str(), "codex" | "claude" | "cursor");
        // A qualifier immediately before the next model belongs to its
        // prefix. Never select that account for this model as a suffix.
        let suffix = if next < tokens.len() && right == next && right > end {
            right - 1
        } else {
            right
        };
        let qualifiers: std::collections::BTreeSet<_> = tokens
            [left.max(start.saturating_sub(1))..start]
            .iter()
            .chain(&tokens[end..suffix.min(end + 2)])
            .filter(|s| provider(s))
            .collect();
        // A family alias followed by an unknown version is not an
        // entitlement for the nearest available version. A complete
        // catalog model (including its variant) always wins above.
        let truncated = end < right
            && tokens.get(end).is_some_and(|next| {
                next.chars().all(|ch| ch.is_ascii_digit())
                    || matches!(
                        next.as_str(),
                        "mini" | "nano" | "lite" | "pro" | "turbo" | "preview" | "flash" | "plus"
                    )
            });
        let ids = options
            .iter()
            .filter(|o| {
                !truncated
                    && (qualifiers.is_empty()
                        || qualifiers.len() == 1 && qualifiers.contains(&o.provider))
            })
            .map(|o| o.id.clone())
            .collect();
        grants.push(Grant {
            token: key("route", &[source, &index.to_string(), &label]),
            label,
            boundary,
            span: span.chars().take(512).collect(),
            options: ids,
            efforts: efforts.iter().cloned().collect(),
            used: false,
        });
    }
    grants
}

// A literal task label can corroborate a binding, but a paraphrase
// need not appear verbatim. Prefer full titles over short ids.
pub(super) fn labels(item: &BatchItem, entries: &[Grant]) -> Vec<String> {
    for label in [words(&item.name), words(&item.id)] {
        if label.is_empty() {
            continue;
        }
        let matching: Vec<_> = entries
            .iter()
            .filter(|g| words(&g.span).windows(label.len()).any(|w| w == label))
            .map(|g| g.token.clone())
            .collect();
        if !matching.is_empty() {
            return matching;
        }
    }
    vec![]
}
