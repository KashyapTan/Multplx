//! The selected session owns this read model. Build from the retained public
//! transcript before wire clipping, never from provider history or the global
//! session directory. A new owner rebuilds it from the same durable inputs.
use super::*;
use crate::pull_requests::links;
use crate::tools::digest;
use std::cell::Ref;

const PAGE_SIZE: usize = 128;

#[derive(Default)]
pub(super) struct Index {
    cursor: Option<u64>,
    session: String,
    chats: BTreeMap<String, Transcript>,
    fact_count: usize,
    facts: Mentions,
    rows: Vec<SessionPullRequest>,
    revision: String,
}

#[derive(Clone, Eq, Ord, PartialEq, PartialOrd)]
struct Source {
    time: u64,
    order: usize,
    conversation: String,
    message: Option<String>,
}

type Mentions = BTreeMap<String, Source>;

fn insert(rows: &mut Mentions, url: String, source: Source) {
    if rows.get(&url).is_none_or(|existing| *existing <= source) {
        rows.insert(url, source);
    }
}

fn message_links(rows: &mut Mentions, chat: &Chat, row: &Message, order: usize) {
    let text = match row.role.as_str() {
        "user" | "assistant" => row.text.as_str(),
        // Count a visible peer mention once, at its original sender.
        // The recipient label and every in-transit copy are excluded.
        "system" if row.id.starts_with("peer-out-") => {
            row.text.split_once('\n').map_or("", |(_, body)| body)
        }
        "system"
            if chat.routed.contains(&row.id)
                && !row.id.starts_with("notice-")
                && !row.id.starts_with("peer-in-") =>
        {
            row.text.as_str()
        }
        _ => return,
    };
    for (url, end) in links(text) {
        // A trailing number split across deltas is not yet a PR number.
        if end == row.text.len()
            && row.role == "assistant"
            && row.status == "sent"
            && chat
                .execution
                .as_ref()
                .is_some_and(|run| chat.agent.provider != "codex" || run.partials.contains(&row.id))
        {
            continue;
        }
        let message = (row.id.len() <= 256
            && !crate::pull_requests::sensitive(&row.id)
            && row
                .id
                .bytes()
                .all(|c| c.is_ascii_alphanumeric() || b"-_:.".contains(&c)))
        .then(|| row.id.clone());
        insert(
            rows,
            url,
            Source {
                time: row.timestamp_ms.unwrap_or_default(),
                order,
                conversation: chat.agent.target.conversation_id.clone(),
                message,
            },
        );
    }
}

/// Completed transcript text is append-only. Cache only identifiers from the
/// stable prefix. Re-evaluate the in-progress suffix on a new host cursor so
/// replacement text can remove as well as introduce a reference.
#[derive(Default)]
struct Transcript {
    settled: usize,
    references: Mentions,
}

impl Transcript {
    fn collect(&mut self, chat: &Chat, rows: &mut Mentions) {
        let messages = &chat.agent.messages;
        if messages.len() < self.settled {
            *self = Self::default();
        }
        for row in &messages[self.settled..] {
            if row.role == "assistant" && row.status == "sent" {
                break;
            }
            message_links(&mut self.references, chat, row, self.settled);
            self.settled += 1;
        }
        for (url, source) in &self.references {
            insert(rows, url.clone(), source.clone());
        }
        for (n, row) in messages.iter().enumerate().skip(self.settled) {
            message_links(rows, chat, row, n);
        }
        let conversation = &chat.agent.target.conversation_id;
        for (url, time) in &chat.created_pulls {
            if links(url).any(|(canonical, _)| canonical == *url) {
                insert(
                    rows,
                    url.clone(),
                    Source {
                        time: *time,
                        order: 0,
                        conversation: conversation.clone(),
                        message: None,
                    },
                );
            }
        }
        // Submitted assignment and user messages can be waiting for a busy
        // provider. Queue edits and removals must not enter the stable cache.
        let mut queued = |id: &str, text: &str| {
            if !((id.starts_with("notice-") || id.starts_with("peer-in-"))
                && chat.routed.contains(id))
            {
                for (url, _) in links(text) {
                    insert(
                        rows,
                        url,
                        Source {
                            time: u64::MAX,
                            order: 0,
                            conversation: conversation.clone(),
                            message: None,
                        },
                    );
                }
            }
        };
        for item in chat.queue.pending_messages() {
            queued(&item.id, &item.text);
        }
        if let Some(active) = chat.queue.active()
            && chat.execution.as_ref().is_none_or(|run| !run.submitted)
        {
            queued(&active.message.id, &active.message.text);
        }
    }
}

