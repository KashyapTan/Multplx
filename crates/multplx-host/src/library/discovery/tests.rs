mod edge_cases;
mod links;

use super::super::{Payload, Server};
use super::*;
use serde_json::json;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use tempfile::TempDir;

struct Fixture {
    _temp: TempDir,
    home: PathBuf,
    project: PathBuf,
}

impl Fixture {
    fn new() -> Self {
        let tmp = tempfile::tempdir().unwrap();
        let base = tmp.path().canonicalize().unwrap();
        let home = base.join("home");
        let project = base.join("project");
        fs::create_dir(&project).unwrap();
        fs::create_dir(&home).unwrap();
        Self {
            _temp: tmp,
            home,
            project,
        }
    }
    fn scan(&self) -> Scan {
        scan(&self.home, Some(&self.project))
    }
}

fn write(path: PathBuf, data: impl AsRef<[u8]>) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    fs::write(path, data).unwrap();
}

fn skill(root: &Path, name: &str) {
    write(
        root.join(format!("skills/{name}/SKILL.md")),
        format!("---\nname: {name}\ndescription: A test skill\n---\nUse this instruction."),
    );
}

fn find<'a>(result: &'a Scan, name: &str) -> &'a Candidate {
    result
        .items
        .iter()
        .find(|i| i.name == name)
        .unwrap_or_else(|| panic!("Missing {name}. {:?}", result.warnings))
}

#[test]
fn user_and_selected_project_keep_private_and_shared_sources_distinct() {
    let f = Fixture::new();
    for source in ["codex", "claude", "cursor", "agents"] {
        skill(&f.home.join(format!(".{source}")), source);
        skill(
            &f.project.join(format!(".{source}")),
            &format!("repo-{source}"),
        );
    }
    let entry = json!({"url":"https://example.org/mcp"});
    write(f.home.join(".claude.json"),json!({
        "mcpServers":{"global":entry},
        "projects": {
            f.project.to_str().unwrap():{"mcpServers":{"local":entry},"disabledMcpjsonServers":["project"]},
            "/elsewhere":{"mcpServers":{"unrelated":entry}}
        }
    }).to_string());
    write(
        f.project.join(".mcp.json"),
        json!({"mcpServers":{"project":entry}}).to_string(),
    );
    write(
        f.project.join(".cursor/mcp.json"),
        json!({"mcpServers":{"cursor-repo":entry}}).to_string(),
    );
    write(
        f.project.join(".codex/config.toml"),
        "[mcp_servers.code]\nurl='https://example.org/mcp'\n",
    );
    let result = f.scan();
    assert!(result.warnings.is_empty(), "{:?}", result.warnings);
    assert_eq!(result.items.len(), 13);
    assert_eq!(result.items.iter().filter(|i| i.project).count(), 8);
    assert_eq!(find(&result, "agents").source, "shared");
    assert!(find(&result, "project").disabled);
    for item in &result.items {
        if item.name != "project" {
            assert!(item.payload.is_some(), "{} {:?}", item.name, item.blocked);
        }
    }
    let account = scan(&f.home, None);
    assert_eq!(account.items.len(), 5);
    assert!(account.items.iter().all(|i| !i.project));
}

