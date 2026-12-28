//! Continuations refer to the next retained source, not the host's write
//! counter. A provider delta, a read marker or a message appended while the
//! user browses must not make older pages unreachable.
use super::*;

pub(super) enum Slot<'a> {
    Metadata(Record<'a>),
    Message(&'a Chat, usize),
}

impl<'a> Slot<'a> {
    pub(super) fn record(self) -> Option<Record<'a>> {
        match self {
            Self::Metadata(row) => Some(row),
            Self::Message(chat, index) => message_record(chat, &chat.agent.messages[index]),
        }
    }

    // IDs from a skipped (possibly private) record are never sent in plain
    // text. The ordinal alone is not an identity and cannot redirect a read.
    pub(super) fn continuation(&self, scope: &str) -> String {
        match self {
            Self::Metadata(row) => key(
                "metadata",
                &[scope, &row.origin.conversation_id, row.kind, &row.source],
            ),
            Self::Message(chat, index) => {
                let address = key(
                    "message",
                    &[
                        scope,
                        &chat.agent.target.conversation_id,
                        &chat.agent.messages[*index].id,
                    ],
                );
                format!("{index}.{address}")
            }
        }
    }
}

impl State {
    pub(super) fn search_records<'a>(
        &'a self,
        pin: Option<&'a SearchSelection>,
        before: Option<&str>,
        scope: &str,
    ) -> Result<impl Iterator<Item = Slot<'a>> + 'a, Fault> {
        let stale = || Fault("stale_page", "History changed. Search again.".into());
        let mut metadata = self.metadata_records(pin).map(Slot::Metadata);
        let mut chats = match pin {
            Some(p) => vec![self.chats.get(&p.conversation_id).ok_or_else(stale)?],
            None => {
                // Preserve the stable map order within each group. Sorting by
                // the newest reply would move active chats across a boundary.
                let mut chats: Vec<_> = self.chats.values().collect();
                chats.sort_by_cached_key(|chat| {
                    !self.in_selected_session(&chat.agent.target.conversation_id)
                });
                chats
            }
        };
        let mut first = None;
        let mut resume = None;
        if let Some(token) = before {
            if token.starts_with("metadata-") {
                // Follow the exact address even if an earlier fact was added.
                first = Some(
                    metadata
                        .find(|row| row.continuation(scope) == token)
                        .ok_or_else(stale)?,
                );
            } else {
                let index: usize = token
                    .split_once('.')
                    .and_then(|(n, _)| n.parse().ok())
                    .ok_or_else(stale)?;
                let position = chats
                    .iter()
                    .position(|chat| {
                        chat.agent.messages.get(index).is_some()
                            && Slot::Message(chat, index).continuation(scope) == token
                    })
                    .ok_or_else(stale)?;
                chats.drain(..position);
                resume = Some(index + 1);
            }
        }
        // Jump straight into the addressed vector. Neither earlier chats
        // nor earlier transcript pages are walked to reach an older result.
        let headers = resume.is_none().then_some(metadata).into_iter().flatten();
        let messages = chats.into_iter().flat_map(move |chat| {
            let count = resume.take().unwrap_or(chat.agent.messages.len());
            (0..count)
                .rev()
                .map(move |index| Slot::Message(chat, index))
        });
        Ok(first.into_iter().chain(headers).chain(messages))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn exact_reads_skip_unrelated_history_and_continuations_jump_to_the_addressed_vector() {
        let (_tmp, host, main, _, child) = crate::host::events::tests::fixture();
        let mut state = host.store.state().clone();
        let chat = state.chat(&main).unwrap();
        chat.agent.messages = (0..20_000)
            .map(|n| Message {
                id: n.to_string(),
                role: "assistant".into(),
                text: "Unrelated".into(),
                attachments: vec![],
                timestamp_ms: None,
                status: "completed".into(),
                images: vec![],
                actual_model: None,
            })
            .collect();
        let boundary = Slot::Message(chat, 2).continuation("scope");
        let pin = SearchSelection {
            id: "hit".into(),
            source_id: child.task_id.clone(),
            conversation_id: child.conversation_id.clone(),
        };
        let pinned = state
            .search_records(Some(&pin), None, "scope")
            .map_err(|failure| failure.0)
            .unwrap();
        let mut count = 0;
        for slot in pinned {
            assert_eq!(
                slot.record().unwrap().origin.conversation_id,
                child.conversation_id
            );
            count += 1;
        }
        assert!((1..10).contains(&count));
        let history = state
            .search_records(None, Some(&boundary), "scope")
            .map_err(|failure| failure.0)
            .unwrap();
        assert_eq!(
            history
                .map(|slot| slot.record().unwrap().source)
                .collect::<Vec<_>>(),
            ["2", "1", "0"]
        );
        state.chat(&main).unwrap().agent.messages[2].id = "replaced".into();
        assert!(
            state
                .search_records(None, Some(&boundary), "scope")
                .is_err()
        );
    }
}
