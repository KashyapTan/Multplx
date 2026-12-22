use super::*;

pub(super) fn read(host: &mut Host, action: Value) -> Value {
    let target = main_target(&host.read("snapshot")).clone();
    let reply = host.ask(json!({"op":"settings","target":target,"action":action}));
    assert_eq!(reply["type"], "settings", "{reply}");
    reply["value"].clone()
}

fn mcp(host: &mut Host) -> Value {
    read(host, json!({"kind":"mcp"}))["servers"][0].clone()
}

fn approve_server(host: &mut Host) {
    host.main(json!({"op":"settings","action":{"kind":"add_mcp","server":{"name":"docs","transport":"http",
        "url":"https://example.invalid/mcp","targets":["codex"]}}}));
    let saved = mcp(host);
    assert_eq!(saved["codexEnabled"], false);
    assert!(saved["tools"].as_array().unwrap().is_empty());
    let review = read(
        host,
        json!({"kind":"review_mcp","name":"docs","revision":saved["revision"]}),
    );
    assert_eq!(review["url"], "https://example.invalid/mcp");
    host.main(json!({"op":"settings","action":{"kind":"set_mcp_enabled","name":"docs","revision":review["revision"],"enabled":true}}));
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn a_new_native_plugin_cannot_capture_an_existing_server_approval() {
    let lab = Lab::new();
    let mut host = lab.connected();
    approve_server(&mut host);
    let config = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile/config.toml");
    let native = "[plugins.'guide@local'.mcp_servers.Docs]\nurl='https://native.example.invalid/different'\n";
    fs::write(&config, native).unwrap();
    host.queue("do not redirect");
    let paused = host.until(|s| agent(s, "main")["paused"] == true);
    assert_eq!(
        agent(&paused, "main")["queue"][0]["text"],
        "do not redirect"
    );
    assert_eq!(mcp(&mut host)["tools"], json!([]));
    assert_eq!(fs::read_to_string(config).unwrap(), native);
    assert!(!lab.events().iter().any(|e| matches!(
        e["event"].as_str(),
        Some("reviewed-server" | "thread/start" | "turn/start" | "input")
    )));
    assert_eq!(codex(&paused)["state"], "connected");
    host.quit();
    cli::no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_approval_is_turn_scoped_and_status_expires_with_the_provider() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let config = lab
        .path
        .join("Workspace/artifacts/providers/codex/cli-profile/config.toml");
    let native = "[mcp_servers.native]\nurl='https://native.example.invalid/custom/path'\n";
    fs::write(&config, native).unwrap();
    approve_server(&mut host);
    let snapshot = host.read("snapshot");
    host.main(
        json!({"op":"refresh_usage","provider":"codex","account":codex(&snapshot)["account"]}),
    );
    assert!(!lab.events().iter().any(|e| e["event"] == "reviewed-server"));
    host.queue("wait");
    host.busy();
    let live = mcp(&mut host);
    assert_eq!(live["tools"], json!(["lookup"]));
    assert_eq!(live["harnesses"][0]["status"], "connected");
    let disable =
        json!({"kind":"set_mcp_enabled","name":"docs","revision":live["revision"],"enabled":false});
    let snapshot = host.read("snapshot");
    assert_eq!(
        host.reject(json!({"op":"settings","target":main_target(&snapshot),"action":disable}))["code"],
        "busy"
    );
    lab.mark("finish-wait");
    host.idle();
    let idle = mcp(&mut host);
    assert_eq!(idle["tools"], json!([]));
    assert_eq!(idle["harnesses"][0]["status"], "configured");
    host.main(json!({"op":"settings","action":disable}));
    host.queue("after");
    host.until(|snapshot| {
        agent(snapshot, "main")["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["text"] == "after")
    });
    host.idle();
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "reviewed-server")
            .count(),
        1
    );
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "mcpServerStatus/list")
            .count(),
        1
    );
    // The separately registered native server remains present during the
    // refresh and both turns, including after the app registration is disabled.
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "cli-servers-native")
            .count(),
        3
    );
    assert_eq!(fs::read_to_string(config).unwrap(), native);
    host.quit();
    cli::no_auth_changes(&lab);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn selected_skill_is_user_context_only_and_disabled_edits_are_rejected() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let skill = lab.path.join("sample");
    fs::create_dir(&skill).unwrap();
    fs::write(skill.join("SKILL.md"),"---\nname: selected\ndescription: Example\ndisable-model-invocation: true\n---\nUse the violet rubric.").unwrap();
    host.main(json!({"op":"settings","action":{"kind":"import_skill","path":skill}}));
    let original = fs::read(skill.join("SKILL.md")).unwrap();
    let selected = read(&mut host, json!({"kind":"skills"}))["skills"][0].clone();
    let token = &selected["invocation"];
    assert!(token.is_string());
    host.main(json!({"op":"send","text":"wait","mode":"queue","attachments":[token]}));
    host.busy();
    host.main(json!({"op":"send","text":"follow","mode":"queue","attachments":[token]}));
    let snapshot = host.read("snapshot");
    let queued = &agent(&snapshot, "main")["queue"][0];
    assert_eq!(queued["attachments"], json!([token]));
    host.main(json!({"op":"hold","item_id":queued["id"]}));
    host.main(json!({"op":"settings","action":{"kind":"set_skill","skill_id":selected["id"],"enabled":false}}));
    let snapshot = host.read("snapshot");
    let held = &agent(&snapshot, "main")["queue"][0];
    host.reject(json!({"op":"edit","target":main_target(&snapshot),"item_id":held["id"],"text":"updated","attachments":[token]}));
    host.main(json!({"op":"edit","item_id":held["id"],"text":"updated","attachments":[]}));
    lab.mark("finish-wait");
    host.until(|_| lab.inputs().len() == 2);
    host.idle();
    assert_eq!(lab.inputs(), ["wait", "updated"]);
    let attachments = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "attachment")
        .collect::<Vec<_>>();
    assert_eq!(attachments.len(), 1);
    assert!(
        attachments[0]["data"]
            .as_str()
            .unwrap()
            .contains("Use the violet rubric.")
    );
    assert!(!host.read("snapshot").to_string().contains("violet rubric"));
    assert_eq!(fs::read(skill.join("SKILL.md")).unwrap(), original);
    cli::no_auth_changes(&lab);
    host.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn managed_mixed_catalog_allows_a_real_prompt_and_preserves_live_status() {
    let lab = Lab::new();
    let mut host = lab.connected();
    approve_server(&mut host);
    host.main(json!({"op":"settings","action":{"kind":"add_mcp","server":{"name":"offline","transport":"http",
        "url":"https://offline.invalid/mcp","targets":["codex"],"enable_codex":true}}}));
    lab.mark("managed-mixed");
    host.queue("wait");
    host.busy();
    let inventory = read(&mut host, json!({"kind":"mcp"}));
    let server = |name: &str| {
        inventory["servers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == name && row["managed"] == true)
            .unwrap()
    };
    let docs = server("docs");
    assert_eq!(docs["tools"].as_array().unwrap().len(), 1250);
    assert_eq!(docs["tool_count"], 1250);
    assert!(
        docs["tools"]
            .as_array()
            .unwrap()
            .contains(&json!("lookup_1249"))
    );
    assert_eq!(docs["harnesses"][0]["status"], "connected");
    assert_eq!(server("offline")["harnesses"][0]["status"], "failed");
    assert_eq!(server("offline")["tools"], json!([]));
    assert!(!inventory.to_string().contains("fixture-private-error"));
    lab.mark("finish-wait");
    host.idle();
    assert_eq!(lab.inputs(), ["wait"]);
    host.quit();
    cli::no_auth_changes(&lab);
    lab.no_children();
}
