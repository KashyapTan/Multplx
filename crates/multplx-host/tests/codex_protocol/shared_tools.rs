use super::*;

fn shared() -> Config {
    Config {
        codex_inactive_servers: ["local.test", "remote"].map(String::from).into(),
        ..existing()
    }
}

fn readback() -> Value {
    let mut v = policy();
    v["config"]["mcp_servers"] = json!({
        "local.test":{"enabled":false,"command":"private","env":{"SECRET":"private"}},
        "remote":{"enabled":false,"url":"https://example.invalid"}
    });
    v["config"]["skills"]["config"] = json!([{"path":"/private","enabled":false}]);
    v
}

#[test]
fn explicit_suppression_must_be_confirmed_before_account_and_thread_access() {
    let mut c = shared();
    c.codex_hooks_approved = true;
    for phase in ["probe", "new", "resume"] {
        if phase != "probe" {
            c.probe = false;
            c.account = Some(binding(existing()));
            c.resume = (phase == "resume").then(|| "thread".into());
        }
        for entries in [
            Value::Null,
            json!({}),
            json!({"local.test":{"enabled":false},"remote":{}}),
            json!({"local.test":{"enabled":false},"remote":{"enabled":true}}),
            json!({"unexpected":{"enabled":false},"remote":{"enabled":false}}),
            json!({"local.test":{"enabled":false},"remote":{"enabled":false},"new":{"enabled":false}}),
        ] {
            let mut p = init(c.clone());
            let mut v = readback();
            v["config"]["mcp_servers"] = entries;
            assert_eq!(p.result(v), Err(Error::CodexMcpIsolation));
            assert_eq!(p.method(), "config/read");
        }
        let mut p = init(c.clone());
        let args = p.adapter.args();
        assert!(args.contains(
            &r#"mcp_servers={"local.test"={enabled=false},"remote"={enabled=false}}"#.into()
        ));
        assert!(
            !args
                .iter()
                .any(|s| s.contains("private") || s.contains("example.invalid"))
        );
        let mut settings = readback();
        settings["config"]["features"]["hooks"] = json!(true);
        p.result(settings).unwrap();
        p.result(required()).unwrap();
        p.result(inventory()).unwrap();
        p.until("account/read");
        p.result(auth()).unwrap();
        p.result(session()).unwrap();
        p.until("account/rateLimits/read");
        p.result(defaults("account/rateLimits/read", false))
            .unwrap();
        if c.probe {
            assert!(matches!(p.events.last(), Some(Event::Probed)));
        } else {
            let method = if c.resume.is_some() {
                "thread/resume"
            } else {
                "thread/start"
            };
            p.until(method);
            p.result(defaults(method, true)).unwrap();
            p.until("account/read");
            p.result(auth()).unwrap();
            p.result(session()).unwrap();
            p.apply(start()).unwrap();
            assert_eq!(p.method(), "turn/start");
        }
        assert!(!p.sent.iter().any(|v| v["method"] == "mcpServerStatus/list"));
    }
}

#[test]
fn mixed_cli_profile_keeps_hook_trust_and_workspace_consent_separate() {
    let mut work = session();
    work["sessions"][0]["workspaces"][0]["kind"] = json!("workspace");
    let mut account = None;
    for phase in ["probe", "new", "resume"] {
        for (consent, workspace) in [(false, true), (true, false), (true, true)] {
            let mut c = shared();
            c.codex_hooks_approved = consent;
            c.codex_workspace_approved = workspace;
            if phase != "probe" {
                c.probe = false;
                c.account = account.clone();
                c.resume = (phase == "resume").then(|| "thread".into());
            }
            let mut p = init(c);
            let mut settings = readback();
            settings["config"]["features"]["hooks"] = json!(true);
            p.result(settings).unwrap();
            p.result(json!({"requirements":null})).unwrap();
            let result = p.result(json!({"data":[{"cwd":"/checkout","errors":[],"hooks":[
                {"source":"user","handlerType":"command","eventName":"preToolUse","enabled":true,"isManaged":false,"trustStatus":"trusted"},
                {"source":"user","handlerType":"command","eventName":"permissionRequest","enabled":true,"isManaged":false,"trustStatus":"untrusted"}
            ]}]}));
            if !consent {
                assert_eq!(result, Err(Error::CodexHookConsent));
                assert_eq!(p.method(), "hooks/list");
                continue;
            }
            result.unwrap();
            p.result(auth()).unwrap();
            if !workspace {
                assert_eq!(p.result(work.clone()), Err(Error::CodexWorkspace));
                assert_eq!(p.method(), "accountSession/list");
                continue;
            }
            p.result(work.clone()).unwrap();
            if phase == "probe" {
                let Event::Account(id) = &p.events[0] else {
                    panic!()
                };
                account = Some(id.clone());
                p.until("account/rateLimits/read");
                p.result(defaults("account/rateLimits/read", false))
                    .unwrap();
                assert!(matches!(p.events.last(), Some(Event::Probed)));
                assert!(!p.events.contains(&Event::AutomaticApproval));
            } else {
                p.until("account/read");
                p.result(auth()).unwrap();
                p.result(work.clone()).unwrap();
                p.apply(start()).unwrap();
                assert_eq!(p.method(), "turn/start");
            }
        }
    }
}

