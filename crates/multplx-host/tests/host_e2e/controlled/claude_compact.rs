use super::*;

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_compacts_the_resumed_session_without_a_chat_turn_or_skill_fallback() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "claude");
    let setup = accounts::verified(&mut h, &lab, "claude");
    h.accept(accounts::select(&setup, "claude"));
    h.queue("original");
    let before = h.idle();
    let session = &main_target(&before)["session_id"];
    assert!(session.is_string());
    for status in ["completed", "failed"] {
        if status == "failed" {
            lab.mark("compact-shadowed");
        }
        let snapshot = h.read("snapshot");
        assert_eq!(agent(&snapshot, "main")["can_compact"], true);
        let receipt = h.accept(json!({"op":"compact","target":main_target(&snapshot)}));
        let settled = h.until(|s| {
            let action = &agent(s, "main")["compaction"];
            action["id"] == receipt["id"] && action["status"] != "running"
        });
        let after = agent(&settled, "main");
        assert_eq!(after["compaction"]["status"], status, "{after}");
        assert_eq!(&main_target(&settled)["session_id"], session);
        assert!(main_target(&settled)["turn_id"].is_null());
        for key in ["messages", "queue", "preferences"] {
            assert_eq!(after[key], agent(&before, "main")[key]);
        }
        assert_eq!(
            after["context_window"],
            json!({"used_tokens":467,"capacity_tokens":200000})
        );
        assert_eq!(lab.inputs(), ["original"]);
        let events = lab.events();
        let commands: Vec<_> = events.iter().filter(|e| e["event"] == "compact").collect();
        assert_eq!(commands.len(), 1);
        assert_eq!(&commands[0]["session"], session);
        assert!(!events.iter().any(|e| e["event"] == "login"));
    }
    h.queue("continue");
    assert_eq!(&main_target(&h.idle())["session_id"], session);
    assert_eq!(lab.inputs(), ["original", "continue"]);
    h.quit();
    lab.no_children();
}
