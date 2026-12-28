//! Conversation ownership and explicit publication. Only the private app
//! can read bytes. A provider may select its own current-turn references
//! or an explicit output accepted through the verified delivery chain.
use super::*;
use crate::media::{ImagePayload, MAX_BATCH_BYTES, MAX_IMAGES, Selection};
use std::collections::BTreeSet;

const UNAVAILABLE: &str = "This image is not available in this conversation.";
const CHANGED: &str = "The image request no longer belongs to this turn.";
const LIMIT: &str = "This batch exceeds the image limit. Choose fewer or smaller images.";
const MAX_TURN_IMAGES: usize = 64;
const MAX_TURN_BYTES: u64 = 128 * 1024 * 1024;
const MAX_REFERENCES: usize = 16_384;
const MAX_INTERMEDIATE_BYTES: u64 = 256 * 1024 * 1024;
const MAX_INTERMEDIATE_AGE_MS: u64 = 7 * 24 * 60 * 60 * 1000;

fn image_rows<'a>(agent: &'a Agent, target: &'a Target) -> impl Iterator<Item = &'a Message> {
    agent.messages.iter().filter(move |row| {
        row.id
            .strip_prefix(&target.execution_id)
            .is_some_and(|suffix| {
                (row.role == "assistant" && suffix.starts_with(':'))
                    || (row.role == "system" && suffix.starts_with(":tool:"))
            })
    })
}

impl State {
    pub(super) fn image_turn(&self, target: &Target) -> Result<&Chat, String> {
        let chat = self.chats.get(&target.conversation_id).ok_or(CHANGED)?;
        if &chat.agent.target != target
            || target.session_id.is_none()
            || target.turn_id.is_none()
            || chat
                .queue
                .active()
                .is_none_or(|a| a.provider_turn_id != target.turn_id)
            || !chat.execution.as_ref().is_some_and(|run| {
                run.submitted
                    && !run.compact
                    && run.lost.is_none()
                    && run.terminal.is_none()
                    && run.failure.is_none()
            })
        {
            return Err(CHANGED.into());
        }
        Ok(chat)
    }

    /// Native assistant blocks, local output files and explicit selections
    /// must respect the same publication boundary. Intermediate tool results
    /// may still settle after Stop or while a separate decision is pending.
    pub(super) fn image_run(&self, actor: &Target) -> Result<&provider::Dispatch, String> {
        let chat = self.image_turn(actor)?;
        if chat.agent.archived || chat.queue.paused() || chat.queue.state() != "busy" {
            return Err(CHANGED.into());
        }
        chat.execution
            .as_ref()
            .filter(|run| !run.prelaunch && run.completion.is_none())
            .ok_or_else(|| CHANGED.into())
    }

    pub(super) fn turn_images(&self, target: &Target) -> Result<Vec<ChatImage>, String> {
        let chat = self.image_turn(target)?;
        let mut seen = BTreeSet::new();
        Ok(image_rows(&chat.agent, target)
            .flat_map(|row| &row.images)
            .filter(|image| {
                let mut expected = (*image).clone();
                expected.bind(target);
                expected.id == image.id && seen.insert(&image.id)
            })
            .cloned()
            .collect())
    }

    pub(super) fn accepted_images(
        &self,
        actor: &Target,
        child: &Target,
    ) -> Result<Vec<ChatImage>, String> {
        let run = self.image_run(actor)?;
        let evidence = self.tree.completion(child)?.ok_or(CHANGED)?;
        let chat = self.chats.get(&child.conversation_id).ok_or(CHANGED)?;
        if &chat.agent.target != child
            || chat.agent.archived
            || !chat.no_execution_effects()
            || self.tree.quiescent(child).is_err()
            || !self.tree.verified(child, evidence)
            || !self.same_session(actor, child)
            || self.tree.parent(child)? != Some(actor)
            || !self.tree.delivered(child)?
            || self.ledger.service_authored(evidence)
            || run
                .accepted
                .get(evidence)
                .or_else(|| run.answered.get(evidence))
                != Some(child)
            || !self.history.completed_turn(child)
        {
            return Err(CHANGED.into());
        }
        let mut seen = BTreeSet::new();
        Ok(image_rows(&chat.agent, child)
            .filter(|row| row.role == "assistant" && row.status == "completed")
            .flat_map(|row| &row.images)
            .filter(|image| seen.insert(&image.id))
            .cloned()
            .collect())
    }

