//! Bind catalog mentions to the current input. General prose requires
//! explicit task references. A compact directive may supply a missing link.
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

// Keep supported names even if that account is unavailable. Dropping a
// qualifier in that case could authorize a different provider's only match.
const PROVIDER_ALIASES: &[(&str, &str)] = &[
    ("openai codex", "codex"),
    ("codex cli", "codex"),
    ("claude code", "claude"),
    ("claude cli", "claude"),
    ("cursor agent", "cursor"),
    ("cursor cli", "cursor"),
];

pub(super) fn matches_provider(supplied: &str, expected: &str) -> bool {
    if supplied.is_empty() {
        return true;
    }
    let value = words(supplied).join(" ");
    value == expected || PROVIDER_ALIASES.contains(&(value.as_str(), expected))
}

fn connector(token: &str, qualified: bool) -> bool {
    matches!(token, "via" | "on" | "using" | "with" | "in")
        || qualified && matches!(token, "through" | "running" | "from")
}

fn link(token: &str, qualified: bool) -> bool {
    connector(token, qualified)
        || matches!(
            token,
            "a" | "an"
                | "the"
                | "model"
                | "cli"
                | "agent"
                | "sub"
                | "worker"
                | "harness"
                | "provider"
        )
        || qualified && token == "subagent"
}

enum Side {
    Before,
    After,
}

struct Providers<'a> {
    names: BTreeMap<Vec<String>, BTreeSet<&'a str>>,
    longest: usize,
}

#[derive(Default)]
struct Qualifier<'a> {
    ids: BTreeSet<&'a str>,
    width: usize,
}

impl<'a> Providers<'a> {
    fn new(catalog: &'a [ModelOption]) -> Self {
        let mut names: BTreeMap<_, BTreeSet<_>> = BTreeMap::new();
        for &(alias, id) in PROVIDER_ALIASES {
            names.entry(words(alias)).or_default().insert(id);
            names.entry(words(id)).or_default().insert(id);
        }
        for id in catalog
            .iter()
            .map(|o| o.provider.as_str())
            .collect::<BTreeSet<_>>()
        {
            names.entry(words(id)).or_default().insert(id);
        }
        let longest = names.keys().map(Vec::len).max().unwrap_or_default();
        Self { names, longest }
    }

    // Walk outwards from the matched model, never through it. In particular
    // a provider name inside a model's full label is not a route qualifier.
    fn adjacent(&self, tokens: &[String], side: Side, separated: bool) -> Qualifier<'a> {
        let before = matches!(side, Side::Before);
        let mut found = Qualifier::default();
        let mut rest = tokens;
        while !rest.is_empty() {
            let edge = |n| {
                if before {
                    &rest[rest.len() - n..]
                } else {
                    &rest[..n]
                }
            };
            let name = (1..=self.longest.min(rest.len()))
                .rev()
                .find_map(|n| self.names.get(edge(n)).map(|ids| (n, ids)));
            let width = if let Some((n, ids)) = name {
                // A bare name across a comma may be unrelated prose. A
                // connector on the model side ("Atlas, via Cursor") is clear.
                if separated && rest.len() == tokens.len() {
                    break;
                }
                found.ids.extend(ids);
                found.width = tokens.len() - rest.len() + n;
                n
            } else {
                let word = edge(1)[0].as_str();
                // "for" links a provider to a following model, but a model
                // "for Cursor integration" describes the job, not the CLI.
                if !(link(word, true)
                    || before && word == "for"
                    || found.width != 0 && matches!(word, "or" | "and"))
                {
                    break;
                }
                1
            };
            rest = if before {
                &rest[..rest.len() - width]
            } else {
                &rest[width..]
            };
        }
        found
    }

    // Partition the words between two model mentions once, after any
    // attached effort. Keep "or" within a phrase to detect alternatives.
    fn limits(
        &self,
        tokens: &[String],
        separators: &BTreeSet<usize>,
        end: usize,
        next: usize,
    ) -> (usize, usize) {
        let gap = &tokens[end..next];
        if let Some(offset) = gap
            .iter()
            .position(|s| s.is_empty() || matches!(s.as_str(), "and" | "then"))
        {
            return (end + offset, end + offset);
        }
        let mut marks = separators.range(end..=next).copied();
        if let Some(first) = marks.next() {
            // A comma can introduce a linked suffix. Keep that whole
            // phrase on the left and start the next search after it.
            if let Some(second) = marks.next()
                && connector(&tokens[first], true)
                && self
                    .adjacent(&tokens[first..second], Side::After, true)
                    .width
                    > 0
            {
                return (second, second);
            }
            return (first, first);
        }
        // No list marker. Reserve a linked prefix or suffix for its
        // model, but never pick a side for a bare "A Provider B".
        let prefix = self.adjacent(gap, Side::Before, false).width;
        let suffix = self.adjacent(gap, Side::After, false).width;
        match (prefix == gap.len(), suffix == gap.len()) {
            (true, false) => (end, end),
            (false, true) => (next, next),
            _ => (next - prefix, end + suffix),
        }
    }
}

