//! Synthetic MCP results used by all three adopted peers. Generate actual
//! compressed RGB images only for the requested turn, outside the test tree.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
#[path = "../../tests/fixtures/png.rs"]
mod fixture;

pub(crate) use fixture::png;

pub fn results(text: &str, record: impl Fn(&str, Value)) -> Vec<(&'static str, Vec<Value>)> {
    match text {
        "controlled image results" => {
            let originals = [
                png(96, 64, [15, 15, 15]),
                png(1024, 640, [0, 45, 78]),
                png(240, 320, [78, 15, 0]),
            ];
            assert!(originals[1].len() > 1024 * 1024);
            record("image-bytes", json!(originals.each_ref().map(Vec::len)));
            record(
                "image-hashes",
                json!(
                    originals
                        .each_ref()
                        .map(|bytes| { format!("{:x}", Sha256::digest(bytes)) })
                ),
            );
            let [preview, large, portrait] = originals.map(|bytes| {
                json!({"type":"image","mimeType":"image/png","data":STANDARD.encode(bytes)})
            });
            vec![
                ("navigation", vec![preview]),
                ("output", vec![large, portrait]),
            ]
        }
        "controlled invalid preview" => {
            // Valid transport and successful tool, invalid declared image.
            // The failed display must not erase tool settlement or block chat.
            let data = STANDARD.encode(vec![0x5au8; 1024 * 1024 + 1]);
            vec![(
                "invalid-preview",
                vec![json!({
                    "type":"image","mimeType":"image/png","data":data
                })],
            )]
        }
        "controlled dataset" => {
            let table = "private-cell,125,87\n".repeat(65_536);
            assert!(table.len() > 1024 * 1024);
            vec![("dataset", vec![json!({"type":"text","text":table})])]
        }
        _ => vec![],
    }
}

// Use the handles delivered over this provider's real tool channel. The
// preview must stay in activity. Never derive UI identifiers or read storage.
pub(super) fn promote(mut rpc: impl FnMut(&str, Value) -> (bool, Value)) {
    let (success, list) = rpc("mx_images", json!({"action":"list"}));
    assert!(success, "{list}");
    let entries = list["images"].as_array().unwrap();
    assert_eq!(entries.len(), 3, "{list}");
    assert!(entries[1]["size"].as_u64().unwrap() > 1024 * 1024);
    let chosen = [&entries[1], &entries[2]].map(|entry| {
        assert_eq!(entry["mime"], "image/png");
        let id = entry["id"].as_str().unwrap();
        assert_eq!(id.len(), 64);
        assert!(id.bytes().all(|b| b.is_ascii_hexdigit()));
        json!({"id":id})
    });
    let (success, shown) = rpc("mx_images", json!({"action":"show","images":chosen}));
    assert!(success, "{shown}");
    assert_eq!(shown["status"], "shown");
    assert_eq!(shown["images"].as_array().unwrap().len(), 2);
}
