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
pub(super) const INVALID_FORMAT: &str = "Image not shown. The file appears damaged or its contents don’t match the extension. Check the image encoding before sharing it.";
const INVALID_DIMENSIONS: &str = "Image not shown. Resize the PNG to at most 16,384 pixels per side and 40 million pixels total.";
const UNREADABLE: &str = "Use a new PNG, JPEG, WebP or GIF in this turn's writable starting directory. Each file must be at most 16 MiB and the selection at most 32 MiB.";

struct Available<'a> {
    id: String,
    image: ChatImage,
    from: Option<&'a Target>,
    capture: Option<(usize, usize)>,
    shown: bool,
}

fn summary(id: &str, image: &ChatImage) -> Value {
    json!({"id":id, "mime":image.mime, "size":image.size})
}

impl State {
    fn available_images<'a>(&'a self, actor: &Target) -> Result<Vec<Available<'a>>, String> {
        let run = self.image_run(actor)?;
        let mut available = Vec::new();
        let mut seen = BTreeSet::new();
        let mut add = |image: ChatImage, from: Option<&'a Target>| {
            let id = image_handle(actor, &image);
            if seen.insert(id.clone()) {
                available.push(Available {
                    id,
                    image,
                    from,
                    capture: None,
                    shown: false,
                });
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
        // Providers can repeat or omit media across several representations
        // of one result. Only the retained sequence has reliable positions.
        // Use the latest occurrence, without exporting private tool details.
        let mut local: BTreeMap<_, _> = available
            .iter_mut()
            .filter(|item| item.from.is_none())
            .map(|item| (item.image.id.clone(), item))
            .collect();
        let mut result = 0;
        for row in &self.chats[&actor.conversation_id].agent.messages {
            if row.images.is_empty() || !row.images.iter().any(|i| local.contains_key(&i.id)) {
                continue;
            }
            if row.role == "system" {
                result += 1;
            }
            for (index, image) in row.images.iter().enumerate() {
                if let Some(entry) = local.get_mut(&image.id) {
                    if row.role == "system" {
                        entry.capture = Some((result, index + 1));
                    } else if row.role == "assistant" {
                        entry.shown = true;
                    }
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
                        item["list_position"] = json!(index + 1);
                        item["shown"] = json!(entry.shown);
                        if let Some((result, index)) = entry.capture {
                            item["retained_result"] = json!(result);
                            item["retained_image"] = json!(index);
                        }
                        if let Some(child) = entry.from {
                            item["from_task"] = json!(child.task_id);
                        }
                        item
                    })
                    .collect();
                let mut result = json!({"images": images});
                if available.iter().any(|entry| entry.capture.is_some()) {
                    result["order"] = json!(
                        "Positions count only retained results and distinct images in each. Missing or duplicate images can shift positions. Check the ID, type and size. Do not guess if uncertain."
                    );
                }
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
        let mut verified = BTreeSet::new();
        for input in &inputs {
            if let ImageInput::Id(id) = input {
                let entry = available
                    .iter()
                    .find(|item| &item.id == id)
                    .ok_or(MISSING)?;
                if let Some(child) = entry.from
                    && verified.insert(&child.conversation_id)
                {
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
                    Selection::Import(root.read(Path::new(path), &mut remaining)?)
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
    // A failed selection must not commit the staged action or acknowledge
    // pending work. Record each host-authored explanation once per turn.
    pub(super) fn note_invalid_image(&mut self, actor: &Target, reason: &str) -> Result<(), Fault> {
        let (marker, text) = match reason {
            INVALID_FORMAT => ("image-format", INVALID_FORMAT),
            INVALID_DIMENSIONS => ("image-dimensions", INVALID_DIMENSIONS),
            _ => return Ok(()),
        };
        let mut next = self.store.state().clone();
        let chat = next.chat(actor)?;
        let id = format!("{}:{marker}", actor.execution_id);
        if !chat.agent.messages.iter().any(|row| row.id == id) {
            chat.agent.messages.push(Message {
                id,
                timestamp_ms: Some(now()),
                actual_model: None,
                role: "system".into(),
                status: "failed".into(),
                text: text.into(),
                attachments: vec![],
                images: vec![],
            });
            self.store.commit(next)?;
        }
        Ok(())
    }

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
            .filter_map(|path| root.read(path, &mut remaining).ok().map(Selection::Import))
            .collect();
        if selections.is_empty() {
            return Err(UNREADABLE.into());
        }
        state.show_images(&self.home, actor, selections)
    }
}
