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
        // A Side Chat borrows its source's checkout and has no project
        // assignment of its own. It cannot publish a local file through
        // output_directory. Pinning it would fence the source's next send.
        if chat.agent.target.is_side_chat()
            || chat.compacting()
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
        if crate::attachments::mime(&data) != mime {
            return Err(INVALID_FORMAT);
        }
        if mime == "image/png" {
            let (width, height) = png_dimensions(&data).ok_or(INVALID_FORMAT)?;
            if !fits_viewer(width, height) {
                return Err(INVALID_DIMENSIONS);
            }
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
fn png_dimensions(data: &[u8]) -> Option<(u32, u32)> {
    let (_, mut bytes) = data.split_first_chunk::<8>()?;
    let mut dimensions = None;
    let mut pixels = false;
    while let Some((length, chunk)) = bytes.split_first_chunk::<4>() {
        let len = u32::from_be_bytes(*length) as usize;
        let (kind, rest) = chunk.split_first_chunk::<4>()?;
        let (body, rest) = rest.split_at_checked(len)?;
        let (expected, next) = rest.split_first_chunk::<4>()?;
        let mut crc = flate2::Crc::new();
        crc.update(kind);
        crc.update(body);
        if crc.sum() != u32::from_be_bytes(*expected) {
            return None;
        }
        match kind {
            b"IHDR" if dimensions.is_none() && len == 13 => {
                let (width, rest) = body.split_first_chunk::<4>()?;
                let height = rest.first_chunk::<4>()?;
                dimensions = Some((u32::from_be_bytes(*width), u32::from_be_bytes(*height)));
            }
            b"IHDR" => return None,
            _ if dimensions.is_none() => return None,
            b"IDAT" => pixels |= len > 0,
            b"IEND" if pixels && len == 0 && next.is_empty() => return dimensions,
            b"IEND" => return None,
            _ => {}
        }
        bytes = next;
    }
    None
}

// Keep the chat viewer limit aligned with ChatImageLoader.dimensionsFit.
fn fits_viewer(width: u32, height: u32) -> bool {
    (1..=16_384).contains(&width)
        && (1..=16_384).contains(&height)
        && u64::from(width) * u64::from(height) <= 40_000_000
}

#[test]
fn viewer_limits_include_the_boundary_without_decoding_pixels() {
    assert!(fits_viewer(1, 16_384));
    assert!(fits_viewer(8_000, 5_000));
    assert!(!fits_viewer(8_000, 5_001));
    assert!(!fits_viewer(1, 16_385));
    assert!(!fits_viewer(u32::MAX, u32::MAX));
    assert!(!fits_viewer(0, 1));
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
