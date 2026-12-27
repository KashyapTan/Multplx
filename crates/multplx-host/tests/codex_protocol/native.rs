use super::*;

fn native() -> Config {
    Config {
        account: Some(binding(existing())),
        probe: false,
        ..existing()
    }
}

fn authenticated(c: Config) -> Peer {
    let mut p = account(c);
    p.result(session()).unwrap();
    p
}

fn fail(p: &mut Peer, code: i32, message: &str) -> Result<(), Error> {
    p.apply(Input::Frame(
        json!({"id":p.current()["id"],"error":{"code":code,"message":message}}),
    ))
}

#[test]
fn sandbox_denials_are_specific_to_thread_setup_and_never_reveal_provider_text() {
    let denied = "error creating thread: failed to load AGENTS.md instructions for environment local: /sensitive/fixture: Operation not permitted (os error 1)";
    let nested = "fs sandbox helper failed with status exit status: 71: sandbox-exec: sandbox_apply: Operation not permitted";
    for (code, message, expected) in [
        (-32603, denied, Error::CodexSandboxLaunch),
        (-32603, nested, Error::CodexSandboxLaunch),
        (-32603, "Permission denied", Error::Protocol),
        (
            -32603,
            "failed to load AGENTS.md instructions: malformed file",
            Error::Protocol,
        ),
        (-32602, denied, Error::Protocol),
    ] {
        let mut p = authenticated(native());
        p.until("thread/start");
        let error = fail(&mut p, code, message).unwrap_err();
        assert_eq!(error, expected);
        assert!(!error.to_string().contains("sensitive"));
        assert!(!p.sent.iter().any(|v| v["method"] == "turn/start"));
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
    }
    let mut p = init(native());
    assert_eq!(fail(&mut p, -32603, denied), Err(Error::Protocol));
}

#[test]
fn enterprise_unknown_allowance_preserves_native_tools_and_supports_submission() {
    let mut cfg = existing();
    cfg.codex_workspace_approved = true;
    let mut auth = auth();
    auth["account"]["planType"] = json!("future_enterprise");
    let mut org = session();
    org["sessions"][0]["workspaces"][0] =
        json!({"accountId":"personal-1","kind":"workspace","name":"Enterprise"});
    let mut first = open(cfg.clone());
    first.result(auth.clone()).unwrap();
    first.result(org.clone()).unwrap();
    let Event::Account(id) = &first.events[0] else {
        panic!()
    };
    assert!(matches!(first.events[1], Event::LegacyAccount(_)));
    cfg.account = Some(id.clone());
    cfg.probe = false;
    cfg.native_command_message = Some("one".into());
    cfg.options.insert("serviceTier".into(), "standard".into());
    let mut p = init(cfg);
    let args = p.adapter.args().join(" ");
    for key in [
        "features.plugins",
        "features.apps",
        "mcp_servers",
        "skills.",
        "shell_environment_policy",
        "model_provider",
        "forced_login",
        "notify=",
    ] {
        assert!(!args.contains(key), "{key}");
    }
    let mut settings = policy();
    settings["config"]["features"]["apps"] = json!(true);
    settings["config"]["plugins"] =
        json!({"fixture@local":{"enabled":true,"mcp_servers":{"docs":{"enabled":true}}}});
    settings["config"]["mcp_servers"] = json!({"docs":{"url":"https://example.invalid"}});
    p.result(settings).unwrap();
    p.result(json!({"requirements":{"allowedLoginMethods":["chatgpt"],"futurePolicy":true}}))
        .unwrap();
    p.result(auth.clone()).unwrap();
    p.result(org.clone()).unwrap();
    p.result(json!({"data":[{"invalid":true},{"model":"fixture","serviceTiers":[{"id":"standard"}],"isDefault":true}]})).unwrap();
    assert!(
        p.events
            .iter()
            .any(|e| matches!(e,Event::Controls{controls,..} if controls[0].id=="serviceTier"))
    );
    p.result(
        json!({"ordinaryUsageAllowed":null,"accountId":"personal-1","rateLimits":{
            "spendControlReached":false,"rateLimitReachedType":null,
            "primary":null,"secondary":null,"credits":{"hasCredits":true,"unlimited":false},
            "individualLimit":{"unit":"usd","remainingPercent":68,"limit":"100.00","used":"32.00"}
        }}),
    )
    .unwrap();
    assert!(
        matches!(p.events.last(),Some(Event::AccountUsage{allowed:None,primary:None,details,..})
        if details.remaining_percent==Some(68) && details.currency.as_deref()==Some("USD") && details.has_credits==Some(true)
        && details.organization.as_deref()==Some("Ente…") && details.subscription.as_deref()==Some("future_enterprise"))
    );
    assert_eq!(p.method(), "skills/list");
    p.result(json!({"data":[{"cwd":"/checkout","errors":[],"skills":[{"scope":"admin","name":"plan","enabled":true,"path":"/provider/managed/plan/SKILL.md"}]}]})).unwrap();
    assert_eq!(p.method(), "thread/start");
    assert!(p.current()["params"]["config"]["skills"].is_null());
    p.result(defaults("thread/start", true)).unwrap();
    p.result(auth).unwrap();
    p.result(org).unwrap();
    p.apply(Input::Start {
        id: "one".into(),
        text: "$plan do this".into(),
    })
    .unwrap();
    assert_eq!(p.method(), "turn/start");
    assert_eq!(p.current()["params"]["serviceTierForTurn"], "standard");
    assert_eq!(
        p.current()["params"]["input"][1],
        json!({"type":"skill","name":"plan","path":"/provider/managed/plan/SKILL.md"})
    );
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
    let count = p.events.len();
    p.notify(
        "account/rateLimits/updated",
        json!({"rateLimits":{"limitId":"other","primary":{"usedPercent":91}}}),
    )
    .unwrap();
    assert_eq!(p.events.len(), count);
    p.notify(
        "account/rateLimits/updated",
        json!({"ordinaryUsageAllowed":true,
        "rateLimits":{"limitId":"codex","primary":{"usedPercent":24,"windowDurationMins":300}}}),
    )
    .unwrap();
    assert!(matches!(
        p.events.last(),
        Some(Event::AccountUsage {
            primary: Some(24),
            primary_minutes: Some(300),
            allowed: None,
            ..
        })
    ));
    for (method, status) in [
        ("item/started", "inProgress"),
        ("item/completed", "completed"),
    ] {
        p.notify(method,json!({"threadId":"thread","turnId":"t","item":{"type":"mcpToolCall","id":"call","server":"docs","pluginId":"fixture@local","tool":"list","status":status}})).unwrap();
        assert!(matches!(p.events.last(),Some(Event::Tool{name,..}) if name=="docs/list"));
    }
}

