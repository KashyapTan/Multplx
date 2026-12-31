//! The app receives a compact first page with every snapshot. Page anchors
//! use immutable creation order, so completion and new messages cannot move a
//! session past the cursor. A changed owner or selection invalidates the read.
use super::*;

const PAGE_SIZE: usize = 64;

pub(in crate::host) struct Page {
    rows: Vec<WorkspaceSession>,
    before: Option<String>,
    active: usize,
    pending: usize,
}

fn anchor(current: &Target, last: &str) -> String {
    key(
        "history",
        &[&current.owner_id, &current.conversation_id, last],
    )
}

impl Page {
    pub(in crate::host) fn install(self, snapshot: &mut Snapshot) {
        snapshot.workspace_background_active_count = Some(self.active);
        snapshot.workspace_background_pending_count = Some(self.pending);
        snapshot.workspace_sessions = self.rows;
        snapshot.workspace_sessions_before = self.before;
    }
}

impl Snapshot {
    /// Shorten the first page before clipping messages. Keep the selected
    /// row even for a full transcript and publish the new continuation.
    pub(in crate::host) fn shrink_session_page(&mut self, mut excess: usize) -> bool {
        if self.workspace_sessions.len() <= 1 {
            return false;
        }
        // Allow for a new continuation field and its opaque anchor.
        excess = excess.saturating_add(128);
        while excess > 0 && self.workspace_sessions.len() > 1 {
            let row = self.workspace_sessions.pop().expect("nonempty page");
            let saved = serde_json::to_vec(&row).map_or(1, |data| data.len() + 1);
            excess = excess.saturating_sub(saved);
        }
        if let (Some(main), Some(last)) = (self.agents.first(), self.workspace_sessions.last()) {
            self.workspace_sessions_before = Some(anchor(&main.target, &last.id));
        }
        true
    }
}

impl Chat {
    pub(in crate::host) fn opening_message(&self) -> Option<(&str, &str)> {
        self.agent
            .messages
            .iter()
            .find(|m| m.role == "user")
            .map(|m| (m.id.as_str(), m.text.as_str()))
            .or_else(|| {
                self.queue
                    .first_direct_message()
                    .map(|m| (m.id.as_str(), m.text.as_str()))
            })
    }

    pub(in crate::host) fn session_preview(&self) -> &str {
        self.opening_message().map_or("", |(_, text)| text)
    }

    /// Keep stable Thread N labels in peer lists, shared handles and provider input.
    pub(in crate::host) fn display_name(&self) -> std::borrow::Cow<'_, str> {
        if self.agent.target.is_worker_thread()
            && (self.saved_title().is_some() || events::search::public(self.session_preview()))
        {
            let title = self.session_title();
            if !title.is_empty() {
                return title.into();
            }
        }
        self.agent.name.as_str().into()
    }

    pub(in crate::host) fn session_title(&self) -> String {
        if let Some(title) = self.saved_title() {
            return title.to_owned();
        }
        // Pre-existing histories retain their original title.
        self.session_preview()
            .trim()
            .chars()
            .take(80)
            .map(|c| if c.is_control() { ' ' } else { c })
            .collect()
    }
}

