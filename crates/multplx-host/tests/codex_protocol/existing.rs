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
    v["config"]["allow_login_shell"] = json!(false);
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
    assert_eq!(other.result(session()), Err(Error::AccountChanged));
    assert!(other.events.is_empty());
    c.existing_codex = None;
    assert!(matches!(codex::new(&c), Err(Error::Auth)));
}

#[test]
fn changed_or_unknown_identity_never_becomes_a_session() {
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    let assert_no_session = |p: &Peer| {
        assert!(p.events.is_empty());
        assert!(p.sent.iter().all(|frame| !matches!(
            frame["method"].as_str(),
            Some("thread/start" | "thread/resume" | "turn/start" | "account/login/start")
        )));
    };
    for (field, changed) in [
        ("userId", json!("same-org-other-user")),
        ("selectedWorkspaceAccountId", json!("other-workspace")),
    ] {
        for value in [Value::Null, changed.clone()] {
            let mut p = account(c.clone());
            let mut info = session();
            info["sessions"][0][field] = value;
            assert_eq!(p.result(info), Err(Error::Auth));
            assert_no_session(&p);
        }
        let mut p = open(c.clone());
        let mut info = session();
        info["sessions"][0][field] = changed;
        let mut unknown = auth();
        unknown["userId"] = Value::Null;
        unknown["workspaceRouting"] = Value::Null;
        p.result(unknown).unwrap();
        // A valid different user proves a binding change. A workspace
        // missing from the returned catalog is still unverifiable.
        let error = if field == "userId" {
            Error::AccountChanged
        } else {
            Error::Auth
        };
        assert_eq!(p.result(info), Err(error));
        assert_no_session(&p);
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
            Err(Error::Auth | Error::AccountMetadata)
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
fn native_configuration_and_managed_layers_are_resolved_by_codex() {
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
        p.result(cfg).unwrap();
        assert_eq!(p.method(), "configRequirements/read");
    }
    let mut p = init(existing());
    p.result(policy()).unwrap();
    p.result(json!({"requirements":{"cliAuthCredentialsStore":"keyring","futurePolicy":true}}))
        .unwrap();
    assert_eq!(p.method(), "account/read");
    let mut c = existing();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    c.mcp_servers.push(ApprovedServer {
        name: "fixture".into(),
        revision: "a".repeat(32),
        entry: json!({"url":"https://example.invalid"}),
        executable_sha256: None,
    });
    let mut p = init(c);
    let mut v = policy();
    v["config"]["mcp_servers"]["fixture"] = json!({"enabled":true});
    p.result(v).unwrap();
    assert!(matches!(
        p.events.last(),
        Some(Event::Blocked(Error::Policy))
    ));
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
        let error = if workspaces[0]["kind"] == "workspace" {
            Error::CodexWorkspace
        } else {
            Error::Auth
        };
        details["sessions"][0]["workspaces"] = workspaces;
        assert_eq!(p.result(details), Err(error));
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
            p.result(json!({"rateLimits":{},"ordinaryUsageAllowed":false}))
                .unwrap();
            assert!(matches!(
                p.events.last(),
                Some(Event::Blocked(Error::Quota))
            ));
            assert!(p.apply(start()).is_err());
            continue;
        }
        p.result(defaults("account/rateLimits/read", false))
            .unwrap();
        p.until("thread/start");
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
                Err(Error::AccountMetadata)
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
                let error = if case == "organization" {
                    Error::CodexWorkspace
                } else {
                    Error::AccountChanged
                };
                assert_eq!(p.result(details), Err(error));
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
        p.result(v).unwrap();
    }
}

#[path = "shared_tools.rs"]
mod shared_tools;

