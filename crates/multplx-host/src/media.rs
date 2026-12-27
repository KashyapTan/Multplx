//! Private provider output. Only a host-accepted turn may retain an original.
//! An adapter can pass bytes, never a file name, URL, or a durable handle.
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
};
use std::{
    fmt,
    sync::{
        Arc,
        atomic::{AtomicUsize, Ordering},
    },
};

mod storage;
pub(crate) use storage::{Index, valid_id};

pub const MAX_IMAGE_BYTES: usize = 16 * 1024 * 1024;
pub const MAX_BATCH_BYTES: usize = 32 * 1024 * 1024;
pub const MAX_IMAGES: usize = 16;

/// Constructed only after the host action has validated the request and,
/// for deliveries, verified the receiving parent's accepted child result.
pub enum Selection {
    Existing(String),
    Import(ImagePayload),
    Delivered {
        child: Box<crate::protocol::Target>,
        id: String,
    },
}

// Across all pending provider observations, independent of queue depth.
// Sharing the last reference through the driver does not double charge it.
const MAX_RESIDENT_BYTES: usize = 128 * 1024 * 1024;
static RESIDENT: AtomicUsize = AtomicUsize::new(0);

#[derive(PartialEq, Eq)]
struct Bytes(Vec<u8>);

impl Drop for Bytes {
    fn drop(&mut self) {
        RESIDENT.fetch_sub(self.0.capacity(), Ordering::Relaxed);
    }
}

/// Temporary, redacted and shared across in-process provider observations.
/// No serializer, public byte accessor, or provider-controlled MIME labels.
#[derive(Clone, PartialEq, Eq)]
pub struct ImagePayload {
    bytes: Arc<Bytes>,
    mime: &'static str,
}

impl fmt::Debug for ImagePayload {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.write_str("ImagePayload")
    }
}

impl ImagePayload {
    pub fn from_base64(data: &str, mime: Option<&str>) -> Option<Self> {
        if data.is_empty() || data.len() > MAX_IMAGE_BYTES.div_ceil(3) * 4 {
            return None;
        }
        let engine = if data.ends_with('=') {
            STANDARD
        } else {
            STANDARD_NO_PAD
        };
        Self::from_bytes(engine.decode(data).ok()?, mime)
    }

    pub fn from_bytes(bytes: Vec<u8>, mime: Option<&str>) -> Option<Self> {
        if bytes.len() > MAX_IMAGE_BYTES {
            return None;
        }
        let actual = crate::attachments::mime(&bytes);
        if !matches!(
            actual,
            "image/png" | "image/jpeg" | "image/gif" | "image/webp"
        ) || mime.is_some_and(|claim| {
            !actual.eq_ignore_ascii_case(claim)
                && !(actual == "image/jpeg" && claim.eq_ignore_ascii_case("image/jpg"))
        }) {
            return None;
        }
        RESIDENT
            .fetch_update(Ordering::Relaxed, Ordering::Relaxed, |used| {
                used.checked_add(bytes.capacity())
                    .filter(|&total| total <= MAX_RESIDENT_BYTES)
            })
            .ok()?;
        Some(Self {
            bytes: Arc::new(Bytes(bytes)),
            mime: actual,
        })
    }

    /// Reject an authenticated integration's credential echo before storage.
    pub(crate) fn contains(&self, needle: &[u8]) -> bool {
        !needle.is_empty()
            && self
                .bytes
                .0
                .windows(needle.len())
                .any(|slice| slice == needle)
    }

    pub fn len(&self) -> usize {
        self.bytes.0.len()
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.0.is_empty()
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn adapter_payload_is_bounded_typed_and_redacted() {
        let bytes = b"\x89PNG\r\n\x1a\nprivate";
        let image = ImagePayload::from_base64(&STANDARD.encode(bytes), Some("image/png")).unwrap();
        assert_eq!(image.len(), bytes.len());
        assert!(!image.is_empty());
        assert!(image.contains(b"private"));
        assert!(!image.contains(b""));
        assert!(!image.contains(b"other"));
        assert_eq!(image.mime, "image/png");
        assert_eq!(format!("{image:?}"), "ImagePayload");
        assert!(Arc::ptr_eq(&image.bytes, &image.clone().bytes));
        assert_eq!(
            Some(image),
            ImagePayload::from_base64(&STANDARD_NO_PAD.encode(bytes), None)
        );
        assert!(ImagePayload::from_bytes(bytes.to_vec(), Some("image/jpeg")).is_none());
        assert!(ImagePayload::from_bytes(b"not an image".to_vec(), None).is_none());
        assert!(ImagePayload::from_base64("!", None).is_none());
        assert!(ImagePayload::from_base64("", None).is_none());
        assert!(ImagePayload::from_bytes(vec![0; MAX_IMAGE_BYTES + 1], None).is_none());
    }
}
