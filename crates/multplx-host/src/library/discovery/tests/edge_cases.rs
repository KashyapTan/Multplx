//! Variants from independently configured profiles. Use disposable roots and
//! static endpoints only. No provider, command, credential or network probe.
use super::*;

#[test]
fn public_flags_loopback_and_empty_header_tables_survive_without_ambient_settings() {
    let f = Fixture::new();
    let marker = f.home.join("unexpected");
    let helper = f.home.join("notify");
    write(
        helper.clone(),
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    );
    fs::set_permissions(&helper, fs::Permissions::from_mode(0o700)).unwrap();
    write(
        f.home.join(".codex/config.toml"),
        format!(
            r#"
        notify = ['{}']
        [mcp_servers.loopback]
        url = 'http://127.0.0.1:45678/api/mcp'
        http_headers = {{}}
        env_http_headers = {{}}
        startup_timeout_sec = 3.5
        tool_timeout_sec = 5
        required = false
    "#,
            helper.display()
        ),
    );
    write(
        f.home.join(".claude.json"),
        json!({
            "history":[null, -1, 65537, 4.25, "NOT_IMPORTED"],
            "mcpServers":{"local":{"type":"stdio","command":"true","args":["--transport=stdio"]}}
        })
        .to_string(),
    );
    write(
        f.home.join(".cursor/mcp.json"),
        json!({"mcpServers":{
            "cloud":{"type":"streamable-http","url":"https://example.org/v1/mcp",
                     "headers":{"authorization":"Bearer ${env:DOCS_TOKEN}"},
                     "enabledTools":["lookup"],"disabledTools":["write"]},
            "helper":{"url":"https://example.org/mcp","headersHelper":helper}
        }})
        .to_string(),
    );
    let result = f.scan();
    assert_eq!(result.items.len(), 4);
    let loopback = find(&result, "loopback");
    assert_eq!(loopback.detail, "127.0.0.1:45678/api/mcp");
    assert!(loopback.summary.contains("Loopback"));
    assert!(find(&result, "local").detail.contains("--transport=stdio"));
    assert!(matches!(&find(&result,"cloud").payload,
        Some(Payload::Mcp(Server::Http{bearer_env:Some(name),allow:Some(allow),deny,..}))
        if name=="DOCS_TOKEN" && allow.as_slice()==["lookup"] && deny.as_slice()==["write"]));
    assert!(find(&result, "helper").blocked.is_some());
    let encoded = serde_json::to_string(&result.items).unwrap();
    assert!(!encoded.contains("NOT_IMPORTED") && !encoded.contains(helper.to_str().unwrap()));
    assert!(!marker.exists());
}

#[test]
fn incompatible_credentials_and_unsupported_dependencies_do_not_leave_partial_transports() {
    let url = "https://example.org/mcp";
    for (source, raw) in [
        (
            "codex",
            json!({"command":"true","env":{"TOKEN":"${PRIVATE:-dynamic}"}}),
        ),
        (
            "codex",
            json!({"command":"true","env_vars":["PRIVATE_TOKEN",{"name":"PRIVATE_TOKEN","source":"remote"}]}),
        ),
        (
            "codex",
            json!({"url":url,"bearer_token_env_var":"PRIVATE_TOKEN","headers":{"Authorization":"Bearer PRIVATE"}}),
        ),
        (
            "claude",
            json!({"command":"true","env_vars":["PRIVATE_TOKEN"]}),
        ),
        (
            "claude",
            json!({"command":"true","env":{"bad key":"${PRIVATE_TOKEN}"}}),
        ),
        (
            "claude",
            json!({"command":"true","env":{"TOKEN":"${PRIVATE_TOKEN:-fallback}"}}),
        ),
        (
            "claude",
            json!({"url":url,"headers":{"Authorization":"Bearer ${PRIVATE_TOKEN}","authorization":"Bearer ${OTHER_TOKEN}"}}),
        ),
        ("claude", json!({"url":url,"headers":{"Host":"PRIVATE"}})),
        (
            "cursor",
            json!({"command":"true","cwd":"${workspaceFolder}/PRIVATE"}),
        ),
        ("cursor", json!({"command":"true","envFile":".PRIVATE.env"})),
        ("cursor", json!({"url":url,"type":"websocket"})),
        ("cursor", json!({"url":url,"enabledTools":[]})),
        ("cursor", json!({"url":url,"disabledTools":["PRIVATE/*"]})),
        (
            "cursor",
            json!({"url":url,"enabledTools":vec!["PRIVATE";129]}),
        ),
        (
            "cursor",
            json!({"url":url,"disabledTools":(0..100).map(|i|format!("PRIVATE_{}_{i}","a".repeat(40))).collect::<Vec<_>>()}),
        ),
    ] {
        let item = servers::candidate(source, "sample", &raw, false, false);
        assert!(
            item.blocked.is_some() && item.payload.is_none(),
            "{source} {raw}"
        );
        assert!(item.warnings.is_empty() && item.detail.is_empty());
        assert!(!serde_json::to_string(&item).unwrap().contains("PRIVATE"));
    }
}

