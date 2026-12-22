//! Only fixed vendor status commands, and an explicitly authorized browser
//! login, may run before opening the interactive provider protocol.
use super::{AdapterProtocol, Config, Error, Guard, Path, command_base, environment};
use crate::providers::{Control, Event, HANDSHAKE, LOGIN, Observation, Target, Worker};
use std::time::Duration;

const CLAUDE_STATUS: [&str; 3] = ["auth", "status", "--json"];
const CLAUDE_LOGIN: [&str; 2] = ["auth", "login"];

fn spawn(
    guard: &Path,
    c: &Config,
    adapter: &dyn AdapterProtocol,
    args: &[String],
) -> Result<Guard, Error> {
    let mut cmd = command_base(c, adapter)?;
    cmd.current_dir(&c.home).args(args);
    if c.provider == "cursor" {
        crate::providers::cursor::check_credentials(c, &cmd)?;
    }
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

fn cursor_command(c: &Config, args: &[String], operation: &[&str]) -> bool {
    if let [script, rest @ ..] = args
        && Path::new(script) == c.executable.with_file_name("index.js")
    {
        return rest == operation;
    }
    c.existing_native.is_some() && c.executable_sha256.is_none() && args == operation
}

fn valid_status(c: &Config, args: &[String]) -> bool {
    match c.provider.as_str() {
        "claude" => args == CLAUDE_STATUS,
        "cursor" => cursor_command(c, args, &["status", "--format", "json"]),
        _ => false,
    }
}

fn valid_login(c: &Config, args: &[String]) -> bool {
    if !c.probe || c.logout || c.usage_only {
        return false;
    }
    match c.provider.as_str() {
        "claude" => args == CLAUDE_LOGIN && (c.native_login || c.private_login),
        "cursor" => c.native_login && cursor_command(c, args, &["login"]),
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
        .map_err(|error| match error.kind() {
            std::io::ErrorKind::TimedOut => Error::Timeout,
            _ => Error::Transport,
        })?;
    let code = proof.code.ok_or(Error::Transport)?;
    adapter.status(code, status_value(&c.provider, code, &bytes)?)
}

fn failure(provider: &str, message: &str) -> Option<Error> {
    if provider == "cursor" {
        crate::providers::cursor::failure(message)
    } else {
        environment::failure(message)
    }
}

fn status_value(provider: &str, code: i32, bytes: &[u8]) -> Result<serde_json::Value, Error> {
    // Claude uses exit 1 for a signed-out JSON status. Other nonzero
    // exits are failed probes and cannot justify opening a browser.
    let value = serde_json::from_slice::<serde_json::Value>(bytes);
    if let Ok(v) = &value {
        for field in [&v["error"]["message"], &v["error"]["code"], &v["error"]] {
            if let Some(error) = field.as_str().and_then(|s| failure(provider, s)) {
                return Err(error);
            }
        }
        if provider == "cursor"
            && code != 0
            && let Some(error) = v["message"]
                .as_str()
                .and_then(crate::providers::cursor::failure)
        {
            return Err(error);
        }
    } else if let Some(error) = std::str::from_utf8(bytes)
        .ok()
        .and_then(|s| failure(provider, s))
    {
        return Err(error);
    }
    if code != 0 && !(provider == "claude" && code == 1) {
        return Err(Error::Transport);
    }
    let value = value.map_err(|_| Error::Protocol)?;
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
    if !c.native_login && !c.private_login {
        return Err(Error::Auth);
    }
    if !valid_login(c, &args) {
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
    let (proof, bytes) = result.map_err(|_| Error::Uncertain)?;
    if proof.code != Some(0) {
        return Err(std::str::from_utf8(&bytes)
            .ok()
            .and_then(|s| failure(&c.provider, s))
            .unwrap_or(Error::Auth));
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
    fn cursor_status_distinguishes_entitlement_errors_from_auth_and_account_data() {
        for payload in [
            br#"{"error":{"code":"ENTITLEMENT_REQUIRED"}}"#.as_slice(),
            br#"{"message":"Your account is not entitled to this model"}"#,
            b"Model access denied",
        ] {
            assert_eq!(
                status_value("cursor", 1, payload),
                Err(Error::CursorEntitlement)
            );
        }
        assert_eq!(
            status_value("claude", 2, b"Model access denied"),
            Err(Error::Transport)
        );
        assert!(
            status_value(
                "cursor",
                0,
                br#"{"userInfo":{"teamName":"Model access denied"}}"#
            )
            .is_ok()
        );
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

    #[test]
    fn native_browser_requires_an_explicit_probe_and_fixed_arguments() {
        let mut c = Config {
            provider: "claude".into(),
            executable: "/bin/node".into(),
            probe: true,
            existing_native: Some("selected".into()),
            ..Config::default()
        };
        let login = CLAUDE_LOGIN.map(String::from);
        assert!(!valid_login(&c, &login));
        c.native_login = true;
        assert!(valid_login(&c, &login));
        c.provider = "cursor".into();
        let args = ["/bin/index.js", "login"].map(String::from);
        assert!(valid_login(&c, &args));
        assert!(!valid_login(
            &c,
            &["/other/index.js".into(), "login".into()]
        ));
        c.usage_only = true;
        assert!(!valid_login(&c, &args));
        assert_eq!(
            status_value(
                "cursor",
                1,
                br#"{"error":{"message":"certificate verification failed"}}"#
            ),
            Err(Error::Certificate)
        );
        assert_eq!(status_value("claude", 1, b"Proxy error"), Err(Error::Proxy));
    }
}
