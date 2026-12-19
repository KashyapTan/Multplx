use super::*;

pub(super) fn read(host: &mut Host, action: Value) -> Value {
    let target = main_target(&host.read("snapshot")).clone();
    let reply = host.ask(json!({"op":"settings","target":target,"action":action}));
    assert_eq!(reply["type"], "settings", "{reply}");
    reply["value"].clone()
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn explicit_approval_is_turn_scoped_and_status_expires_with_the_provider() {
    let lab = Lab::new();
    let mut host = lab.connected();
    host.main(json!({"op":"settings","action":{"kind":"add_mcp","server":{"name":"docs","transport":"http",
        "url":"https://example.invalid/mcp","targets":["codex"]}}}));
    let mcp = |host: &mut Host| read(host, json!({"kind":"mcp"}))["servers"][0].clone();
    let saved = mcp(&mut host);
    assert_eq!(saved["codexEnabled"], false);
    assert!(saved["tools"].as_array().unwrap().is_empty());
    let review = read(
        &mut host,
        json!({"kind":"review_mcp","name":"docs","revision":saved["revision"]}),
    );
    assert_eq!(review["url"], "https://example.invalid/mcp");
    host.main(json!({"op":"settings","action":{"kind":"set_mcp_enabled","name":"docs","revision":review["revision"],"enabled":true}}));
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
    host.quit();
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
    host.quit();
    lab.no_children();
}