impl Index {
    fn update(&mut self, state: &State, cursor: u64, owner: &str) {
        let session = state.selected_session();
        if self.session != session {
            *self = Self {
                session: session.to_owned(),
                ..Self::default()
            };
        }
        if self.cursor == Some(cursor) {
            return;
        }
        // Immutable coordinator facts grow on reports, not on streamed deltas.
        let fact_count = state.tree.facts().count();
        if self.fact_count != fact_count {
            self.facts = Self::collect_facts(state);
            self.fact_count = fact_count;
        }
        let mut mentions = self.facts.clone();
        for (cid, chat) in &state.chats {
            if !chat.agent.target.is_side_chat() && state.in_selected_session(cid) {
                self.chats
                    .entry(cid.clone())
                    .or_default()
                    .collect(chat, &mut mentions);
            }
        }
        let mut ordered: Vec<_> = mentions.into_iter().collect();
        ordered.sort_by(|a, b| b.1.cmp(&a.1));
        let rows: Vec<_> = ordered
            .into_iter()
            .map(|(url, source)| SessionPullRequest {
                url,
                conversation_id: source.conversation,
                message_id: source.message,
            })
            .collect();
        if self.revision.is_empty() || rows != self.rows {
            self.revision = digest(&("session-pulls/v1", owner, session, &rows));
            self.rows = rows;
        }
        self.cursor = Some(cursor);
    }

    // Includes progress, questions, answers and verified evidence summaries,
    // including facts the parent hasn't yet opened. Permission requests and
    // application approval arguments are separate, private sources.
    fn collect_facts(state: &State) -> Mentions {
        let mut mentions = Mentions::new();
        for fact in state.tree.facts() {
            let cid = &fact.origin.conversation_id;
            if !state.in_selected_session(cid) {
                continue;
            }
            for (url, _) in links(&fact.envelope.summary) {
                let time = events::fact_stamp_ns(fact)
                    .and_then(|ns| u64::try_from(ns / 1_000_000).ok())
                    .unwrap_or_default();
                insert(
                    &mut mentions,
                    url,
                    Source {
                        time,
                        order: 0,
                        conversation: cid.clone(),
                        message: None,
                    },
                );
            }
        }
        mentions
    }
}

impl Host {
    fn selected_pulls(&self) -> Ref<'_, Index> {
        self.session_pulls.borrow_mut().update(
            self.store.state(),
            self.store.cursor(),
            &self.store.lease().owner_id,
        );
        self.session_pulls.borrow()
    }

    pub(super) fn describe_session_pulls(&self, snapshot: &mut Snapshot) {
        let index = self.selected_pulls();
        // An authoritative empty index must not trigger legacy re-parsing of
        // partial assistant text or system activity on the app side.
        snapshot.session_pull_request_count = Some(index.rows.len());
        snapshot.session_pull_request_revision = Some(index.revision.clone());
    }

    pub(super) fn fill_session_pulls(&self, snapshot: &mut Snapshot, room: usize) {
        let mut remaining = room.saturating_sub(r#","session_pull_requests":[]"#.len());
        for row in self.session_pulls.borrow().rows.iter().take(PAGE_SIZE) {
            let size = serde_json::to_vec(row).map_or(MAX_FRAME_BYTES, |bytes| bytes.len() + 1);
            if size > remaining {
                break;
            }
            remaining -= size;
            snapshot.session_pull_requests.push(row.clone());
        }
    }

    pub(super) fn read_session_pulls(
        &self,
        id: String,
        target: &Target,
        revision: &str,
        offset: usize,
    ) -> Result<Reply, Fault> {
        let index = self.selected_pulls();
        if !target.is_main()
            || index.session != target.conversation_id
            || index.revision != revision
            || offset >= index.rows.len()
        {
            return Err(Fault(
                "stale_target",
                "Session pull requests changed. Refresh the list.".into(),
            ));
        }
        let end = (offset + PAGE_SIZE).min(index.rows.len());
        Ok(Reply::Settings {
            id,
            value: serde_json::json!({
                "home_id": target.home_id, "owner_id": target.owner_id,
                "workspace_session_id": index.session, "revision": revision, "offset": offset,
                "count": index.rows.len(), "rows": &index.rows[offset..end],
            }),
        })
    }
}