#[test]
fn optional_telemetry_does_not_override_an_explicit_restriction() {
    for denied in [
        json!({"ordinaryUsageAllowed":false}),
        json!({"rateLimits":{"spendControlReached":true}}),
        json!({"rateLimits":{"rateLimitReachedType":"workspace_member_usage_limit_reached"}}),
        json!({"rateLimits":{"secondary":{"usedPercent":100}}}),
        Value::Null,
    ] {
        let mut p = authenticated(native());
        p.until("account/rateLimits/read");
        if denied.is_null() {
            fail(&mut p, 429, "limited").unwrap();
        } else {
            p.result(denied).unwrap();
        }
        assert_eq!(p.events.last(), Some(&Event::Blocked(Error::Quota)));
        assert_eq!(p.apply(start()), Err(Error::Busy));
    }
    let mut p = authenticated(native());
    p.until("account/rateLimits/read");
    fail(&mut p, -32601, "unavailable").unwrap();
    fail(&mut p, -32601, "no skill method").unwrap();
    assert_eq!(p.method(), "thread/start");
}

#[test]
fn discovery_pages_and_partial_results_stay_bound_and_sanitized() {
    let mut p = authenticated(Config {
        probe: true,
        usage_only: true,
        discovery: true,
        ..native()
    });
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert_eq!(p.method(), "app/list");
    p.result(json!({"data":[{"id":"chat","name":"Chat","isEnabled":true,"isAccessible":true,"installUrl":"https://secret.invalid"}],"nextCursor":"page"})).unwrap();
    assert_eq!(p.current()["params"]["cursor"], "page");
    p.result(json!({"data":[{"id":"drive","name":"Drive","isEnabled":true,"isAccessible":false}]}))
        .unwrap();
    assert_eq!(p.method(), "app/installed");
    p.result(json!({"apps":[{"id":"chat","enabled":true,"callable":true}]}))
        .unwrap();
    assert_eq!(p.method(), "plugin/installed");
    p.result(json!({"marketplaces":[{"plugins":[{"id":"example@local","name":"example","installed":true,"enabled":false,"availability":"DISABLED_BY_ADMIN"}]}]})).unwrap();
    assert_eq!(p.method(), "mcpServerStatus/list");
    p.result(json!({"data":[{"name":"codex_apps","runtimeStatus":"connected","authStatus":"oAuth","httpUrl":"https://secret.invalid","tools":{"query":{"name":"query","_meta":{"connector_id":"chat"}}}}],"nextCursor":"next"})).unwrap();
    assert_eq!(p.current()["params"]["cursor"], "next");
    fail(&mut p, -32601, "secret").unwrap();
    assert_eq!(p.method(), "skills/list");
    p.result(json!({"data":[{"cwd":"/checkout","errors":[],"skills":[{"name":"guide","scope":"repo","enabled":true,"path":"/secret/SKILL.md"}]}]})).unwrap();
    let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
        panic!()
    };
    assert!(items.iter().any(|i| i.partial));
    assert!(items.iter().any(|i| i.id == "app:chat"
        && i.excludable
        && i.accessible == Some(true)
        && i.installed == Some(true)));
    assert!(
        items
            .iter()
            .any(|i| i.id == "app:drive" && i.accessible == Some(false))
    );
    assert!(
        items
            .iter()
            .any(|i| i.id == "plugin:example@local" && i.restricted)
    );
    assert!(
        items
            .iter()
            .any(|i| i.kind == "tool" && i.name == "query" && i.authenticated == Some(true))
    );
    assert!(
        items
            .iter()
            .any(|i| i.invocation.as_deref() == Some("$guide"))
    );
    assert!(items.iter().any(|row| row.name == "query"
        && row.parents.contains(&"app:chat".to_owned())
        && row.parents.iter().any(|p| p.starts_with("mcp:"))));
    assert!(!serde_json::to_string(items).unwrap().contains("secret"));
    assert_eq!(p.events.last(), Some(&Event::Probed));
    assert!(!p.sent.iter().any(|v| v["method"] == "thread/start"));
}

fn discovery() -> Peer {
    let mut p = authenticated(Config {
        probe: true,
        usage_only: true,
        discovery: true,
        ..native()
    });
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert_eq!(p.method(), "app/list");
    p
}

#[test]
fn catalog_limits_are_scoped_to_notifications_and_correlated_replies() {
    let p = discovery();
    let id = p.current()["id"].as_u64().unwrap();
    let accepted = |frame| p.adapter.accepts_large_catalog(&frame);
    assert!(accepted(json!({"id":id,"result":{"data":[]}})));
    let notification = json!({"method":"app/list/updated","params":{"data":[]}});
    assert!(accepted(notification.clone()));
    assert!(
        !Peer::new(config())
            .adapter
            .accepts_large_catalog(&notification)
    );
    for bad in [
        json!({"id":id+1,"result":{"data":[]}}),
        json!({"id":id,"error":{"message":"invalid"}}),
        json!({"id":id,"method":"app/list/updated","params":{"data":[]}}),
        json!({"method":"app/list/updated","params":{"data":{}}}),
        json!({"method":"app/list/updated","params":{"data":[]},"result":{}}),
        json!({"method":"turn/started","params":{"data":[]}}),
    ] {
        assert!(!accepted(bad));
    }
    let normal = authenticated(native());
    assert!(!normal.adapter.accepts_large_catalog(&json!({
        "id":normal.current()["id"], "result":{"data":[]}
    })));
}