impl State {
    pub(in crate::host) fn session_page(&self, after: Option<&str>) -> Page {
        let selected = self.selected_session();
        let mut roots =
            std::iter::once(selected).chain(self.tree.session_roots().filter(|&id| id != selected));
        if let Some(boundary) = after {
            let _ = roots.find(|&id| id == boundary);
        }
        let ids: Vec<_> = roots.by_ref().take(PAGE_SIZE).collect();
        let before = roots
            .next()
            .and_then(|_| ids.last())
            .map(|id| anchor(&self.chats[selected].agent.target, id));
        let mut sessions = BTreeMap::new();
        for &id in &ids {
            let chat = &self.chats[id];
            let title = chat.session_title();
            sessions.insert(
                id,
                WorkspaceSession {
                    id: id.to_owned(),
                    title: if title.is_empty() {
                        "New session".into()
                    } else {
                        title
                    },
                    updated_at_ms: self.tree.last_admission(id).unwrap_or_default(),
                    active_count: 0,
                    pending_count: 0,
                },
            );
        }
        // Aggregates cover even the pages that have not been opened, so quit
        // and update prompts never depend on scrolling to a live branch.
        let mut active = 0;
        let mut pending = 0;
        for (cid, chat) in &self.chats {
            let Some(id) = self.session_of(cid) else {
                continue;
            };
            let working = chat.execution.is_some()
                || chat.queue.active().is_some()
                || chat.has_pending_effects()
                || (chat.awaiting_model.is_none() && chat.queue.ready())
                || self.timing.active(&chat.agent.target);
            let mut requests = self.tree.unanswered(cid);
            if requests > 0 && self.check_reporting_route(&chat.agent.target).is_err() {
                requests = 0;
            }
            requests += chat
                .permissions
                .iter()
                .filter(|q| q.status == "pending")
                .count();
            if id != selected {
                active += usize::from(working);
                pending += requests;
            }
            if let Some(row) = sessions.get_mut(id) {
                row.active_count += usize::from(working);
                row.pending_count += requests;
                let latest = chat
                    .agent
                    .messages
                    .iter()
                    .rev()
                    .find_map(|m| m.timestamp_ms)
                    .or_else(|| self.tree.last_admission(cid));
                if let Some(time) = latest {
                    row.updated_at_ms = row.updated_at_ms.max(time);
                }
            }
        }
        for target in self
            .pending_model_parents()
            .chain(self.pending_reviews().map(|r| r.origin))
        {
            let Some(id) = self.session_of(&target.conversation_id) else {
                continue;
            };
            pending += usize::from(id != selected);
            if let Some(row) = sessions.get_mut(id) {
                row.pending_count += 1;
            }
        }
        self.project_session_dates(&mut sessions);
        let rows = ids.iter().filter_map(|id| sessions.remove(id)).collect();
        Page {
            rows,
            before,
            active,
            pending,
        }
    }
}