#[test]
fn custom_profiles_supplement_defaults_and_recheck_only_reviewed_items() {
    let f = Fixture::new();
    let roots = || Overrides {
        codex: Some(f.home.join("custom-codex")),
        claude: Some(f.home.join("custom-claude")),
        cursor: Some(f.home.join("custom-cursor")),
    };
    let profiles = roots();
    skill(&f.home.join(".codex"), "standard");
    skill(profiles.codex.as_ref().unwrap(), "selected");
    for path in [
        profiles.claude.unwrap().join(".claude.json"),
        profiles.cursor.unwrap().join("mcp.json"),
    ] {
        write(
            path,
            r#"{"mcpServers":{"common":{"url":"https://example.org/mcp"}}}"#,
        );
    }
    let account = Inventory::new(&f.home, None, None).read(roots());
    assert_eq!(account.items.len(), 4);
    assert!(find(&account, "standard").warnings.is_empty());
    assert!(
        find(&account, "selected")
            .warnings
            .iter()
            .any(|s| s.contains("custom"))
    );
    assert_ne!(account.items[0].origin, account.items[1].origin);
    let selected = find(&account, "selected");
    let changed = profiles.codex.unwrap().join("config.toml");
    write(
        changed,
        "[[skills.config]]\npath='skills/selected/SKILL.md'\nenabled=false\n",
    );
    let refreshed = Inventory::new(&f.home, None, Some(&[selected])).read(roots());
    assert_eq!(refreshed.items.len(), 1);
    assert!(refreshed.items[0].disabled);
    assert!(refreshed.items[0].payload.is_none());
}

#[test]
fn native_skill_settings_follow_project_and_account_scope() {
    let f = Fixture::new();
    for root in [&f.home, &f.project] {
        skill(&root.join(".agents"), "review");
        skill(&root.join(".claude"), "docs");
    }
    write(
        f.home.join(".claude/settings.json"),
        r#"{"skillOverrides":{"docs":"user-invocable-only"}}"#,
    );
    write(
        f.project.join(".codex/config.toml"),
        "[[skills.config]]\nname='review'\nenabled=false\n",
    );
    let result = f.scan();
    assert_eq!(result.items.len(), 4);
    for item in &result.items {
        assert_eq!(item.manual, item.name == "docs");
        assert_eq!(item.disabled, item.name == "review");
    }
}

#[test]
fn environment_references_permissions_and_disabled_state_are_explicit() {
    let f = Fixture::new();
    write(
        f.home.join(".codex/config.toml"),
        r#"
        [mcp_servers.readonly]
        command = "true"
        env_vars = ["EXAMPLE_KEY"]
        enabled_tools = ["read"]
        disabled_tools = ["write"]
        [mcp_servers.remote]
        url = "https://example.org/mcp"
        bearer_token_env_var = "EXAMPLE_TOKEN"
        [mcp_servers.off]
        enabled = false
        command = "/unavailable"
    "#,
    );
    write(
        f.home.join(".claude.json"),
        r#"{"mcpServers":{"docs":{"type":"http","url":"https://example.org/mcp","headers":{"Authorization":"Bearer ${SERVICE_TOKEN}"}}}}"#,
    );
    write(
        f.home.join(".cursor/mcp.json"),
        r#"{"mcpServers":{"mapped":{"command":"true","env":{"LOCAL_KEY":"${env:EXAMPLE_KEY}"}}}}"#,
    );
    let result = f.scan();
    assert_eq!(result.items.len(), 5);
    assert!(find(&result, "off").disabled);
    let readonly = find(&result, "readonly");
    let Some(Payload::Mcp(Server::Stdio {
        allow: Some(allow),
        deny,
        env,
        ..
    })) = &readonly.payload
    else {
        panic!("{:?}", readonly.blocked)
    };
    assert_eq!(allow, &["read"]);
    assert_eq!(deny, &["write"]);
    assert_eq!(env["EXAMPLE_KEY"], "EXAMPLE_KEY");
    for (name, var) in [
        ("mapped", "EXAMPLE_KEY"),
        ("remote", "EXAMPLE_TOKEN"),
        ("docs", "SERVICE_TOKEN"),
    ] {
        let item = find(&result, name);
        assert!(item.payload.is_some(), "{name} {:?}", item.blocked);
        assert!(item.warnings.iter().any(|w| w.contains(var)));
    }
}