#[test]
fn credential_policy_is_resolved_by_the_provider_without_overrides() {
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
            p.result(effective).unwrap();
            p.result(json!({"requirements":null})).unwrap();
            assert_eq!(p.method(), "account/read");
            assert_eq!(p.result(json!({"account":null})), Err(Error::Auth));
            assert!(p.apply(Input::Login).is_err());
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
fn native_extensions_preserve_the_hook_and_remote_control_gates() {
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
        Err(Error::ManagedHooks)
    );
    for (pointer, value) in [
        ("/config/features/plugins", json!(true)),
        ("/config/features/hooks", json!("invalid")),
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
        if pointer == "/config/features/hooks" {
            assert_eq!(p.result(bad), Err(Error::CodexHooks));
        } else {
            p.result(bad).unwrap();
        }
    }
    for method in [
        "remoteControl/status/changed",
        "hook/started",
        "hook/completed",
    ] {
        let mut p = open(existing());
        assert_eq!(
            p.notify(method, json!({"status":"connected"})),
            Err(if method.starts_with("hook/") {
                Error::CodexHooks
            } else {
                Error::Policy
            })
        );
    }
}

fn inventory() -> Value {
    json!({"data":[{"cwd":"/checkout","errors":[],"hooks":[{
        "source":"mdm","eventName":"preToolUse","enabled":true,
        "isManaged":true,"trustStatus":"managed","handlerType":"command"
    }]}]})
}

fn required() -> Value {
    json!({"requirements":{
        "allowedLoginMethods":["chatgpt"],"allowManagedHooksOnly":true,"allowLocal":true,
        "featureRequirements":{"hooks":true},
        "hooks":{"PreToolUse":[{"hooks":[{"type":"command","command":"not-displayed"}]}]}
    }})
}

#[test]
fn managed_command_hooks_precede_private_and_shared_account_access() {
    for shared in [false, true] {
        for version in ["0.174.0", "0.177.4"] {
            let mut c = if shared { existing() } else { config() };
            c.probe = true;
            c.codex_hooks_approved = true;
            c.version = version.into();
            let mut p = Peer::new(c);
            assert!(
                !p.adapter
                    .args()
                    .iter()
                    .any(|s| s.starts_with("features.hooks="))
            );
            let home = if shared {
                "/synthetic/cli"
            } else {
                "/provider"
            };
            p.result(json!({"userAgent":format!("multplx/{version} (test)"),"codexHome":home}))
                .unwrap();
            let mut cfg = if shared {
                policy()
            } else {
                defaults("config/read", false)
            };
            cfg["config"]["features"]["hooks"] = json!(true);
            p.result(cfg).unwrap();
            p.result(required()).unwrap();
            assert_eq!(p.method(), "hooks/list");
            assert_eq!(p.current()["params"], json!({"cwds":["/checkout"]}));
            p.result(inventory()).unwrap();
            assert_eq!(p.method(), "account/read");
            assert_eq!(p.current()["params"], json!({"refreshToken":false}));
            p.result(auth()).unwrap();
            if shared {
                p.result(session()).unwrap();
            }
            p.until("account/rateLimits/read");
            p.result(defaults("account/rateLimits/read", false))
                .unwrap();
            assert!(p.events.iter().any(
                |e| matches!(e,Event::AccountDisplay(label) if label.ends_with(" · Managed hooks"))
            ));
            assert!(matches!(p.events.last(), Some(Event::Probed)));
            assert!(
                p.sent
                    .iter()
                    .all(|msg| !msg.to_string().contains("not-displayed"))
            );
        }
    }
}

#[test]
fn incompatible_or_unconfirmed_hooks_stop_before_account_access() {
    let mut cfg = policy();
    cfg["config"]["features"]["hooks"] = json!(true);
    let mut c = existing();
    for (pointer, bad) in [
        ("/data/0/hooks", json!([])),
        ("/data/0/errors", json!([{"message":"not-displayed"}])),
        ("/data/0/cwd", json!("/other")),
        ("/data/0/hooks/0/isManaged", json!(false)),
        ("/data/0/hooks/0/trustStatus", json!("untrusted")),
        ("/data/0/hooks/0/source", json!("project")),
        ("/data/0/hooks/0/handlerType", json!("agent")),
        ("/data/0/hooks/0/eventName", json!("sessionStart")),
        ("/data/0/hooks/0/enabled", json!(false)),
    ] {
        let mut approved = c.clone();
        approved.codex_hooks_approved = true;
        let mut p = init(approved);
        p.result(cfg.clone()).unwrap();
        p.result(required()).unwrap();
        let mut list = inventory();
        *list.pointer_mut(pointer).unwrap() = bad;
        assert_eq!(p.result(list), Err(Error::ManagedHooks));
        assert_eq!(p.method(), "hooks/list");
    }
    let mut denied = init(c.clone());
    denied.result(cfg.clone()).unwrap();
    assert_eq!(
        denied.result(json!({"requirements":{"allowLocal":false}})),
        Err(Error::CodexLocalPolicy)
    );
    assert_eq!(denied.method(), "configRequirements/read");
    let mut legacy = init(c.clone());
    legacy.result(cfg.clone()).unwrap();
    legacy.result(required()).unwrap();
    assert_eq!(legacy.result(inventory()), Err(Error::CodexHookConsent));
    c.codex_hooks_approved = true;
    let mut disabled = init(c);
    disabled.result(policy()).unwrap();
    assert_eq!(disabled.result(required()), Err(Error::ManagedHooks));
}

