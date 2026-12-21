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
    assert_eq!(p.method(), "plugin/list");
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
    p.result(json!({"ordinaryUsageAllowed":null,"rateLimits":{"billingModel":"tokens","individualLimit":{"unit":"tokens","used":"20000","limit":"unlimited","remainingPercent":100}}})).unwrap();
    assert!(
        matches!(p.events.last(),Some(Event::AccountUsage{allowed:None,details,..}) if
        details.billing_model.as_deref()==Some("tokens") && details.currency.is_none()
        && details.unlimited==Some(true) && details.remaining_percent.is_none()
        && details.consumed.as_deref()==Some("20000"))
    );
    assert_eq!(p.method(), "skills/list");
}
