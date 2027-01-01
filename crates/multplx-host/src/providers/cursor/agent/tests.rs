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
    assert_eq!(a.status(0, changed), Err(Error::AccountChanged));
    let mut changed = status();
    changed["userInfo"]["userId"] = json!("user-456");
    let mut unknown = status();
    unknown["userInfo"]["userId"] = Value::Null;
    for (response, error) in [
        (unknown, Error::AccountMetadata),
        (changed, Error::AccountChanged),
    ] {
        let mut rejected = new(&c).unwrap();
        assert_eq!(rejected.status(0, response), Err(error));
        assert!(rejected.login_args().is_none());
        assert!(rejected.handle(Input::Open).is_err());
    }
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

/// The provider loads its own HTTP/SSE configuration. Only host-owned stdio
/// servers should appear in the ACP request. Exercise the independent session
/// and permission protocol across two advertised release versions.
#[test]
fn native_mcp_permissions_and_session_recovery_across_cli_versions() {
    fn sent(out: &[Output]) -> &Value {
        out.iter()
            .find_map(|output| match output {
                Output::Send(v) => Some(v),
                _ => None,
            })
            .unwrap()
    }
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(dir.path());
    fs::create_dir(&c.cwd).unwrap();
    let definition = c.cursor_home.as_ref().unwrap().join("mcp.json");
    let settings = json!({"mcpServers":{
        "http":{"url":"http://127.0.0.1:8177/tenant/test/mcp"},
        "sse":{"url":"http://127.0.0.1:8177/tenant/test/sse"}
    }})
    .to_string();
    fs::write(&definition, &settings).unwrap();
    c.account = Some(identity(None, "user-123", "123"));
    c.probe = false;
    let requested = "gemini-test";
    c.model = Some(requested.into());
    for (version, transport) in [
        ("2026.10.01-e373342", "http"),
        ("2026.12.15-99da7c2", "sse"),
    ] {
        c.version = version.into();
        c.executable = dir.path().join(version).join("node");
        let mut a = new(&c).unwrap();
        a.status(0, status()).unwrap();
        assert!(a.login_args().is_none());
        a.handle(Input::Open).unwrap();
        let out = a
            .handle(reply(
                1,
                json!({
                    "protocolVersion":1,"agentInfo":{"version":version},
                    "agentCapabilities":{"loadSession":true,"sessionCapabilities":{"list":{}},
                        "mcpCapabilities":{"http":true,"sse":true}},
                    "authMethods":[{"id":"cursor_login"}]
                }),
            ))
            .unwrap();
        assert_eq!(sent(&out)["method"], "cursor/list_available_models");
        let mut out = a
            .handle(reply(2, json!({"models":[{"value":requested}]})))
            .unwrap();
        if let Some(session) = &c.resume {
            assert_eq!(sent(&out)["method"], "session/list");
            assert_eq!(sent(&out)["params"]["cwd"], json!(c.cwd));
            out = a
                .handle(reply(
                    3,
                    json!({"sessions":[{"sessionId":session,"cwd":c.cwd}]}),
                ))
                .unwrap();
            assert_eq!(sent(&out)["method"], "session/load");
            assert_eq!(sent(&out)["params"]["sessionId"], json!(session));
        } else {
            assert_eq!(sent(&out)["method"], "session/new");
        }
        assert_eq!(sent(&out)["params"]["mcpServers"], json!([]));
        assert!(a.recheck_status());
        a.status(0, status()).unwrap();
        assert!(!a.recheck_status());
        let out = a.handle(reply(sent(&out)["id"].as_u64().unwrap(),json!({
            "sessionId":"managed","cwd":c.cwd,"configOptions":[
                {"category":"mode","id":"mode","type":"select","currentValue":"ask","options":[{"value":"ask"}]},
                {"category":"model","id":"model","type":"select","currentValue":requested,"options":[{"value":requested}]}
            ]
        }))).unwrap();
        let Some(Output::Event(Event::Ready { session, model })) = out.last() else {
            panic!()
        };
        assert_eq!(model, requested);
        c.resume = Some(session.clone());
        let out = a
            .handle(Input::Start {
                id: transport.into(),
                text: "Use fixture_echo".into(),
            })
            .unwrap();
        assert_eq!(sent(&out)["params"]["sessionId"], "managed");
        let wire = if transport == "http" {
            "echo"
        } else {
            "call-abc-1\nfc_def_0"
        };
        let call = json!({"kind":"other","toolCallId":wire,"title":format!("{transport}: fixture_echo"),
            "sessionUpdate":"tool_call","status":"pending"});
        let update = |body: Value| {
            Input::Frame(
                json!({"jsonrpc":"2.0","method":"session/update","params":{"sessionId":"managed","update":body}}),
            )
        };
        let out = a.handle(update(call.clone())).unwrap();
        let Some(Output::Event(Event::Tool {
            active: true,
            id: observed,
            ..
        })) = out.last()
        else {
            panic!("missing tool announcement")
        };
        let observed = observed.clone();
        assert!(!observed.contains('\n'));
        let out = a
            .handle(Input::Frame(json!({
                "jsonrpc":"2.0","id":12,"method":"session/request_permission",
                "params":{"sessionId":"managed","toolCall":call,"options":[
                    {"kind":"allow_once","optionId":"one","name":"Use once"},
                    {"kind":"allow_always","optionId":"all","name":"Always"},
                    {"kind":"reject_once","optionId":"no","name":"Deny"}
                ]}
            })))
            .unwrap();
        let Some(Output::Event(Event::Permission {
            id,
            summary,
            reason,
        })) = out.last()
        else {
            panic!()
        };
        assert_eq!(*reason, crate::protocol::ReviewReason::Provider);
        assert!(summary.contains("one-time confirmation"));
        assert!(summary.contains(transport));
        let out = a
            .handle(Input::Decide {
                id: id.clone(),
                allow: true,
            })
            .unwrap();
        assert_eq!(sent(&out)["result"]["outcome"]["optionId"], "one");
        let out = a
            .handle(update(
                json!({"sessionUpdate":"tool_call_update","toolCallId":wire,"status":"completed"}),
            ))
            .unwrap();
        assert!(matches!(
            out.last(),
            Some(Output::Event(Event::Tool { active: false, id, .. })) if *id == observed
        ));
        let out = a
            .handle(Input::Frame(
                json!({"jsonrpc":"2.0","id":transport,"result":{"stopReason":"end_turn"}}),
            ))
            .unwrap();
        assert!(matches!(
            out.last(),
            Some(Output::Event(Event::Ended {
                status: End::Completed,
                ..
            }))
        ));
        assert_eq!(fs::read_to_string(&definition).unwrap(), settings);
    }
}

