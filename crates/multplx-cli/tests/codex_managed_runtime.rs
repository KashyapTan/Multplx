//! Exercise the private-socket launcher and wake lifecycle under Rust coverage.
use std::path::Path;
use std::process::Command;

#[test]
fn managed_codex_binds_the_exact_provider_and_holds_unsettled_wakes() {
    let repository = Path::new(env!("CARGO_MANIFEST_DIR")).join("../..");
    let output = Command::new("python3")
        .arg(repository.join("tests/fixtures/codex-managed-runtime.py"))
        .arg(env!("CARGO_BIN_EXE_mx"))
        .arg(&repository)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "fixture failed: {}\n{}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}
