//! Accept bytes only at typed output boundaries. The host owns all file
//! imports, storage, and promotion of private tool images to a reply.
use super::ToolActivity;
use crate::media::{ImagePayload, MAX_BATCH_BYTES, MAX_IMAGES};
use crate::providers::Event;
use serde_json::Value;

#[derive(Default)]
struct Batch {
    images: Vec<ImagePayload>,
    omitted: bool,
}

impl Batch {
    fn bytes(&self) -> usize {
        self.images.iter().map(ImagePayload::len).sum()
    }

    fn add(&mut self, image: Option<ImagePayload>) {
        let Some(image) = image else {
            self.omitted = true;
            return;
        };
        if self.images.contains(&image) {
            return;
        }
        if self.images.len() >= MAX_IMAGES || self.bytes() + image.len() > MAX_BATCH_BYTES {
            self.omitted = true;
            return;
        }
        self.images.push(image);
    }

    fn blocks<'a>(&mut self, blocks: impl IntoIterator<Item = &'a Value>) {
        for block in blocks {
            if !image_block(block) {
                continue;
            }
            if self.images.len() >= MAX_IMAGES || self.bytes() >= MAX_BATCH_BYTES {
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

fn data_url(url: &str) -> Option<ImagePayload> {
    let (mime, data) = url.strip_prefix("data:")?.split_once(";base64,")?;
    ImagePayload::from_base64(data, Some(mime))
}

impl ToolActivity {
    pub(in crate::providers) fn codex_images(&mut self, kind: &str, item: &Value) {
        if self.status != "completed" || !item["error"].is_null() {
            return;
        }
        match kind {
            "mcpToolCall" => {
                (self.images, self.omitted_images) = Self::mcp_images(&item["result"]);
            }
            "dynamicToolCall" if item["success"] == true => {
                let mut batch = Batch::default();
                for block in item["contentItems"].as_array().into_iter().flatten() {
                    if block["type"] != "inputImage" {
                        continue;
                    }
                    if batch.images.len() == MAX_IMAGES || batch.bytes() == MAX_BATCH_BYTES {
                        batch.omitted = true;
                        break;
                    }
                    batch.add(block["imageUrl"].as_str().and_then(data_url));
                }
                self.images = batch.images;
                self.omitted_images = batch.omitted;
            }
            // savedPath and fileId are not authority to open anything.
            "imageGeneration" if item["failure"].is_null() => {
                let image = item["result"].as_str().and_then(|result| {
                    if result.starts_with("data:") {
                        data_url(result)
                    } else {
                        ImagePayload::from_base64(result, None)
                    }
                });
                self.omitted_images = image.is_none();
                self.images.extend(image);
            }
            _ => {}
        }
    }

    pub(in crate::providers) fn claude_images(&mut self, block: &Value) {
        if !matches!(block.get("is_error"), None | Some(Value::Bool(false)))
            || block.get("status").is_some_and(|s| s != "completed")
            || !block["error"].is_null()
        {
            return;
        }
        let mut batch = Batch::default();
        batch.blocks(block["content"].as_array().into_iter().flatten());
        if batch.omitted || !batch.images.is_empty() {
            self.omitted_images = batch.omitted;
            // The Messages protocol allows a successful tool_result to omit
            // is_error. This only affects the label on this matched result.
            self.status = "completed";
            self.images = batch.images;
        }
    }
}

/// ACP 1 patches `content` and `rawOutput` independently. Omitted fields
/// keep their previous values until the matched tool settles. Retain only
/// decoded bytes, capped across all live calls for this prompt.
#[derive(Default)]
pub(in crate::providers) struct AcpImages(std::collections::BTreeMap<String, Patch>);

#[derive(Default)]
struct Patch {
    content: Batch,
    output: Batch,
    charge: (usize, usize),
}

impl Patch {
    fn update(&mut self, update: &Value) {
        if !update["content"].is_null() {
            self.content = Batch::default();
            let blocks = update["content"].as_array().into_iter().flatten();
            self.content.blocks(
                blocks
                    .filter(|part| part["type"] == "content")
                    .map(|part| &part["content"]),
            );
        }
        let raw = &update["rawOutput"];
        if !raw.is_null() {
            self.output = Batch::default();
            let blocks = raw.as_array().or_else(|| raw["content"].as_array());
            if let Some(blocks) = blocks {
                self.output.blocks(blocks);
            } else {
                self.output.blocks([raw]);
            }
        }
    }

    // Cursor can repeat the same bytes in both fields. Share one payload
    // while retaining both associations so that either field may be cleared.
    fn limit(&mut self, available: (usize, usize)) {
        self.charge = (0, 0);
        let mut keep = |image: &ImagePayload| {
            if self.charge.0 == available.0 || self.charge.1 + image.len() > available.1 {
                return false;
            }
            self.charge.0 += 1;
            self.charge.1 += image.len();
            true
        };
        let before = self.content.images.len();
        self.content.images.retain(&mut keep);
        self.content.omitted |= self.content.images.len() < before;
        let before = self.output.images.len();
        self.output.images.retain_mut(|image| {
            if let Some(shared) = self.content.images.iter().find(|other| **other == *image) {
                *image = shared.clone();
                true
            } else {
                keep(image)
            }
        });
        self.output.omitted |= self.output.images.len() < before;
    }
}

impl AcpImages {
    pub(in crate::providers) fn observe(
        &mut self,
        id: &str,
        update: &Value,
        eligible: bool,
        active: bool,
        activity: &mut ToolActivity,
    ) {
        let mut patch = self.0.remove(id).unwrap_or_default();
        if !eligible || update["status"] == "pending" || !active && activity.status != "completed" {
            return;
        }
        patch.update(update);
        if active {
            let available = self
                .0
                .values()
                .fold((MAX_IMAGES, MAX_BATCH_BYTES), |(count, bytes), other| {
                    (count - other.charge.0, bytes - other.charge.1)
                });
            patch.limit(available);
            if patch.charge.0 > 0 || patch.content.omitted || patch.output.omitted {
                self.0.insert(id.to_owned(), patch);
            }
        } else {
            let mut batch = patch.content;
            for image in patch.output.images {
                batch.add(Some(image));
            }
            activity.images = batch.images;
            activity.omitted_images = batch.omitted || patch.output.omitted;
        }
    }
}

impl Event {
    /// Native assistant output is already a deliverable. An empty list
    /// lets the host report an unavailable image without failing the turn.
    pub(in crate::providers) fn assistant_images(
        item: String,
        blocks: &[Value],
    ) -> impl Iterator<Item = Self> {
        let mut batch = Batch::default();
        batch.blocks(blocks);
        // Keep valid siblings. The host deduplicates this warning per turn.
        let warning = batch.omitted.then(|| Self::Images {
            item: item.clone(),
            images: vec![],
        });
        let retained = (!batch.images.is_empty()).then_some(Self::Images {
            item,
            images: batch.images,
        });
        retained.into_iter().chain(warning)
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
    fn large_images_across_adapters_use_the_same_bounded_decoding() {
        let mut bytes = vec![17; crate::protocol::MAX_FRAME_BYTES + 1];
        bytes[..3].copy_from_slice(&[255, 216, 255]);
        let data = base64(&bytes);
        let mcp = json!({"type":"image","mimeType":"image/jpeg","data":data});
        let mut codex = ToolActivity::codex("mcpToolCall", &json!({"status":"completed"}));
        codex.codex_images("mcpToolCall", &json!({"result":{"content":[mcp]}}));
        assert_eq!(codex.images.len(), 1);
        assert_eq!(codex.images[0].len(), bytes.len());
        let mut claude = ToolActivity::claude("Read", None);
        claude.claude_images(&json!({"content":[{"type":"image","source":{"type":"base64","media_type":"image/jpeg","data":data}}]}));
        assert_eq!(claude.images, codex.images);
        let mut acp = AcpImages::default();
        let mut cursor = ToolActivity::cursor("read", Some("completed"));
        acp.observe(
            "t",
            &json!({"status":"completed", "content":[{"type":"content","content":mcp}]}),
            true,
            false,
            &mut cursor,
        );
        assert_eq!(cursor.images, codex.images);
        assert!(format!("{codex:?}").len() < 512);
    }

    #[test]
    fn acp_limits_pending_images_across_live_calls_and_releases_on_failure() {
        let mut acp = AcpImages::default();
        let mut activity = ToolActivity::cursor("read", None);
        let patch = json!({"rawOutput":{"content":[png(3)]}});
        for i in 0..=MAX_IMAGES {
            acp.observe(&i.to_string(), &patch, true, true, &mut activity);
        }
        let charged = |acp: &AcpImages| acp.0.values().map(|p| p.charge.0).sum::<usize>();
        assert_eq!(charged(&acp), MAX_IMAGES);
        assert!(activity.images.is_empty());
        acp.observe("0", &json!({"status":"failed"}), true, false, &mut activity);
        assert_eq!(charged(&acp), MAX_IMAGES - 1);
        assert!(activity.images.is_empty());
    }

    #[test]
    fn mirrored_acp_images_are_charged_once_without_losing_sparse_results() {
        let mut acp = AcpImages::default();
        let mut activity = ToolActivity::cursor("read", None);
        let images: Vec<_> = (0..MAX_IMAGES).map(|i| png(i as u8)).collect();
        let content: Vec<_> = images
            .iter()
            .map(|image| json!({"type":"content","content":image}))
            .collect();
        let patch = json!({"content":content,"rawOutput":{"content":images}});
        acp.observe("tool", &patch, true, true, &mut activity);
        assert_eq!(acp.0["tool"].charge.0, MAX_IMAGES);
        let mut completed = ToolActivity::cursor("read", Some("completed"));
        acp.observe(
            "tool",
            &json!({"content":[],"status":"completed"}),
            true,
            false,
            &mut completed,
        );
        assert_eq!(completed.images.len(), MAX_IMAGES);
        assert!(acp.0.is_empty());
    }

    #[test]
    fn unavailable_images_never_replace_tool_completion_or_expose_data() {
        let result = json!({"status":"completed","result":{"content":[{"type":"image","mimeType":"image/png","data":"PRIVATE!"}]}});
        let mut codex = ToolActivity::codex("mcpToolCall", &result);
        codex.codex_images("mcpToolCall", &result);
        let mut claude = ToolActivity::claude("Read", None);
        claude.claude_images(&result["result"]);
        let mut cursor = ToolActivity::cursor("read", Some("completed"));
        let mut acp = AcpImages::default();
        acp.observe(
            "tool",
            &json!({"rawOutput":result["result"]}),
            true,
            true,
            &mut cursor,
        );
        acp.observe(
            "tool",
            &json!({"status":"completed"}),
            true,
            false,
            &mut cursor,
        );
        for activity in [codex, claude, cursor] {
            assert_eq!(activity.status, "completed");
            assert!(activity.images.is_empty());
            assert!(activity.text().ends_with(" · Image unavailable"));
            assert!(!activity.text().contains("PRIVATE"));
        }
    }

    #[test]
    fn partial_images_warn_once_and_keep_the_valid_payload() {
        let blocks = [
            png(0),
            json!({"type":"image","mimeType":"image/png","data":""}),
            png(1),
        ];
        let events: Vec<_> = Event::assistant_images("item".into(), &blocks).collect();
        assert!(
            matches!(&events[..], [Event::Images{images:kept,..},Event::Images{images:warning,..}] if kept.len()==2 && warning.is_empty())
        );
        let content:Vec<_> = (0..=MAX_IMAGES).map(|i| json!({
            "type":"inputImage","imageUrl":format!("data:image/png;base64,{}",png(i as u8)["data"].as_str().unwrap())
        })).collect();
        let item = json!({"status":"completed","success":true,"contentItems":content});
        let mut activity = ToolActivity::codex("dynamicToolCall", &item);
        activity.codex_images("dynamicToolCall", &item);
        assert_eq!(activity.images.len(), MAX_IMAGES);
        assert!(activity.text().ends_with(" · Some images unavailable"));
        activity.images.clear();
        assert_eq!(activity.text(), "Workspace tool · Image unavailable");
    }

    #[test]
    fn mcp_omits_excess_images_without_discarding_accepted_siblings() {
        let images: Vec<_> = (0..=MAX_IMAGES).map(|i| png(i as u8)).collect();
        let (retained, omitted) = ToolActivity::mcp_images(&json!({"content":images}));
        assert!(omitted);
        assert_eq!(retained.len(), MAX_IMAGES);
    }
}
