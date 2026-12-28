//! A launch directory is a ceiling, including under Full Access. Keep the
//! descriptor private to this live execution. Never fall back to a selected
//! project, a provider-supplied workspace, the user's home or the network.
use super::*;
use crate::{
    library::{discovery, skills},
    media::{ImagePayload, MAX_IMAGE_BYTES},
};
use std::{
    fs::{File, Metadata},
    io::Read,
    os::unix::fs::MetadataExt,
    path::Component,
};

pub(in crate::host) struct OutputDirectory {
    scope: bridge::Scope,
    path: PathBuf,
    root: File,
    started_ms: u64,
}

impl State {
    pub(super) fn output_directory(&self, actor: &Target) -> Result<&OutputDirectory, String> {
        let output = self
            .image_run(actor)?
            .image_output
            .as_deref()
            .ok_or(UNREADABLE)?;
        let chat = &self.chats[&actor.conversation_id];
        if output.scope != bridge::Scope::new(chat) {
            return Err(UNREADABLE.into());
        }
        let checkout = self.projects.checkout(actor).map_err(|_| UNREADABLE)?;
        chat.check_project(checkout.as_ref())
            .map_err(|_| UNREADABLE)?;
        if checkout.is_some_and(|c| c.path != output.path) || !output.current() {
            return Err(UNREADABLE.into());
        }
        Ok(output)
    }
}

impl OutputDirectory {
    pub(in crate::host) fn pin(cwd: &Path, chat: &Chat) -> Option<Arc<Self>> {
        if chat.compacting()
            || !(chat.workspace_edit() || chat.permission() == FileAccess::FullAccess)
        {
            return None;
        }
        let root = discovery::open(cwd, true).ok()?;
        Some(Arc::new(Self {
            scope: bridge::Scope::new(chat),
            path: cwd.to_owned(),
            root,
            started_ms: now(),
        }))
    }

    fn current(&self) -> bool {
        let Ok(pinned) = self.root.metadata() else {
            return false;
        };
        discovery::open(&self.path, true)
            .and_then(|dir| dir.metadata())
            .is_ok_and(|now| now.dev() == pinned.dev() && now.ino() == pinned.ino())
    }

    pub(super) fn read(&self, path: &Path, remaining: &mut usize) -> Option<ImagePayload> {
        let relative = path.strip_prefix(&self.path).unwrap_or(path);
        let relative = relative.strip_prefix(".").unwrap_or(relative);
        let mime = output_type(relative)?;
        // Reuse the no-follow descriptor walk. It rejects links at every
        // component and opens nonblocking before checking for a regular file.
        let open = || discovery::open_relative(&self.root, relative, false).ok();
        let file = open()?;
        let before = file.metadata().ok()?;
        let len = usize::try_from(before.len()).ok()?;
        let modified = before
            .modified()
            .ok()?
            .duration_since(UNIX_EPOCH)
            .ok()?
            .as_millis();
        if before.dev() != self.root.metadata().ok()?.dev()
            || before.uid() != rustix::process::geteuid().as_raw()
            || modified < u128::from(self.started_ms)
            || modified > u128::from(now())
            || len == 0
            || len > MAX_IMAGE_BYTES
            || len > *remaining
        {
            return None;
        }
        *remaining -= len;
        let mut data = Vec::with_capacity(len);
        (&file).take(len as u64 + 1).read_to_end(&mut data).ok()?;
        if data.len() != len
            || !unchanged(&before, &file.metadata().ok()?)
            || !unchanged(&before, &open()?.metadata().ok()?)
            || !self.current()
        {
            return None;
        }
        ImagePayload::from_bytes(data, Some(mime))
    }
}

fn unchanged(before: &Metadata, after: &Metadata) -> bool {
    before.dev() == after.dev()
        && before.ino() == after.ino()
        && after.nlink() == 1
        && before.len() == after.len()
        && before.ctime() == after.ctime()
        && before.ctime_nsec() == after.ctime_nsec()
        && before.mtime() == after.mtime()
        && before.mtime_nsec() == after.mtime_nsec()
}

fn output_type(path: &Path) -> Option<&'static str> {
    let text = path.to_str()?;
    if text.len() > 4096
        || text.contains(['\\', ':'])
        || text.contains(char::is_control)
        || settings::sensitive(text)
    {
        return None;
    }
    for component in path.components() {
        let Component::Normal(name) = component else {
            return None;
        };
        let name = name.to_str()?;
        if name.starts_with(['.', '~'])
            || skills::private_file(name)
            || skills::private_file(Path::new(name).file_stem()?.to_str()?)
        {
            return None;
        }
    }
    match path.extension()?.to_str()?.to_ascii_lowercase().as_str() {
        "png" => Some("image/png"),
        "jpg" | "jpeg" => Some("image/jpeg"),
        "webp" => Some("image/webp"),
        "gif" => Some("image/gif"),
        _ => None,
    }
}
