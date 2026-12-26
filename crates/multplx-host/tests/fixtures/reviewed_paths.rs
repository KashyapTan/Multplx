//! Paths in tool requests and reviews pass through credential checks. Both
//! TMPDIR and tempfile's alphanumeric suffix can contain credential markers.
//! Keep the entire canonical path neutral and each directory private and unique.
use std::{fs::File, io::Read, os::unix::fs::PermissionsExt};

pub(super) fn tempdir() -> tempfile::TempDir {
    let mut nonce = [0; 16];
    File::open("/dev/urandom")
        .unwrap()
        .read_exact(&mut nonce)
        .unwrap();
    let name = format!(".mx-{:032x}", u128::from_be_bytes(nonce));
    tempfile::Builder::new()
        .prefix(&name)
        .rand_bytes(0)
        .permissions(std::fs::Permissions::from_mode(0o700))
        .tempdir_in("/tmp")
        .unwrap()
}