#[test]
fn real_scale_directory_preserves_late_pages_and_installed_tools() {
    let mut p = discovery();
    assert!(p.current()["params"]["limit"].as_u64().unwrap() >= 5055);
    assert_eq!(p.current()["params"]["forceRefetch"], false);
    let apps: Vec<_> = (0..5053)
        .map(|i| {
            json!({
                "id":format!("app{i}"),"name":format!("Connector {i}"),
                "isEnabled":true,"isAccessible":false,"description":"x".repeat(900)
            })
        })
        .collect();
    let snapshot = serde_json::to_vec(&json!({"method":"app/list/updated","params":{"data":apps},"emittedAtMs":1797851123456_u64})).unwrap();
    assert!(snapshot.len() > 4 * 1024 * 1024);
    let frame = p.adapter.large_frame(&snapshot).unwrap();
    p.apply(Input::Frame(frame)).unwrap();
    // An apparently complete notification can be missing the last few apps.
    p.result(json!({"data":[apps[0]],"nextCursor":"late"}))
        .unwrap();
    assert_eq!(p.current()["params"]["cursor"], "late");
    p.result(json!({"data":[{"id":"app5053","name":"Late"},{"id":"app5054","name":"Last"}]}))
        .unwrap();
    assert_eq!(p.method(), "app/installed");
    p.result(json!({"apps":[{"id":"app5054","enabled":true,"callable":true}]}))
        .unwrap();
    p.notify(
        "app/list/updated",
        json!({"data":[{"id":"app5054","name":"Last","isAccessible":false}]}),
    )
    .unwrap();
    assert_eq!(p.method(), "plugin/installed");
    assert_eq!(p.current()["params"], json!({"cwds":["/checkout"]}));
    p.result(json!({"marketplaces":[{"plugins":[{"id":"disabled@company","name":"Disabled","installed":true,"enabled":false}]}]})).unwrap();
    assert_eq!(p.method(), "mcpServerStatus/list");
    assert_eq!(p.current()["params"]["limit"], 20);
    let tools: serde_json::Map<_, _> = (0..259)
        .map(|i| {
            let tool = format!("tool_{i}");
            (
                tool.clone(),
                json!({"name":tool,"description":"x".repeat(4300)}),
            )
        })
        .collect();
    let page = json!({"data":[{"name":"tools","runtimeStatus":"connected","tools":tools}],"nextCursor":"next"});
    let bytes = serde_json::to_vec(&json!({"id":p.current()["id"],"result":page})).unwrap();
    assert!(bytes.len() > 1024 * 1024);
    let frame = p.adapter.large_frame(&bytes).unwrap();
    p.apply(Input::Frame(frame)).unwrap();
    assert_eq!(p.current()["params"]["cursor"], "next");
    p.result(json!({"data":[{"name":"last","runtimeStatus":"connected","tools":{}}]}))
        .unwrap();
    p.result(json!({"data":[{"cwd":"/checkout","skills":[{"name":"guide","scope":"repo","enabled":true}]}]})).unwrap();
    let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
        panic!()
    };
    assert_eq!(items.iter().filter(|i| i.kind == "app").count(), 5055);
    assert_eq!(items.iter().filter(|i| i.kind == "tool").count(), 259);
    assert!(items.iter().any(|i| i.name == "last" && i.kind == "mcp"));
    assert!(items.iter().any(|i| i.name == "guide" && i.kind == "skill"));
    assert!(
        items.iter().any(|i| i.id == "app:app5054"
            && i.accessible == Some(true)
            && i.installed == Some(true))
    );
    assert!(items.iter().any(|i| i.id == "plugin:disabled@company"
        && i.enabled == Some(false)
        && i.installed == Some(true)));
    assert!(items[0].installed == Some(true));
    assert!(!items.iter().any(|i| i.partial));
    assert!(!p.sent.iter().any(|v| v["method"] == "plugin/list"));
    assert_eq!(p.events.last(), Some(&Event::Probed));
}

#[test]
fn saturated_app_directory_yields_to_installations_and_authorized_integrations() {
    const MAX: usize = multplx_host::protocol::NativeCapability::MAX_ITEMS;
    let mut p = discovery();
    let apps: Vec<_> = (0..=MAX)
        .map(|i| json!({"id":format!("offer_{i}")}))
        .collect();
    p.notify("app/list/updated", json!({"data":apps})).unwrap();
    p.result(json!({"data":[{"id":"approved","isAccessible":true,"isEnabled":true,"isAuthenticated":true}]})).unwrap();
    p.result(json!({"apps":[{"id":"late","callable":true,"enabled":true}]}))
        .unwrap();
    p.result(json!({"marketplaces":[{"plugins":[{"id":"policy@org","name":"Policy","installed":true,"enabled":false}]}]})).unwrap();
    p.result(json!({"data":[{"name":"service","runtimeStatus":"connected","tools":{"query":{"name":"query"}}}]})).unwrap();
    p.result(json!({"data":[{"cwd":"/checkout","skills":[{"name":"guide","enabled":true}]}]}))
        .unwrap();
    let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
        panic!()
    };
    assert_eq!(items.len(), MAX);
    assert!(items.iter().any(|i| i.partial));
    for title in ["approved", "late", "Policy", "service", "query", "guide"] {
        assert!(items.iter().any(|i| i.name == title), "{title}");
    }
}

#[test]
fn plugin_skill_names_follow_native_mentions_and_preserve_display_metadata() {
    let names = [
        "docs:search",
        "future-tools:suite:get_2",
        "Review notes",
        "foo.v2",
        "HOME",
        "bad\nname",
        "bad/secret",
        "duplicate",
        "duplicate",
    ];
    let skills: Vec<_> = names
        .iter()
        .enumerate()
        .map(|(i, name)| {
            json!({
                "name":name,"scope":"user","enabled":true,"pluginId":"docs@team",
                "path":format!("/private/{i}/SKILL.md")
            })
        })
        .collect();
    let catalog = json!({"data":[{"cwd":"/checkout","errors":[],"skills":skills}]});
    let mut p = discovery();
    p.result(empty()).unwrap();
    p.result(json!({"apps":[]})).unwrap();
    p.result(json!({"marketplaces":[]})).unwrap();
    p.result(empty()).unwrap();
    p.result(catalog.clone()).unwrap();
    let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
        panic!()
    };
    assert_eq!(items.iter().filter(|item| item.kind == "skill").count(), 7);
    assert_eq!(items.len(), 8);
    assert!(
        items
            .last()
            .is_some_and(|item| item.partial && item.id.is_empty())
    );
    for name in &names[..5] {
        let item = items.iter().find(|r| &r.name == name).unwrap();
        assert_eq!(item.parents, ["plugin:docs@team"]);
        assert_eq!(
            item.invocation,
            name.contains(':').then(|| format!("${name}"))
        );
    }
    assert!(!serde_json::to_string(items).unwrap().contains("/private"));
    for (text, valid) in [
        ("$docs:search notes", true),
        ("$future-tools:suite:get_2", true),
        ("$foo.v2", false),
        ("$HOME", false),
        ("$duplicate", false),
    ] {
        let mut p = authenticated(Config {
            native_command_message: Some("one".into()),
            ..native()
        });
        p.until("skills/list");
        p.result(catalog.clone()).unwrap();
        p.result(defaults("thread/start", true)).unwrap();
        p.result(auth()).unwrap();
        p.result(session()).unwrap();
        p.apply(Input::Start {
            id: "one".into(),
            text: text.into(),
        })
        .unwrap();
        let input = &p.current()["params"]["input"];
        assert_eq!(input[1]["type"] == "skill", valid);
        if valid {
            assert_eq!(
                input[1]["name"],
                &text.split_whitespace().next().unwrap()[1..]
            );
        }
    }
}