#[test]
fn active_cli_workspace_requires_consent_and_is_bound_before_every_submission() {
    let mut c = existing();
    let personal = binding(c.clone());
    let mut org = session();
    org["sessions"][0]["workspaces"][0]["kind"] = json!("workspace");
    assert_eq!(
        account(c.clone()).result(org.clone()),
        Err(Error::CodexWorkspace)
    );
    c.codex_workspace_approved = true;
    let mut setup = account(c.clone());
    setup.result(org.clone()).unwrap();
    let Event::Account(id) = &setup.events[0] else {
        panic!()
    };
    assert_ne!(id, &personal);
    c.account = Some(personal);
    assert_eq!(
        account(c.clone()).result(org.clone()),
        Err(Error::AccountChanged)
    );
    c.probe = false;
    c.codex_hooks_approved = true;
    c.account = Some(id.clone());
    for change in ["none", "user", "workspace", "kind"] {
        let mut p = init(c.clone());
        let mut cfg = policy();
        cfg["config"]["features"]
            .as_object_mut()
            .unwrap()
            .remove("hooks");
        p.result(cfg).unwrap();
        p.result(required()).unwrap();
        p.result(inventory()).unwrap();
        p.result(auth()).unwrap();
        p.result(org.clone()).unwrap();
        p.until("thread/start");
        p.result(defaults("thread/start", true)).unwrap();
        assert_eq!(p.method(), "account/read");
        let mut info = auth();
        let mut details = org.clone();
        match change {
            "user" => {
                info["userId"] = json!("new");
                details["sessions"][0]["userId"] = json!("new");
            }
            "workspace" => {
                info["workspaceRouting"]["chatgptAccountId"] = json!("new");
                details["sessions"][0]["selectedWorkspaceAccountId"] = json!("new");
                details["sessions"][0]["workspaces"][0]["accountId"] = json!("new");
            }
            "kind" => details = session(),
            _ => {}
        }
        p.result(info).unwrap();
        assert_eq!(p.current()["params"]["refreshWorkspaceMetadata"], true);
        if change != "none" {
            assert_eq!(p.result(details), Err(Error::AccountChanged));
            assert!(p.apply(start()).is_err());
            assert!(p.sent.iter().all(|m| m["method"] != "turn/start"));
            continue;
        }
        p.result(details).unwrap();
        p.apply(start()).unwrap();
        assert_eq!(p.method(), "turn/start");
        let mut run = json!({"threadId":"thread","run":{"source":"mdm","eventName":"preToolUse","handlerType":"command"}});
        p.notify("hook/started", run.clone()).unwrap();
        p.notify("hook/completed", run.clone()).unwrap();
        run["run"]["source"] = json!("user");
        assert_eq!(p.notify("hook/started", run), Err(Error::ManagedHooks));
    }
}

