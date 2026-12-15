//! Exercise the private process boundary with large, synthetic saved history.
//! No real account, transcript, or provider is involved.
use super::*;

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn large_saved_home_retains_the_thread_and_submits_the_followup_once() {
    let lab = Lab::new();
    let mut host = lab.adopt();
    // Register offline assignments so only Home can launch a provider.
    let children: Vec<_> = (0..25)
        .map(|i| {
            json!({"id":format!("case-{i}"),"role":"researcher","name":format!("Case {i}"),
        "provider":"codex","model":"fixture","text":"held"})
        })
        .collect();
    for items in children.chunks(10) {
        host.main(json!({"op":"batch","items":items}));
    }
    host.main(json!({"op":"connect","provider":"codex"}));
    host.select_model();
    host.queue("initial");
    let before = host.idle();
    assert_eq!(before["agents"].as_array().unwrap().len(), 26);
    let session = main_target(&before)["session_id"].as_str().unwrap();
    host.quit();
    let path = lab.controls.join(session);
    let mut history: Vec<Value> = serde_json::from_slice(&fs::read(&path).unwrap()).unwrap();
    for i in 1..18 {
        history.push(json!({"id":format!("turn-old-{i}"),"status":"completed","completedAt":i,"itemsView":"full",
            "items":[{"type":"dynamicToolCall","id":format!("call-{i}"),"tool":"mx_inspect","status":"completed",
            "contentItems":[{"type":"inputText","text":"a".repeat(58000)}]}]}));
    }
    // Under the old default this one reply slightly exceeded a frame,
    // despite every history page fitting individually.
    let old_size = serde_json::to_vec(&history).unwrap().len();
    let excess = 1024 * 1024 + 30 - old_size;
    history[1]["items"][0]["contentItems"][0]["text"] = json!("a".repeat(58000 + excess));
    let encoded = serde_json::to_vec(&history).unwrap();
    assert!(encoded.len() > 1024 * 1024);
    fs::write(path, encoded).unwrap();
    let mut h = lab.launch();
    h.read("hello");
    h.queue("followup");
    let after = h.until(|s| {
        agent(s, "main")["paused"] == true
            || agent(s, "main")["state"] == "uncertain"
            || (agent(s, "main")["state"] == "idle" && lab.inputs().len() == 2)
    });
    let main = agent(&after, "main");
    assert_eq!(
        main["state"],
        "idle",
        "reason={}, queue={}, inputs={:?}",
        main["reason"],
        main["queue"],
        lab.inputs()
    );
    assert_eq!(main_target(&after)["session_id"], session);
    assert_eq!(lab.inputs(), ["initial", "followup"]);
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "thread/resume")
            .count(),
        1
    );
    h.quit();
    lab.no_children();
}
