//! Exercise the signed UI fixture discovery path through the real host.
use super::*;
use std::os::unix::fs::symlink;

fn detect(host: &mut Host, provider: &str) -> Value {
    let snapshot = host.read("snapshot");
    let response = host.ask(json!({
        "op":"settings", "target":main_target(&snapshot),
        "action":{"kind":"detect_provider","provider":provider}
    }));
    assert_eq!(response["type"], "settings", "{response}");
    response["value"].clone()
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn only_pinned_peers_in_opted_in_ui_workspaces_are_detected() {
    let mut lab = Lab::new();
    lab.path = lab.path.join("mx-ui-12345678-1234-1234-1234-123456789ABC");
    lab.controls = lab.path.join(".host-e2e");
    for path in [&lab.path, &lab.controls, &lab.path.join("user")] {
        fs::DirBuilder::new().mode(0o700).create(path).unwrap();
    }
    let mut host = lab.launch_with_profile("user");
    host.read("hello");
    let peers = [
        ("codex", "codex", "MULTPLX_TEST_CODEX_PEER"),
        ("claude", "claude", "MULTPLX_TEST_CLAUDE_PEER"),
        ("cursor", "cursor-agent", "MULTPLX_TEST_CURSOR_PEER"),
    ];
    let empty = json!({"candidate":null,"homebrew":false});
    for (id, name, key) in peers {
        let source = std::env::var_os(key).unwrap();
        let path = lab.controls.join(name);
        fs::copy(&source, &path).unwrap();
        assert_eq!(detect(&mut host, id), empty);
        let flag = lab.controls.join(format!("discover-{id}"));
        symlink(&path, &flag).unwrap();
        assert_eq!(detect(&mut host, id), empty);
        fs::remove_file(&flag).unwrap();
        fs::write(&flag, []).unwrap();
        let detected = detect(&mut host, id);
        assert_eq!(detected["candidate"]["path"], json!(path));
        assert_eq!(detected["candidate"]["origin"], "path");
        assert_eq!(detected["cli_profile"], true);
        fs::remove_file(&path).unwrap();
        symlink(&source, &path).unwrap();
        assert_eq!(detect(&mut host, id), empty);
        fs::remove_file(&path).unwrap();
        fs::write(&path, b"untrusted replacement").unwrap();
        assert_eq!(detect(&mut host, id), empty);
        fs::remove_file(&path).unwrap();
        fs::copy(std::env::var_os("MULTPLX_TEST_CODEX_NEXT").unwrap(), &path).unwrap();
        if id == "codex" {
            assert_eq!(detected["candidate"]["version"], "0.174.0");
            let next = detect(&mut host, id);
            assert_eq!(next["candidate"]["path"], json!(path));
            assert_eq!(next["candidate"]["version"], "0.177.4");
            assert_eq!(next["cli_profile"], true);
            fs::remove_file(&flag).unwrap();
            assert_eq!(detect(&mut host, id), empty);
            fs::write(&flag, []).unwrap();
        } else {
            assert_eq!(detect(&mut host, id), empty);
        }
        fs::remove_file(&path).unwrap();
        fs::copy(&source, &path).unwrap();
        let snapshot = host.read("snapshot");
        host.accept(json!({"op":"adopt_provider","provider":id,"path":path,
            "expected_version":detected["candidate"]["version"],
            "target":main_target(&snapshot)}));
    }
    host.quit();
    fs::DirBuilder::new()
        .mode(0o700)
        .create(lab.path.join("home"))
        .unwrap();
    let mut other = lab.launch();
    other.read("hello");
    for (id, _, _) in peers {
        assert_eq!(detect(&mut other, id), empty);
    }
    other.quit();
    assert!(!lab.controls.join("events").exists());
}