#[test]
fn executable_alias_cannot_reveal_a_sensitive_resolved_path() {
    let f = Fixture::new();
    let target = f.home.join("PRIVATE-credential-helper");
    write(target.clone(), "fixture");
    fs::set_permissions(&target, fs::Permissions::from_mode(0o700)).unwrap();
    let alias = f.home.join("helper");
    symlink(target, &alias).unwrap();
    write(
        f.home.join(".cursor/mcp.json"),
        json!({"mcpServers":{"local":{"command":alias}}}).to_string(),
    );
    let result = f.scan();
    let item = find(&result, "local");
    assert!(item.blocked.is_some() && item.payload.is_none());
    assert!(!serde_json::to_string(item).unwrap().contains("PRIVATE"));
}

#[test]
fn profile_and_checkout_boundaries_reject_aliases_and_traversal() {
    let f = Fixture::new();
    skill(&f.home.join(".codex"), "docs");
    let duplicate = Overrides {
        codex: Some(f.home.join(".codex")),
        ..Default::default()
    };
    let result = Inventory::new(&f.home, None, None).read(duplicate);
    assert_eq!(result.items.len(), 1);
    assert!(result.items[0].warnings.is_empty());
    let alias = f.home.join("alias");
    symlink(&f.project, &alias).unwrap();
    for scan in [
        scan(Path::new("profile"), None),
        scan(&f.home.join("../home"), None),
        scan(&f.home, Some(&alias)),
        scan(&f.home, Some(&f.home)),
    ] {
        assert!(scan.items.is_empty() && !scan.warnings.is_empty());
    }
}

#[test]
fn invalid_private_project_or_server_tables_do_not_disclose_unrelated_entries() {
    let f = Fixture::new();
    write(
        f.home.join(".claude.json"),
        json!({
            "mcpServers":{"personal":{"url":"https://example.org/mcp"}},
            "projects":{f.project.to_str().unwrap():["PRIVATE"]}
        })
        .to_string(),
    );
    write(
        f.home.join(".cursor/mcp.json"),
        r#"{"mcpServers":["PRIVATE"]}"#,
    );
    write(
        f.project.join(".mcp.json"),
        r#"{"mcpServers":{"bad/PRIVATE":{"command":"true"}}}"#,
    );
    let result = f.scan();
    assert_eq!(result.warnings.len(), 3);
    assert_eq!(result.items.len(), 1);
    assert!(find(&result, "personal").blocked.is_some());
    assert!(
        !serde_json::to_string(&(&result.items, &result.warnings))
            .unwrap()
            .contains("PRIVATE")
    );
    assert!(find(&scan(&f.home, None), "personal").payload.is_some());
}