#[test]
fn vendor_trust_and_shared_consent_gate_personal_hooks() {
    let mut cfg = policy();
    cfg["config"]["features"]["hooks"] = json!(true);
    cfg["config"]["apps"] =
        json!({"synthetic":{"enabled":true,"destructive_enabled":false,"links":null,"tools":null}});
    cfg["config"]["notify"] = json!([]);
    for (trust, consent, accepted) in [
        ("untrusted", false, true),
        ("modified", false, true),
        ("trusted", false, false),
        ("trusted", true, true),
        ("managed", true, false),
        ("unknown", true, false),
    ] {
        let mut c = existing();
        c.codex_hooks_approved = consent;
        let mut p = init(c);
        assert!(!p.adapter.args().contains(&"notify=[]".to_string()));
        p.result(cfg.clone()).unwrap();
        p.result(json!({"requirements":null})).unwrap();
        let mut list = inventory();
        let hook = &mut list["data"][0]["hooks"][0];
        hook["isManaged"] = json!(false);
        hook["trustStatus"] = json!(trust);
        hook["source"] = json!("user");
        assert_eq!(p.result(list).is_ok(), accepted);
        if !accepted {
            assert_eq!(p.method(), "hooks/list");
            continue;
        }
        assert_eq!(p.method(), "account/read");
        let observed = p.notify(
            "hook/started",
            json!({"run":{"handlerType":"command","source":"user","eventName":"preToolUse"}}),
        );
        assert_eq!(observed.is_ok(), trust == "trusted");
    }
    cfg["config"]["features"]["apps"] = json!(true);
    cfg["config"]["apps"] = json!({"extension":{"option":"not-displayed"}});
    cfg["config"]["notify"] = json!(["not-displayed"]);
    let mut p = init(existing());
    p.result(cfg).unwrap();
    assert!(!p.adapter.args().iter().any(|s| s.contains("not-displayed")));
}

#[test]
fn old_private_account_can_sign_out_without_granting_hook_authority() {
    let mut login = Peer::new(config());
    login.until("model/list");
    let Event::Account(pin) = &login.events[0] else {
        panic!()
    };
    let mut p = Peer::new(Config {
        logout: true,
        probe: true,
        account: Some(pin.clone()),
        ..config()
    });
    p.until("config/read");
    let mut cfg = defaults("config/read", false);
    cfg["config"]["features"]["hooks"] = json!(true);
    p.result(cfg).unwrap();
    p.result(required()).unwrap();
    p.result(inventory()).unwrap();
    p.result(auth()).unwrap();
    assert_eq!(p.method(), "account/logout");
    p.result(json!({})).unwrap();
    p.result(json!({"account":null})).unwrap();
    assert_eq!(p.events, [Event::LoggedOut]);
    assert!(!p.sent.iter().any(|m| matches!(
        m["method"].as_str(),
        Some("thread/start" | "turn/start" | "account/login/start")
    )));
}

#[test]
fn permission_hooks_are_incompatible_with_interactive_approval() {
    for full_access in [false, true] {
        for managed in [false, true] {
            let mut c = existing();
            c.account = Some(binding(c.clone()));
            c.probe = false;
            c.full_access = full_access;
            c.codex_hooks_approved = true;
            let mut cfg = policy();
            if full_access {
                for key in [
                    "default_permissions",
                    "permissions",
                    "approval_policy",
                    "approvals_reviewer",
                ] {
                    cfg["config"][key] = Value::Null;
                }
            }
            cfg["config"]["features"]["hooks"] = json!(true);
            for event in ["permissionRequest", "preToolUse", "newApprovalEvent"] {
                let mut p = init(c.clone());
                p.result(cfg.clone()).unwrap();
                p.result(json!({"requirements":null})).unwrap();
                let mut list = inventory();
                let hook = &mut list["data"][0]["hooks"][0];
                hook["eventName"] = json!(event);
                if !managed {
                    hook["isManaged"] = json!(false);
                    hook["source"] = json!("user");
                    hook["trustStatus"] = json!("trusted");
                }
                let result = p.result(list);
                if event == "preToolUse" || (full_access && event == "permissionRequest") {
                    result.unwrap();
                    assert_eq!(p.method(), "account/read");
                    continue;
                }
                let error = match (event, managed) {
                    ("permissionRequest", _) => Error::CodexPermissionHook,
                    (_, true) => Error::ManagedHooks,
                    (_, false) => Error::CodexHooks,
                };
                assert_eq!(result, Err(error));
                assert_eq!(p.method(), "hooks/list");
                assert!(p.events.is_empty());
            }
        }
    }
}