#[test]
fn shared_suppression_cannot_be_injected_into_private_launch_or_change_other_settings() {
    let mut bad = config();
    bad.codex_inactive_servers = shared().codex_inactive_servers;
    assert_eq!(codex::new(&bad).err(), Some(Error::InvalidConfig));
    for name in ["", "x\nfoo", "evil\"={enabled=true}"] {
        let mut bad = shared();
        bad.codex_inactive_servers.insert(name.into());
        assert_eq!(codex::new(&bad).err(), Some(Error::CodexMcpIsolation));
    }
    let mut v = readback();
    v["config"]["skills"]["command"] = json!("unsafe");
    assert_eq!(init(shared()).result(v), Err(Error::CodexSkillIsolation));
}

#[test]
fn library_mcp_requires_manual_approvals_even_when_native_servers_are_inactive() {
    for managed in [false, true] {
        let mut c = shared();
        c.account = Some(binding(existing()));
        c.probe = false;
        c.full_access = true;
        c.codex_hooks_approved = true;
        c.library_mcp = true;
        let mut p = init(c);
        let mut v = readback();
        for key in [
            "default_permissions",
            "permissions",
            "approval_policy",
            "approvals_reviewer",
        ] {
            v["config"][key] = Value::Null;
        }
        v["config"]["features"]["hooks"] = json!(true);
        p.result(v).unwrap();
        p.result(json!({"requirements":null})).unwrap();
        let mut list = inventory();
        let hook = &mut list["data"][0]["hooks"][0];
        hook["eventName"] = json!("permissionRequest");
        if !managed {
            hook["source"] = json!("user");
            hook["trustStatus"] = json!("trusted");
            hook["isManaged"] = json!(false);
        }
        assert_eq!(p.result(list), Err(Error::CodexPermissionHook));
        assert_eq!(p.method(), "hooks/list");
    }
}

#[test]
fn local_skill_paths_are_disabled_for_new_and_resumed_turns_without_altering_text() {
    for resume in [false, true] {
        let mut p = if resume {
            Peer::resume()
        } else {
            Peer::new(config())
        };
        p.until("skills/list");
        assert_eq!(
            p.current()["params"],
            json!({"cwds":["/checkout"],"forceReload":true})
        );
        p.result(json!({"data":[{"cwd":"/checkout","errors":[],"skills":[
            {"scope":"repo","enabled":true,"path":"/checkout/skills/ambient/SKILL.md"},
            {"scope":"user","enabled":false,"path":"/user/skills/ambient/SKILL.md"}
        ]}]}))
        .unwrap();
        assert_eq!(
            p.method(),
            if resume {
                "thread/resume"
            } else {
                "thread/start"
            }
        );
        assert_eq!(
            p.current()["params"]["config"]["skills"]["config"],
            json!([
                {"path":"/checkout/skills/ambient/SKILL.md","enabled":false},
                {"path":"/user/skills/ambient/SKILL.md","enabled":false}
            ])
        );
        p.result(defaults(p.method(), true)).unwrap();
        if resume {
            p.until("thread/backgroundTerminals/list");
            p.result(empty()).unwrap();
        }
        let message = "Read literal $ambient and echo $HOME";
        p.apply(Input::Start {
            id: "one".into(),
            text: message.into(),
        })
        .unwrap();
        assert_eq!(p.current()["params"]["input"][0]["text"], message);
    }
}

#[test]
fn cannot_override_managed_skills_or_proceed_with_unverified_inventory() {
    for response in [
        json!({"data":[]}),
        json!({"data":[{"cwd":"/other","errors":[],"skills":[]}]}),
        json!({"data":[{"cwd":"/checkout","errors":["incomplete"],"skills":[]}]}),
        json!({"data":[{"cwd":"/checkout","errors":[],"skills":[
            {"scope":"admin","enabled":true,"path":"/managed/SKILL.md"}
        ]}]}),
    ] {
        let mut p = Peer::resume();
        p.until("skills/list");
        assert_eq!(p.result(response), Err(Error::CodexSkillIsolation));
        assert!(p.sent.iter().all(|v| v["method"] != "thread/resume"));
    }
}