#[test]
fn quick_discovery_skips_remote_directories_including_unsupported_plugin_fallback() {
    for supported in [true, false] {
        let mut p = authenticated(Config {
            probe: true,
            usage_only: true,
            discovery: true,
            installed_only: true,
            ..native()
        });
        p.result(defaults("account/rateLimits/read", false))
            .unwrap();
        assert_eq!(p.method(), "app/installed");
        p.notify(
            "app/list/updated",
            json!({"data":[{"id":"passive","name":"Not installed"}]}),
        )
        .unwrap();
        p.result(
            json!({"apps":[{"id":"docs","runtimeName":"Docs","enabled":true,"callable":true}]}),
        )
        .unwrap();
        assert_eq!(p.method(), "plugin/installed");
        if supported {
            p.result(json!({"marketplaces":[{"plugins":[{"id":"guide@org","name":"Guide","installed":true,"enabled":true}]}]})).unwrap();
        } else {
            fail(&mut p, -32601, "unsupported").unwrap();
        }
        assert_eq!(p.method(), "mcpServerStatus/list");
        p.result(json!({"data":[{"name":"docs","tools":{"query":{"name":"query"}}}]}))
            .unwrap();
        assert_eq!(p.method(), "skills/list");
        p.result(json!({"data":[{"cwd":"/checkout","errors":[],"skills":[{"name":"guide:read","pluginId":"guide@org","enabled":true}]}]})).unwrap();
        let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
            panic!()
        };
        assert!(
            items
                .iter()
                .any(|i| i.id == "app:docs" && i.accessible == Some(true))
        );
        assert!(!items.iter().any(|i| i.id == "app:passive"));
        assert_eq!(items.iter().any(|i| i.id == "plugin:guide@org"), supported);
        assert_eq!(items.iter().any(|i| i.partial), !supported);
        assert!(
            items
                .iter()
                .any(|i| i.invocation.as_deref() == Some("$guide:read"))
        );
        assert!(items.iter().any(|i| i.kind == "tool"));
        assert!(
            !p.sent
                .iter()
                .any(|v| v["method"] == "plugin/list" || v["method"] == "app/list")
        );
    }
}

#[test]
fn only_an_unsupported_installed_plugins_method_uses_the_marketplace_fallback() {
    for code in [-32601, -32000] {
        let mut p = discovery();
        p.result(empty()).unwrap();
        p.result(json!({"apps":[{"id":"docs","enabled":true}]}))
            .unwrap();
        assert_eq!(p.method(), "plugin/installed");
        fail(&mut p, code, "unavailable").unwrap();
        if code == -32601 {
            assert_eq!(p.method(), "plugin/list");
            p.result(json!({"marketplaces":[{"plugins":[{"id":"example@local","name":"example","installed":true}]}]})).unwrap();
        }
        assert_eq!(p.method(), "mcpServerStatus/list");
        p.result(empty()).unwrap();
        p.result(defaults("skills/list", false)).unwrap();
        let Event::NativeInventory(items) = &p.events[p.events.len() - 2] else {
            panic!()
        };
        assert!(items.iter().any(|i| i.id == "app:docs"));
        assert_eq!(
            items.iter().any(|i| i.id == "plugin:example@local"),
            code == -32601
        );
        assert_eq!(items.iter().any(|i| i.partial), code != -32601);
        assert_eq!(p.events.last(), Some(&Event::Probed));
    }
}

