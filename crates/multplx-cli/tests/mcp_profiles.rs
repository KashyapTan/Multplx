//! The CLI must discover and edit provider configuration without launching
//! any configured program, logging credentials, or relying on a live account.
use std::fs;
use std::io::Write;
use std::os::unix::fs::PermissionsExt;
use std::path::Path;
use std::process::{Command, Stdio};

use serde_json::{Value, json};

fn invoke(home: &Path, action: &str, request: Value, success: bool) -> Value {
    let mut child = Command::new(env!("CARGO_BIN_EXE_mx"))
        .args(["mcp", action, "--json"])
        .env_clear()
        // Preserve coverage collection for the child without inheriting the caller’s profile.
        .envs(std::env::var_os("LLVM_PROFILE_FILE").map(|value| ("LLVM_PROFILE_FILE", value)))
        .env("HOME", home)
        .env("CODEX_HOME", home.join("codex-data"))
        .env("CLAUDE_CONFIG_DIR", home.join("claude-data"))
        .env("PI_CODING_AGENT_DIR", home.join("pi-data"))
        .env("XDG_CONFIG_HOME", home.join("preferences"))
        .current_dir(home)
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    if !request.is_null() {
        child
            .stdin
            .take()
            .unwrap()
            .write_all(request.to_string().as_bytes())
            .unwrap();
    }
    let output = child.wait_with_output().unwrap();
    assert_eq!(output.status.success(), success, "{output:?}");
    assert!(output.stderr.is_empty());
    let value: Value = serde_json::from_slice(&output.stdout).unwrap();
    assert!(!value.to_string().contains("fixture-secret"));
    assert!(!value.to_string().contains(home.to_str().unwrap()));
    value
}

#[test]
fn mcp_scoped_profiles_are_passive_and_reversible() {
    let temp = tempfile::tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let home = root.as_path();
    let server = home.join("mock-server");
    fs::write(&server, "#!/bin/sh\n: > \"$HOME/server-launched\"\n").unwrap();
    fs::set_permissions(&server, fs::Permissions::from_mode(0o700)).unwrap();
    let request = json!({"name":"fixture","transport":"stdio","targets":["codex","cursor","pi","claude"],"command":server,
        "args":["fixture-secret","two words"]});
    let first = invoke(home, "list", Value::Null, true);
    assert_eq!(first, json!({"servers":[],"warnings":[]}));
    assert!(!home.join("preferences").exists());
    let added = invoke(home, "add", request.clone(), true);
    let row = &added["servers"][0];
    assert_eq!(row["harnesses"].as_array().unwrap().len(), 4);
    assert_eq!(row["tools"], json!([]));
    assert_eq!(invoke(home, "list", Value::Null, true), added);
    assert!(invoke(home, "add", request, false)["error"].is_string());
    let files = [
        "codex-data/config.toml",
        "claude-data/.claude.json",
        "pi-data/mcp.json",
        ".cursor/mcp.json",
    ];
    for file in files {
        let content = fs::read_to_string(home.join(file)).unwrap();
        assert!(content.contains("fixture-secret"));
    }
    let remove = json!({"name":"fixture","revision":row["revision"]});
    assert_eq!(invoke(home, "remove", remove, true), first);
    for file in files {
        assert!(
            !fs::read_to_string(home.join(file))
                .unwrap()
                .contains("fixture")
        );
    }
    assert!(!home.join("server-launched").exists());
}
