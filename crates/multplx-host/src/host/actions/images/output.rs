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

    pub(super) fn read(
        &self,
        path: &Path,
        remaining: &mut usize,
    ) -> Result<ImagePayload, &'static str> {
        let (data, mime) = self.read_file(path, remaining).ok_or(UNREADABLE)?;
        // Only diagnose the format after the entire authorized read succeeds.
        if crate::attachments::mime(&data) != mime || (mime == "image/png" && !complete_png(&data))
        {
            return Err(INVALID_FORMAT);
        }
        ImagePayload::from_bytes(data, Some(mime)).ok_or(UNREADABLE)
    }

    fn read_file(&self, path: &Path, remaining: &mut usize) -> Option<(Vec<u8>, &'static str)> {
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
        Some((data, mime))
    }
}

// Check the framing of a signature-matched PNG before issuing a shown receipt.
// Leave pixel decoding to ImageIO. Walk the bounded file once, without
// allocating from chunk lengths or inflating potentially large pixel data.
fn complete_png(data: &[u8]) -> bool {
    let Some((_, mut bytes)) = data.split_first_chunk::<8>() else {
        return false;
    };
    let mut header = false;
    let mut pixels = false;
    while let Some((length, chunk)) = bytes.split_first_chunk::<4>() {
        let len = u32::from_be_bytes(*length) as usize;
        let Some((kind, rest)) = chunk.split_first_chunk::<4>() else {
            return false;
        };
        let Some((body, rest)) = rest.split_at_checked(len) else {
            return false;
        };
        let Some((expected, next)) = rest.split_first_chunk::<4>() else {
            return false;
        };
        let mut crc = flate2::Crc::new();
        crc.update(kind);
        crc.update(body);
        if crc.sum() != u32::from_be_bytes(*expected) {
            return false;
        }
        match kind {
            b"IHDR" if !header && len == 13 => header = true,
            b"IHDR" => return false,
            _ if !header => return false,
            b"IDAT" => pixels |= len > 0,
            b"IEND" => return pixels && len == 0 && next.is_empty(),
            _ => {}
        }
        bytes = next;
    }
    false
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
