//! Synthetic MCP results used by all three adopted peers. Generate actual
//! compressed RGB images only for the requested turn, outside the test tree.
use base64::{Engine as _, engine::general_purpose::STANDARD};
use flate2::{Compression, Crc, write::ZlibEncoder};
use serde_json::{Value, json};
use sha2::{Digest, Sha256};
use std::io::Write;

fn chunk(out: &mut Vec<u8>, name: &[u8; 4], data: &[u8]) {
    let mut crc = Crc::new();
    crc.update(name);
    crc.update(data);
    out.extend(u32::try_from(data.len()).unwrap().to_be_bytes());
    out.extend(name);
    out.extend(data);
    out.extend(crc.sum().to_be_bytes());
}

// A deterministic textured gradient. The dither leaves enough entropy to
// exceed the old frame limit even *after* PNG compression, without padding.
fn png(width: u32, height: u32, tint: [u8; 3]) -> Vec<u8> {
    let mut out = b"\x89PNG\r\n\x1a\n".to_vec();
    let mut header = width.to_be_bytes().to_vec();
    header.extend(height.to_be_bytes());
    header.extend([8, 2, 0, 0, 0]);
    chunk(&mut out, b"IHDR", &header);
    let mut pixels = ZlibEncoder::new(Vec::new(), Compression::fast());
    let mut row = Vec::new();
    let mut seed = 1u32;
    for y in 0..height {
        row.clear();
        row.push(0);
        for x in 0..width {
            let glow = ((x * 70 / width) + ((height - y) * 40 / height)) as u8;
            for base in tint {
                seed = seed.wrapping_mul(1664525).wrapping_add(1013904223);
                row.push(base + glow + (seed >> 26) as u8);
            }
        }
        pixels.write_all(&row).unwrap();
    }
    chunk(&mut out, b"IDAT", &pixels.finish().unwrap());
    chunk(&mut out, b"IEND", &[]);
    out
}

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