    fn prepare_images(
        &mut self,
        home: &Path,
        target: &Target,
        selections: Vec<Selection>,
    ) -> Result<Vec<ChatImage>, String> {
        if selections.is_empty() || selections.len() > MAX_IMAGES {
            return Err(LIMIT.into());
        }
        let existing = self.turn_images(target)?;
        let retained = self
            .chats
            .values()
            .flat_map(|c| &c.agent.messages)
            .map(|m| m.images.len())
            .sum::<usize>();
        let row_count = image_rows(&self.chats[&target.conversation_id].agent, target)
            .map(|m| m.images.len())
            .sum::<usize>();
        if retained + selections.len() > MAX_REFERENCES
            || row_count + selections.len() > 2 * MAX_TURN_IMAGES
        {
            return Err(LIMIT.into());
        }
        let mut output = Vec::new();
        let mut pending = BTreeMap::new();
        let mut seen = BTreeSet::new();
        let mut batch_bytes = 0;
        let mut turn_bytes = existing.iter().map(|image| image.size).sum::<u64>();
        let mut count = existing.len();
        for selection in selections {
            let mut candidate = match selection {
                Selection::Existing(id) => existing
                    .iter()
                    .find(|i| i.id == id)
                    .cloned()
                    .ok_or(UNAVAILABLE)?,
                Selection::Import(payload) => {
                    let image = payload.describe(target);
                    pending.entry(image.sha256.clone()).or_insert(payload);
                    image
                }
                Selection::Delivered { child, id } => {
                    let mut image = self
                        .accepted_images(target, &child)?
                        .into_iter()
                        .find(|i| i.id == id)
                        .ok_or(UNAVAILABLE)?;
                    image.bind(target);
                    image
                }
            };
            if !seen.insert(candidate.sha256.clone()) {
                continue;
            }
            if let Some(same) = existing.iter().find(|i| i.sha256 == candidate.sha256) {
                candidate = same.clone();
            } else {
                turn_bytes += candidate.size;
                count += 1;
            }
            batch_bytes += candidate.size;
            if batch_bytes > MAX_BATCH_BYTES as u64
                || turn_bytes > MAX_TURN_BYTES
                || count > MAX_TURN_IMAGES
            {
                return Err(LIMIT.into());
            }
            if self.images.includes(&candidate) || !pending.contains_key(&candidate.sha256) {
                self.images.verify(home, &candidate)?;
            }
            output.push(candidate);
        }
        self.images.store(home, pending)?;
        Ok(output)
    }

    /// Caller attaches the returned references to a completed tool activity
    /// and commits it together with the private index. Never fail the tool
    /// settlement because an optional display payload could not be retained.
    pub(super) fn capture_images(
        &mut self,
        home: &Path,
        target: &Target,
        images: Vec<ImagePayload>,
    ) -> Result<Vec<ChatImage>, String> {
        self.prepare_images(
            home,
            target,
            images.into_iter().map(Selection::Import).collect(),
        )
    }

    pub(super) fn show_images(
        &mut self,
        home: &Path,
        target: &Target,
        images: Vec<Selection>,
    ) -> Result<Vec<ChatImage>, String> {
        self.present_images(home, target, None, images)
    }

