//! The UI projects assignment facts, never per-hop wake receipts. Only an
//! explicit marker command mutates user reading state. No provider effects.
use super::*;
mod outcomes;
mod projection;
mod records;
use crate::coordinator::{Wake, key, same_assignment};
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct History {
    #[serde(default)]
    markers: BTreeMap<String, EventMarker>,
    // A provider removes its prompt from the live controls on resolution.
    // Persist its original binding and subsequent observations separately.
    #[serde(default)]
    permissions: BTreeMap<String, Prompt>,
    // A fallback blocker on failed verification has the same subject as a
    // worker's blocker. Do not infer the author from the envelope sender.
    #[serde(default)]
    issues: BTreeMap<String, Reporter>,
    #[serde(default)]
    turns: BTreeMap<String, Turn>,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
pub(super) enum Reporter {
    Host,
    Agent,
}

#[derive(Clone, Copy, Serialize, Deserialize)]
pub(super) enum Stage {
    Started,
    Settled(Option<Outcome>),
}

#[derive(Clone, Serialize, Deserialize)]
struct Turn {
    origin: Target,
    parent: Option<String>,
    stage: Stage,
    #[serde(default, skip_serializing_if = "std::ops::Not::not")]
    denied: bool,
    observed_ns: u64,
}

#[derive(Clone, Serialize, Deserialize)]
struct Prompt {
    origin: Target,
    parent: Option<String>,
    id: String,
    text: String,
    requested_ns: Option<u64>,
    #[serde(default, deserialize_with = "read_choice")]
    choice: Option<(PermissionChoice, u64)>,
    resolved_ms: Option<u64>,
}

// Older images stored a binary decision. Keep it unscoped, even if the
// prompt text looks like a request for a specific duration.
fn read_choice<'de, D: serde::Deserializer<'de>>(
    input: D,
) -> Result<Option<(PermissionChoice, u64)>, D::Error> {
    #[derive(Deserialize)]
    #[serde(untagged)]
    enum Stored {
        Legacy(bool),
        Typed(PermissionChoice),
    }
    Ok(
        Option::<(Stored, u64)>::deserialize(input)?.map(|(choice, ns)| {
            let choice = match choice {
                Stored::Legacy(true) => PermissionChoice::Approved,
                Stored::Legacy(false) => PermissionChoice::Denied,
                Stored::Typed(choice) => choice,
            };
            (choice, ns)
        }),
    )
}

fn observed_ns() -> u64 {
    u64::try_from(OffsetDateTime::now_utc().unix_timestamp_nanos()).unwrap_or_default()
}

fn permission_id(target: &Target, id: &str) -> String {
    key(
        "permission",
        &[
            &target.home_id,
            &target.attempt_id,
            &target.execution_id,
            target.turn_id.as_deref().unwrap_or_default(),
            id,
        ],
    )
}

impl History {
    pub(super) fn is_empty(&self) -> bool {
        self.markers.is_empty()
            && self.permissions.is_empty()
            && self.issues.is_empty()
            && self.turns.is_empty()
    }

    pub(super) fn issue(&mut self, t: &Target, id: &str, author: Reporter) {
        self.issues
            .entry(key("issue", &[&t.home_id, id]))
            .or_insert(author);
    }

    pub(super) fn turn(&mut self, t: &Target, parent: Option<&str>, stage: Stage, denied: bool) {
        let phase = match stage {
            Stage::Started => "start",
            Stage::Settled(_) => "end",
        };
        let id = key(phase, &[&t.home_id, &t.attempt_id, &t.execution_id]);
        self.turns.entry(id).or_insert_with(|| Turn {
            origin: t.clone(),
            parent: parent.map(str::to_owned),
            stage,
            denied,
            observed_ns: observed_ns(),
        });
    }

    pub(super) fn completed_turn(&self, t: &Target) -> bool {
        let id = key("end", &[&t.home_id, &t.attempt_id, &t.execution_id]);
        self.turns.get(&id).is_some_and(|turn| {
            same_assignment(&turn.origin, t)
                && turn.origin.execution_id == t.execution_id
                && turn.origin.session_id == t.session_id
                && turn.origin.turn_id.is_some()
                && !turn.denied
                && matches!(turn.stage, Stage::Settled(Some(Outcome::Completed)))
        })
    }

    pub(super) fn restore(&mut self, chat: &Chat) {
        // Legacy live or isolated prompts have no known request timestamp.
        for q in chat
            .permissions
            .iter()
            .chain(chat.recovery.iter().flat_map(|r| &r.permissions))
        {
            self.permissions
                .entry(permission_id(&q.target, &q.id))
                .or_insert_with(|| Prompt {
                    origin: q.target.clone(),
                    parent: chat.agent.parent_id.clone(),
                    id: q.id.clone(),
                    text: q.text.clone(),
                    requested_ns: None,
                    choice: None,
                    resolved_ms: None,
                });
        }
    }

    pub(super) fn permission(
        &mut self,
        t: &Target,
        id: &str,
        text: &str,
        parent: Option<&str>,
    ) -> Result<bool, String> {
        let k = permission_id(t, id);
        if let Some(p) = self.permissions.get(&k) {
            if p.origin != *t || p.text != text || p.resolved_ms.is_some() {
                return Err("Conflicting provider permission identity.".into());
            }
            return Ok(false);
        }
        self.permissions.insert(
            k,
            Prompt {
                origin: t.clone(),
                parent: parent.map(str::to_owned),
                id: id.into(),
                text: text.into(),
                requested_ns: Some(observed_ns()),
                choice: None,
                resolved_ms: None,
            },
        );
        Ok(true)
    }

    // Only the dedicated tool-scope prompt encodes a decision. Arbitrary
    // form answers, even the words "session" and "once", remain ephemeral.
    pub(super) fn answer_prompt(&mut self, t: &Target, id: &str, text: &str) -> Result<(), String> {
        let Some(scope) = id.strip_prefix("codex-input.mcp-scope.") else {
            return Ok(());
        };
        let valid = scope.split_once('.').is_some_and(|(digest, attempt)| {
            digest.len() == 64
                && digest
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
                && !attempt.starts_with('0')
                && attempt.bytes().all(|b| b.is_ascii_digit())
                && attempt.parse::<usize>().is_ok()
        });
        if !valid {
            return Err("Invalid Codex tool approval request.".into());
        }
        let choice = match text {
            "once" => PermissionChoice::Once,
            "session" => PermissionChoice::Session,
            _ => return Err("Choose Allow once, Allow for session or Decline.".into()),
        };
        self.record_choice(t, id, choice)
    }

    pub(super) fn decision(&mut self, t: &Target, id: &str, allow: bool) -> Result<(), String> {
        let choice = if allow {
            PermissionChoice::Approved
        } else {
            PermissionChoice::Denied
        };
        self.record_choice(t, id, choice)
    }

    fn record_choice(
        &mut self,
        t: &Target,
        id: &str,
        choice: PermissionChoice,
    ) -> Result<(), String> {
        let prompt = self
            .permissions
            .get_mut(&permission_id(t, id))
            .filter(|p| p.origin == *t && p.choice.is_none() && p.resolved_ms.is_none())
            .ok_or("Permission history changed.")?;
        prompt.choice = Some((choice, observed_ns()));
        Ok(())
    }

    pub(super) fn resolved(&mut self, t: &Target, id: &str) {
        if let Some(prompt) = self
            .permissions
            .get_mut(&permission_id(t, id))
            .filter(|p| p.origin == *t)
        {
            prompt.resolved_ms.get_or_insert_with(now);
        }
    }
}

fn in_scope(scope: Option<&Target>, origin: &Target) -> bool {
    scope.is_none_or(|s| s.conversation_id == origin.conversation_id)
}

impl State {
    fn bound(&self, origin: &Target) -> Option<&Target> {
        let t = &self.chats.get(&origin.conversation_id)?.agent.target;
        (same_assignment(t, origin) && !matches!(self.tree.state(t).ok()?, "cancelled" | "retired"))
            .then_some(t)
    }

    // Ordinary answers require a new turn. Provider decisions instead
    // belong to an existing live turn and remain available to resolve it.
    pub(super) fn inbox_questions(&self) -> Vec<Question> {
        let mut questions = self.tree.questions();
        for q in &mut questions {
            if q.status == "pending" && self.check_reporting_route(&q.target).is_err() {
                q.status = "unavailable".into();
            }
        }
        for chat in self.chats.values() {
            questions.extend(chat.permissions.iter().cloned());
        }
        questions
    }

    fn actionable(&self, q: &Question) -> bool {
        q.status == "pending"
            && self.bound(&q.target) == Some(&q.target)
            && match q.kind.as_str() {
                "question" => {
                    matches!(self.tree.state(&q.target).ok(), Some("idle" | "blocked"))
                        && self.check_reporting_route(&q.target).is_ok()
                }
                "permission" => self.chats[&q.target.conversation_id].queue.state() == "blocked",
                _ => false,
            }
    }

    // The snapshot does not build or sort the feed. The same predicates are
    // used for global, scoped and category-filtered pages.
    pub(super) fn counts(&self, scope: Option<&Target>, questions: &[Question]) -> InboxCounts {
        let mut counts = InboxCounts::default();
        for q in questions
            .iter()
            .filter(|q| in_scope(scope, &q.target) && self.actionable(q))
        {
            if q.kind == "permission" {
                counts.approvals += 1;
            } else {
                counts.questions += 1;
            }
        }
        counts.approvals += self
            .pending_reviews()
            .filter(|p| in_scope(scope, p.origin))
            .count();
        counts.unread_results = self
            .tree
            .facts()
            .filter(|f| {
                let e = &f.envelope;
                e.kind == "done"
                    && in_scope(scope, &f.origin)
                    && !self.history.markers.contains_key(&e.message_id)
                    && e.artifact.as_ref().is_some_and(|id| {
                        self.tree.verified(&f.origin, id)
                            && self
                                .bound(&f.origin)
                                .is_some_and(|t| self.tree.completion(t).ok().flatten() == Some(id))
                    })
            })
            .count();
        counts
    }

    fn task(&self, t: &Target) -> Result<EventTask, String> {
        let chat = &self.chats[&t.conversation_id];
        let item = self.tree.item(t)?;
        let evidence_id = self.tree.completion(t)?.map(String::from);
        Ok(EventTask {
            target: t.clone(),
            parent_id: chat.agent.parent_id.clone(),
            role: chat.agent.role.clone(),
            name: chat.agent.name.clone(),
            text: item.map(|i| i.text.clone()),
            project_id: chat.agent.project_id.clone(),
            accepted_at_ms: self.tree.accepted_at(t)?,
            state: chat.project(self).state,
            verified: evidence_id
                .as_ref()
                .is_some_and(|id| self.tree.verified(t, id)),
            delivered: self.tree.delivered(t)?,
            evidence_id,
            dependencies: self.tree.pinned_dependencies(t)?.to_vec(),
        })
    }
}

#[derive(Clone, Copy)]
enum Source<'a> {
    Fact(&'a Wake),
    Turn(&'a Turn),
    Assignment(&'a Target),
    Permission(&'a Prompt),
    Choice(&'a Prompt, PermissionChoice),
    Application(application::ReviewEvent<'a>),
}

#[derive(Clone)]
struct Entry<'a> {
    id: String,
    source: Source<'a>,
    kind: &'static str,
    category: EventCategory,
    // Keep the precision of coordinator facts until after sorting.
    stamp_ns: Option<i128>,
}

impl<'a> Entry<'a> {
    fn fact(f: &'a Wake) -> Self {
        use EventCategory::*;
        let e = &f.envelope;
        let (kind, category) = match e.kind.as_str() {
            "question" => ("question", Question),
            "done" => ("result", Result),
            "working" => ("progress", Update),
            "blocked" => ("blocked", Update),
            "failed" => ("failed", Update),
            "evidence" => ("evidence", Activity),
            "human-decision" => ("decision", Activity),
            "resolved" => ("reply", Activity),
            "final-disposition" if e.artifact.is_some() => ("delivery", Activity),
            "final-disposition" if f.declined_by_user() || e.summary == "Cancellation accepted" => {
                ("cancellation", Activity)
            }
            "final-disposition" if e.summary == "Retired" => ("retirement", Activity),
            _ => ("note", Activity),
        };
        let stamp = OffsetDateTime::parse(&e.created_at, &Rfc3339)
            .ok()
            .map(|dt| dt.unix_timestamp_nanos());
        Self {
            id: e.message_id.clone(),
            source: Source::Fact(f),
            kind,
            category,
            stamp_ns: stamp,
        }
    }

    fn origin(&self) -> &'a Target {
        match self.source {
            Source::Fact(f) => &f.origin,
            Source::Application(review) => review.origin,
            Source::Turn(t) => &t.origin,
            Source::Assignment(t) => t,
            Source::Permission(p) | Source::Choice(p, ..) => &p.origin,
        }
    }
}

impl State {
    fn entries(&self, scope: Option<&Target>) -> impl Iterator<Item = Entry<'_>> {
        let facts = self
            .tree
            .facts()
            .filter(move |f| in_scope(scope, &f.origin))
            .map(Entry::fact);
        let assignments = self
            .tree
            .assignments()
            .filter(move |(t, _)| in_scope(scope, t))
            .map(|(t, ms)| Entry {
                id: key("assignment", &[&t.home_id]),
                source: Source::Assignment(t),
                kind: "assignment",
                category: EventCategory::Activity,
                stamp_ns: Some(i128::from(ms) * 1_000_000),
            });
        let prompts = self
            .history
            .permissions
            .iter()
            .filter(move |(_, p)| in_scope(scope, &p.origin))
            .flat_map(|(id, p)| {
                let request = Entry {
                    id: id.clone(),
                    source: Source::Permission(p),
                    kind: "permission",
                    category: EventCategory::Permission,
                    stamp_ns: p.requested_ns.map(i128::from),
                };
                std::iter::once(request).chain(p.choice.map(|(choice, ns)| Entry {
                    id: key("choice", &[id]),
                    source: Source::Choice(p, choice),
                    kind: "decision",
                    category: EventCategory::Activity,
                    stamp_ns: Some(i128::from(ns)),
                }))
            });
        let turns = self
            .history
            .turns
            .iter()
            .filter(move |(_, t)| in_scope(scope, &t.origin))
            .map(|(id, t)| Entry {
                id: id.clone(),
                source: Source::Turn(t),
                kind: "note",
                category: EventCategory::Activity,
                stamp_ns: Some(i128::from(t.observed_ns)),
            });
        let proposals = self
            .application_reviews()
            .filter(move |review| in_scope(scope, review.origin))
            .map(|review| Entry {
                id: key("application", &[review.id]),
                source: Source::Application(review),
                kind: "application",
                category: EventCategory::Permission,
                stamp_ns: review.time_ms.map(|ms| i128::from(ms) * 1_000_000),
            });
        facts
            .chain(assignments)
            .chain(prompts)
            .chain(turns)
            .chain(proposals)
    }
}

struct Window<'a> {
    before: Option<&'a str>,
    limit: u16,
    selected: Option<&'a EventSelection>,
}

impl State {
    fn event_page(
        &self,
        target: &Target,
        scoped: bool,
        category: Option<EventCategory>,
        window: Window<'_>,
        cursor: u64,
    ) -> Result<EventPage, Fault> {
        let Window {
            before,
            limit,
            selected,
        } = window;
        if !scoped && target.conversation_id != MAIN {
            return Err(Fault(
                "invalid_state",
                "Global events require the main conversation.".into(),
            ));
        }
        if !(1..=100).contains(&limit) {
            return Err(Fault("invalid_request", "Invalid event page limit.".into()));
        }
        let scope = scoped.then_some(target);
        let questions = self.inbox_questions();
        let mut page = EventPage {
            owner_id: target.owner_id.clone(),
            home_id: self.chats[MAIN].agent.target.home_id.clone(),
            cursor,
            counts: self.counts(scope, &questions),
            events: Vec::new(),
            selected: None,
            next_before: None,
            task: scope.map(|t| self.task(t)).transpose()?,
        };
        let mut entries: Vec<_> = self
            .entries(scope)
            .filter(|e| category.is_none_or(|c| c == e.category))
            .collect();
        // An older approval, including an untimed legacy request, must
        // remain reachable ahead of a stream of progress and turn events.
        let pending: std::collections::BTreeSet<_> = questions
            .iter()
            .filter(|q| q.kind == "permission" && self.actionable(q))
            .map(|q| permission_id(&q.target, &q.id))
            .collect();
        let priority = |e: &Entry<'_>| match e.source {
            Source::Application(review) => review.pending(),
            Source::Permission(_) => pending.contains(&e.id),
            _ => false,
        };
        entries.sort_unstable_by(|a, b| {
            priority(b)
                .cmp(&priority(a))
                .then_with(|| b.stamp_ns.cmp(&a.stamp_ns))
                .then_with(|| b.id.cmp(&a.id))
        });
        let prefix = key(
            "page",
            &[
                &page.home_id,
                if scoped { &target.home_id } else { "global" },
                &format!("{category:?}"),
            ],
        );
        let start = if let Some(token) = before {
            token
                .strip_prefix(&prefix)
                .and_then(|id| entries.iter().position(|e| e.id == id))
                .map(|n| n + 1)
                .ok_or_else(|| Fault("stale_target", "Reload the event list.".into()))?
        } else {
            0
        };
        // A pin may be outside this slice, never outside its scope. Use the
        // immutable origin for lookup, and only project from this snapshot.
        page.selected = selected.and_then(|pin| {
            entries
                .iter()
                .find(|entry| entry.id == pin.id && entry.origin() == &pin.origin)
                .map(|entry| self.project_entry(entry.clone(), &questions))
        });
        // Include the pin, escaped UTF-8 and task metadata in the wire budget.
        let mut bytes = serde_json::to_vec(&page).map_err(|e| e.to_string())?.len() + 4096;
        if bytes > MAX_FRAME_BYTES {
            return Err(Fault(
                "frame_limit",
                "Event selection exceeds the frame limit.".into(),
            ));
        }
        for entry in entries.into_iter().skip(start) {
            let row = page
                .selected
                .as_ref()
                .filter(|row| row.id == entry.id)
                .cloned()
                .unwrap_or_else(|| self.project_entry(entry, &questions));
            bytes += serde_json::to_vec(&row).map_err(|e| e.to_string())?.len() + 1;
            if page.events.len() >= usize::from(limit) || bytes > MAX_FRAME_BYTES {
                let last = page
                    .events
                    .last()
                    .ok_or_else(|| Fault("frame_limit", "Event exceeds the frame limit.".into()))?;
                page.next_before = Some(format!("{prefix}{}", last.id));
                break;
            }
            page.events.push(row);
        }
        Ok(page)
    }
}

impl Host {
    pub(super) fn event_command(
        &mut self,
        req: &Request,
        target: &Target,
        key: &str,
    ) -> Result<Option<Reply>, Fault> {
        let state = self.store.state();
        match &req.command {
            Command::ReadDependencies {
                project_id,
                before,
                limit,
                ..
            } => {
                let read = records::Read::new(
                    target,
                    project_id.as_deref(),
                    before.as_deref(),
                    *limit,
                    self.store.cursor(),
                )?;
                Ok(Some(Reply::Dependencies {
                    id: req.id.clone(),
                    page: Box::new(state.dependencies_page(read)?),
                }))
            }
            Command::ReadDecisions {
                project_id,
                before,
                limit,
                ..
            } => {
                let read = records::Read::new(
                    target,
                    project_id.as_deref(),
                    before.as_deref(),
                    *limit,
                    self.store.cursor(),
                )?;
                Ok(Some(Reply::Decisions {
                    id: req.id.clone(),
                    page: Box::new(state.decisions_page(read)?),
                }))
            }
            Command::ReadEvents {
                scoped,
                before,
                limit,
                category,
                selected,
                ..
            } => {
                let page = state.event_page(
                    target,
                    *scoped,
                    *category,
                    Window {
                        before: before.as_deref(),
                        limit: *limit,
                        selected: selected.as_ref(),
                    },
                    self.store.cursor(),
                )?;
                Ok(Some(Reply::Events {
                    id: req.id.clone(),
                    page: Box::new(page),
                }))
            }
            Command::MarkEvent {
                event_id,
                origin,
                marker,
                ..
            } => {
                if target.conversation_id != MAIN {
                    return Err(Fault(
                        "invalid_state",
                        "Use the main conversation to mark events.".into(),
                    ));
                }
                let valid = state.entries(Some(origin)).any(|e| {
                    e.id == *event_id
                        && e.origin() == origin
                        && (*marker == EventMarker::Read
                            || matches!(e.category, EventCategory::Result | EventCategory::Update))
                });
                if !valid {
                    return Err(Fault(
                        "stale_target",
                        "No matching event for this marker.".into(),
                    ));
                }
                let mut next = state.clone();
                let previous = next
                    .history
                    .markers
                    .entry(event_id.clone())
                    .or_insert(*marker);
                if *marker == EventMarker::Acknowledged {
                    *previous = *marker;
                }
                // Deliberately bypass scheduling and every provider control.
                let saved = self.store.accept(key, req, next, "saved", "Event marked")?;
                Ok(Some(receipt(req.id.clone(), saved)))
            }
            _ => Ok(None),
        }
    }
}

#[cfg(test)]
mod tests;
