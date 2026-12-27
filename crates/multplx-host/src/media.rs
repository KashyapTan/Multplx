//! Private provider output. Only a host-accepted turn may retain an original.
//! An adapter can pass bytes, never a file name, URL, or a durable handle.
use base64::{
    Engine as _,
    engine::general_purpose::{STANDARD, STANDARD_NO_PAD},
};
use std::{fmt, sync::Arc};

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

/// Temporary, redacted and shared across in-process provider observations.
/// No serializer, public byte accessor, or provider-controlled MIME labels.
#[derive(Clone, PartialEq, Eq)]
pub struct ImagePayload {
    bytes: Arc<Vec<u8>>,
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
        Some(Self {
            bytes: Arc::new(bytes),
            mime: actual,
        })
    }

    pub fn len(&self) -> usize {
        self.bytes.len()
    }

    pub fn is_empty(&self) -> bool {
        self.bytes.is_empty()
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
