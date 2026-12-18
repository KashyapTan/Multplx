//! Only fixed vendor status commands, and one explicit private browser
//! login, may run before opening the interactive provider protocol.
use super::{AdapterProtocol, Config, Error, Guard, Path, command_base};
use crate::providers::{Control, Event, HANDSHAKE, LOGIN, Observation, Target, Worker};
use std::time::Duration;

const CLAUDE_STATUS: [&str; 6] = [
    "--safe-mode",
    "--setting-sources",
    "",
    "auth",
    "status",
    "--json",
];
const CLAUDE_LOGIN: [&str; 6] = [
    "--safe-mode",
    "--setting-sources",
    "",
    "auth",
    "login",
    "--claudeai",
];

fn spawn(
    guard: &Path,
    c: &Config,
    adapter: &dyn AdapterProtocol,
    args: &[String],
) -> Result<Guard, Error> {
    let mut cmd = command_base(c, adapter)?;
    cmd.current_dir(&c.home).args(args);
    if input_free(c, args) {
        Guard::spawn_verified_probe(guard, cmd, c.launch_sha256())
    } else {
        Guard::spawn_verified(guard, cmd, c.launch_sha256())
    }
    .map_err(|_| Error::Transport)
}

// The driver never sends input to JSON status commands. Keep the real
// browser login's input pipe open for the entire authorization flow.
fn input_free(c: &Config, args: &[String]) -> bool {
    #[cfg(all(feature = "host-fixtures", debug_assertions))]
    if c.provider == "claude"
        && args == CLAUDE_LOGIN
        && option_env!("MULTPLX_TEST_CLAUDE_SHA256") == Some(c.sha256.as_str())
    {
        return true;
    }
    valid_status(c, args)
}

fn valid_status(c: &Config, args: &[String]) -> bool {
    match c.provider.as_str() {
        "claude" => args == CLAUDE_STATUS,
        "cursor" => {
            matches!(args,[script,operation,format,json] if Path::new(script)==c.executable.with_file_name("index.js") && operation=="status" && format=="--format" && json=="json")
        }
        _ => false,
    }
}

pub(super) fn status(
    guard: &Path,
    c: &Config,
    adapter: &mut dyn AdapterProtocol,
) -> Result<(), Error> {
    let args = adapter.status_args().ok_or(Error::Policy)?;
    if !valid_status(c, &args) {
        return Err(Error::Policy);
    }
    let (proof, bytes) = spawn(guard, c, adapter, &args)?
        .finish_probe(Duration::from_secs(15), || false)
        .map_err(|_| Error::Transport)?;
    let code = proof.code.ok_or(Error::Transport)?;
    adapter.status(code, status_value(&c.provider, code, &bytes)?)
}

fn status_value(provider: &str, code: i32, bytes: &[u8]) -> Result<serde_json::Value, Error> {
    // Claude uses exit 1 for a signed-out JSON status. Other nonzero
    // exits are failed probes and cannot justify opening a browser.
    if code != 0 && !(provider == "claude" && code == 1) {
        return Err(Error::Transport);
    }
    let value: serde_json::Value = serde_json::from_slice(bytes).map_err(|_| Error::Protocol)?;
    if !value.is_object() {
        return Err(Error::Protocol);
    }
    Ok(value)
}

fn interrupted(worker: &Worker, target: &Target) -> bool {
    !matches!(worker.receive(target), Ok(None))
}

pub(super) fn prepare(
    guard: &Path,
    c: &Config,
    adapter: &mut dyn AdapterProtocol,
    route: Option<(&Worker, &Target)>,
) -> Result<(), Error> {
    // Generic ACP 2.x negotiated its cached identity in-band. It has no
    // native status command and cannot launch with role tools or write access.
    if c.provider == "codex"
        || (c.provider == "cursor"
            && crate::providers::version::generic_acp(&c.version)
            && c.tools.is_empty()
            && !c.writable
            && !c.full_access
            && !c.private_login
            && adapter.status_args().is_none())
    {
        return Ok(());
    }
    status(guard, c, adapter)?;
    let Some(args) = adapter.login_args() else {
        return Ok(());
    };
    if args != CLAUDE_LOGIN
        || c.provider != "claude"
        || !c.private_login
        || !c.probe
        || c.logout
        || c.usage_only
        || c.existing_native.is_some()
        || c.claude_home.is_some()
    {
        return Err(Error::Policy);
    }
    // The host can decline when setup was cancelled or is draining. A
    // stand-alone Driver has no authority to open a browser on its own.
    let (worker, target) = route.ok_or(Error::Policy)?;
    worker.publish(Observation::Event(Event::SignedOut))?;
    let permit = worker
        .receiver
        .recv_timeout(HANDSHAKE)
        .map_err(|_| Error::Transport)?;
    if permit.target != *target
        || !matches!(permit.command, Control::Login)
        || interrupted(worker, target)
    {
        return Err(Error::Stale);
    }
    let mut login = spawn(guard, c, adapter, &args)?;
    worker.publish(Observation::Authenticating(login.proof().clone()))?;
    let result = login.finish_probe(LOGIN, || interrupted(worker, target));
    let exit = login.stop().map_err(|_| Error::Uncertain)?;
    if !exit.output_closed {
        return Err(Error::Uncertain);
    }
    worker.publish(Observation::AuthExited(exit))?;
    // Closing a local browser handoff does not establish remote cancellation.
    let (proof, _) = result.map_err(|_| Error::Uncertain)?;
    if proof.code != Some(0) {
        return Err(Error::Auth);
    }
    if interrupted(worker, target) {
        return Err(Error::Uncertain);
    }
    status(guard, c, adapter)?;
    if adapter.login_args().is_some() {
        return Err(Error::Auth);
    }
    if interrupted(worker, target) {
        return Err(Error::Uncertain);
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn failed_probes_are_not_a_sign_in_request() {
        let signed_out = br#"{"loggedIn":false,"authMethod":"none"}"#;
        assert!(status_value("claude", 1, signed_out).is_ok());
        assert!(status_value("claude", 0, br#"{"loggedIn":true}"#).is_ok());
        assert_eq!(
            status_value("claude", 1, b"unexpected output"),
            Err(Error::Protocol)
        );
        assert_eq!(status_value("claude", 2, signed_out), Err(Error::Transport));
        assert_eq!(status_value("cursor", 1, b"{}"), Err(Error::Transport));
    }
    #[test]
    fn preflight_accepts_no_prompt_login_or_script_substitution() {
        let mut c = Config {
            provider: "claude".into(),
            executable: "/bundle/node".into(),
            ..Config::default()
        };
        assert!(input_free(&c, &CLAUDE_STATUS.map(String::from)));
        assert!(!input_free(&c, &CLAUDE_LOGIN.map(String::from)));
        assert!(valid_status(&c, &CLAUDE_STATUS.map(String::from)));
        assert!(!valid_status(&c, &CLAUDE_LOGIN.map(String::from)));
        c.provider = "cursor".into();
        let mut args = ["/bundle/index.js", "status", "--format", "json"].map(String::from);
        assert!(input_free(&c, &args));
        assert!(valid_status(&c, &args));
        args[0] = "/other/index.js".into();
        assert!(!valid_status(&c, &args));
    }
}
