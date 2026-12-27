//! Accept bytes only at typed output boundaries. The host owns all file
//! imports, storage, and promotion of private tool images to a reply.
use super::ToolActivity;
use crate::media::{ImagePayload, MAX_BATCH_BYTES, MAX_IMAGES};
use serde_json::Value;

#[derive(Default)]
struct Batch {
    images: Vec<ImagePayload>,
    bytes: usize,
    omitted: bool,
}

impl Batch {
    fn add(&mut self, image: Option<ImagePayload>) {
        let Some(image) = image else {
            self.omitted = true;
            return;
        };
        if self.images.contains(&image) {
            return;
        }
        if self.images.len() >= MAX_IMAGES || self.bytes + image.len() > MAX_BATCH_BYTES {
            self.omitted = true;
            return;
        }
        self.bytes += image.len();
        self.images.push(image);
    }

    fn blocks<'a>(&mut self, blocks: impl IntoIterator<Item = &'a Value>) {
        for block in blocks {
            if !image_block(block) {
                continue;
            }
            if self.images.len() >= MAX_IMAGES || self.bytes >= MAX_BATCH_BYTES {
                self.omitted = true;
                break;
            }
            self.add(decode_block(block));
        }
    }
}

fn image_block(block: &Value) -> bool {
    let image_mime = |v: &Value| v.as_str().is_some_and(|s| s.starts_with("image/"));
    match block["type"].as_str() {
        Some("image") => true,
        Some("resource") => image_mime(&block["resource"]["mimeType"]),
        Some("resource_link") => image_mime(&block["mimeType"]),
        _ => false,
    }
}

fn decode_block(block: &Value) -> Option<ImagePayload> {
    if let Some(audience) = block["annotations"].get("audience")
        && !audience.as_array()?.iter().any(|who| who == "user")
    {
        return None;
    }
    let (data, mime) = match block["type"].as_str()? {
        "image" if block.get("source").is_some() => {
            let source = &block["source"];
            if source["type"] != "base64" {
                return None;
            }
            (&source["data"], &source["media_type"])
        }
        "image" => (&block["data"], &block["mimeType"]),
        "resource" => {
            let resource = &block["resource"];
            (&resource["blob"], &resource["mimeType"])
        }
        // In particular, never fetch a resource_link or a source URL.
        _ => return None,
    };
    ImagePayload::from_base64(data.as_str()?, Some(mime.as_str()?))
}

impl ToolActivity {
    /// Returns the bounded, ordered images and whether declared images were
    /// omitted. An MCP result cannot assert a stored image ID or a file path.
    pub(crate) fn mcp_images(result: &Value) -> (Vec<ImagePayload>, bool) {
        if !result["error"].is_null()
            || !matches!(result.get("isError"), None | Some(Value::Bool(false)))
        {
            return (vec![], false);
        }
        let mut batch = Batch::default();
        batch.blocks(result["content"].as_array().into_iter().flatten());
        (batch.images, batch.omitted)
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::attachments::base64;
    use serde_json::json;

    fn png(index: u8) -> Value {
        let bytes = [b"\x89PNG\r\n\x1a\n".as_slice(), &[index]].concat();
        json!({"type":"image","data":base64(&bytes),"mimeType":"image/png"})
    }

    #[test]
    fn mcp_takes_only_typed_user_visible_output_bytes_in_order() {
        let gif = base64(b"GIF89aPRIVATE");
        let result = json!({
            "content":[
                {"type":"text","text":"PRIVATE","image":png(3)},
                png(1), png(1),
                {"type":"resource","resource":{"uri":"file:///outside","mimeType":"image/gif","blob":gif}},
                {"type":"resource","resource":{"mimeType":"text/plain","blob":gif}},
                {"type":"image","mimeType":"image/gif","data":gif,"annotations":{"audience":["assistant","user"]}}
            ],
            "structuredContent":{"images":[png(4)]},
            "_meta":{"images":[png(5)]}
        });
        let (images, omitted) = ToolActivity::mcp_images(&result);
        assert!(!omitted);
        assert_eq!(images.len(), 2);
        assert_eq!(Some(&images[0]), decode_block(&png(1)).as_ref());
        assert_eq!(
            Some(&images[1]),
            ImagePayload::from_base64(&gif, None).as_ref()
        );
        assert!(!format!("{images:?}").contains("PRIVATE"));
        assert!(!format!("{images:?}").contains(&gif));
    }

    #[test]
    fn mcp_does_not_import_links_private_blocks_failed_results_or_spoofed_handles() {
        let mut private = png(7);
        private["annotations"] = json!({"audience":["assistant"]});
        let invalid = json!({"content":[
            private,
            {"type":"image","source":{"type":"url","url":"https://example.invalid/private"}},
            {"type":"image","mimeType":"image/webp","data":png(0)["data"]},
            {"type":"image","mimeType":"image/png","data":""},
            {"type":"image","id":"unverified","path":"/outside"},
            {"type":"resource_link","mimeType":"image/png","uri":"file:///outside"}
        ]});
        assert_eq!(ToolActivity::mcp_images(&invalid), (vec![], true));
        for result in [
            json!({"content":[png(1)], "isError":true}),
            json!({"content":[png(1)], "isError":"false"}),
            json!({"content":[png(1)], "error":{}}),
            json!({"content":[{"type":"text","text":"ordinary"}]}),
            json!({"content":[{"type":"audio","data":"AA=="}]}),
        ] {
            assert_eq!(ToolActivity::mcp_images(&result), (vec![], false));
        }
    }

    #[test]
    fn mcp_omits_excess_images_without_discarding_accepted_siblings() {
        let images: Vec<_> = (0..=MAX_IMAGES).map(|i| png(i as u8)).collect();
        let (retained, omitted) = ToolActivity::mcp_images(&json!({"content":images}));
        assert!(omitted);
        assert_eq!(retained.len(), MAX_IMAGES);
    }
}