#[test]
fn ambiguous_worker_overrides_deny_the_grant_until_both_sources_agree() {
    let f = Fixture::new();
    let checkout = f.home.join("worker");
    let public =
        json!({"mcpServers":{"repo":{"url":"https://example.org/mcp","enabledTools":["read"]}}});
    write(f.project.join(".mcp.json"), public.to_string());
    let original = f.scan();
    let chosen = find(&original, "repo");
    let refresh = || refresh_in_checkout(&f.home, Some(&f.project), Some(&checkout), &[chosen]);
    let worker_file = checkout.join(".mcp.json");
    write(worker_file.clone(), public.to_string());
    write(
        f.home.join(".claude.json"),
        json!({"projects":{
            checkout.to_str().unwrap():{"mcpServers":{"repo":{"enabledTools":["write"]}}}
        }})
        .to_string(),
    );
    assert!(find(&refresh(), "repo").disabled);
    fs::remove_file(f.home.join(".claude.json")).unwrap();
    assert!(find(&refresh(), "repo").payload.is_some());
    write(worker_file, r#"{"mcpServers":[]}"#);
    assert!(find(&refresh(), "repo").payload.is_none());
    assert!(find(&f.scan(), "repo").payload.is_some());
}

#[test]
fn named_and_path_opt_outs_take_precedence_over_other_profiles() {
    let f = Fixture::new();
    for name in ["path", "named", "default"] {
        skill(&f.home.join(".agents"), name);
    }
    write(
        f.home.join(".cursor/cli-config.json"),
        json!({
            "skills":["-~/.agents/skills/path/SKILL.md"],
            "disabledSkills":["named"],
        })
        .to_string(),
    );
    write(
        f.home.join(".claude/settings.json"),
        r#"{"skillOverrides":{"named":"on","default":"default"}}"#,
    );
    let result = f.scan();
    assert!(find(&result, "named").disabled);
    assert!(find(&result, "path").disabled);
    assert!(find(&result, "default").payload.is_some());
    write(
        f.project.join(".claude/settings.local.json"),
        r#"{"permissions":{"ask":["Skill(*)"]}}"#,
    );
    assert!(
        f.scan()
            .items
            .iter()
            .all(|i| i.disabled && i.payload.is_none())
    );
}

#[test]
fn unknown_skill_rules_and_mcp_allowlists_never_grant_access_by_default() {
    let f = Fixture::new();
    skill(&f.project.join(".agents"), "shared");
    write(
        f.project.join(".mcp.json"),
        r#"{"mcpServers":{"docs":{"url":"https://example.org/mcp"}}}"#,
    );
    let settings = f.project.join(".claude/settings.local.json");
    for rules in [
        json!({"skillOverrides":{"shared":"unrecognized"}}),
        json!({"skills":["-../outside"]}),
        json!({"disabledSkills":"shared"}),
    ] {
        write(settings.clone(), rules.to_string());
        let result = f.scan();
        assert!(find(&result, "shared").blocked.is_some());
        assert!(find(&result, "docs").payload.is_some());
    }
    write(
        settings.clone(),
        r#"{"allowedMcpServers":[{"serverName":"elsewhere"}]}"#,
    );
    let result = f.scan();
    assert!(find(&result, "shared").payload.is_some());
    assert!(find(&result, "docs").blocked.is_some());
    write(settings, "{");
    let mut item = find(&result, "shared").clone();
    project_skill_policy(&f.project).skill(&f.project.join(".agents/skills/shared"), &mut item);
    assert!(item.blocked.is_some() && item.payload.is_none());
}

#[test]
fn malformed_json_and_excessive_collections_leave_other_profiles_usable() {
    let f = Fixture::new();
    let profile = f.home.join(".claude.json");
    skill(&f.home.join(".codex"), "independent");
    for input in [
        String::from("[null]"),
        json!({"history":vec![0;16385]}).to_string(),
        String::from(r#"{"mcpServers":{"bad":{"disabled":false,"disabled":true}}}"#),
    ] {
        write(profile.clone(), &input);
        let result = f.scan();
        assert_eq!(result.items.len(), 1);
        assert!(find(&result, "independent").payload.is_some());
        assert!(!result.warnings.is_empty());
        assert_eq!(fs::read_to_string(&profile).unwrap(), input);
    }
}

#[test]
fn large_server_inventory_warns_without_starting_or_partially_parsing_entries() {
    let f = Fixture::new();
    let entries = (0..=MAX_ITEMS)
        .map(|i| {
            (
                format!("sample-{i}"),
                json!({"command":"unused","disabled":true}),
            )
        })
        .collect::<serde_json::Map<_, _>>();
    write(
        f.project.join(".mcp.json"),
        json!({"mcpServers":entries}).to_string(),
    );
    let result = f.scan();
    assert_eq!(result.items.len(), MAX_ITEMS);
    assert!(
        result
            .items
            .iter()
            .all(|i| i.disabled && i.payload.is_none())
    );
    assert_eq!(result.warnings, [LIMIT]);
}

#[test]
fn overfull_skill_directory_is_not_silently_partially_imported() {
    let f = Fixture::new();
    let dir = f.project.join(".cursor/skills");
    skill(&f.project.join(".cursor"), "first");
    for n in 0..1024 {
        fs::File::create(dir.join(n.to_string())).unwrap();
    }
    let result = f.scan();
    assert!(result.items.is_empty());
    assert!(result.warnings.iter().any(|w| w.contains("cursor")));
}

#[test]
fn managed_runner_keeps_only_current_command_bindings_and_restrictions() {
    let f = Fixture::new();
    let runner = f.home.join(".local/bin/multplx-fixture-runner");
    let marker = f.home.join("ran");
    write(
        runner.clone(),
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    );
    fs::set_permissions(&runner, fs::Permissions::from_mode(0o700)).unwrap();
    write(
        f.home.join(".codex/config.toml"),
        format!(
            r#"
        [mcp_servers.wrapped]
        command = "multplx-fixture-runner"
        args = ["--", "npx", "-y", "@example/test-server@1.2.3", "--log-level=info"]
        cwd = '{}'
        env = {{ REGION = "test-region", BINDING_KEY = "DO-NOT-COPY" }}
        env_vars = ["LAB_KEY", {{ name = "LAB_REGION", source = "local" }}]
        enabled_tools = ["list", "update"]
        disabled_tools = ["update"]
        default_tools_approval_mode = "writes"
        tools.list.approval_mode = "auto"
        _previous_definition = {{command = "/DO-NOT-COPY", args = ["--password"]}}
    "#,
            f.project.display()
        ),
    );
    let scan = f.scan();
    let item = find(&scan, "wrapped");
    let Some(Payload::Mcp(Server::Stdio {
        command,
        args,
        cwd,
        env,
        literals,
        allow,
        deny,
        ..
    })) = &item.payload
    else {
        panic!("Missing wrapped command {:?}", item.blocked)
    };
    assert_eq!(command, runner.to_str().unwrap());
    assert_eq!(cwd.as_deref(), f.project.to_str());
    assert_eq!(args[3], "@example/test-server@1.2.3");
    assert_eq!(env["LAB_KEY"], "LAB_KEY");
    assert_eq!(env["LAB_REGION"], "LAB_REGION");
    assert_eq!(literals[&env["REGION"]], "test-region");
    assert_eq!(literals[&env["BINDING_KEY"]], "DO-NOT-COPY");
    assert_eq!(allow.as_ref().unwrap(), &["list", "update"]);
    assert_eq!(deny, &["update"]);
    assert!(!serde_json::to_string(item).unwrap().contains("DO-NOT-COPY"));
    assert!(!marker.exists());
}

#[test]
fn project_relative_scripts_bind_to_the_selected_root_and_are_pinned() {
    let f = Fixture::new();
    let file = f.project.join("tools/run.py");
    write(file.clone(), "print('hello')\n");
    write(f.project.join(".cursor/mcp.json"),json!({"mcpServers":{
        "relative":{"cwd":"${workspaceFolder}/tools","command":"python3","args":["run.py","--mode=stdio","${userHome}/public files"]},
        "project":{"command":"python3","args":["tools/run.py"],"env":{"RESOURCE_DIR":"${workspaceFolder}/assets","PYTHONUNBUFFERED":"1"}}
    }}).to_string());
    let check = || {
        let scan = f.scan();
        let project = find(&scan, "project");
        assert!(
            matches!(&project.payload, Some(Payload::Mcp(Server::Stdio {cwd,env,literals,..}))
            if cwd.as_deref()==f.project.to_str() && literals[&env["RESOURCE_DIR"]] == f.project.join("assets").to_str().unwrap())
        );
        let item = find(&scan, "relative");
        let Some(Payload::Mcp(Server::Stdio {
            sha256, cwd, args, ..
        })) = &item.payload
        else {
            panic!("missing script {:?}", item.blocked);
        };
        assert_eq!(cwd.as_deref(), file.parent().unwrap().to_str());
        assert_eq!(args[2], f.home.join("public files").to_str().unwrap());
        sha256.clone()
    };
    let original = check();
    write(file.clone(), "print('different')\n");
    assert_ne!(check(), original);
    fs::remove_file(&file).unwrap();
    assert!(find(&f.scan(), "relative").payload.is_none());
}

#[test]
fn distinct_headers_keep_provider_bindings_and_authentication_separate() {
    let url = "https://example.org/team/v3/inventory";
    let codex = servers::candidate(
        "codex",
        "cloud",
        &json!({
            "url":url, "http_headers":{"X-Region":"value-from-profile"},
            "env_http_headers":{"X-Session":"SESSION_ID"}, "bearer_token_env_var":"CLOUD_TOKEN"
        }),
        false,
        false,
    );
    let Some(Payload::Mcp(Server::Http {
        headers,
        bearer_env,
        literals,
        ..
    })) = &codex.payload
    else {
        panic!("{:?}", codex.blocked)
    };
    assert_eq!(bearer_env.as_deref(), Some("CLOUD_TOKEN"));
    assert_eq!(headers["x-session"], "SESSION_ID");
    assert_eq!(literals[&headers["x-region"]], "value-from-profile");
    assert!(
        !serde_json::to_string(&codex)
            .unwrap()
            .contains("value-from-profile")
    );
    for (source, reference) in [("claude", "${PROJECT_ID}"), ("cursor", "${env:PROJECT_ID}")] {
        let item = servers::candidate(
            source,
            "cloud",
            &json!({
                "url":url,"type":"sse","headers":{"X-Project":reference,"Authorization":"Bearer demo-private"}
            }),
            false,
            false,
        );
        assert!(
            matches!(&item.payload,Some(Payload::Mcp(Server::Http{headers,bearer_env:Some(name),literals,legacy_sse:true,..}))
            if headers["x-project"]=="PROJECT_ID" && literals[name]=="demo-private")
        );
        assert!(
            !serde_json::to_string(&item)
                .unwrap()
                .contains("demo-private")
        );
    }
}

#[test]
fn conflicting_and_unsafe_fields_cannot_override_import_policy() {
    let url = "https://example.org/a/bridge";
    for data in [
        json!({"command":"true","env":{"PATH":"do-not-copy"}}),
        json!({"command":"true","env":{"HOME":"do-not-copy"}}),
        json!({"command":"true","env":{"MODE":"do-not-copy"},"env_vars":["MODE","bad key"]}),
        json!({"command":"true","env_vars":[{"name":"SERVICE_TOKEN","source":"remote"}]}),
        json!({"command":"true","tools":{"query":{"approval_mode":"anything"}}}),
        json!({"command":"true","args":["--api-key=do-not-copy"]}),
        json!({"command":"true","args":["--header","X-Account: do-not-copy"]}),
        json!({"command":"true","env":{"NODE_OPTIONS":"do-not-copy"}}),
        json!({"command":"true","args":["--uri=https://do-not-copy@example.org"]}),
        json!({"command":"true","cwd":"/nonexistent/do-not-copy"}),
        json!({"url":url,"env_http_headers":{"X-Key":"REF"},"http_headers":{"x-key":"do-not-copy"}}),
        json!({"url":url,"bearer_token_env_var":"TOKEN","http_headers":{"authorization":"Bearer do-not-copy"}}),
        json!({"url":url,"http_headers":{"Mcp-Session-Id":"do-not-copy"}}),
        json!({"url":url,"http_headers":{"X-Header":"do-not-copy\r\n"}}),
        json!({"url":url,"http_headers":{"Proxy-Authorization":"do-not-copy"}}),
        json!({"url":url,"http_headers":{"Content-Length":"1"}}),
        json!({"url":url,"http_headers_helper": "do-not-copy"}),
    ] {
        let item = servers::candidate("codex", "sample", &data, false, false);
        assert!(item.payload.is_none() && item.blocked.is_some(), "{data}");
        assert!(
            !serde_json::to_string(&item)
                .unwrap()
                .contains("do-not-copy")
        );
    }
}

#[test]
fn codex_explicit_environment_wins_and_empty_tables_are_inert() {
    let item = servers::candidate(
        "codex",
        "tool",
        &json!({
            "command":"true","env_vars":["MODE","ZONE",{"name":"MODE","source":"local"},"ZONE"],
            "env":{"MODE":"","SERVICE_KEY":"${CLOUD_KEY}"},"args":[],
            "http_headers":{},"env_http_headers":{},"scopes":[]
        }),
        false,
        false,
    );
    let Some(Payload::Mcp(Server::Stdio { env, literals, .. })) = &item.payload else {
        panic!("{:?}", item.blocked)
    };
    assert_eq!(env.len(), 3);
    assert_eq!(env["ZONE"], "ZONE");
    assert_eq!(env["SERVICE_KEY"], "CLOUD_KEY");
    assert_eq!(literals[&env["MODE"]], "");
    assert!(item.warnings.iter().any(|s| s.contains("override")));
    assert_eq!(item.environment(), ["CLOUD_KEY", "ZONE"]);
}

#[test]
fn endpoint_options_are_ephemeral_and_bearer_references_require_review() {
    let endpoint = "https://example.org/area/bridge";
    for (source, header, token) in [
        ("codex", "http_headers", "Bearer ${CLOUD_TOKEN}"),
        ("claude", "headers", "Bearer ${CLOUD_TOKEN}"),
        ("cursor", "headers", "Bearer ${env:CLOUD_TOKEN}"),
    ] {
        let raw = json!({"url":format!("{endpoint}?tenant=sample-zone&read_only=true"),
            (header):{"Authorization":token},"args":[],"env":{}});
        let item = servers::candidate(source, "service", &raw, false, false);
        let Some(Payload::Mcp(
            server @ Server::Http {
                url,
                query,
                bearer_env,
                ..
            },
        )) = &item.payload
        else {
            panic!("{:?}", item.blocked)
        };
        assert_eq!(url, endpoint);
        assert_eq!(query.as_deref(), Some("tenant=sample-zone&read_only=true"));
        assert_eq!(bearer_env.as_deref(), Some("CLOUD_TOKEN"));
        assert!(item.warnings.iter().any(|s| s.contains("CLOUD_TOKEN")));
        let stored = serde_json::to_string(&item).unwrap();
        assert!(
            !stored.contains("tenant")
                && !stored.contains("sample-zone")
                && !stored.contains("read_only")
        );
        let copy: Server = serde_json::from_value(serde_json::to_value(server).unwrap()).unwrap();
        assert!(crate::library::mcp::validate(&copy).is_err());
        let mut changed = server.clone();
        if let Server::Http { query, .. } = &mut changed {
            *query = Some("tenant=changed".into());
        }
        assert!(crate::library::mcp::validate(&changed).is_err());
    }
    for query in [
        "api_key=PRIVATE",
        "token=PRIVATE",
        "sig=PRIVATE",
        "mode=sk-PRIVATE",
        "mode=%23PRIVATE",
        "format=one&Format=PRIVATE",
        "mode=${PRIVATE}",
        "a=ok#PRIVATE",
        "sessionid=PRIVATE",
        "callback=https://PRIVATE",
    ] {
        let item = servers::candidate(
            "cursor",
            "sample",
            &json!({"url":format!("{endpoint}?{query}")}),
            false,
            false,
        );
        assert!(item.payload.is_none() && item.blocked.is_some(), "{query}");
        assert!(!serde_json::to_string(&item).unwrap().contains("PRIVATE"));
    }
}

#[test]
fn malformed_binding_types_name_the_field_without_copying_its_values() {
    for (field, value) in [
        ("env", json!(["DO_NOT_DISPLAY"])),
        ("env", json!({"DO_NOT_DISPLAY":false})),
        ("env_vars", json!({"DO_NOT_DISPLAY":"KEY"})),
        ("env_vars", json!([{"name":["DO_NOT_DISPLAY"]}])),
    ] {
        let item = servers::candidate(
            "codex",
            "sample",
            &json!({"command":"true",(field):value}),
            false,
            false,
        );
        assert!(
            item.blocked
                .as_deref()
                .is_some_and(|error| error.contains(field))
        );
        assert!(
            !serde_json::to_string(&item)
                .unwrap()
                .contains("DO_NOT_DISPLAY")
        );
    }
}
