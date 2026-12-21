use super::*;
use std::fs;

fn config(dir: &Path) -> Config {
    let profile = dir.join(".cursor");
    fs::create_dir(&profile).unwrap();
    let mut c = Config {
        provider: "cursor".into(),
        version: "2026.12.15-99da7c2".into(),
        native_home: Some(dir.into()),
        home: dir.join("cli-process"),
        cwd: dir.join("project"),
        executable: dir.join("package/node"),
        probe: true,
        ..Default::default()
    };
    let pin = use_cli_profile(&mut c, &profile).unwrap();
    c.existing_native = Some(pin);
    c
}

fn status() -> Value {
    json!({"status":"authenticated","isAuthenticated":true,"hasAccessToken":true,"hasRefreshToken":true,
        "userInfo":{"userId":"user-123","teamId":123,"teamName":"Demo","subscriptionTier":"Enterprise","email":"fixture@demo.invalid"}})
}

fn reply(id: u64, result: Value) -> Input {
    Input::Frame(json!({"jsonrpc":"2.0","id":id,"result":result}))
}

fn initialize(a: &mut Adapter) -> Vec<Output> {
    a.handle(Input::Open).unwrap();
    a.handle(reply(
        1,
        json!({"protocolVersion":1,"agentCapabilities":{"mcpCapabilities":{"http":true,"sse":true}},
        "authMethods":[{"id":"other"},{"id":"cursor_login"}]}),
    ))
    .unwrap()
}

#[test]
fn native_team_account_is_stable_across_upgrade_and_refuses_an_account_switch() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(dir.path());
    let mut a = new(&c).unwrap();
    assert_eq!(
        a.env(),
        vec![("CURSOR_INVOKED_AS".into(), "cursor-agent".into())]
    );
    a.status(0, status()).unwrap();
    assert!(a.login_args().is_none());
    initialize(&mut a);
    let models = json!({"models":[{"value":"worker"}]});
    let out = a.handle(reply(2, models.clone())).unwrap();
    assert!(out.contains(&Output::Event(Event::AccountDisplay("f…@d…".into()))));
    assert!(
        out.iter()
            .any(|o| matches!(o, Output::Event(Event::LegacyAccount(_))))
    );
    assert!(out.iter().any(|o|matches!(o,Output::Event(Event::AccountUsage{allowed:None,details,..})
        if details.organization.as_deref()==Some("D…")&&details.subscription.as_deref()==Some("Enterprise"))));
    assert!(a.binding.starts_with("cli:cursor-"));
    c.account = Some(a.binding);
    c.version = "2030.11.01-new".into();
    c.executable = dir.path().join("updated/node");
    c.probe = false;
    c.model = Some("worker".into());
    let mut a = new(&c).unwrap();
    a.status(0, status()).unwrap();
    initialize(&mut a);
    a.handle(reply(2, models)).unwrap();
    assert!(a.recheck_status());
    let mut changed = status();
    changed["userInfo"]["teamId"] = json!(456);
    assert_eq!(a.status(0, changed), Err(Error::Auth));
    let mut changed = status();
    changed["userInfo"]["userId"] = json!("user-456");
    assert_eq!(new(&c).unwrap().status(0, changed), Err(Error::Auth));
    fs::rename(dir.path().join(".cursor"), dir.path().join("previous")).unwrap();
    fs::create_dir(dir.path().join(".cursor")).unwrap();
    assert_eq!(check_cli_launch(&c), Err(Error::Auth));
}

#[test]
fn native_cli_login_requires_an_explicit_request_and_reverification() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(dir.path());
    let signed_out = json!({"status":"unauthenticated","isAuthenticated":false,"hasAccessToken":false,"hasRefreshToken":false});
    assert_eq!(
        new(&c).unwrap().status(0, signed_out.clone()),
        Err(Error::Auth)
    );
    c.native_login = true;
    let mut a = new(&c).unwrap();
    a.status(0, signed_out.clone()).unwrap();
    assert_eq!(a.login_args().unwrap(), [a.entrypoint(), "login".into()]);
    assert_eq!(a.handle(Input::Open), Err(Error::Auth));
    a.status(0, status()).unwrap();
    assert!(a.login_args().is_none());
    initialize(&mut a);
    assert!(matches!(a.phase, Phase::Catalog));
    for (key, value, error) in [
        ("hasApiKey", json!(true), Error::CursorCredential),
        (
            "message",
            json!("self signed certificate"),
            Error::Certificate,
        ),
        ("userInfo", Value::Null, Error::AccountMetadata),
        (
            "userInfo",
            json!({"userId":"u","teamName":"demo"}),
            Error::AccountMetadata,
        ),
    ] {
        let mut response = status();
        response[key] = value;
        let mut a = new(&c).unwrap();
        assert_eq!(a.status(0, response), Err(error));
        assert!(a.login_args().is_none());
    }
}

