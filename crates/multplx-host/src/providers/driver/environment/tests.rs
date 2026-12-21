use super::*;
use std::collections::BTreeMap;

fn child(provider: &str, variables: &[(&str, &str)]) -> Result<Command, Error> {
    let vars = variables.iter().copied().collect::<BTreeMap<_, _>>();
    let mut cmd = Command::new("/usr/bin/env");
    cmd.env("STALE", "sensitive");
    configure(
        &mut cmd,
        provider,
        Path::new("/test home"),
        "effective-name",
        &|key| vars.get(key).map(|s| s.to_string()),
    )?;
    Ok(cmd)
}

fn received(mut cmd: Command) -> BTreeMap<String, String> {
    let output = cmd.output().unwrap();
    assert!(output.status.success());
    String::from_utf8(output.stdout)
        .unwrap()
        .lines()
        .map(|s| s.split_once('=').unwrap())
        .map(|(k, v)| (k.into(), v.into()))
        .collect()
}

#[test]
fn native_process_receives_identity_network_and_only_its_settings() {
    let values = [
        ("HOME", "/fake"),
        ("LOGNAME", "impersonated"),
        ("USER", "fake"),
        (
            "PATH",
            "/custom/bin::.:relative:/opt/homebrew/bin:/custom/bin:/tools/../bad",
        ),
        ("TMPDIR", "/temp"),
        ("NODE_EXTRA_CA_CERTS", "/user/trust (v2)/ca.pem"),
        ("SSL_CERT_DIR", "/trust:/custom roots"),
        ("SSL_CERT_FILE", "/ca.pem"),
        ("HTTPS_PROXY", "https://proxy.invalid:443"),
        ("no_proxy", "localhost,example.invalid"),
        ("XDG_CONFIG_HOME", "/config path"),
        ("CODEX_HOME", "/custom/.codex"),
        ("AWS_PROFILE", "cloud"),
        ("ANTHROPIC_BASE_URL", "https://endpoint.invalid/compat"),
        ("OPENAI_BASE_URL", "https://endpoint.invalid/openai"),
        ("GOOGLE_APPLICATION_CREDENTIALS", "/credential ref/file"),
        ("AGENT_CLI_CREDENTIAL_STORE", "file"),
        ("NODE_OPTIONS", "--require=unsafe"),
        ("NODE_TLS_REJECT_UNAUTHORIZED", "0"),
        ("OPENAI_API_KEY", "secret"),
        ("SSH_AUTH_SOCK", "/anything"),
        ("BASH_ENV", "/hook"),
        ("DYLD_INSERT_LIBRARIES", "/code"),
    ];
    for provider in ["codex", "cursor", "claude"] {
        let env = received(child(provider, &values).unwrap());
        assert_eq!(env["HOME"], "/test home");
        assert_eq!(env["USER"], "effective-name");
        assert_eq!(env["LOGNAME"], env["USER"]);
        for &(key, value) in &values[4..=10] {
            assert_eq!(env[key], value);
        }
        let path = env["PATH"].split(':').collect::<Vec<_>>();
        assert_eq!(&path[..2], &["/custom/bin", "/opt/homebrew/bin"]);
        assert_eq!(path.iter().filter(|p| **p == "/custom/bin").count(), 1);
        assert!(path.iter().all(|p| directory(p)));
        assert_eq!(env["NODE_USE_ENV_PROXY"], "1");
        assert_eq!(env["NODE_USE_SYSTEM_CA"], "1");
        for &(key, value) in &values[11..=16] {
            let expected = match key {
                "CODEX_HOME" | "OPENAI_BASE_URL" => "codex",
                "AGENT_CLI_CREDENTIAL_STORE" => "cursor",
                _ => "claude",
            };
            assert_eq!(
                env.get(key).map(String::as_str),
                (provider == expected).then_some(value)
            );
        }
        for key in [
            "STALE",
            "NODE_OPTIONS",
            "NODE_TLS_REJECT_UNAUTHORIZED",
            "OPENAI_API_KEY",
            "SSH_AUTH_SOCK",
            "BASH_ENV",
            "DYLD_INSERT_LIBRARIES",
            "CLAUDE_CONFIG_DIR",
            "CURSOR_CONFIG_DIR",
        ] {
            assert!(!env.contains_key(key), "{key}");
        }
    }
}

#[test]
fn finder_and_git_keep_local_tools_and_literal_profiles() {
    let finder = [
        ("PATH", "/usr/bin:/bin"),
        ("CLAUDE_CONFIG_DIR", "/test home/$(literal) $x/"),
    ];
    let mut cmd = child("claude", &finder).unwrap();
    super::super::git_env(&mut cmd, Path::new("/verified"), None).unwrap();
    let env = received(cmd);
    assert!(env["PATH"].starts_with("/verified:/usr/bin:/bin:"));
    for dir in [
        "/test home/.local/bin",
        "/usr/local/bin",
        "/opt/homebrew/bin",
    ] {
        assert!(env["PATH"].split(':').any(|p| p == dir));
    }
    assert_eq!(env["CLAUDE_CONFIG_DIR"], finder[1].1);
    let home = Path::new("/home");
    let xdg = |k: &str| (k == "XDG_CONFIG_HOME").then(|| "/xdg".into());
    assert_eq!(
        location("cursor", home, &xdg).unwrap().1,
        Path::new("/xdg/cursor")
    );
    assert_eq!(
        location("claude", home, &xdg).unwrap().1,
        home.join(".claude")
    );
    assert_eq!(
        location("codex", home, &xdg).unwrap().1,
        home.join(".codex")
    );
    assert_eq!(
        location("cursor", home, &|k| if k == "CURSOR_CONFIG_DIR" {
            Some("/literal".into())
        } else {
            xdg(k)
        })
        .unwrap()
        .1,
        Path::new("/literal")
    );
}