#[test]
fn never_runs_a_command_or_returns_hidden_configuration() {
    let f = Fixture::new();
    let command = f.home.join("probe");
    let sentinel = f.home.join("marker");
    write(
        command.clone(),
        format!("#!/bin/sh\ntouch '{}'\n", sentinel.display()),
    );
    fs::set_permissions(&command, fs::Permissions::from_mode(0o700)).unwrap();
    let data = json!({
        "history":"PRIVATE",
        "mcpServers":{
            "probe":{"command":command},
            "inline":{"command":"true","env":{"KEY":"PRIVATE"}},
            "secret":{"command":"true","args":["--password","PRIVATE"]},
            "url":{"url":"https://PRIVATE@example.org/mcp"},
            "query":{"url":"https://example.org/mcp?token=PRIVATE"},
            "path":{"url":"https://example.org/sk-PRIVATE"},
            "header":{"url":"https://example.org/mcp","headers":{"Authorization":"Bearer PRIVATE"}},
            "helper":{"url":"https://example.org/mcp","headersHelper":"PRIVATE"},
            "access":{"command":"true","allowedTools":["PRIVATE"]},
            "ambiguous":{"command":"true","url":"https://example.org/mcp"}
        }
    })
    .to_string();
    let file = f.home.join(".claude.json");
    write(file.clone(), &data);
    let result = f.scan();
    assert_eq!(result.items.len(), 10);
    for item in &result.items {
        let accepted = matches!(item.name.as_str(), "probe" | "inline" | "header");
        assert_eq!(item.payload.is_some(), accepted, "{}", item.name);
        assert_eq!(item.blocked.is_none(), accepted, "{}", item.name);
    }
    assert!(
        !serde_json::to_string(&(&result.items, &result.warnings))
            .unwrap()
            .contains("PRIVATE")
    );
    assert!(!sentinel.exists());
    assert_eq!(fs::read_to_string(file).unwrap(), data);
}

#[test]
fn malformed_oversized_duplicate_and_linked_sources_are_isolated() {
    let f = Fixture::new();
    write(
        f.home.join(".claude.json"),
        r#"{"mcpServers":{"a":{"command":"true","command":"PRIVATE"}}}"#,
    );
    write(
        f.home.join(".cursor/mcp.json"),
        vec![b' '; 2 * 1024 * 1024 + 1],
    );
    write(f.home.join(".codex/config.toml"), "malformed = PRIVATE");
    skill(&f.home.join("outside"), "hidden");
    let dir = f.project.join(".agents/skills");
    fs::create_dir_all(&dir).unwrap();
    symlink(f.home.join("outside/skills/hidden"), dir.join("linked")).unwrap();
    symlink(f.home.join("outside"), f.project.join(".claude")).unwrap();
    write(
        f.project.join(".cursor/mcp.json"),
        r#"{"mcpServers":{"valid":{"url":"https://example.org/mcp"}}}"#,
    );
    let result = f.scan();
    assert!(result.warnings.len() >= 4);
    assert!(!result.warnings.join(" ").contains("PRIVATE"));
    assert_eq!(result.items.len(), 1);
    assert_eq!(result.items[0].name, "valid");
}

#[test]
fn selected_refresh_invalidates_when_a_definition_changes_or_disappears() {
    let f = Fixture::new();
    let path = f.home.join(".cursor/mcp.json");
    write(
        path.clone(),
        r#"{"mcpServers":{"one":{"url":"https://example.org/mcp"},"two":{"url":"https://example.org/mcp"}}}"#,
    );
    let first = f.scan();
    let chosen = find(&first, "one");
    write(
        path.clone(),
        r#"{"mcpServers":{"one":{"url":"https://example.org/mcp","disabled":true},"two":{"command":"true"}}}"#,
    );
    let changed = refresh(&f.home, None, &[chosen]);
    assert_eq!(changed.items.len(), 1);
    assert_eq!(changed.items[0].origin, chosen.origin);
    assert_ne!(changed.items[0].fingerprint, chosen.fingerprint);
    assert!(changed.items[0].disabled);
    fs::remove_file(path).unwrap();
    assert!(refresh(&f.home, None, &[chosen]).items.is_empty());
}