// List punctuation is a soft separator: "Model, via Provider" is fine. Between
// model mentions, constrain each search to its own side of the list.
fn input(text: &str) -> (Vec<String>, BTreeSet<usize>) {
    let mut tokens = Vec::new();
    let mut separators = BTreeSet::new();
    for (i, chunk) in text.split([',', '，', '、', '&', '+', '|']).enumerate() {
        if i > 0 {
            separators.insert(tokens.len());
        }
        tokens.extend(words(chunk));
    }
    (tokens, separators)
}

pub(super) fn matches_model(supplied: &str, grant: &Grant, option: &ModelOption) -> bool {
    if supplied.is_empty() {
        return true;
    }
    let value = words(supplied);
    [words(&option.model), words(&grant.label)]
        .iter()
        .any(|base| {
            value == *base
                || value.strip_prefix(base.as_slice()).is_some_and(|suffix| {
                    grant
                        .inline_effort
                        .as_ref()
                        .is_some_and(|e| effort_label(&suffix.join(" ")) == effort_label(e))
                })
        })
}

fn effort_label(value: &str) -> String {
    let label = words(value).join(" ");
    if label == "extra high" {
        "xhigh".into()
    } else {
        label
    }
}

// Only an exact, unique spelling from this model's supported efforts may
// cross the provider boundary. Never forward a display string to the CLI.
pub(super) fn effort<'a>(
    grant: &Grant,
    option: &'a ModelOption,
    supplied: &str,
) -> Option<&'a str> {
    let label = effort_label(supplied);
    let mut matches = option.efforts.iter().filter(|e| effort_label(e) == label);
    let value = matches.next()?;
    (matches.next().is_none()
        && grant.efforts.contains(value)
        && grant.inline_effort.as_ref().is_none_or(|e| e == value))
    .then_some(value.as_str())
}

// A level elsewhere in the clause must have an explicit effort marker.
// The marker also supports one shared model with per-task effort settings.
fn marked(tokens: &[String], effort: &str) -> bool {
    let label = effort_label(effort);
    tokens.iter().enumerate().any(|(i, t)| {
        if t != "effort" {
            return false;
        }
        let before = if i >= 2 && tokens[i - 2..i] == ["extra", "high"] {
            Some("xhigh")
        } else {
            i.checked_sub(1).map(|i| tokens[i].as_str())
        };
        let after = if tokens
            .get(i + 1..i + 3)
            .is_some_and(|w| w == ["extra", "high"])
        {
            Some("xhigh")
        } else {
            tokens.get(i + 1).map(String::as_str)
        };
        before == Some(label.as_str()) || after == Some(label.as_str())
    })
}