#[test]
fn cursor_entitlements_do_not_authorize_login_or_retry_after_a_turn_started() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(dir.path());
    c.native_login = true;
    let mut adapter = new(&c).unwrap();
    let mut denied = status();
    denied["message"] = json!("This account does not have access to Grok Build");
    assert_eq!(adapter.status(0, denied), Err(Error::CursorEntitlement));
    assert!(adapter.login_args().is_none());

    let mut adapter = new(&c).unwrap();
    adapter.status(0, status()).unwrap();
    initialize(&mut adapter);
    let error = json!({"code":-32000,"message":"denied","data":{"code":"MISSING_ENTITLEMENT"}});
    assert_eq!(
        adapter.rpc_error(&error).err(),
        Some(Error::CursorEntitlement)
    );
    assert!(adapter.login_args().is_none());
    let policy = json!({"code":-32000,"message":"blocked by policy"});
    assert_eq!(
        adapter.rpc_error(&policy).err(),
        Some(Error::OrganizationPolicy)
    );
    adapter.phase = Phase::Prompt;
    adapter.started = true;
    assert_eq!(adapter.rpc_error(&error).err(), Some(Error::Uncertain));
}

#[test]
fn project_profile_overlap_only_blocks_existing_cursor_trust_path() {
    let dir = tempfile::tempdir().unwrap();
    let mut c = config(&dir.path().canonicalize().unwrap());
    c.account = Some(identity(None, "user-123", "123"));
    c.probe = false;
    c.cwd = c.cursor_home.as_ref().unwrap().join("task");
    fs::create_dir(&c.cwd).unwrap();
    check_cli_launch(&c).unwrap();
    c.cursor_workspace_approval =
        Some(workspace_approval(c.existing_native.as_ref().unwrap(), &c.cwd).unwrap());
    assert!(
        check_cli_launch(&c)
            .unwrap_err()
            .to_string()
            .contains("separate project folder")
    );
    assert_eq!(check_workspace(&c), Err(Error::ProjectProfileOverlap));
    c.writable = true;
    c.role = "researcher".into();
    assert_eq!(check_cli_launch(&c), Err(Error::Policy));
    c.writable = false;
    c.cursor_workspace_approval = Some("stale".into());
    assert_eq!(check_cli_launch(&c), Err(Error::CursorWorkspace));
}