#[test]
fn unsafe_overrides_never_select_a_different_account_by_falling_back() {
    for (provider, key, value, error) in [
        (
            "cursor",
            "CURSOR_CONFIG_DIR",
            "../profile",
            Error::Environment,
        ),
        ("codex", "CODEX_HOME", "/", Error::Environment),
        (
            "claude",
            "CLAUDE_CONFIG_DIR",
            "/dir\nname",
            Error::Environment,
        ),
        (
            "cursor",
            "NODE_EXTRA_CA_CERTS",
            "ca.pem",
            Error::Certificate,
        ),
        (
            "claude",
            "SSL_CERT_DIR",
            "/trusted:./other",
            Error::Certificate,
        ),
        (
            "codex",
            "OPENAI_BASE_URL",
            "http://remote.invalid",
            Error::Environment,
        ),
        (
            "claude",
            "ANTHROPIC_BASE_URL",
            "https://user:secret@remote.invalid",
            Error::Environment,
        ),
    ] {
        assert_eq!(child(provider, &[(key, value)]).unwrap_err(), error);
    }
    assert!(child("codex", &[("OPENAI_BASE_URL", "http://127.0.0.1:1234/v1")]).is_ok());
}

#[test]
fn errors_are_distinct_and_do_not_echo_upstream_details() {
    for (message, error) in [
        ("UNABLE_TO_VERIFY_LEAF_SIGNATURE", Error::Certificate),
        ("proxy auth failed", Error::Proxy),
        ("ETIMEDOUT", Error::Timeout),
        ("HTTP 503", Error::Outage),
        ("blocked by policy", Error::OrganizationPolicy),
        ("invalid_grant", Error::InvalidAuth),
        ("token revoked", Error::InvalidAuth),
        ("access token has been revoked", Error::InvalidAuth),
        ("refresh token was revoked", Error::InvalidAuth),
        ("token_revoked", Error::InvalidAuth),
        (
            "authentication service temporarily unavailable",
            Error::Outage,
        ),
        ("missing environment variable", Error::Environment),
    ] {
        let parsed = failure(&format!("{message} sensitive")).unwrap();
        assert_eq!(parsed, error);
        assert!(!parsed.to_string().contains("sensitive"));
    }
    assert_eq!(failure("signed out"), None);
    assert_eq!(network("OPENAI_API_KEY"), None);
}

#[test]
fn controlled_launch_uses_effective_uid_and_disposable_home() {
    let home = tempfile::tempdir().unwrap();
    let mut command = Command::new("/usr/bin/env");
    configure_native(&mut command, "claude", home.path()).unwrap();
    let values = received(command);
    let user = User::from_uid(Uid::effective()).unwrap().unwrap();
    assert_eq!(values["USER"], user.name);
    assert_eq!(values["LOGNAME"], user.name);
    assert_eq!(Path::new(&values["HOME"]), home.path());
    assert!(!values.contains_key("CLAUDE_CONFIG_DIR"));
    assert!(!values.contains_key("AWS_SHARED_CREDENTIALS_FILE"));
}

#[test]
fn a_changed_public_certificate_requires_renewed_selection() {
    use sha2::{Digest, Sha256};
    use std::os::unix::fs::{PermissionsExt, symlink};
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("public bundle");
    let original = b"selected";
    let pin = format!("{:x}", Sha256::digest(original));
    std::fs::write(&path, original).unwrap();
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    assert!(matches_certificate(&path, &pin));
    let alias = dir.path().join("alias");
    symlink(&path, &alias).unwrap();
    assert!(!matches_certificate(&alias, &pin));
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o666)).unwrap();
    assert!(!matches_certificate(&path, &pin));
    std::fs::set_permissions(&path, std::fs::Permissions::from_mode(0o600)).unwrap();
    std::fs::write(&path, b"unreviewed").unwrap();
    assert!(!matches_certificate(&path, &pin));
    std::fs::remove_file(&path).unwrap();
    assert!(!matches_certificate(&path, &pin));
}

#[test]
fn cursor_trust_directory_is_independent_of_settings_and_other_providers() {
    let data = [
        ("XDG_CONFIG_HOME", "/xdg"),
        ("CURSOR_CONFIG_DIR", "/custom"),
        ("CURSOR_DATA_DIR", "/custom data"),
    ];
    let env = received(child("cursor", &data).unwrap());
    assert_eq!(env["CURSOR_CONFIG_DIR"], "/custom");
    assert_eq!(env["CURSOR_DATA_DIR"], "/custom data");
    assert_eq!(
        data_directory(Path::new("/test"), None).unwrap(),
        Path::new("/test/.cursor")
    );
    assert!(!received(child("claude", &data).unwrap()).contains_key("CURSOR_DATA_DIR"));
    assert_eq!(
        child("cursor", &[("CURSOR_DATA_DIR", "../trust")]).unwrap_err(),
        Error::Environment
    );
}

#[test]
fn unresolved_os_identity_is_a_setup_error_not_a_signed_out_account() {
    let uid = Uid::effective();
    for result in [Ok(None), Err(nix::errno::Errno::EIO)] {
        assert!(matches!(resolve_user(uid, result), Err(Error::Environment)));
    }
    let mut record = User::from_uid(uid).unwrap().unwrap();
    record.name.clear();
    assert!(matches!(
        resolve_user(uid, Ok(Some(record))),
        Err(Error::Environment)
    ));
}