#[test]
fn native_discovery_preserves_project_policy_without_running_hook_or_server() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(dir.path());
    let root = c.cursor_home.as_ref().unwrap();
    fs::create_dir_all(root.join("plugins/sample")).unwrap();
    fs::create_dir_all(root.join("commands")).unwrap();
    fs::write(root.join("commands/usage.md"), "body").unwrap();
    fs::create_dir_all(c.cwd.join(".claude")).unwrap();
    for path in [root.join("hooks.json"), c.cwd.join(".claude/settings.json")] {
        fs::write(
            path,
            r#"{"hooks":{"beforeShellExecution":[{"command":"private"}]}}"#,
        )
        .unwrap();
    }
    let mcp = r#"{"mcpServers":{"fixture":{"url":"https://example.invalid"}}}"#;
    for path in [root.join("mcp.json"), c.cwd.join(".mcp.json")] {
        fs::write(path, mcp).unwrap();
    }
    fs::write(c.cwd.join(".envrc"), "exit 1").unwrap();
    c.account = Some(identity(None, "user-123", "123"));
    c.discovery = true;
    c.usage_only = true;
    let mut a = new(&c).unwrap();
    a.status(0, status()).unwrap();
    let out = initialize(&mut a);
    assert!(out.iter().all(|event| matches!(event, Output::Event(_))));
    assert!(out.iter().any(|event|matches!(event,Output::Event(Event::NativeInventory(items))
        if ["plugin.sample","command.usage","hook.beforeShellExecution"].iter().all(|id|items.iter().any(|item|&item.id==id&&!item.selectable)))));
    assert_eq!(fs::read_to_string(root.join("mcp.json")).unwrap(), mcp);
    c.discovery = false;
    c.usage_only = false;
    c.probe = false;
    c.model = Some("worker".into());
    let mut a = new(&c).unwrap();
    let mut limited = status();
    limited["spendLimitReached"] = json!(true);
    a.status(0, limited).unwrap();
    initialize(&mut a);
    assert_eq!(
        a.handle(reply(2, json!({"models":[{"value":"worker"}]}))),
        Err(Error::Quota)
    );
}

#[test]
fn workspace_trust_requires_an_exact_profile_and_directory_grant() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(&dir.path().canonicalize().unwrap());
    c.account = Some(identity(None, "user-123", "123"));
    c.probe = false;
    c.model = Some("worker".into());
    c.full_access = true;
    fs::create_dir(&c.cwd).unwrap();
    let initial = new(&c).unwrap().args();
    assert!(
        !initial
            .iter()
            .any(|arg| matches!(arg.as_str(), "--trust" | "--force" | "--approve-mcps"))
    );
    c.cursor_workspace_approval =
        Some(workspace_approval(c.existing_native.as_ref().unwrap(), &c.cwd).unwrap());
    let approved = new(&c).unwrap().args();
    assert!(approved.iter().any(|arg| arg == "--trust"));
    assert!(
        !approved
            .iter()
            .any(|arg| matches!(arg.as_str(), "--force" | "--approve-mcps"))
    );
    assert_eq!(
        check_cli_launch(&Config {
            probe: true,
            ..c.clone()
        }),
        Err(Error::CursorWorkspace)
    );
    assert_eq!(
        check_cli_launch(&Config {
            verify_checkpoint: true,
            ..c.clone()
        }),
        Err(Error::CursorWorkspace)
    );
    assert_eq!(
        check_cli_launch(&Config {
            existing_native: Some("b".repeat(64)),
            ..c.clone()
        }),
        Err(Error::CursorWorkspace)
    );
    fs::rename(&c.cwd, dir.path().join("old")).unwrap();
    fs::create_dir(&c.cwd).unwrap();
    assert_eq!(check_cli_launch(&c), Err(Error::CursorWorkspace));
}
