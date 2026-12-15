//! Selected-profile protocol checks. No process, profile file or network access.
use super::*;

fn existing() -> Config {
    let mut c = config();
    c.existing_codex = Some("a".repeat(64));
    c.codex_home = Some("/synthetic/cli".into());
    c.codex_store = Some("file".into());
    c.probe = true;
    c
}

fn session() -> Value {
    json!({"activeSessionId":"active","sessions":[{"sessionId":"active","isActive":true,
        "userId":"user1","selectedWorkspaceAccountId":"personal-1","workspaces":[{"accountId":"personal-1","kind":"personal"}]}]})
}

fn policy() -> Value {
    let mut v = defaults("config/read", false);
    v["config"]["forced_login_method"] = Value::Null;
    v["config"]["skills"] = json!({"include_instructions":false});
    for key in [
        "mcp_connection_sharing",
        "remote_plugin",
        "auth_elicitation",
        "api_key_model_discovery",
        "local_thread_store_compression",
        "background_paginated_rollout_migration",
    ] {
        v["config"]["features"][key] = json!(false);
    }
    v
}

fn init(c: Config) -> Peer {
    let mut p = Peer::new(c.clone());
    p.result(json!({"userAgent":format!("multplx/{} (test)",c.version),"codexHome":c.codex_home}))
        .unwrap();
    assert_eq!(p.method(), "config/read");
    p
}

fn open(c: Config) -> Peer {
    let mut p = init(c);
    p.result(policy()).unwrap();
    p.result(json!({"requirements":null})).unwrap();
    assert_eq!(p.method(), "account/read");
    assert_eq!(p.current()["params"], json!({"refreshToken":false}));
    p
}

fn account(c: Config) -> Peer {
    let mut p = open(c);
    p.result(auth()).unwrap();
    assert_eq!(p.method(), "accountSession/list");
    assert_eq!(
        p.current()["params"],
        json!({"refreshWorkspaceMetadata":true})
    );
    p
}

fn binding(c: Config) -> String {
    let mut p = account(c);
    p.result(session()).unwrap();
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    let Event::Account(id) = &p.events[0] else {
        panic!()
    };
    assert!(
        p.events
            .iter()
            .any(|e| matches!(e,Event::AccountUsage{account,allowed:Some(true),..} if account==id))
    );
    assert!(
        p.events.iter().any(
            |e| matches!(e,Event::AccountDisplay(label) if label=="pr…@ex… · Personal · plus")
        )
    );
    assert!(matches!(p.events.last(), Some(Event::Probed)));
    assert!(p.sent.iter().all(|v| !matches!(
        v["method"].as_str(),
        Some(
            "account/login/start"
                | "account/logout"
                | "accountSession/switch"
                | "thread/start"
                | "turn/start"
        )
    )));
    id.clone()
}

#[test]
fn profile_and_workspace_are_bound_before_use_on_each_pin() {
    let id = binding(existing());
    assert!(id.strip_prefix("cli:").is_some_and(|s| {
        s.len() == 64
            && s.bytes()
                .all(|b| b.is_ascii_hexdigit() && !b.is_ascii_uppercase())
    }));
    let mut c = existing();
    c.version = "0.177.4".into();
    assert_eq!(binding(c.clone()), id);
    c.account = Some(id.clone());
    c.probe = false;
    let mut p = account(c.clone());
    p.result(session()).unwrap();
    p.until("thread/start");
    p.result(defaults("thread/start", true)).unwrap();
    assert_eq!(
        p.notify("account/updated", json!({"authMode":"chatgpt"})),
        Err(Error::Auth)
    );
    assert!(p.apply(start()).is_err());
    assert!(p.sent.iter().all(|v| v["method"] != "turn/start"));
    c.existing_codex = Some("b".repeat(64));
    let mut other = account(c.clone());
    assert_eq!(other.result(session()), Err(Error::Auth));
    assert!(other.events.is_empty());
    c.existing_codex = None;
    assert!(matches!(codex::new(&c), Err(Error::Auth)));
}