#[test]
fn native_agent_preferences_and_restrictive_shells_survive_only_in_their_own_scope() {
    for source in [
        json!({"inherit":"none","filters":{"*KEY*":"exclude","PATH":"include"}}),
        json!({"inherit":"core","exclude":["SECRET_*"],"include_only":["PATH","LANG"]}),
    ] {
        let mut c = shared();
        c.codex_shell = Some(codex::ShellPolicy::read(&source).unwrap());
        let mut v = readback();
        v["config"]["agents"] = json!({"enabled":false, "max_concurrent_threads_per_session":3,
            "max_depth":2,"custom":{"config_file":"/private/role.toml"}});
        v["config"]["shell_environment_policy"] = source;
        let mut p = init(c.clone());
        let args = p.adapter.args();
        for arg in [
            "agents.enabled=false",
            "features.multi_agent=false",
            "features.multi_agent_v2=false",
        ] {
            assert!(args.iter().any(|a| a == arg));
        }
        assert!(
            !args
                .iter()
                .any(|s| s.contains("shell_environment_policy") || s.contains("private"))
        );
        p.result(v.clone()).unwrap();
        p.result(json!({"requirements":null})).unwrap();
        assert_eq!(p.method(), "account/read");

        for key in [
            "agents.enabled",
            "features.multi_agent",
            "features.multi_agent_v2",
        ] {
            let mut active = v.clone();
            let (table, field) = key.split_once('.').unwrap();
            active["config"][table][field] = json!(true);
            assert_eq!(init(c.clone()).result(active), Err(Error::Policy));
        }
        let mut login_shell = v.clone();
        login_shell["config"]["allow_login_shell"] = json!(true);
        assert!(matches!(
            init(c.clone()).result(login_shell),
            Err(Error::CodexPreference(_))
        ));
        for drift in [
            Value::Null,
            json!({"inherit":"all"}),
            json!({"set":{"BASH_ENV":"private"}}),
        ] {
            v["config"]["shell_environment_policy"] = drift;
            assert!(matches!(
                init(c.clone()).result(v.clone()),
                Err(Error::CodexPreference(_))
            ));
        }
    }
}

#[test]
fn custom_shell_values_require_verified_suppression_before_login() {
    let mut c = shared();
    let mut policy = json!({"inherit":"core","exclude":["TOKEN"],"include_only":["PATH","LANG"],
        "set":{"LANG":"private", "BASH_ENV":"private"}});
    let expected = codex::ShellPolicy::read(&policy).unwrap();
    assert!(!format!("{expected:?}").contains("private"));
    c.codex_shell = Some(expected);
    let mut p = init(c.clone());
    let args = p.adapter.args();
    assert!(
        args.iter()
            .any(|s| s == r#"shell_environment_policy.include_only=["PATH"]"#)
    );
    assert!(
        !args
            .iter()
            .any(|s| s.contains("private") || s.contains("BASH_ENV"))
    );
    let mut v = readback();
    v["config"]["shell_environment_policy"] = policy.clone();
    assert!(init(c.clone()).result(v.clone()).is_err());
    policy["include_only"] = json!(["PATH"]);
    v["config"]["shell_environment_policy"] = policy.clone();
    p.result(v.clone()).unwrap();
    assert_eq!(p.method(), "configRequirements/read");
    assert!(init(shared()).result(v.clone()).is_err());
    for key in ["Path", "HOME", "GIT_CONFIG_COUNT"] {
        v["config"]["shell_environment_policy"]["set"][key] = json!("private");
        assert!(init(c.clone()).result(v.clone()).is_err());
    }
}

#[test]
fn shared_mcp_names_are_quoted_even_with_namespaces_and_spaces() {
    let mut c = shared();
    c.codex_inactive_servers = [String::from("@fixture/docs (β)")].into();
    let mut p = init(c);
    assert!(
        p.adapter
            .args()
            .iter()
            .any(|s| s == r#"mcp_servers={"@fixture/docs (β)"={enabled=false}}"#)
    );
    let mut v = readback();
    v["config"]["mcp_servers"] = json!({"@fixture/docs (β)":{"enabled":false}});
    p.result(v).unwrap();
    assert_eq!(p.method(), "configRequirements/read");
}
