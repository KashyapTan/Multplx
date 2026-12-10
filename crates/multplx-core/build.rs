//! Build identity used by the installed runtime's native Codex hook bundle.
use std::env;
use std::fs;
use std::path::{Path, PathBuf};

use sha2::{Digest, Sha256};

// The handlers share runtime dispatch, terminal/queue transport, task state,
// and supervision. Include those crates conservatively. The excluded CLI
// modules are independent entry points that the handlers cannot dispatch to.
const RUNTIME_CRATES: [&str; 4] = ["backend", "cli", "core", "domain"];
const UNRELATED_CLI: [&str; 6] = [
    "session_start.rs",
    "status_snapshot.rs",
    "system_snapshot.rs",
    "tooling",
    "workspace_message.rs",
    "workspace_tui.rs",
];

fn input(hash: &mut Sha256, name: &str, bytes: &[u8]) {
    hash.update((name.len() as u64).to_le_bytes());
    hash.update(name.as_bytes());
    hash.update((bytes.len() as u64).to_le_bytes());
    hash.update(bytes);
}

fn track(path: &Path) {
    println!("cargo:rerun-if-changed={}", path.display());
}

fn file(hash: &mut Sha256, workspace: &Path, path: &Path) {
    track(path);
    let resolved = path.canonicalize().unwrap();
    if path != resolved {
        track(&resolved);
    }
    input(
        hash,
        path.strip_prefix(workspace).unwrap().to_str().unwrap(),
        &fs::read(path).unwrap_or_else(|error| panic!("cannot read {}: {error}", path.display())),
    );
}

fn sources(hash: &mut Sha256, workspace: &Path, directory: &Path, exclusions: &[&str]) {
    track(directory);
    let mut entries = fs::read_dir(directory)
        .unwrap()
        .map(|entry| entry.unwrap())
        .collect::<Vec<_>>();
    entries.sort_by_key(|entry| entry.file_name());
    for entry in entries {
        if exclusions.iter().any(|name| entry.file_name() == *name) {
            continue;
        }
        let path = entry.path();
        if entry.file_type().unwrap().is_dir() {
            sources(hash, workspace, &path, &[]);
        } else {
            file(hash, workspace, &path);
        }
    }
}

fn main() {
    let manifest = PathBuf::from(env::var_os("CARGO_MANIFEST_DIR").unwrap())
        .canonicalize()
        .unwrap();
    let workspace = manifest.join("../..").canonicalize().unwrap();
    let mut hash = Sha256::new();
    file(&mut hash, &workspace, &manifest.join("build.rs"));

    // A Multplx version bump by itself does not change the hook implementation.
    // Track the actual dependency versions, checksums and build settings.
    let workspace_manifest = workspace.join("Cargo.toml");
    track(&workspace_manifest);
    let workspace_manifest = fs::read_to_string(workspace_manifest).unwrap();
    let build_settings = workspace_manifest
        .lines()
        .filter(|line| !line.starts_with("version = "))
        .collect::<Vec<_>>()
        .join("\n");
    input(&mut hash, "Cargo.toml", build_settings.as_bytes());
    let lock = workspace.join("Cargo.lock");
    track(&lock);
    for package in fs::read_to_string(lock).unwrap().split("[[package]]") {
        let local = package.contains("\nname = \"multplx-") && !package.contains("\nsource = ");
        let dependency = package
            .lines()
            .filter(|line| !local || !line.starts_with("version = "))
            .collect::<Vec<_>>()
            .join("\n");
        input(&mut hash, "Cargo.lock", dependency.as_bytes());
    }

    for name in RUNTIME_CRATES {
        let directory = workspace.join("crates").join(format!("multplx-{name}"));
        file(&mut hash, &workspace, &directory.join("Cargo.toml"));
        let exclusions = if name == "cli" {
            &UNRELATED_CLI[..]
        } else {
            &[]
        };
        sources(&mut hash, &workspace, &directory.join("src"), exclusions);
    }
    let mut options = env::vars()
        .filter(|(key, _)| key.starts_with("CARGO_CFG_") || key.starts_with("CARGO_FEATURE_"))
        .collect::<Vec<_>>();
    options.sort();
    for (name, value) in options {
        input(&mut hash, &name, value.as_bytes());
    }
    println!(
        "cargo:rustc-env=MX_CODEX_HOOK_RUNTIME_SOURCE={:x}",
        hash.finalize()
    );
}
