//! Ephemeral lookup in the owner's retained graph. Search never reads provider
//! files, drafts, raw tool data or execution inputs. Neither queries nor results
//! are written back to the store. A result is an address, never a send target.
use super::*;
use regex::RegexBuilder;
use serde_json::{Value, json};
use std::borrow::Cow;

// Yield to normal host traffic even for a miss across many large transcripts.
// The viewer follows scan continuations until it has a page of actual hits.
const SCAN_BYTES: usize = 2 * 1024 * 1024;
const SCAN_ROWS: usize = 4_096;

struct Record<'a> {
    origin: &'a Target,
    source: Cow<'a, str>,
    kind: &'static str,
    speaker: Option<&'static str>,
    text: Cow<'a, str>,
    time: Option<u64>,
}

fn public(text: &str) -> bool {
    !text.contains("\u{2063}MULTPLX_OP:")
        && !text.trim_start().starts_with("[mx-from-")
        && !text
            .chars()
            .any(|c| matches!(c, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}'))
        && !crate::library::skills::sensitive(text)
        && !settings::sensitive(text)
}

fn label(value: &str) -> Option<String> {
    if value.trim().is_empty() || !public(value) {
        return None;
    }
    Some(
        value
            .chars()
            .take(100)
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect(),
    )
}

fn excerpt(text: &str, hit: regex::Match<'_>, radius: usize) -> (String, String, String) {
    let left = &text[..hit.start()];
    let right = &text[hit.end()..];
    let start = left
        .char_indices()
        .rev()
        .nth(radius)
        .map_or(0, |(i, c)| i + c.len_utf8());
    let end = right
        .char_indices()
        .nth(radius)
        .map_or(right.len(), |(i, _)| i);
    let mut prefix = if start == 0 {
        String::new()
    } else {
        "…".into()
    };
    prefix.push_str(&left[start..]);
    let mut suffix = right[..end].to_owned();
    if end < right.len() {
        suffix.push('…');
    }
    (prefix, hit.as_str().to_owned(), suffix)
}

fn message_record<'a>(chat: &'a Chat, m: &'a Message) -> Option<Record<'a>> {
    let speaker = match m.role.as_str() {
        "user" if !chat.routed.contains(&m.id) => Some("You"),
        "assistant" => None,
        _ => return None,
    };
    Some(Record {
        origin: &chat.agent.target,
        source: m.id.as_str().into(),
        kind: "message",
        speaker,
        text: m.text.as_str().into(),
        time: m.timestamp_ms,
    })
}

impl State {
    // Only join the ordinary saved answer with its exact immutable question.
    // Neither provider forms nor other facts sharing a display label qualify.
    fn related_text(&self, row: &Record<'_>) -> Option<String> {
        if !matches!(row.kind, "question" | "decision") {
            return None;
        }
        let fact = self
            .tree
            .fact(&row.source)
            .filter(|f| f.origin == *row.origin)?;
        let text = if row.kind == "question" {
            self.tree.saved_answer(fact)?
        } else {
            &self.tree.decision_links(fact)?.asked.envelope.summary
        };
        if !public(text) {
            return None;
        }
        let mut clipped: String = text.chars().take(1_024).collect();
        if clipped.len() < text.len() {
            clipped.push('…');
        }
        Some(clipped)
    }

    fn metadata_records<'a>(
        &'a self,
        pin: Option<&'a SearchSelection>,
    ) -> impl Iterator<Item = Record<'a>> + 'a {
        // Pinned reads start at the addressed chat and immutable fact. No
        // title, assignment or transcript in another session is visited.
        let subject = pin.and_then(|p| self.chats.get(&p.conversation_id));
        let sessions = pin
            .is_none()
            .then(|| self.tree.session_roots())
            .into_iter()
            .flatten()
            .chain(
                subject
                    .filter(|c| c.agent.target.is_main())
                    .map(|c| c.agent.target.conversation_id.as_str()),
            )
            .filter_map(|id| {
                let chat = self.chats.get(id)?;
                let title = chat.session_title();
                Some(Record {
                    origin: &chat.agent.target,
                    source: id.into(),
                    kind: "session",
                    speaker: None,
                    time: self.tree.last_admission(id),
                    text: if title.is_empty() {
                        "New session".into()
                    } else {
                        title.into()
                    },
                })
            });
        let agents = pin
            .is_none()
            .then(|| self.chats.values())
            .into_iter()
            .flatten()
            .chain(subject)
            .flat_map(|chat| {
                let agent = &chat.agent;
                let origin = &agent.target;
                let record = |kind, text| Record {
                    origin,
                    source: origin.task_id.as_str().into(),
                    kind,
                    text,
                    speaker: None,
                    time: self.tree.accepted_at(origin).ok().flatten(),
                };
                let assignment = self.tree.item(origin).ok().flatten();
                // The latest scope lives on the assignment. Preserve prior
                // public revisions, including the original assignment event.
                let earlier = self
                    .tree
                    .task(origin)
                    .ok()
                    .flatten()
                    .into_iter()
                    .flat_map(|task| task.briefs.iter().rev())
                    .filter(move |brief| brief.revision != origin.revision)
                    .map(move |brief| Record {
                        origin,
                        kind: "task",
                        speaker: None,
                        source: key("brief", &[&origin.task_id, &brief.revision.to_string()])
                            .into(),
                        text: brief.scope.as_str().into(),
                        time: None,
                    });
                let pending = chat
                    .queue
                    .direct_pending()
                    .filter(move |m| !chat.routed.contains(&m.id))
                    .map(move |m| Record {
                        origin,
                        kind: "message",
                        speaker: Some("You"),
                        source: m.id.as_str().into(),
                        text: m.text.as_str().into(),
                        time: None,
                    });
                std::iter::once(record("agent", agent.name.as_str().into()))
                    .chain(assignment.map(|item| record("task", item.text.as_str().into())))
                    .chain(assignment.map(|_| record("task_id", origin.task_id.as_str().into())))
                    .chain(earlier)
                    .chain(pending)
            });
        // These are the original public Inbox facts, not relay copies or
        // provider prompts. An ordinary saved answer is a human decision.
        let source = pin.and_then(|p| p.source_id.as_deref());
        let facts = source
            .is_none()
            .then(|| self.tree.facts())
            .into_iter()
            .flatten()
            .chain(source.and_then(|id| self.tree.fact(id)))
            .filter_map(|fact| {
                let e = &fact.envelope;
                let entry = Entry::fact(fact);
                let speaker = match entry.kind {
                    "decision" => Some("You"),
                    "cancellation" if fact.declined_by_user() => Some("You"),
                    "delivery"
                        if e.artifact
                            .as_deref()
                            .is_some_and(|id| self.accepted_by_user(id)) =>
                    {
                        Some("You")
                    }
                    "question" | "progress" | "reply" => None,
                    "result"
                        if e.artifact
                            .as_ref()
                            .is_some_and(|id| self.ledger.user_reply(id)) =>
                    {
                        Some("You")
                    }
                    "result"
                        if e.artifact
                            .as_ref()
                            .is_some_and(|id| self.ledger.service_authored(id)) =>
                    {
                        Some("Multplx")
                    }
                    "result" => None,
                    "failed" | "blocked"
                        if matches!(self.history.reporter(fact), Some(Reporter::Agent)) =>
                    {
                        None
                    }
                    "failed" | "blocked" | "delivery" | "cancellation" | "retirement" | "note" => {
                        Some("Multplx")
                    }
                    _ => return None,
                };
                Some(Record {
                    origin: &fact.origin,
                    source: e.message_id.as_str().into(),
                    kind: entry.kind,
                    speaker,
                    time: entry.stamp_ns.and_then(timestamp_ms),
                    text: e.summary.as_str().into(),
                })
            });
        // A provider prompt may include command arguments or a form. Only
        // search the public decision, without copying any of the input.
        let permissions = self
            .history
            .permissions
            .iter()
            .filter(move |(_, p)| pin.is_none_or(|s| p.origin.conversation_id == s.conversation_id))
            .map(|(id, prompt)| {
                let (source, speaker, text, time) = match prompt.choice {
                    Some((choice, ns)) => {
                        let text = match choice {
                            PermissionChoice::Approved => "Approved request",
                            PermissionChoice::Denied => "Denied request",
                            PermissionChoice::Once => "Approved tool once",
                            PermissionChoice::Session => "Approved tool for this session",
                        };
                        (
                            Cow::Owned(key("choice", &[id])),
                            "You",
                            text,
                            Some(ns / 1_000_000),
                        )
                    }
                    None => (
                        Cow::Borrowed(id.as_str()),
                        "Provider",
                        "Permission requested",
                        prompt.requested_ns.map(|n| n / 1_000_000),
                    ),
                };
                Record {
                    origin: &prompt.origin,
                    source,
                    kind: "permission",
                    speaker: Some(speaker),
                    time,
                    text: text.into(),
                }
            });
        let reviews = self
            .application_reviews()
            .filter(move |r| pin.is_none_or(|s| r.origin.conversation_id == s.conversation_id))
            .map(|review| Record {
                origin: review.origin,
                source: key("application", &[review.id]).into(),
                kind: "application",
                speaker: Some("Multplx"),
                time: review.time_ms,
                text: review.search_label().into(),
            });
        sessions
            .chain(agents)
            .chain(facts)
            .chain(permissions)
            .chain(reviews)
    }

    fn search_records<'a>(
        &'a self,
        pin: Option<&'a SearchSelection>,
    ) -> impl Iterator<Item = Record<'a>> + 'a {
        let chats: Vec<_> = match pin {
            Some(p) => self.chats.get(&p.conversation_id).into_iter().collect(),
            None => self.chats.values().collect(),
        };
        let messages = chats.into_iter().flat_map(|chat| {
            chat.agent
                .messages
                .iter()
                .rev()
                .filter_map(move |m| message_record(chat, m))
        });
        self.metadata_records(pin).chain(messages)
    }

    pub(super) fn search_workspace(
        &self,
        target: &Target,
        query: &str,
        before: Option<&str>,
        limit: u16,
        selected: Option<&SearchSelection>,
        cursor: u64,
    ) -> Result<Value, Fault> {
        let query = query.trim();
        let stale = || Fault("stale_page", "History changed. Search again.".into());
        if !target.is_main()
            || target.conversation_id != self.selected_session()
            || query.is_empty()
            || query.len() > 256
            || !(1..=40).contains(&limit)
            || selected.is_some_and(|pin| !self.in_selected_session(&pin.conversation_id))
        {
            return Err(stale());
        }
        // Never interpret the user's query as a pattern or expose it in a
        // continuation. Stable offsets apply to one committed image only.
        let pattern = RegexBuilder::new(&regex::escape(query))
            .case_insensitive(true)
            .build()
            .map_err(|_| stale())?;
        let page_key = key(
            "search",
            &[
                &target.owner_id,
                &target.home_id,
                &target.conversation_id,
                &cursor.to_string(),
                query,
            ],
        );
        let start = match before {
            None => 0,
            Some(token) => token
                .strip_prefix(&page_key)
                .and_then(|n| n.parse::<usize>().ok())
                .filter(|n| *n > 0)
                .ok_or_else(stale)?,
        };
        let mut records = self
            .search_records(selected)
            .enumerate()
            .skip(start)
            .peekable();
        if start != 0 && records.peek().is_none() {
            return Err(stale());
        }
        let projects = self.projects.list();
        let mut rows = Vec::new();
        let mut next_before = None;
        let mut detail = None;
        let mut bytes = 0;
        let mut partial = false;
        let mut titles = BTreeMap::<&str, String>::new();
        for (offset, row) in records {
            if let Some(pin) = selected {
                if row.origin.conversation_id != pin.conversation_id
                    || pin.source_id.as_deref().is_some_and(|id| id != row.source)
                {
                    continue;
                }
            } else if rows.len() == limit as usize
                || offset - start >= SCAN_ROWS
                || bytes >= SCAN_BYTES
            {
                next_before = Some(format!("{page_key}{offset}"));
                break;
            }
            bytes += row.text.len();
            let Some(found) = pattern.find(&row.text) else {
                continue;
            };
            if !public(&row.text) || !public(&row.source) {
                continue;
            }
            let cid = &row.origin.conversation_id;
            let Some(session) = self.session_of(cid) else {
                partial = true;
                continue;
            };
            let (Some(chat), Some(root)) = (self.chats.get(cid), self.chats.get(session)) else {
                partial = true;
                continue;
            };
            // Don't expose a credential split by clipping the session title.
            if row.kind == "session" && !public(root.session_preview()) {
                continue;
            }
            let subject = &chat.agent.target;
            if subject.home_id != row.origin.home_id
                || subject.task_id != row.origin.task_id
                || !root.agent.target.is_main()
                || row.source.is_empty()
                || row.source.len() > 512
                || row
                    .source
                    .chars()
                    .any(|c| c.is_whitespace() || c.is_control())
            {
                partial = true;
                continue;
            }
            // Hash an immutable address and the reviewed content. Rebind only
            // to the same assignment. A new execution alone is not a new chat.
            let event_origin = match row.kind {
                "agent" | "session" | "task" | "task_id" | "message" => String::new(),
                _ => crate::tools::digest(&row.origin),
            };
            let id = key(
                "hit",
                &[
                    &target.owner_id,
                    session,
                    cid,
                    &subject.home_id,
                    &subject.task_id,
                    &subject.attempt_id,
                    &subject.generation.to_string(),
                    &subject.revision.to_string(),
                    &event_origin,
                    row.kind,
                    &row.source,
                    &row.text,
                ],
            );
            if selected.is_some_and(|pin| pin.id != id) {
                continue;
            }
            let title = titles.entry(session).or_insert_with(|| {
                if public(root.session_preview()) {
                    label(&root.session_title()).unwrap_or_else(|| "New session".into())
                } else {
                    "Session".into()
                }
            });
            let name = label(&chat.agent.name).unwrap_or_else(|| "Agent".into());
            let project = projects
                .iter()
                .find(|p| !subject.is_main() && chat.agent.project_id.as_ref() == Some(&p.id))
                .and_then(|p| label(&p.name));
            let (prefix, matched, suffix) = excerpt(&row.text, found, 54);
            let hit = json!({
                "id": id, "session_id": session, "conversation_id": cid, "source_id": row.source,
                "kind": row.kind, "speaker": row.speaker.unwrap_or(&name), "agent_name": name,
                "session_title": title, "project_name": project, "timestamp_ms": row.time,
                "prefix": prefix, "matched": matched, "suffix": suffix,
            });
            if selected.is_some() {
                if detail.is_some()
                    || (row.kind == "message"
                        && chat
                            .agent
                            .messages
                            .iter()
                            .map(|m| &m.id)
                            .chain(chat.queue.direct_pending().map(|m| &m.id))
                            .filter(|id| id.as_str() == row.source)
                            .nth(1)
                            .is_some())
                {
                    return Err(stale());
                }
                let (before, exact, after) = excerpt(&row.text, found, 8_192);
                let text = before + &exact + &after;
                detail = Some(json!({
                    "hit": hit, "target": subject, "text": text, "truncated": text != row.text,
                    "related_text": self.related_text(&row),
                }));
            } else {
                rows.push(hit);
            }
        }
        if selected.is_some() && detail.is_none() {
            return Err(stale());
        }
        Ok(json!({
            "owner_id": target.owner_id, "home_id": target.home_id, "workspace_session_id": target.conversation_id,
            "cursor": cursor, "rows": rows, "next_before": next_before, "partial": partial, "selected": detail,
        }))
    }
}