    pub(super) fn present_images(
        &mut self,
        home: &Path,
        target: &Target,
        item: Option<&str>,
        selections: Vec<Selection>,
    ) -> Result<Vec<ChatImage>, String> {
        self.image_run(target)?;
        let images = self.prepare_images(home, target, selections)?;
        let chat = self.chat(target)?;
        let mut additions = images.clone();
        for row in image_rows(&chat.agent, target).filter(|row| row.role == "assistant") {
            additions.retain(|i| !row.images.iter().any(|old| old.id == i.id));
        }
        if additions.is_empty() {
            return Ok(images);
        }
        let id = match item {
            Some(item) => format!("{}:{item}", target.execution_id),
            None => format!("{}:images:{}", target.execution_id, additions[0].id),
        };
        if let Some(row) = chat
            .agent
            .messages
            .iter_mut()
            .rev()
            .find(|row| row.id == id && row.role == "assistant")
        {
            row.images.extend(additions);
        } else {
            chat.agent.messages.push(Message {
                id,
                timestamp_ms: Some(now()),
                actual_model: chat.execution.as_ref().and_then(|d| d.actual_model.clone()),
                text: String::new(),
                status: "sent".into(),
                role: "assistant".into(),
                attachments: vec![],
                images: additions,
            });
        }
        Ok(images)
    }

    pub(super) fn image_for_app(&self, target: &Target, id: &str) -> Result<ChatImage, String> {
        self.check(target).map_err(|e| e.1)?;
        if !self.in_selected_session(&target.conversation_id) || !crate::media::valid_id(id) {
            return Err(UNAVAILABLE.into());
        }
        let agent = &self.chats[&target.conversation_id].agent;
        agent
            .messages
            .iter()
            .flat_map(|m| &m.images)
            .chain(&agent.saved_images)
            .find(|i| i.id == id)
            .cloned()
            .ok_or_else(|| UNAVAILABLE.into())
    }

    pub(super) fn save_image(
        &mut self,
        home: &Path,
        target: &Target,
        id: &str,
    ) -> Result<(), String> {
        let mut image = self.image_for_app(target, id)?;
        self.images.verify(home, &image)?;
        let agent = &mut self.chat(target)?.agent;
        if agent.saved_images.iter().any(|saved| saved.id == id) {
            return Ok(());
        }
        for found in agent
            .messages
            .iter_mut()
            .flat_map(|m| &mut m.images)
            .filter(|i| i.id == id)
        {
            found.saved = true;
        }
        image.saved = true;
        agent.saved_images.push(image);
        self.check_space_for(&target.conversation_id)
    }

    /// Drop only older, unsaved intermediate references. Keep activity text,
    /// accepted outputs, saved artifacts and live turns. The sole writer
    /// unlinks orphaned originals only after this change is durable.
    pub(super) fn expire_images(&mut self, timestamp: u64) -> bool {
        if self.images.is_empty() {
            return false;
        }
        let mut captures = Vec::new();
        for chat in self.chats.values() {
            let current = &chat.agent.target.execution_id;
            for row in &chat.agent.messages {
                if row.role != "system"
                    || (chat.execution.is_some()
                        && row
                            .id
                            .strip_prefix(current)
                            .is_some_and(|s| s.starts_with(':')))
                {
                    continue;
                }
                for image in row.images.iter().filter(|i| !i.saved) {
                    captures.push((row.timestamp_ms.unwrap_or_default(), image));
                }
            }
        }
        captures.sort_unstable_by_key(|(when, _)| std::cmp::Reverse(*when));
        let mut total = 0_u64;
        let mut keep = BTreeSet::new();
        let mut expire = BTreeSet::new();
        for (when, image) in captures {
            if !keep.insert(&image.id) {
                continue;
            }
            total = total.saturating_add(image.size);
            if total > MAX_INTERMEDIATE_BYTES
                || keep.len() > 1024
                || timestamp.saturating_sub(when) > MAX_INTERMEDIATE_AGE_MS
            {
                expire.insert(image.id.clone());
            }
        }
        let mut live = BTreeSet::new();
        for chat in self.chats.values_mut() {
            for row in &mut chat.agent.messages {
                if row.role == "system" {
                    row.images.retain(|i| i.saved || !expire.contains(&i.id));
                }
                live.extend(row.images.iter().map(|i| i.sha256.as_str()));
            }
            live.extend(chat.agent.saved_images.iter().map(|i| i.sha256.as_str()));
        }
        self.images.retain(&live)
    }
}

#[cfg(test)]
mod tests;