#[test]
fn changed_or_unknown_identity_never_becomes_a_session() {
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    for (field, changed) in [
        ("userId", json!("same-org-other-user")),
        ("selectedWorkspaceAccountId", json!("other-workspace")),
    ] {
        for value in [Value::Null, changed.clone()] {
            let mut p = account(c.clone());
            let mut info = session();
            info["sessions"][0][field] = value;
            assert_eq!(p.result(info), Err(Error::Auth));
        }
        let mut p = open(c.clone());
        let mut info = session();
        info["sessions"][0][field] = changed;
        let mut unknown = auth();
        unknown["userId"] = Value::Null;
        unknown["workspaceRouting"] = Value::Null;
        p.result(unknown).unwrap();
        assert_eq!(p.result(info), Err(Error::Auth));
        assert!(p.events.is_empty());
    }
    let mut usage = c;
    usage.probe = true;
    usage.usage_only = true;
    let mut p = account(usage);
    p.result(session()).unwrap();
    assert_eq!(p.method(), "account/rateLimits/read");
    assert_eq!(
        p.notify(
            "account/updated",
            json!({"authMode":"apikey","reason":"workspaceRoutingReady"})
        ),
        Err(Error::Auth)
    );
}

#[test]
fn missing_or_unusable_logins_never_open_browser_switch_or_logout() {
    let c = existing();
    let args = codex::new(&c).unwrap().args();
    assert!(
        args.iter()
            .all(|s| !s.contains("forced_") && !s.contains("credentials_store"))
    );
    for kind in [
        "apikey",
        "chatgptAuthTokens",
        "agentIdentity",
        "personalAccessToken",
        "",
    ] {
        let mut p = open(c.clone());
        let account = if kind.is_empty() {
            Value::Null
        } else {
            json!({"type":kind})
        };
        assert!(matches!(
            p.result(json!({"requiresOpenaiAuth":true,"account":account})),
            Err(Error::Auth | Error::Billing)
        ));
        assert!(p.apply(Input::Login).is_err());
        assert!(p.apply(Input::CancelLogin).is_err());
        assert_eq!(p.method(), "account/read");
        assert!(p.events.is_empty());
    }
    let mut stale = open(c.clone());
    assert_eq!(
        stale.apply(Input::Frame(
            json!({"id":stale.current()["id"],"error":{"code":401}})
        )),
        Err(Error::Auth)
    );
    assert!(stale.apply(Input::Login).is_err());
    let mut bad = c.clone();
    bad.existing_codex = Some("not-a-digest".into());
    assert!(codex::new(&bad).is_err());
    bad = c.clone();
    bad.account = Some("a".repeat(64));
    assert!(codex::new(&bad).is_err());
    bad.account = Some(binding(c));
    bad.logout = true;
    assert!(matches!(codex::new(&bad), Err(Error::InvalidConfig)));
}

#[test]
fn cannot_inherit_a_different_backend_policy_or_external_tool() {
    for (name, value) in [
        ("cli_auth_credentials_store", json!("keyring")),
        ("cli_auth_credentials_store", json!("auto")),
        ("cli_auth_credentials_store", Value::Null),
        ("forced_login_method", json!("chatgpt")),
        ("forced_chatgpt_workspace_id", json!("other")),
        (
            "model_providers",
            json!({"openai":{"base_url":"https://example.invalid"}}),
        ),
        ("hooks", json!({"start":{}})),
        (
            "plugins",
            json!({"ambient":{"mcp_servers":{"ambient":{"enabled":true}}}}),
        ),
    ] {
        let mut p = init(existing());
        let mut cfg = policy();
        cfg["config"][name] = value;
        assert_eq!(p.result(cfg), Err(Error::Policy));
        assert_eq!(p.method(), "config/read");
    }
    let mut p = init(existing());
    p.result(policy()).unwrap();
    assert_eq!(
        p.result(json!({"requirements":{"cliAuthCredentialsStore":"keyring"}})),
        Err(Error::Policy)
    );
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    c.mcp_servers.push(ApprovedServer {
        name: "fixture".into(),
        revision: "a".repeat(32),
        entry: json!({"url":"https://example.invalid"}),
        executable_sha256: None,
    });
    assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
}