impl Host {
    pub(in crate::host) fn read_sessions(
        &self,
        id: String,
        target: &Target,
        before: &str,
    ) -> Result<Reply, Fault> {
        let state = self.store.state();
        let stale = || {
            Fault(
                "stale_target",
                "Session history changed. Refresh the list.".into(),
            )
        };
        if !target.is_main() || target.conversation_id != state.selected_session() {
            return Err(stale());
        }
        let after = state
            .tree
            .session_roots()
            .find(|cid| anchor(target, cid) == before)
            .ok_or_else(stale)?;
        let page = state.session_page(Some(after));
        Ok(Reply::Settings {
            id,
            value: serde_json::json!({
                "owner_id": target.owner_id,
                "workspace_session_id": target.conversation_id,
                "cursor": self.store.cursor(),
                "workspace_sessions": page.rows,
                "workspace_sessions_before": page.before,
            }),
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn paging_preserves_the_transcript_and_hidden_work_without_skips_or_double_reads() {
        let tmp = tempfile::tempdir().unwrap();
        let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
        host.connected = true;
        let main = host.snapshot().agents.remove(0).target;
        let mut state = host.store.state().clone();
        let mut added = vec![];
        // Stage all the history at once. Simulate two old roots with activity
        // beyond the first page, one with a decision and one with queued work.
        for index in 0..PAGE_SIZE + 6 {
            added.push(
                state
                    .create_session(host.store.lease(), &index.to_string(), &host.home)
                    .unwrap(),
            );
        }
        let first = state.chats[&added[0]].agent.target.clone();
        let second = state.chats[&added[1]].agent.target.clone();
        state
            .tree
            .ask(&first, "question", "Choose a source")
            .unwrap();
        state
            .chat(&second)
            .unwrap()
            .apply(
                "queued",
                &Command::Send {
                    chat_reference_ids: vec![],
                    target: second.clone(),
                    text: "Original work".into(),
                    attachments: vec![],
                    mode: BusyMode::Queue,
                },
            )
            .unwrap_or_else(|e| panic!("{}", e.1));
        host.store.commit(state).unwrap();
        let snapshot = host.snapshot();
        assert_eq!(snapshot.workspace_sessions.len(), PAGE_SIZE);
        assert_eq!(snapshot.workspace_background_active_count, Some(1));
        assert_eq!(snapshot.workspace_background_pending_count, Some(1));
        assert!(snapshot.questions.is_empty());
        let token = snapshot.workspace_sessions_before.clone().unwrap();
        let request = |before: &str| Request {
            v: VERSION,
            id: "history".into(),
            command: Command::ReadWorkspaceSessions {
                target: main.clone(),
                before: before.into(),
            },
        };
        let read = |host: &mut Host, before: &str| {
            let wire = serde_json::to_vec(&request(before)).unwrap();
            let Reply::Settings { value, .. } = host
                .handle(&Request::decode(&wire).unwrap())
                .unwrap_or_else(|e| panic!("{}", e.1))
            else {
                panic!("missing history")
            };
            assert_eq!(value["owner_id"], main.owner_id);
            assert_eq!(value["workspace_session_id"], MAIN);
            assert_eq!(value["cursor"], host.store.cursor());
            value
        };
        let page = read(&mut host, &token);
        let mut state = host.store.state().clone();
        assert!(state.tree.admit(&second, now() + 60_000).unwrap());
        state.tree.release(&second).unwrap();
        let pad = MAX_FRAME_BYTES - 4096 - serde_json::to_vec(&snapshot).unwrap().len() + 3200;
        state.chat(&main).unwrap().agent.messages.push(Message {
            id: "large".into(),
            timestamp_ms: Some(now()),
            role: "assistant".into(),
            status: "completed".into(),
            text: "x".repeat(pad),
            images: vec![],
            actual_model: None,
            attachments: vec![],
        });
        host.store.commit(state).unwrap();
        let after_dispatch = read(&mut host, &token);
        let ids = |value: &serde_json::Value| {
            value["workspace_sessions"]
                .as_array()
                .unwrap()
                .iter()
                .map(|row| row["id"].as_str().unwrap().to_owned())
                .collect::<Vec<_>>()
        };
        assert_eq!(ids(&page), ids(&after_dispatch));
        let snapshot = host.snapshot();
        assert!(snapshot.workspace_sessions.len() < PAGE_SIZE);
        assert!(serde_json::to_vec(&snapshot).unwrap().len() <= MAX_FRAME_BYTES - 4096);
        assert_eq!(snapshot.agents[0].messages[0].text.len(), pad);
        let mut all: Vec<_> = snapshot
            .workspace_sessions
            .iter()
            .map(|s| s.id.clone())
            .collect();
        let mut next = snapshot.workspace_sessions_before;
        while let Some(token) = next {
            let page = read(&mut host, &token);
            all.extend(ids(&page));
            assert!(all.len() <= added.len() + 1);
            next = page["workspace_sessions_before"].as_str().map(String::from);
        }
        assert_eq!(all.remove(0), MAIN);
        assert_eq!(all, added.into_iter().rev().collect::<Vec<_>>());
        assert!(host.handle(&request("fabricated")).is_err());
        let select = Request {
            v: VERSION,
            id: "back".into(),
            command: Command::SelectWorkspaceSession {
                target: main.clone(),
                expected_workspace_session_id: MAIN.into(),
                workspace_session_id: first.conversation_id.clone(),
            },
        };
        host.handle(&select).unwrap_or_else(|e| panic!("{}", e.1));
        assert_eq!(host.snapshot().questions[0].target, first);
        assert!(host.handle(&request(&token)).is_err());
        assert!(host.read_sessions("later".into(), &first, &token).is_err());
    }
}