#[test]
fn permission_hooks_are_disclosed_at_sign_in_without_opening_threads() {
    let mut c = existing();
    c.codex_hooks_approved = true;
    let mut p = init(c);
    let mut cfg = policy();
    cfg["config"]["features"]["hooks"] = json!(true);
    p.result(cfg).unwrap();
    p.result(
        json!({"requirements":{"hooks":{"PermissionRequest":[{"hooks":[{"type":"command"}]}]}}}),
    )
    .unwrap();
    let mut list = inventory();
    list["data"][0]["hooks"][0]["eventName"] = json!("permissionRequest");
    p.result(list).unwrap();
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert!(
        p.events.iter().any(
            |e| matches!(e,Event::AccountDisplay(label) if label.ends_with(" · Managed hooks"))
        )
    );
    assert!(p.events.contains(&Event::AutomaticApproval));
    assert!(matches!(p.events.last(), Some(Event::Probed)));
    assert!(
        !p.sent
            .iter()
            .any(|msg| matches!(msg["method"].as_str(), Some("thread/start" | "turn/start")))
    );
}

#[path = "elicitation.rs"]
mod elicitation;

#[path = "native.rs"]
mod native;

#[path = "login.rs"]
mod login;

#[test]
fn persistent_effort_requires_live_support_and_reaches_the_native_turn() {
    let mut c = existing();
    c.version = "0.177.4".into();
    c.account = Some(binding(c.clone()));
    c.probe = false;
    c.model = Some("fixture".into());
    c.effort = Some("persistent".into());
    let open_catalog = |config: Config| {
        let mut peer = account(config);
        peer.result(session()).unwrap();
        peer.until("model/list");
        peer
    };
    let mut catalog = defaults("model/list", false);
    catalog["data"].as_array_mut().unwrap().push(json!({
        "model":"other","supportedReasoningEfforts":[{"reasoningEffort":"persistent"}]
    }));
    let mut unavailable = open_catalog(c.clone());
    assert_eq!(unavailable.result(catalog.clone()), Err(Error::Model));
    assert!(unavailable.sent.iter().all(|m| !matches!(
        m["method"].as_str(),
        Some("thread/start" | "thread/resume" | "turn/start")
    )));

    // An unrequested choice inherited from a stale native thread must
    // still be supported by the actual model.
    let mut ordinary = c.clone();
    ordinary.effort = None;
    let mut stale = open_catalog(ordinary);
    stale.result(catalog.clone()).unwrap();
    stale.until("thread/start");
    let mut response = defaults("thread/start", true);
    response["reasoningEffort"] = json!("persistent");
    assert_eq!(stale.result(response.clone()), Err(Error::Model));

    catalog["data"][0]["supportedReasoningEfforts"]
        .as_array_mut()
        .unwrap()
        .push(json!({"reasoningEffort":"persistent"}));
    let mut downgraded = open_catalog(c.clone());
    downgraded.result(catalog.clone()).unwrap();
    downgraded.until("thread/start");
    let mut wrong = response.clone();
    wrong["reasoningEffort"] = json!("ultra");
    assert_eq!(downgraded.result(wrong), Err(Error::Model));
    assert!(!downgraded.sent.iter().any(|m| m["method"] == "turn/start"));

    let mut p = open_catalog(c);
    assert!(
        p.adapter
            .args()
            .iter()
            .any(|v| v == r#"model_reasoning_effort="persistent""#)
    );
    p.result(catalog).unwrap();
    p.until("thread/start");
    assert!(p.events.contains(&Event::Efforts {
        model: "fixture".into(),
        efforts: vec!["high".into(), "ultra".into(), "persistent".into()],
    }));
    assert_eq!(
        p.current()["params"]["config"]["model_reasoning_effort"],
        "persistent"
    );
    p.result(response).unwrap();
    assert_eq!(p.method(), "account/read");
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
    p.apply(start()).unwrap();
    assert_eq!(p.method(), "turn/start");
    assert_eq!(p.current()["params"]["effort"], "persistent");
    assert_eq!(p.current()["params"]["model"], "fixture");
    assert_eq!(p.notify("thread/settings/updated", json!({
        "threadId":"thread","threadSettings":{"modelProvider":"openai","model":"fixture","effort":"high"}
    })), Err(Error::Model));
}