// Distinguish a compact model/effort expression from ordinary prose such
// as "high priority". Multi-task lists may still specify efforts per ref.
fn attached(after: &[String], efforts: &[String]) -> (Option<String>, usize) {
    let mut i = usize::from(after.first().is_some_and(|w| {
        matches!(w.as_str(), "at" | "with")
            || matches!(w.as_str(), "in" | "using")
                && after.get(1..3).is_some_and(|w| w == ["persistent", "mode"])
    }));
    if after.get(i).is_some_and(|s| s == "reasoning") {
        i += 1;
    }
    let marker = after.get(i).is_some_and(|s| s == "effort");
    if marker {
        i += 1;
    }
    let width = if after.get(i..i + 2).is_some_and(|w| w == ["extra", "high"]) {
        2
    } else {
        1
    };
    let Some(value) = after.get(i..i + width) else {
        return (None, 0);
    };
    let key = effort_label(&value.join(" "));
    let mut end = i + width;
    let suffix = after
        .get(end)
        .is_some_and(|s| s == "effort" || (key == "persistent" && s == "mode"));
    // "Persistent worker" describes assignment lifetime. Only a compact
    // model suffix or an explicit mode/effort marker selects reasoning.
    if key == "persistent"
        && !marker
        && !suffix
        && after.get(end).is_some_and(|s| {
            !s.is_empty()
                && !connector(s, true)
                && !matches!(s.as_str(), "to" | "for" | "and" | "or")
        })
    {
        return (None, 0);
    }
    if suffix {
        end += 1;
    }
    if !marker && !suffix && (i != 0 || after.get(end).is_some_and(|s| s == "priority")) {
        return (None, 0);
    }
    if let Some(matched) = efforts.iter().find(|e| effort_label(e) == key) {
        (Some(matched.clone()), end)
    } else if marker
        || suffix
        || matches!(
            key.as_str(),
            "minimal" | "low" | "medium" | "high" | "xhigh" | "ultra" | "max" | "persistent"
        )
    {
        // An explicitly named unsupported level must not silently become a default.
        (Some(key), end)
    } else {
        (None, 0)
    }
}

// Recover only a complete, positive, single-model directive from this
// exact human turn. Quoted instructions, alternatives, requests to choose,
// additional controls and unrelated prose do not have this shape.
fn directive(
    text: &str,
    before: &[String],
    after: &[String],
    qualified: bool,
) -> Option<Directive> {
    if text
        .chars()
        .any(|c| !c.is_alphanumeric() && !c.is_whitespace() && !"-_/.:,@+".contains(c))
    {
        return None;
    }
    let mut head = before.iter().map(String::as_str).peekable();
    let _ = head.next_if_eq(&"please");
    let _ = head.next_if(|s| {
        matches!(
            *s,
            "use" | "spawn" | "delegate" | "start" | "run" | "launch"
        ) || qualified && *s == "create"
    });
    if !head.all(|s| link(s, qualified) || s == "one") {
        return None;
    }
    let tail = after.strip_suffix(&[String::new()]).unwrap_or(after);
    let mut tail = tail.iter().map(String::as_str);
    match (tail.next(), tail.next(), tail.next(), tail.next()) {
        (None, None, None, None) => Some(Directive::Single),
        (Some("for"), Some("task"), Some(id), None) if !id.is_empty() => {
            Some(Directive::Task(id.into()))
        }
        _ => None,
    }
}

#[cfg(test)]
pub(super) fn parse(source: &str, text: &str, catalog: &[ModelOption]) -> Vec<Grant> {
    index(source, text, catalog, |_| None)
}

type Names<'a> = BTreeMap<Vec<String>, Vec<&'a ModelOption>>;

pub(super) fn names<'a, 'b>(
    catalog: &'a [ModelOption],
    display: impl Fn(&ModelOption) -> Option<&'b str>,
) -> Names<'a> {
    let mut names: BTreeMap<Vec<String>, Vec<&ModelOption>> = BTreeMap::new();
    for option in catalog {
        for name in aliases(&option.model)
            .into_iter()
            .chain(display(option).map(words))
        {
            if name.is_empty() || name.iter().any(String::is_empty) {
                continue;
            }
            let list = names.entry(name).or_default();
            if !list.contains(&option) {
                list.push(option);
            }
        }
    }
    names
}