#[test]
fn personal_membership_must_be_fresh_and_unambiguous() {
    for workspaces in [
        Value::Null,
        json!([]),
        json!([{"accountId":"personal-1"}]),
        json!([{"accountId":"another","kind":"personal"}]),
        json!([{"accountId":"personal-1","kind":"workspace"},{"accountId":"another","kind":"personal"}]),
        json!([{"accountId":"personal-1","kind":"personal"},{"accountId":"personal-1","kind":"workspace"}]),
    ] {
        let mut p = account(existing());
        let mut details = session();
        details["sessions"][0]["workspaces"] = workspaces;
        assert_eq!(p.result(details), Err(Error::Auth));
        assert_eq!(p.method(), "accountSession/list");
        assert!(p.events.is_empty());
    }
}

#[test]
fn message_waits_for_same_personal_owner_before_submission() {
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    for case in [
        "same",
        "changed",
        "organization",
        "signed-out",
        "api",
        "unavailable",
        "session-unavailable",
        "billing",
    ] {
        let mut p = account(c.clone());
        p.result(session()).unwrap();
        p.until("account/rateLimits/read");
        if case == "billing" {
            p.result(json!({"rateLimits":{},"ordinaryUsageAllowed":null}))
                .unwrap();
            assert!(matches!(
                p.events.last(),
                Some(Event::Blocked(Error::Billing))
            ));
            assert!(p.apply(start()).is_err());
            continue;
        }
        p.result(defaults("account/rateLimits/read", false))
            .unwrap();
        p.result(defaults("thread/start", true)).unwrap();
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
        assert_eq!(p.apply(start()), Err(Error::Busy));
        assert_eq!(p.method(), "account/read");
        assert_eq!(p.current()["params"], json!({"refreshToken":false}));
        assert!(p.sent.iter().all(|v| !v.to_string().contains("hello")));
        match case {
            "signed-out" => assert_eq!(p.result(json!({"account":null})), Err(Error::Auth)),
            "api" => assert_eq!(
                p.result(json!({"account":{"type":"apikey"}})),
                Err(Error::Billing)
            ),
            "unavailable" | "session-unavailable" => {
                if case == "session-unavailable" {
                    p.result(auth()).unwrap();
                    assert_eq!(p.method(), "accountSession/list");
                }
                assert_eq!(
                    p.apply(Input::Frame(
                        json!({"id":p.current()["id"],"error":{"code":-32603}})
                    )),
                    Err(Error::Transport)
                );
            }
            _ => {
                let mut identity = auth();
                let mut details = session();
                if case == "changed" {
                    identity["userId"] = json!("other");
                    details["sessions"][0]["userId"] = json!("other");
                } else if case == "organization" {
                    details["sessions"][0]["workspaces"][0]["kind"] = json!("workspace");
                }
                p.result(identity).unwrap();
                assert_eq!(p.method(), "accountSession/list");
                assert_eq!(
                    p.current()["params"],
                    json!({"refreshWorkspaceMetadata":true})
                );
                if case == "same" {
                    p.result(details).unwrap();
                    assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
                    p.apply(start()).unwrap();
                    assert_eq!(p.method(), "turn/start");
                    assert_eq!(p.current()["params"]["input"][0]["text"], "hello");
                    assert_eq!(
                        p.apply(Input::Frame(
                            json!({"id":p.current()["id"],"error":{"code":-32603}})
                        )),
                        Err(Error::Uncertain)
                    );
                    continue;
                }
                assert_eq!(p.result(details), Err(Error::Auth));
            }
        }
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
        assert!(p.sent.iter().all(|v| !v.to_string().contains("hello")));
        assert!(p.apply(start()).is_err());
    }
}

