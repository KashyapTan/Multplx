//! Compatibility adapter. Profile mutation and redaction live in the shared library.
use multplx_core::mcp::{Action, Provider, manage};
use serde_json::{Value, json};
use std::{collections::BTreeMap, ffi::OsString, io::Read, path::PathBuf};
type Result<T> = std::result::Result<T, &'static str>;
const HELP: &str = r#"Usage: mx mcp <list|add|remove> --json

list      Read the active user's Codex, Claude, Cursor and Pi MCP configuration.
          Configured servers may require approval, login or a new session.
add       Read one JSON object on stdin. Select user profiles explicitly.
          {"name":"docs","transport":"http","url":"https://example.org/mcp","targets":["codex","claude","cursor","pi"]}
          {"name":"local","transport":"stdio","command":"my-server","args":[],"targets":["pi"]}
remove    Read {"name":"docs","revision":"..."} using the revision from list.
          Only unchanged entries added by Multplx can be removed.

Changes affect selected user profiles outside Multplx too. Only add trusted
servers. A harness can run the command or connect automatically. Supply no
secrets. Use provider-native authentication and approval controls.
"#;

pub(crate) fn run(args: &[OsString]) -> i32 {
    if args.is_empty() || args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return 0;
    }
    let result = match args {
        [action, flag] if flag == "--json" => {
            execute(action.to_str().unwrap_or_default(), std::io::stdin().lock())
        }
        _ => Err("Expected mx mcp <list|add|remove> --json."),
    };
    match result {
        Ok(value) => {
            println!("{value}");
            0
        }
        Err(message) => {
            println!("{}", json!({"error":message}));
            1
        }
    }
}

fn execute(action: &str, input: impl Read) -> Result<Value> {
    let home = std::env::var_os("HOME")
        .map(PathBuf::from)
        .ok_or("Missing user home.")?;
    let user = |env: &str, default: &str| {
        std::env::var_os(env)
            .filter(|value| !value.is_empty())
            .map(PathBuf::from)
            .unwrap_or_else(|| home.join(default))
    };
    let receipt = user("XDG_CONFIG_HOME", ".config").join("multplx/mcp.json");
    let paths = BTreeMap::from([
        (
            Provider::Codex,
            user("CODEX_HOME", ".codex").join("config.toml"),
        ),
        (
            Provider::Claude,
            std::env::var_os("CLAUDE_CONFIG_DIR")
                .filter(|value| !value.is_empty())
                .map(PathBuf::from)
                .unwrap_or_else(|| home.clone())
                .join(".claude.json"),
        ),
        (Provider::Cursor, home.join(".cursor/mcp.json")),
        (
            Provider::Pi,
            user("PI_CODING_AGENT_DIR", ".pi/agent").join("mcp.json"),
        ),
    ]);
    manage(Action::try_from(action)?, input, &receipt, &paths)
}

#[cfg(test)]
#[test]
fn mcp_arguments() {
    use super::mcp::run;
    assert_eq!(run(&[]), 0);
    assert_eq!(run(&["--help".into()]), 0);
    assert_eq!(run(&["other".into()]), 1);
    assert_eq!(run(&["other".into(), "--json".into()]), 1);
}