#[test]
fn project_policy_blocks_personal_tools_in_this_project_even_on_refresh() {
    let f = Fixture::new();
    skill(&f.home.join(".agents"), "review");
    skill(&f.home.join(".claude"), "manual");
    write(
        f.home.join(".claude.json"),
        json!({
            "mcpServers":{"restricted":{"url":"https://example.org/mcp"}},
            "projects":{f.project.to_str().unwrap():{"disabledMcpServers":["restricted"]}}
        })
        .to_string(),
    );
    let settings = f.project.join(".claude/settings.json");
    write(
        settings.clone(),
        r#"{"skillOverrides":{"manual":"user-invocable-only"},"permissions":{"deny":["mcp__*","Skill(review)"]}}"#,
    );
    let global = scan(&f.home, None);
    assert_eq!(global.items.len(), 3);
    assert!(global.items.iter().all(|item| item.payload.is_some()));
    for selected in &global.items {
        let current = refresh(&f.home, Some(&f.project), &[selected]);
        assert_eq!(current.items.len(), 1);
        assert!(current.items[0].blocked.is_some() && current.items[0].payload.is_none());
    }
    fs::remove_file(settings).unwrap();
    let current = f.scan();
    assert!(find(&current, "restricted").disabled);
    assert!(find(&current, "review").payload.is_some());
}

#[test]
fn links_alternate_roots_and_shared_writes_do_not_expand_scope() {
    let f = Fixture::new();
    let checkout = f.home.join("checkout");
    skill(&checkout.join(".codex"), "local");
    let link = f.home.join("link");
    symlink(checkout.join(".codex"), &link).unwrap();
    let writable = f.home.join("writable");
    skill(&writable, "untrusted");
    fs::set_permissions(&writable, fs::Permissions::from_mode(0o777)).unwrap();
    let hints = Overrides {
        codex: Some(checkout.join(".codex")),
        claude: Some(link),
        cursor: Some(writable),
    };
    let result = Inventory::new(&f.home, Some(&checkout), None).read(hints);
    assert_eq!(result.warnings.len(), 3);
    assert_eq!(result.items.len(), 1);
    assert!(result.items[0].project);
    let config = f.home.join(".claude.json");
    write(config.clone(), "{}");
    fs::hard_link(&config, f.home.join("copy")).unwrap();
    assert!(files::config(&config).is_err());
}

#[test]
fn review_excludes_unselected_origins_before_bundle_inspection() {
    let f = Fixture::new();
    let dir = f.home.join(".codex/skills");
    skill(&f.home.join(".codex"), "allow");
    symlink(f.home.join("missing"), dir.join("do-not-open")).unwrap();
    let id = origin(&dir, "allow", None);
    let result = review(&f.home, None, &|source, key, kind, project| {
        source == "codex" && key == id && kind == "skill" && !project
    });
    assert!(result.warnings.is_empty());
    assert_eq!(result.items.len(), 1);
    assert!(result.items[0].payload.is_some());
}

