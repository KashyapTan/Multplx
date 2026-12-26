//! On-demand reads from one committed revision. These do not run Git,
//! contact a provider, advance receipts, or change Inbox reading state.
use super::*;

/// The main conversation stores the mutable default project, never the
/// historical owner of its questions. Only child assignments have a binding.
fn record_project(chat: &Chat) -> Option<&str> {
    if chat.agent.target.is_main() {
        None
    } else {
        chat.agent.project_id.as_deref()
    }
}

pub(super) struct Read<'a> {
    target: &'a Target,
    project: Option<&'a str>,
    before: Option<&'a str>,
    limit: usize,
    cursor: u64,
}

impl<'a> Read<'a> {
    pub(super) fn new(
        target: &'a Target,
        project: Option<&'a str>,
        before: Option<&'a str>,
        limit: u16,
        cursor: u64,
    ) -> Result<Self, Fault> {
        if !target.is_main() || !(1..=40).contains(&limit) {
            return Err(Fault(
                "invalid_request",
                "Choose the current workspace and a valid page size.".into(),
            ));
        }
        Ok(Self {
            target,
            project,
            before,
            limit: usize::from(limit),
            cursor,
        })
    }

    fn includes(&self, state: &State, chat: &Chat) -> bool {
        state.same_session(self.target, &chat.agent.target)
            && (self.project.is_none() || record_project(chat) == self.project)
    }

    fn page<T: Serialize, S>(
        &self,
        kind: &str,
        records: impl Iterator<Item = (String, S)>,
        project: impl Fn(S) -> Result<T, Fault>,
    ) -> Result<RecordPage<T>, Fault> {
        let mut page = RecordPage {
            owner_id: self.target.owner_id.clone(),
            home_id: self.target.home_id.clone(),
            cursor: self.cursor,
            project_id: self.project.map(str::to_owned),
            rows: Vec::new(),
            next_before: None,
        };
        let prefix = key(
            "records",
            &[
                &page.owner_id,
                &page.home_id,
                &self.target.conversation_id,
                &self.cursor.to_string(),
                kind,
                self.project.unwrap_or(""),
            ],
        );
        let mut records = records;
        if let Some(token) = self.before
            && token
                .strip_prefix(&prefix)
                .is_none_or(|last| !records.any(|(id, _)| id == last))
        {
            return Err(Fault("stale_page", "Reload this record list.".into()));
        }
        let mut bytes = serde_json::to_vec(&page).map_err(|e| e.to_string())?.len() + 4096;
        let mut last = None;
        for (id, record) in records {
            if page.rows.len() == self.limit {
                page.next_before = last;
                break;
            }
            let row = project(record)?;
            bytes += serde_json::to_vec(&row).map_err(|e| e.to_string())?.len() + 1;
            if bytes > MAX_FRAME_BYTES {
                if last.is_none() {
                    return Err(Fault(
                        "frame_limit",
                        "A record exceeds the frame limit.".into(),
                    ));
                }
                page.next_before = last;
                break;
            }
            last = Some(format!("{prefix}{id}"));
            page.rows.push(row);
        }
        Ok(page)
    }
}

impl State {
    fn dependency(&self, read: &Read<'_>, pin: &Target) -> Dependency {
        let Some(chat) = self.chats.get(&pin.conversation_id).filter(|c| {
            read.includes(self, c)
                && c.agent.target.home_id == pin.home_id
                && c.agent.target.task_id == pin.task_id
        }) else {
            return Dependency {
                pin: None,
                status: DependencyStatus::Unknown,
                current_state: None,
            };
        };
        let current = &chat.agent.target;
        let state = self.tree.state(current).ok();
        let status = if !same_assignment(current, pin) {
            DependencyStatus::Stale
        } else if state.is_none() {
            DependencyStatus::Unknown
        } else if self.tree.current_completion(pin) {
            DependencyStatus::Satisfied
        } else {
            DependencyStatus::Pending
        };
        Dependency {
            pin: Some(pin.clone()),
            status,
            current_state: state.map(str::to_owned),
        }
    }

    pub(super) fn dependencies_page(
        &self,
        read: Read<'_>,
    ) -> Result<RecordPage<DependencyRow>, Fault> {
        let assignments = self.chats.iter().filter_map(|(id, chat)| {
            let target = &chat.agent.target;
            if !read.includes(self, chat)
                || chat.agent.archived
                || !matches!(self.tree.state(target), Ok("idle" | "blocked"))
                || self
                    .tree
                    .pinned_dependencies(target)
                    .is_ok_and(|pins| pins.is_empty())
            {
                return None;
            }
            Some((id.clone(), chat))
        });
        read.page("dependencies", assignments, |chat| {
            let target = &chat.agent.target;
            let pins = self.tree.pinned_dependencies(target)?;
            let paused = chat.projected_open_queue_paused(self);
            Ok(DependencyRow {
                target: target.clone(),
                project_id: record_project(chat).map(str::to_owned),
                prerequisites: pins.iter().map(|pin| self.dependency(&read, pin)).collect(),
                gate: self.tree.admission_gate(target)?,
                paused,
                queue_ready: !paused && chat.queue.ready(),
            })
        })
    }

    pub(super) fn decisions_page(&self, read: Read<'_>) -> Result<RecordPage<DecisionRow>, Fault> {
        let mut rows: Vec<_> = self
            .tree
            .facts()
            .filter(|fact| fact.envelope.kind == "human-decision")
            .filter_map(|fact| {
                let chat = self.chats.get(&fact.origin.conversation_id)?;
                let target = &chat.agent.target;
                (read.includes(self, chat)
                    && target.home_id == fact.origin.home_id
                    && target.task_id == fact.origin.task_id)
                    .then(|| (Entry::fact(fact), fact, chat))
            })
            .collect();
        rows.sort_unstable_by(|(a, ..), (b, ..)| {
            b.stamp_ns.cmp(&a.stamp_ns).then_with(|| b.id.cmp(&a.id))
        });
        let records = rows
            .into_iter()
            .map(|(entry, fact, chat)| (entry.id.clone(), (entry, fact, chat)));
        read.page("decisions", records, |(entry, fact, chat)| {
            let links = self.tree.decision_links(fact).ok_or_else(|| {
                Fault(
                    "incomplete_history",
                    "A linked decision record is unavailable.".into(),
                )
            })?;
            let question = self.project_entry(
                Entry::fact(links.asked),
                std::slice::from_ref(&links.question),
            );
            Ok(DecisionRow {
                question,
                decision: self.project_entry(entry, &[]),
                reply: links.reply.map(|f| self.project_entry(Entry::fact(f), &[])),
                submitted: links.submitted,
                choices: links.question.choices,
                project_id: record_project(chat).map(str::to_owned),
                task_name: chat.agent.name.clone(),
            })
        })
    }
}
