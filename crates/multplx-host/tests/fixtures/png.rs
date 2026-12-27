//! Small deterministic image generator for disposable host and provider tests.
use flate2::{Compression, Crc, write::ZlibEncoder};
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
pub fn png(width: u32, height: u32, tint: [u8; 3]) -> Vec<u8> {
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