#[test]
fn explicit_exclusion_requires_confirmation_and_rejects_global_keys() {
    let mut c = native();
    c.native_disabled = vec!["app:_default".into()];
    assert!(matches!(codex::new(&c), Err(Error::Policy)));
    c.native_disabled = vec!["app:chat".into(), "plugin:fixture@local".into()];
    let mut p = init(c.clone());
    assert!(
        p.adapter
            .args()
            .contains(&r#"apps={"chat"={enabled=false}}"#.to_string())
    );
    assert_eq!(p.result(policy()), Err(Error::Policy));
    let mut v = policy();
    v["config"]["apps"] = json!({"chat":{"enabled":false}});
    v["config"]["plugins"] = json!({"fixture@local":{"enabled":false}});
    init(c).result(v).unwrap();
}

#[test]
fn native_login_only_on_explicit_connect_and_provider_rules_apply() {
    let mut c = existing();
    c.native_home = Some("/synthetic".into());
    let mut p = open(c.clone());
    p.result(json!({"account":null})).unwrap();
    assert_eq!(p.apply(Input::Login), Err(Error::Stale));
    c.native_login = true;
    let mut p = open(c.clone());
    p.result(json!({"account":null})).unwrap();
    p.apply(Input::Login).unwrap();
    assert_eq!(p.method(), "account/login/start");
    let mut p = init(c.clone());
    p.result(policy()).unwrap();
    p.result(json!({"requirements":{"allowedLoginMethods":["apiKey"]}}))
        .unwrap();
    assert_eq!(p.result(auth()), Err(Error::CodexLoginPolicy));
    let mut p = open(c);
    assert_eq!(
        fail(&mut p, -32603, "certificate validation failed"),
        Err(Error::Certificate)
    );
}

#[test]
fn optional_account_session_catalog_requires_the_complete_identity_pair() {
    let mut cfg = existing();
    cfg.codex_workspace_approved = true;
    cfg.account = Some(binding(existing()));
    let mut p = account(cfg.clone());
    fail(&mut p, -32601, "unsupported").unwrap();
    assert_eq!(p.method(), "model/list");
    assert_eq!(p.events.first(), Some(&Event::Account(binding(existing()))));
    let mut p = open(cfg);
    let mut detail = auth();
    detail["workspaceRouting"] = Value::Null;
    p.result(detail).unwrap();
    assert_eq!(
        fail(&mut p, -32601, "unsupported"),
        Err(Error::AccountMetadata)
    );
    assert!(p.events.is_empty());
}

#[test]
fn provider_spend_error_is_typed_and_no_new_session_is_opened() {
    let mut p = authenticated(native());
    p.until("account/rateLimits/read");
    p.apply(Input::Frame(json!({"id":p.current()["id"],"error":{"data":{"codexErrorInfo":"organizationSpendLimitExceeded"}}}))).unwrap();
    assert_eq!(p.events.last(), Some(&Event::Blocked(Error::Quota)));
    assert!(!p.sent.iter().any(|m| m["method"] == "thread/start"));
}

#[test]
fn verified_cli_mcp_exclusion_applies_only_to_requested_name() {
    let mut c = native();
    c.native_disabled = vec!["mcp:local.docs".into()];
    let mut p = init(c.clone());
    assert!(
        p.adapter
            .args()
            .contains(&r#"mcp_servers={"local.docs"={enabled=false}}"#.to_string())
    );
    let mut config = policy();
    config["config"]["mcp_servers"] =
        json!({"local.docs":{"enabled":false},"other":{"enabled":true}});
    p.result(config.clone()).unwrap();
    config["config"]["mcp_servers"]["local.docs"]["enabled"] = json!(true);
    assert_eq!(init(c).result(config), Err(Error::Policy));
}

#[test]
fn explicit_service_tier_cannot_be_substituted() {
    let mut c = native();
    c.options.insert("serviceTier".into(), "other".into());
    let mut p = authenticated(c);
    assert_eq!(p.result(defaults("model/list", false)), Err(Error::Model));
}

#[test]
fn model_labels_only_finishes_before_quota_tools_or_any_conversation() {
    let mut cfg = existing();
    cfg.account = Some(binding(existing()));
    cfg.model_labels_only = true;
    cfg.writable = false;
    let mut p = authenticated(cfg);
    assert_eq!(p.method(), "model/list");
    p.result(json!({"data":[{"model":"native","displayName":"Astra"}]}))
        .unwrap();
    assert!(p.events.contains(&Event::ModelLabels(
        [("native".into(), "Astra".into())].into()
    )));
    assert_eq!(p.events.last(), Some(&Event::Probed));
    assert_eq!(p.sent.last().unwrap()["method"], "model/list");
}

#[test]
fn model_labels_use_visible_canonical_ids_across_all_pages() {
    let mut p = authenticated(existing());
    assert_eq!(p.method(), "model/list");
    p.result(json!({"data":[
        {"id":"opaque","model":"gpt-6.3","displayName":"GPT-6.3 Astra","isDefault":true},
        {"model":"hidden","displayName":"Hidden","hidden":true},
        {"model":"conflict","displayName":"First"},
        {"model":"one","displayName":"Shared"}
    ],"nextCursor":"second"}))
        .unwrap();
    assert_eq!(p.method(), "model/list");
    assert!(!p.events.iter().any(|e| matches!(e, Event::ModelLabels(_))));
    p.result(json!({"data":[
        {"model":"conflict","displayName":"Second"},
        {"model":"conflict","displayName":"First"},
        {"model":"two","displayName":"Shared"},
        {"model":"missing","description":"No alias"},
        {"model":"shadow","displayName":"FIRST"},
        {"model":"other-shadow","displayName":"Second"},
        {"model":"invalid","displayName":"sk-fake-credential"}
    ]}))
    .unwrap();
    assert!(
        p.events.contains(&Event::ModelLabels(
            [
                ("gpt-6.3".into(), "GPT-6.3 Astra".into()),
                ("one".into(), "Shared".into()),
                ("two".into(), "Shared".into()),
            ]
            .into()
        ))
    );
    assert_eq!(p.method(), "account/rateLimits/read");
}

#[test]
fn stale_profile_model_does_not_hide_catalog_or_silently_reroute_a_turn() {
    for c in [existing(), native()] {
        let mut p = init(c.clone());
        let mut cfg = policy();
        cfg["config"]["model"] = json!("old-preview");
        p.result(cfg).unwrap();
        p.result(json!({"requirements":null})).unwrap();
        p.result(auth()).unwrap();
        p.result(session()).unwrap();
        let answer=p.result(json!({"data":[{"model":"old-preview","hidden":true},{"model":"alternate"},{"model":"stable","isDefault":true}]}));
        if c.probe {
            answer.unwrap();
            assert!(
                p.events
                    .contains(&Event::Models(vec!["stable".into(), "alternate".into()]))
            );
        } else {
            assert_eq!(answer, Err(Error::Model));
        }
        assert!(!p.sent.iter().any(|v| v["method"] == "thread/start"));
    }
}

#[test]
fn token_budget_and_unlimited_sentinel_are_independent_of_authentication() {
    let mut p = authenticated(native());
    p.until("account/rateLimits/read");
    p.result(json!({"ordinaryUsageAllowed":null,"rateLimits":{"billingModel":"tokens","credits":{"unlimited":false,"balance":"100"},"individualLimit":{"unit":"tokens","used":"20000","limit":"unlimited","remainingPercent":100}}})).unwrap();
    assert!(
        matches!(p.events.last(),Some(Event::AccountUsage{allowed:None,details,..}) if
        details.billing_model.as_deref()==Some("tokens") && details.currency.is_none()
        && details.unlimited==Some(false) && details.remaining_percent.is_none()
        && details.credit_balance.as_deref()==Some("100") && details.spending_limit.as_deref()==Some("Unlimited")
        && details.consumed.as_deref()==Some("20000"))
    );
    assert_eq!(p.method(), "skills/list");
}

#[test]
fn explicit_workspace_denial_stops_connection_and_pre_submission_check() {
    for (field, denial) in [("canAccessWithSession", false), ("isDeactivated", true)] {
        let mut denied = session();
        denied["sessions"][0]["workspaces"][0][field] = json!(denial);
        let mut p = account(existing());
        assert_eq!(p.result(denied.clone()), Err(Error::OrganizationPolicy));
        assert!(p.events.is_empty());
        let mut p = account(native());
        let mut allowed = session();
        allowed["sessions"][0]["workspaces"][0][field] = Value::Null;
        p.result(allowed).unwrap();
        p.until("thread/start");
        p.result(defaults("thread/start", true)).unwrap();
        p.result(auth()).unwrap();
        assert_eq!(p.result(denied), Err(Error::OrganizationPolicy));
        assert!(p.apply(start()).is_err());
        assert!(!p.sent.iter().any(|m| m["method"] == "turn/start"));
    }
}

#[test]
fn missing_kind_cannot_rotate_a_verified_workspace_or_hide_an_identity_change() {
    let mut c = existing();
    c.codex_workspace_approved = true;
    let mut p = account(c.clone());
    let mut org = session();
    org["sessions"][0]["workspaces"][0]["kind"] = json!("workspace");
    p.result(org.clone()).unwrap();
    let Event::Account(pin) = &p.events[0] else {
        panic!()
    };
    c.account = Some(pin.clone());
    org["sessions"][0]["workspaces"][0]["kind"] = Value::Null;
    let mut refreshed = account(c.clone());
    refreshed.result(org.clone()).unwrap();
    assert_eq!(refreshed.events.first(), Some(&Event::Account(pin.clone())));
    let mut changed = open(c);
    let mut next = auth();
    next["userId"] = json!("other-user");
    org["sessions"][0]["userId"] = json!("other-user");
    changed.result(next).unwrap();
    assert_eq!(changed.result(org), Err(Error::AccountChanged));
}

#[test]
fn implicit_selection_requires_a_unique_provider_default_or_profile_preference() {
    for defaults in [false, true] {
        let mut c = native();
        c.model = Some("alphabetical".into());
        c.implicit_model = true;
        let mut p = authenticated(c.clone());
        assert!(!p.adapter.args().iter().any(|s| s.starts_with("model=")));
        let models = json!({"data":[{"model":"alphabetical","isDefault":defaults},{"model":"other","isDefault":defaults}]});
        assert_eq!(p.result(models.clone()), Err(Error::Model));
        let mut p = init(c);
        let mut v = policy();
        v["config"]["model"] = json!("alphabetical");
        p.result(v).unwrap();
        p.result(json!({"requirements":null})).unwrap();
        p.result(auth()).unwrap();
        p.result(session()).unwrap();
        p.result(models).unwrap();
        assert_eq!(p.method(), "account/rateLimits/read");
    }
}

#[test]
fn personal_pro_uses_the_same_identity_and_explicit_provider_allowance() {
    let mut p = open(native());
    let mut pro = auth();
    pro["account"]["planType"] = json!("pro");
    p.result(pro).unwrap();
    p.result(session()).unwrap();
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert!(
        matches!(p.events.last(),Some(Event::AccountUsage{allowed:Some(true),details,..}) if details.subscription.as_deref()==Some("pro"))
    );
    p.until("thread/start");
}

#[test]
fn unavailable_discovery_is_distinct_from_a_verified_empty_inventory() {
    for unavailable in [false, true] {
        let mut p = discovery();
        for (method, empty_reply) in [
            ("app/list", empty()),
            ("app/installed", json!({"apps":[]})),
            ("plugin/installed", json!({"marketplaces":[]})),
            ("mcpServerStatus/list", empty()),
            ("skills/list", defaults("skills/list", false)),
        ] {
            assert_eq!(p.method(), method);
            if unavailable {
                fail(&mut p, -32000, "expired credentials: DO_NOT_ECHO").unwrap();
            } else {
                p.result(empty_reply).unwrap();
            }
        }
        let [.., Event::NativeInventory(items), Event::Probed] = p.events.as_slice() else {
            panic!()
        };
        if unavailable {
            assert_eq!(items.len(), 1);
            assert!(items[0].partial && items[0].id.is_empty());
        } else {
            assert!(items.is_empty());
        }
        assert!(!p.sent.iter().any(|v| matches!(
            v["method"].as_str(),
            Some("thread/start" | "account/login/start")
        )));
    }
}

#[test]
fn incomplete_pages_and_malformed_neighbors_preserve_scoped_usable_rows() {
    let mut p = discovery();
    p.result(json!({"data":[
        {"id":"docs","name":"Docs","isAccessible":true},
        {"name":"missing id"},
        {"id":"http://DO_NOT_ECHO","name":"unsafe"},
        {"id":"bad/name","name":"https://DO_NOT_ECHO"}
    ],"nextCursor":"repeat"}))
        .unwrap();
    p.result(json!({"data":[{"id":"late","name":"Late"}],"nextCursor":"repeat"}))
        .unwrap();
    assert_eq!(p.method(), "app/installed");
    p.result(json!({"apps":[{"id":"docs","enabled":false,"callable":false}]}))
        .unwrap();
    p.result(json!({"marketplaceLoadErrors":[{"message":"DO_NOT_ECHO"}],"marketplaces":[
        {"error":"DO_NOT_ECHO"},
        {"plugins":[{"name":"no id"},{"id":"plain","name":"Plain","installed":true,"enabled":false},
            {"id":"docs@team","interface":{"displayName":"Docs suite"},"installed":true,"enabled":true}]}
    ]})).unwrap();
    p.result(json!({"data":[
        {"name":"bad/DO_NOT_ECHO"},
        {"name":"docs","environmentId":"remote","pluginId":"docs@team","connectorId":"docs",
         "runtimeStatus":"connected","authStatus":"bearerToken","tools":{
            "wrong":{"name":"DO_NOT_ECHO"},
            "read":{"name":"read","_meta":{"connector_id":"docs"}}}},
        {"name":"expired","runtimeStatus":"connected","authStatus":"notLoggedIn","tools":{"cached":{"name":"cached"}}},
        {"name":"down","runtimeStatus":"failed"},
        {"name":"offline","runtimeStatus":"disabled"},
        {"name":"incomplete","toolsError":"DO_NOT_ECHO","tools":{"retry":{"name":"retry"}}}
    ]})).unwrap();
    p.result(json!({"data":[
        {"cwd":"/other","skills":[{"name":"DO_NOT_ECHO","enabled":true}]},
        {"cwd":"/checkout","errors":[{"message":"DO_NOT_ECHO"}],"skills":[
            {"name":"guide","scope":"admin","enabled":true},
            {"name":"disabled","scope":"system","enabled":false}]}
    ]}))
    .unwrap();
    let [.., Event::NativeInventory(items), Event::Probed] = p.events.as_slice() else {
        panic!()
    };
    let row = |name: &str| items.iter().find(|i| i.name == name).unwrap();
    assert_eq!(row("Late").id, "app:late");
    assert_eq!(row("Docs").accessible, Some(false));
    assert!(!row("Plain").excludable);
    assert!(row("Docs suite").excludable);
    assert!(row("read").authenticated == Some(true) && row("read").accessible == Some(true));
    assert_eq!(
        row("read").parents,
        ["plugin:docs@team", "app:docs", &row("docs").id]
    );
    assert!(!row("docs").excludable);
    for name in [
        "expired",
        "cached",
        "down",
        "offline",
        "incomplete",
        "retry",
    ] {
        assert_eq!(row(name).accessible, Some(false), "{name}");
    }
    assert_eq!(row("cached").authenticated, Some(false));
    assert_eq!(row("offline").enabled, Some(false));
    assert!(row("incomplete").partial && row("retry").partial);
    assert_eq!(row("guide").invocation.as_deref(), Some("$guide"));
    assert!(row("disabled").invocation.is_none());
    assert!(
        !serde_json::to_string(items)
            .unwrap()
            .contains("DO_NOT_ECHO")
    );
}

#[test]
fn expired_runtime_authentication_blocks_cached_oauth_tools() {
    let mut p = discovery();
    p.result(empty()).unwrap();
    p.result(json!({"apps":[]})).unwrap();
    p.result(json!({"marketplaces":[]})).unwrap();
    p.result(json!({"data":[
        {"name":"expired","runtimeStatus":"authenticationRequired","authStatus":"oAuth","tools":{"lookup":{"name":"lookup"}}},
        {"name":"other","runtimeStatus":"connected","authStatus":"oAuth","tools":{"list":{"name":"list"}}}
    ]})).unwrap();
    p.result(defaults("skills/list", false)).unwrap();
    let [.., Event::NativeInventory(items), Event::Probed] = p.events.as_slice() else {
        panic!()
    };
    assert_eq!(items.len(), 4);
    for row in items {
        let active = matches!(row.name.as_str(), "other" | "list");
        assert_eq!(row.authenticated, Some(active));
        assert_eq!(row.accessible, Some(active));
    }
}

#[test]
fn independent_discovery_sources_publish_while_other_replies_are_pending() {
    let mut p = discovery();
    let id =
        |method: &str| p.sent.iter().rev().find(|v| v["method"] == method).unwrap()["id"].clone();
    let (apps, installed, plugins, servers, skills) = (
        id("app/list"),
        id("app/installed"),
        id("plugin/installed"),
        id("mcpServerStatus/list"),
        id("skills/list"),
    );
    // Hold plugins and the app directory open while other methods answer.
    p.apply(Input::Frame(json!({"id":installed,"result":{"apps":[
        {"id":"active","runtimeName":"Active","callable":false}
    ]}})))
    .unwrap();
    p.apply(Input::Frame(json!({"id":skills,"result":{"data":[
        {"cwd":"/checkout","skills":false},
        {"cwd":"/checkout","skills":[{"scope":"repo","name":"guide","enabled":true}]}
    ]}})))
    .unwrap();
    assert!(
        matches!(p.events.last(), Some(Event::NativePreview(rows)) if rows.len()==1 &&
        rows[0].project_scoped && rows[0].name=="guide")
    );
    p.apply(Input::Frame(json!({"id":servers,"result":{"data":[
        {"name":"managed","source":"managed","runtimeStatus":"connected","tools":{"query":{"name":"query"}}},
        {"name":"malformed","runtimeStatus":"connected","tools":[]},
        {"name":"offline","runtimeStatus":"failed"},
        {"name":"expired","runtimeStatus":"authenticationRequired"}
    ],"nextCursor":"same"}}))).unwrap();
    let Some(Event::NativePreview(rows)) = p.events.last() else {
        panic!()
    };
    let row = |name: &str| rows.iter().find(|r| r.name == name).unwrap();
    assert!(row("managed").organization && row("query").organization);
    assert_eq!(row("query").parents, [row("managed").id.clone()]);
    assert_eq!(row("query").accessible, Some(true));
    assert!(row("malformed").partial && row("malformed").accessible == Some(false));
    assert_eq!(row("offline").accessible, Some(false));
    assert_eq!(row("expired").authenticated, Some(false));
    let server_next = p.current()["id"].clone();
    p.apply(Input::Frame(json!({"id":apps,"result":{"data":[{"id":"active","isAccessible":true}],"nextCursor":"same"}}))).unwrap();
    assert_eq!(p.method(), "app/list");
    assert_eq!(p.current()["params"]["cursor"], "same");
    let app_next = p.current()["id"].clone();
    p.apply(Input::Frame(json!({"id":server_next,"result":{"data":[{"name":"later","runtimeStatus":"connected"}],"nextCursor":"same"}}))).unwrap();
    p.apply(Input::Frame(json!({"id":app_next,"result":{"data":[]}})))
        .unwrap();
    assert!(
        !p.events
            .iter()
            .any(|e| matches!(e, Event::Probed | Event::NativeInventory(_)))
    );
    p.apply(Input::Frame(json!({"id":plugins,"error":{"code":-32000}})))
        .unwrap();
    let [.., Event::NativeInventory(rows), Event::Probed] = &p.events[..] else {
        panic!()
    };
    assert!(
        rows.iter()
            .any(|r| r.id == "app:active" && r.accessible == Some(false))
    );
    assert!(
        rows.iter()
            .any(|r| r.name == "later" && r.accessible == Some(true))
    );
    assert_eq!(
        p.sent
            .iter()
            .filter(|r| r["method"] == "mcpServerStatus/list")
            .count(),
        2
    );
}

#[test]
fn enterprise_pages_skip_large_schemas_and_preserve_all_tool_names() {
    let mut p = discovery();
    let mut server = p
        .sent
        .iter()
        .find(|r| r["method"] == "mcpServerStatus/list")
        .unwrap()["id"]
        .clone();
    let mut total = 0;
    for count in [10, 100, 500, 1200] {
        let mut tools = serde_json::Map::new();
        for i in 0..count {
            let name = format!("read_{count}_{i}");
            let mut tool = json!({"name":name,"_meta":{"connector_id":"docs"}});
            if count == 1200 {
                tool["inputSchema"] = json!({"description":"large omitted payload".repeat(365)});
            }
            tools.insert(name, tool);
        }
        let raw = serde_json::to_vec(&json!({"id":server,"result":{"data":[
            {"name":format!("source_{count}"),"runtimeStatus":"connected","tools":tools},
            {"name":"broken","runtimeStatus":"failed","toolsError":"private details"}
        ],"nextCursor":format!("page_{count}")}}))
        .unwrap();
        let frame = if count == 1200 {
            assert!(raw.len() > 8 * 1024 * 1024);
            let compact = p.adapter.large_frame(&raw).unwrap();
            assert!(compact.to_string().len() < 256);
            compact
        } else {
            serde_json::from_slice(&raw).unwrap()
        };
        p.apply(Input::Frame(frame)).unwrap();
        let Some(Event::NativePreview(rows)) = p.events.last() else {
            panic!()
        };
        assert_eq!(rows.iter().filter(|r| r.kind == "tool").count(), count);
        assert_eq!(p.current()["params"]["cursor"], format!("page_{count}"));
        server = p.current()["id"].clone();
        total += count;
    }
    p.result(empty()).unwrap();
    p.result(empty()).unwrap();
    p.result(json!({"apps":[]})).unwrap();
    p.result(json!({"marketplaces":[]})).unwrap();
    p.result(defaults("skills/list", false)).unwrap();
    let [.., Event::NativeInventory(rows), Event::Probed] = &p.events[..] else {
        panic!()
    };
    let tools: Vec<_> = rows.iter().filter(|r| r.kind == "tool").collect();
    assert_eq!(tools.len(), total);
    assert!(
        tools
            .iter()
            .all(|r| r.parents.contains(&"app:docs".to_string()) && r.accessible == Some(true))
    );
    let public = serde_json::to_string(rows).unwrap();
    assert!(!public.contains("private details") && !public.contains("large omitted payload"));
}

#[test]
fn configured_labels_wait_for_identity_and_do_not_claim_connectivity() {
    let mut p = init(Config {
        probe: true,
        usage_only: true,
        discovery: true,
        ..native()
    });
    let mut configuration = policy();
    configuration["config"]["mcp_servers"] =
        json!({"configured":{"enabled":true,"url":"https://private.invalid"}});
    p.result(configuration).unwrap();
    p.result(json!({"requirements":null})).unwrap();
    p.result(auth()).unwrap();
    assert!(
        !p.events
            .iter()
            .any(|event| matches!(event, Event::NativePreview(_)))
    );
    p.result(session()).unwrap();
    let [Event::Account(_), Event::NativePreview(rows)] = &p.events[..] else {
        panic!()
    };
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id, "mcp:configured");
    assert!(rows[0].partial && !rows[0].selectable && rows[0].accessible.is_none());
    assert!(
        !serde_json::to_string(rows)
            .unwrap()
            .contains("private.invalid")
    );
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    p.result(empty()).unwrap();
    p.result(json!({"apps":[]})).unwrap();
    p.result(json!({"marketplaces":[]})).unwrap();
    p.result(json!({"data":[{"name":"configured","runtimeStatus":"connected","tools":{}}]}))
        .unwrap();
    p.result(defaults("skills/list", false)).unwrap();
    let [.., Event::NativeInventory(rows), Event::Probed] = &p.events[..] else {
        panic!()
    };
    assert_eq!(rows.len(), 1);
    assert_eq!(rows[0].id, "mcp:configured");
    assert!(!rows[0].partial && rows[0].excludable && rows[0].accessible == Some(true));
}

fn usage_probe() -> Peer {
    let mut p = authenticated(Config {
        probe: true,
        usage_only: true,
        ..native()
    });
    assert_eq!(p.method(), "account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert_eq!(p.method(), "account/usage/read");
    assert_eq!(p.current()["params"], json!({}));
    p
}

#[test]
fn account_usage_buckets_are_private_bounded_and_rechecked() {
    let now = time::OffsetDateTime::now_utc();
    let today = now.unix_timestamp().div_euclid(86_400);
    let row = |ago, count| json!({"startDate":(now - time::Duration::days(ago)).date().to_string(),"tokens":count});
    let usage = json!({"summary":{"lifetimeTokens":999999},
        "dailyUsageBuckets":[row(0,0),row(4,200),row(29,1000),row(31,300),row(-1,42)],
        "threadUsage":{"threadId":"secret-thread","estimatedUsageUsdMicros":123}});
    let mut p = usage_probe();
    p.result(usage.clone()).unwrap();
    assert!(matches!(p.events.as_slice(), [Event::Account(_)]));
    assert_eq!(p.method(), "account/read");
    assert_eq!(p.current()["params"], json!({"refreshToken":false}));
    p.result(auth()).unwrap();
    assert_eq!(p.method(), "accountSession/list");
    p.result(session()).unwrap();
    let [
        Event::Account(pin),
        Event::AccountUsage {
            details,
            account,
            primary: Some(20),
            ..
        },
        Event::Probed,
    ] = p.events.as_slice()
    else {
        panic!()
    };
    assert_eq!(pin, account);
    assert_eq!(
        details.daily_tokens,
        [(today - 29, 1000), (today - 4, 200), (today, 0)]
    );
    assert!(
        !serde_json::to_string(details)
            .unwrap()
            .contains("secret-thread")
    );
    assert!(!p.sent.iter().any(|r| matches!(
        r["method"].as_str(),
        Some(
            "thread/start" | "thread/resume" | "turn/start" | "model/list" | "account/login/start"
        )
    )));

    let mut p = usage_probe();
    p.result(usage.clone()).unwrap();
    let mut second = auth();
    second["userId"] = json!("changed");
    p.result(second).unwrap();
    let mut second = session();
    second["sessions"][0]["userId"] = json!("changed");
    assert_eq!(p.result(second), Err(Error::AccountChanged));
    assert!(matches!(p.events.as_slice(), [Event::Account(_)]));
    let mut p = usage_probe();
    let mut wrong = usage;
    wrong["accountId"] = json!("other");
    assert_eq!(p.result(wrong), Err(Error::Auth));
    assert!(matches!(p.events.as_slice(), [Event::Account(_)]));
}

#[test]
fn account_usage_buckets_missing_or_unsupported_keep_verified_quota() {
    let row = json!({"startDate":time::OffsetDateTime::now_utc().date().to_string(),"tokens":43});
    for input in [
        Value::Null,
        json!({"summary":{},"dailyUsageBuckets":null}),
        json!({"summary":{},"dailyUsageBuckets":[row,row]}),
        json!({"summary":{},"dailyUsageBuckets":[{"startDate":"2026-02-30","tokens":24}]}),
    ] {
        let mut p = usage_probe();
        if input.is_null() {
            fail(&mut p, -32601, "optional method unavailable").unwrap();
        } else {
            p.result(input).unwrap();
        }
        assert!(
            matches!(p.events.as_slice(),[Event::Account(_), Event::AccountUsage{primary:Some(20),details,..},Event::Probed] if details.daily_tokens.is_empty())
        );
    }
    let mut p = usage_probe();
    let expired = p
        .adapter
        .discovery_tick(std::time::Instant::now() + std::time::Duration::from_secs(6));
    assert!(matches!(
        expired.as_slice(),
        [
            Output::Event(Event::AccountUsage {
                primary: Some(20),
                ..
            }),
            Output::Event(Event::Probed)
        ]
    ));
    let mut p = usage_probe();
    assert_eq!(fail(&mut p, 401, "expired"), Err(Error::InvalidAuth));
    assert!(matches!(p.events.as_slice(), [Event::Account(_)]));
}

#[test]
fn account_usage_buckets_never_mix_models_or_query_api_keys() {
    let auth_api = json!({"account":{"type":"apiKey","accountId":"workspace","userId":"owner"}});
    let mut p = open(existing());
    p.result(auth_api.clone()).unwrap();
    let Event::Account(pin) = &p.events[0] else {
        panic!()
    };
    let mut p = open(Config {
        account: Some(pin.clone()),
        usage_only: true,
        ..existing()
    });
    p.result(auth_api).unwrap();
    assert_eq!(p.method(), "account/rateLimits/read");
    p.result(json!({"rateLimitsByLimitId":{
        "special":{"primary":{"usedPercent":75}},
        "codex":{"limitId":"codex","primary":{"usedPercent":18},"secondary":{"usedPercent":52}}
    }}))
    .unwrap();
    assert!(
        matches!(p.events.as_slice(),[Event::Account(_),Event::AccountUsage{
        primary:Some(18),secondary:Some(52),allowed:None,details,..
    },Event::Probed] if details.daily_tokens.is_empty())
    );
    assert!(p.sent.iter().all(|r| r["method"] != "account/usage/read"));
}