// Recheck both the original identity and the live alias set. A renamed
// or newly overlapping display label cannot authorize another account.
pub(super) fn current<'a>(grant: &Grant, names: &Names<'a>) -> Vec<&'a ModelOption> {
    let Some(options) = names.get(&words(&grant.label)) else {
        return vec![];
    };
    let matches: Vec<_> = options
        .iter()
        .copied()
        .filter(|o| grant.provider.as_ref().is_none_or(|v| v == &o.provider))
        .collect();
    if matches.iter().all(|o| grant.options.contains(&o.id)) {
        matches
    } else {
        vec![]
    }
}

pub(super) fn index<'a>(
    source: &str,
    text: &str,
    catalog: &[ModelOption],
    display: impl Fn(&ModelOption) -> Option<&'a str>,
) -> Vec<Grant> {
    let (tokens, separators) = input(text);
    let names = names(catalog, &display);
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
    if spans.is_empty() {
        return vec![];
    }

    let providers = Providers::new(catalog);
    let mut prefix_start = 0;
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
        let before = &tokens[left..start];
        let after = &tokens[end..right];
        let mut efforts: Vec<_> = options
            .iter()
            .flat_map(|o| &o.efforts)
            .cloned()
            .collect::<BTreeSet<_>>()
            .into_iter()
            .collect();
        let (leading_effort, width) = attached(after, &efforts);
        let prefix = providers.adjacent(
            &tokens[left.max(prefix_start)..start],
            Side::Before,
            separators.contains(&start),
        );
        let suffix_start = end + width;
        let suffix_end = if next < tokens.len() {
            let (limit, next_start) = providers.limits(&tokens, &separators, suffix_start, next);
            prefix_start = next_start;
            right.min(limit)
        } else {
            right
        };
        let suffix = providers.adjacent(
            &tokens[suffix_start..suffix_end],
            Side::After,
            separators.contains(&suffix_start),
        );
        // A user can put the effort on either side of a provider
        // qualifier. Never search through another assignment for it.
        let provider_end = suffix_start + suffix.width;
        let (trailing_effort, trailing_width) = if suffix.width > 0 {
            attached(&tokens[provider_end..suffix_end], &efforts)
        } else {
            (None, 0)
        };
        let doubled = leading_effort.is_some() && trailing_effort.is_some();
        let inline_effort = leading_effort.or(trailing_effort);
        let tail = &tokens[provider_end + trailing_width..right];
        let competing = doubled
            || inline_effort.is_some()
                && (tail.iter().any(|s| s == "effort")
                    || tail
                        .first()
                        .is_some_and(|s| matches!(s.as_str(), "and" | "or"))
                        && attached(&tail[1..], &efforts).0.is_some());
        efforts.retain(|e| {
            inline_effort.as_ref() == Some(e)
                || marked(after, e)
                || (previous <= boundary && marked(before, e))
        });
        let mut qualifiers = prefix.ids;
        qualifiers.extend(suffix.ids);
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
        let ids: Vec<_> = options
            .iter()
            .filter(|o| {
                !truncated
                    && !competing
                    && (qualifiers.is_empty()
                        || qualifiers.len() == 1 && qualifiers.contains(o.provider.as_str()))
            })
            .map(|o| o.id.clone())
            .collect();
        let exact = options.iter().any(|o| {
            ids.contains(&o.id)
                && (words(&o.model) == tokens[start..end]
                    || display(o).is_some_and(|name| words(name) == tokens[start..end]))
        });
        // Some providers publish "auto" as a real ID. A generic request
        // for automatic selection does not choose that provider by itself.
        let generic = qualifiers.is_empty() && matches!(label.as_str(), "auto" | "default");
        let direction = if spans.len() == 1 && exact && !generic {
            directive(
                text,
                &tokens[..start - prefix.width],
                &tokens[provider_end + trailing_width..],
                !qualifiers.is_empty(),
            )
        } else {
            None
        };
        grants.push(Grant {
            token: key("route", &[source, &index.to_string(), &label]),
            label,
            boundary,
            span: span.chars().take(512).collect(),
            options: ids,
            efforts,
            inline_effort,
            direction,
            provider: qualifiers
                .first()
                .filter(|_| qualifiers.len() == 1)
                .map(|p| p.to_string()),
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