#[test]
fn home_and_effective_controls_must_survive_initialization() {
    let c = existing();
    assert_eq!(
        codex::new(&c).unwrap().env(),
        [("CODEX_HOME".to_owned(), "/synthetic/cli".to_owned())]
    );
    let mut p = Peer::new(c.clone());
    assert_eq!(
        p.result(defaults("initialize", false)),
        Err(Error::Unsupported)
    );
    for home in [
        None,
        Some("relative"),
        Some("/checkout"),
        Some("/provider/child"),
        Some("/synthetic/../other"),
    ] {
        let mut bad = c.clone();
        bad.codex_home = home.map(Into::into);
        assert!(matches!(codex::new(&bad), Err(Error::InvalidConfig)));
    }
    for key in [
        "/features/mcp_connection_sharing",
        "/features/remote_plugin",
        "/features/auth_elicitation",
        "/skills/include_instructions",
        "/developer_instructions",
        "/model_instructions_file",
    ] {
        let mut p = init(c.clone());
        let mut v = policy();
        if let Some((parent, field)) = key.trim_start_matches('/').split_once('/') {
            v["config"][parent][field] = json!(true);
        } else {
            v["config"][key.trim_start_matches('/')] = json!("override");
        }
        assert_eq!(p.result(v), Err(Error::Policy));
    }
}

#[test]
fn selected_credential_policy_is_verified_without_overriding_the_store() {
    for expected in ["file", "auto", "keyring"] {
        for returned in ["file", "auto", "keyring", "ephemeral"] {
            let mut c = existing();
            c.codex_store = Some(expected.into());
            let mut p = init(c);
            assert!(
                p.adapter
                    .args()
                    .iter()
                    .all(|arg| !arg.contains("credentials_store") && !arg.contains("forced_login"))
            );
            let mut effective = policy();
            effective["config"]["cli_auth_credentials_store"] = json!(returned);
            let result = p.result(effective);
            if expected == returned {
                result.unwrap();
                p.result(json!({"requirements":null})).unwrap();
                assert_eq!(p.method(), "account/read");
                assert_eq!(p.result(json!({"account":null})), Err(Error::Auth));
                assert!(p.apply(Input::Login).is_err());
            } else {
                assert_eq!(result, Err(Error::Policy));
                assert_eq!(p.method(), "config/read");
            }
        }
    }
    for invalid in [None, Some("ephemeral"), Some("unknown")] {
        let mut c = existing();
        c.codex_store = invalid.map(Into::into);
        assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
    }
    let mut private = config();
    private.codex_store = Some("auto".into());
    assert!(matches!(codex::new(&private), Err(Error::Auth)));
}

#[test]
fn disabled_extensions_keep_only_inert_desktop_preferences() {
    let mut cfg = policy();
    cfg["config"]["plugins"] = json!({"sample@local":{"enabled":true},"remote@store":{"enabled":false,"remote_plugin_id":"id","release_id":"revision"}});
    cfg["config"]["hooks"] = json!({"SessionStart":[],"PreToolUse":[],"state":{"entry":{"enabled":true,"trusted_hash":"synthetic"}}});
    cfg["config"]["desktop"] = json!({"theme":"dark"});
    cfg["config"]["tui"] = json!({"animations":true,"status_line":["current-dir"]});
    let mut p = init(existing());
    p.notify("remoteControl/status/changed", json!({"status":"disabled"}))
        .unwrap();
    p.result(cfg.clone()).unwrap();
    assert_eq!(p.method(), "configRequirements/read");
    assert_eq!(
        p.result(json!({"requirements":{"hooks":{"PreToolUse":[{}]}}})),
        Err(Error::Policy)
    );
    for (pointer, value) in [
        ("/config/features/plugins", json!(true)),
        ("/config/features/hooks", json!(true)),
        (
            "/config/hooks/SessionStart",
            json!([{"command":"unexpected"}]),
        ),
        ("/config/hooks/state/entry", json!({"command":"unexpected"})),
        ("/config/plugins/sample@local", json!({"apps":{"extra":{}}})),
    ] {
        let mut bad = cfg.clone();
        *bad.pointer_mut(pointer).unwrap() = value;
        let mut p = init(existing());
        assert_eq!(p.result(bad), Err(Error::Policy));
    }
    for method in [
        "remoteControl/status/changed",
        "hook/started",
        "hook/completed",
    ] {
        let mut p = open(existing());
        assert_eq!(
            p.notify(method, json!({"status":"connected"})),
            Err(Error::Policy)
        );
    }
}