#[test]
fn assigned_checkout_narrows_personal_and_registered_grants_without_replacing_them() {
    let f = Fixture::new();
    let first = f.home.join("work-a");
    let second = f.home.join("work-b");
    skill(&f.project.join(".agents"), "guide");
    skill(&f.home.join(".claude"), "personal");
    write(f.home.join(".claude.json"),json!({
        "mcpServers":{"private":{"url":"https://example.org/mcp"},"keep":{"url":"https://example.org/mcp"}},
        "projects":{first.to_str().unwrap():{"disabledMcpServers":["private"]},
                    second.to_str().unwrap():{"mcpServers":{"keep":{"url":"https://other.invalid/mcp"},"extra":{"command":"true"}}}}
    }).to_string());
    write(
        f.project.join(".mcp.json"),
        r#"{"mcpServers":{"shared":{"url":"https://example.org/mcp"}}}"#,
    );
    write(
        first.join(".claude/settings.local.json"),
        r#"{"skillOverrides":{"personal":"off"},"permissions":{"deny":["mcp__shared__*"]}}"#,
    );
    write(
        first.join(".codex/config.toml"),
        "[[skills.config]]\npath='.agents/skills/guide/SKILL.md'\nenabled=false\n",
    );
    write(
        second.join(".agents/skills/guide/SKILL.md"),
        "Unapproved worker copy",
    );
    let approved = f.scan();
    let selected = approved.items.iter().collect::<Vec<_>>();
    let check = |path: &Path| refresh_in_checkout(&f.home, Some(&f.project), Some(path), &selected);
    let restricted = check(&first);
    assert_eq!(restricted.items.len(), 5);
    for name in ["private", "shared", "personal", "guide"] {
        assert!(find(&restricted, name).disabled, "{name}");
    }
    assert!(find(&restricted, "keep").payload.is_some());
    assert_eq!(
        serde_json::to_value(&approved.items).unwrap(),
        serde_json::to_value(check(&second).items).unwrap()
    );
    assert!(check(&f.home.join("missing")).items.is_empty());
    write(second.join(".claude/settings.local.json"), "invalid");
    assert!(find(&check(&second), "private").blocked.is_some());
}

#[test]
fn worker_server_restrictions_can_only_reduce_source_access() {
    let f = Fixture::new();
    let work = f.home.join("worker");
    let source =
        "[mcp_servers.docs]\nurl='https://example.org/mcp'\nenabled_tools=['read','list']\n";
    write(f.project.join(".codex/config.toml"), source);
    let original = f.scan();
    let selected = [find(&original, "docs")];
    let check = |value: &str| {
        write(work.join(".codex/config.toml"), value);
        refresh_in_checkout(&f.home, Some(&f.project), Some(&work), &selected)
    };
    assert!(find(&check(source), "docs").payload.is_some());
    for changed in ["enabled=false", "disabled_tools=['read']"] {
        assert!(
            find(&check(&format!("[mcp_servers.docs]\n{changed}\n")), "docs")
                .payload
                .is_none()
        );
    }
}

#[test]
fn idle_watch_includes_shared_policy_from_both_approved_profile_roots() {
    let f = Fixture::new();
    let custom = f.home.join("work-profile");
    fs::create_dir(&custom).unwrap();
    let paths = supervised_paths(
        &f.home,
        "claude",
        Overrides {
            claude: Some(custom.clone()),
            cursor: Some(f.project.clone()),
            codex: None,
        },
    );
    for path in [
        f.home.join(".claude.json"),
        f.home.join(".claude/settings.json"),
        custom.join(".claude.json"),
        custom.join("settings.local.json"),
    ] {
        assert!(paths.contains(&path));
    }
    assert!(paths.iter().all(|p| p.starts_with(&f.home)));
    assert!(
        supervised_paths(
            &f.home,
            "cursor",
            Overrides {
                cursor: Some(f.project.clone()),
                ..Default::default()
            }
        )
        .iter()
        .all(|p| p.starts_with(&f.home))
    );
}

