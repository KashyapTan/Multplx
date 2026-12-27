//! Publication is deliberate and local to one active assistant turn. Never
//! infer selection from a tool's completion, its file names or its prose.
mod output;

use super::*;
use crate::{
    media::{MAX_BATCH_BYTES, MAX_IMAGES, Selection},
    tools::{ImageInput, ImageRequest, image_handle},
};
pub(in crate::host) use output::OutputDirectory;
use std::collections::BTreeSet;

const PAGE: usize = 32;
const INACTIVE: &str = "Image delivery requires the current active turn.";
const MISSING: &str =
    "That image is unavailable. List the images for this turn and select a current id.";
const UNREADABLE: &str = "Use a new PNG, JPEG, WebP or GIF in this turn's writable starting directory. Each file must be at most 16 MiB and the selection at most 32 MiB.";

struct Available<'a> {
    id: String,
    image: ChatImage,
    from: Option<&'a Target>,
}

fn summary(id: &str, image: &ChatImage) -> Value {
    json!({"id":id, "mime":image.mime, "size":image.size})
}

impl State {
    fn image_run(&self, actor: &Target) -> Result<&provider::Dispatch, String> {
        self.chats
            .get(&actor.conversation_id)
            .filter(|chat| {
                chat.agent.target == *actor
                    && actor.session_id.is_some()
                    && actor.turn_id.is_some()
                    && !chat.agent.archived
                    && chat.queue.state() == "busy"
                    && chat
                        .queue
                        .active()
                        .is_some_and(|active| active.provider_turn_id == actor.turn_id)
            })
            .and_then(|chat| chat.execution.as_ref())
            .filter(|run| {
                run.submitted
                    && !run.compact
                    && !run.prelaunch
                    && run.lost.is_none()
                    && run.terminal.is_none()
                    && run.failure.is_none()
                    && run.completion.is_none()
            })
            .ok_or_else(|| INACTIVE.into())
    }

    fn available_images<'a>(&'a self, actor: &Target) -> Result<Vec<Available<'a>>, String> {
        let run = self.image_run(actor)?;
        let mut available = Vec::new();
        let mut seen = BTreeSet::new();
        let mut add = |image: ChatImage, from: Option<&'a Target>| {
            let id = image_handle(actor, &image);
            if seen.insert(id.clone()) {
                available.push(Available { id, image, from });
            }
        };
        for image in self.turn_images(actor)? {
            add(image, None);
        }

        // Only a verified mx_deliver in this execution grants its parent the
        // option of re-publishing a child's explicit final selections. Neither
        // an Inbox notice nor historical, sibling or dependency access does.
        for child in run.accepted.values().chain(run.answered.values()) {
            if let Ok(images) = self.accepted_images(actor, child) {
                for image in images {
                    add(image, Some(child));
                }
            }
        }
        Ok(available)
    }

    pub(super) fn image_action(
        &mut self,
        home: &Path,
        actor: &Target,
        request: ImageRequest,
    ) -> Result<Value, String> {
        let available = self.available_images(actor)?;
        let inputs = match request {
            ImageRequest::List { offset } => {
                let images: Vec<_> = available
                    .iter()
                    .enumerate()
                    .skip(offset)
                    .take(PAGE)
                    .map(|(index, entry)| {
                        let mut item = summary(&entry.id, &entry.image);
                        item["position"] = json!(index + 1);
                        if let Some(child) = entry.from {
                            item["from_task"] = json!(child.task_id);
                        }
                        item
                    })
                    .collect();
                let mut result = json!({"images": images});
                if offset + PAGE < available.len() {
                    result["next_offset"] = json!(offset + PAGE);
                }
                return Ok(result);
            }
            ImageRequest::Show(inputs) => inputs,
        };

        // Resolve all handles before reading files. Failure leaves the staged
        // transcript untouched, including in a mixed id and path request.
        let mut resolved = BTreeMap::new();
        for input in &inputs {
            if let ImageInput::Id(id) = input {
                let entry = available
                    .iter()
                    .find(|item| &item.id == id)
                    .ok_or(MISSING)?;
                if let Some(child) = entry.from {
                    self.ledger
                        .verify_completion(&self.tree, &self.projects, child)?;
                }
                resolved.insert(id, entry);
            }
        }
        let mut remaining = MAX_BATCH_BYTES;
        let directory = inputs
            .iter()
            .any(|input| matches!(input, ImageInput::Path(_)))
            .then(|| self.output_directory(actor))
            .transpose()?;
        let mut seen = BTreeSet::new();
        let mut selections = Vec::new();
        for input in &inputs {
            if !seen.insert(input) {
                continue;
            }
            let selection = match input {
                ImageInput::Id(id) => {
                    let entry = resolved[id];
                    let id = entry.image.id.clone();
                    match entry.from {
                        Some(child) => Selection::Delivered {
                            child: Box::new(child.clone()),
                            id,
                        },
                        None => Selection::Existing(id),
                    }
                }
                ImageInput::Path(path) => {
                    let root = directory.ok_or(UNREADABLE)?;
                    Selection::Import(
                        root.read(Path::new(path), &mut remaining)
                            .ok_or(UNREADABLE)?,
                    )
                }
            };
            selections.push(selection);
        }
        let shown = self.show_images(home, actor, selections)?;
        let images = shown
            .iter()
            .map(|image| summary(&image_handle(actor, image), image))
            .collect::<Vec<_>>();
        Ok(json!({"status":"shown","images":images}))
    }
}

impl Host {
    /// A final Markdown response can include unrelated or unavailable links.
    /// Skip them independently and never let a bad link fail the turn.
    pub(in crate::host) fn show_output_files(
        &self,
        state: &mut State,
        actor: &Target,
        paths: &[PathBuf],
    ) -> Result<Vec<ChatImage>, String> {
        if self.quitting || paths.is_empty() {
            return Err(INACTIVE.into());
        }
        let root = state.output_directory(actor)?;
        let mut remaining = MAX_BATCH_BYTES;
        let selections: Vec<_> = paths
            .iter()
            .take(MAX_IMAGES)
            .filter_map(|path| root.read(path, &mut remaining).map(Selection::Import))
            .collect();
        if selections.is_empty() {
            return Err(UNREADABLE.into());
        }
        state.show_images(&self.home, actor, selections)
    }
}
