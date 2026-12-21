use super::*;
use crate::{Cli, Command};
use clap::Parser;

#[test]
fn app_is_a_direct_command_with_no_authority_or_secret_flags() {
    for command in ["read", "discover", "session", "request"] {
        let cli = Cli::try_parse_from(["mx", "app", command]).unwrap();
        assert!(matches!(cli.command, Command::App(_)));
    }
    for command in ["approve", "register", "--target", "--token"] {
        assert!(Cli::try_parse_from(["mx", "app", command]).is_err());
    }
}

#[test]
fn cli_uses_application_actions_only() {
    for action in [
        "read", "discover", "set", "inspect", "preview", "invoke", "validate", "reset", "undo",
    ] {
        let value = json!({"action": action});
        assert_eq!(
            request(value.to_string().as_bytes()).unwrap(),
            value.to_string().as_bytes()
        );
    }
    for action in ["register", "decide", "external", "connect"] {
        assert!(request(json!({"action": action}).to_string().as_bytes()).is_err());
    }
    assert!(request(b"not JSON").is_err());
    assert!(request(br#"{"op":"settings"}"#).is_err());
}