#[test]
fn plugin_files_and_skills_recheck_the_manifest_and_provider_policy() {
    let f = Fixture::new();
    let first = f.home.join(".claude/plugins/cache/store/docs/1.0");
    let second = f.project.join(".cursor/plugins/local/reports");
    let third = f.home.join(".codex/plugins/local/tools");
    skill(&first, "guide");
    skill(&second, "project");
    skill(&third, "utility");
    let manifest = first.join(".claude-plugin/plugin.json");
    write(manifest.clone(), r#"{"name":"docs","version":"1.0"}"#);
    write(
        first.join(".mcp.json"),
        r#"{"docs-svc":{"command":"true","cwd":"${CLAUDE_PLUGIN_ROOT}","env":{"API_TOKEN":"fixture-private"}}}"#,
    );
    write(
        second.join(".cursor-plugin/plugin.json"),
        r#"{"name":"reports","mcpServers":{"charts":{"url":"https://example.org/custom/path"}}}"#,
    );
    write(
        third.join(".mcp.json"),
        r#"{"mcpServers":{"remote":{"url":"https://example.org/stream","type":"sse"}}}"#,
    );
    let scan = f.scan();
    assert_eq!(scan.items.len(), 6, "{:?}", scan.warnings);
    assert!(
        !serde_json::to_string(&scan.items)
            .unwrap()
            .contains("fixture-private")
    );
    for item in &scan.items {
        assert!(item.payload.is_some(), "{} {:?}", item.name, item.blocked);
        assert!(item.source_path.is_some());
        assert!(item.plugin.is_some());
        assert_eq!(item.project, item.source == "cursor");
    }
    let selected = find(&scan, "docs-svc");
    assert_eq!(selected.plugin.as_deref(), Some("docs"));
    assert!(
        matches!(&selected.payload,Some(Payload::Mcp(Server::Stdio{cwd:Some(path),..})) if Some(path.as_str())==first.to_str())
    );
    let refresh = || refresh(&f.home, None, &[selected]).items.remove(0);
    assert_eq!(refresh().fingerprint, selected.fingerprint);
    write(manifest, r#"{"name":"docs","version":"2.0"}"#);
    assert_ne!(refresh().fingerprint, selected.fingerprint);
    write(
        f.home.join(".claude/settings.json"),
        r#"{"enabledPlugins":{"docs@store":false}}"#,
    );
    assert!(refresh().disabled && refresh().payload.is_none());
    assert!(find(&f.scan(), "guide").disabled);
}

#[test]
fn server_additions_do_not_strip_policy_or_expose_custom_initialization() {
    for source in ["codex", "cursor", "claude"] {
        let input = json!({"url":"https://example.org/service/mcp","type":"sse",
            "managedBy":{"legacy":"not-in-catalog"},"startup_timeout_ms":1000,"tool_timeout_sec":3,
            "initializationOptions":{"presentation":"not-in-catalog"}});
        let item = servers::candidate(source, "test", &input, false, false);
        assert!(item.payload.is_some(), "{:?}", item.blocked);
        assert!(
            !serde_json::to_string(&item)
                .unwrap()
                .contains("not-in-catalog")
        );
        for (k, v) in [
            ("allowedTools", json!(["read"])),
            ("startup_timeout_sec", json!(1)),
            (
                "initializationOptions",
                json!({"credentials":{"token":"fixture-private"}}),
            ),
            ("customPolicy", json!(true)),
            ("timeout", json!(-1)),
        ] {
            let mut raw = input.clone();
            raw[k] = v;
            let blocked = servers::candidate(source, "test", &raw, false, false);
            assert!(blocked.payload.is_none(), "{source} {k}");
            assert!(
                !serde_json::to_string(&blocked)
                    .unwrap()
                    .contains("fixture-private")
            );
        }
    }
}

#[test]
fn provider_skill_collections_and_settings_are_reviewed_without_execution() {
    let f = Fixture::new();
    let system = f.home.join(".codex/skills/.system/alpha/SKILL.md");
    let cursor = f.home.join(".cursor/skills-cursor/beta/SKILL.md");
    for (name, path) in [("alpha", system), ("beta", cursor)] {
        write(
            path,
            format!("---\nname: {name}\ndescription: Test\n---\nGuide"),
        );
    }
    write(
        f.project.join(".claude/settings.local.json"),
        r#"{"mcpServers":{"extra":{"command":"true","env_file":"./.env"}}}"#,
    );
    let scan = f.scan();
    for name in ["alpha", "beta", "extra"] {
        let item = find(&scan, name);
        assert!(item.payload.is_some(), "{name} {:?}", item.blocked);
        assert_eq!(refresh(&f.home, Some(&f.project), &[item]).items.len(), 1);
    }
    let service = find(&scan, "extra");
    assert!(service.project);
    assert_eq!(
        service.env_file.as_ref().unwrap().path,
        f.project.join(".env").to_str().unwrap()
    );
}
