//! A Cursor follow-up starts a fresh prompt after the previous process exits.
use super::*;
use std::os::unix::fs::OpenOptionsExt;

fn active(lab: &Lab) -> (Host, Value) {
    let mut h = accounts::adopt(lab, "cursor");
    let connected = accounts::verified(&mut h, lab, "cursor");
    h.accept(accounts::select(&connected, "cursor"));
    h.queue("wait");
    let busy = h.busy();
    assert_ne!(agent(&busy, "main")["can_steer"], true);
    assert_eq!(agent(&busy, "main")["can_interrupt_and_follow_up"], true);
    (h, main_target(&busy).clone())
}

fn follow_up(target: &Value) -> Value {
    json!({"op":"send","mode":"interrupt_and_follow_up","target":target,"text":"guide"})
}

fn has_event(lab: &Lab, name: &str) -> bool {
    lab.events().iter().any(|e| e["event"] == name)
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic Cursor peer"]
fn cursor_follow_up_waits_for_cancel_close_and_exit_and_is_sent_once() {
    let lab = Lab::new();
    lab.mark("cursor-close-barrier");
    lab.mark("hold-cursor-cancel");
    lab.mark("hold-cursor-close");
    let (mut h, target) = active(&lab);
    for field in ["session_id", "turn_id"] {
        let mut stale = target.clone();
        stale[field] = json!("different");
        assert_eq!(h.reject(follow_up(&stale))["code"], "stale_target");
    }
    // This peer never advertised image input. A bad follow-up must leave
    // the original prompt in progress and the attachment editable.
    let staging = lab
        .path
        .join("Attachments/00000000-0000-4000-8000-000000000001");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&staging)
        .unwrap();
    let path = staging.join("screenshot.png");
    fs::OpenOptions::new()
        .write(true)
        .create_new(true)
        .mode(0o600)
        .open(&path)
        .unwrap()
        .write_all(b"\x89PNG\r\n\x1a\n")
        .unwrap();
    let file = h.main(json!({"op":"add_attachment","path":path}));
    let token = &file["attachment_id"];
    assert!(token.is_string());
    let mut image = follow_up(&target);
    image["attachments"] = json!([token]);
    assert_eq!(h.reject(image)["code"], "blocked");
    h.main(json!({"op":"remove_attachment","attachment_id":token}));
    assert_eq!(main_target(&h.busy()), &target);
    assert!(!has_event(&lab, "interrupt"));
    h.queue("later");
    let mut request = follow_up(&target);
    request["id"] = json!("guide-once");
    let receipt = h.accept(request.clone());
    let waiting = h.until(|_| has_event(&lab, "interrupt"));
    assert_eq!(h.accept(request.clone()), receipt);
    h.reject(follow_up(&target));
    assert_eq!(agent(&waiting, "main")["state"], "stopping");
    let queue = &agent(&waiting, "main")["queue"];
    assert_eq!(queue.as_array().unwrap().len(), 2);
    assert_eq!(queue[0]["text"], "guide");
    assert_eq!(queue[1]["text"], "later");
    assert_eq!(lab.inputs(), ["wait"]);
    assert!(!has_event(&lab, "terminal"));
    fs::remove_file(lab.controls.join("hold-cursor-cancel")).unwrap();
    let closing = h.until(|_| has_event(&lab, "close"));
    assert_eq!(agent(&closing, "main")["queue"], *queue);
    assert_eq!(lab.inputs(), ["wait"]);
    assert!(!has_event(&lab, "resume"));
    fs::remove_file(lab.controls.join("hold-cursor-close")).unwrap();
    let done = h.idle();
    assert_eq!(main_target(&done)["session_id"], target["session_id"]);
    assert_eq!(h.accept(request), receipt);
    h.reject(follow_up(&target));
    assert_eq!(lab.inputs(), ["wait", "guide", "later"]);
    let events = lab.events();
    let inputs: Vec<_> = events.iter().filter(|e| e["event"] == "input").collect();
    assert!(inputs.iter().all(|e| e["session"] == target["session_id"]));
    assert_eq!(inputs[0]["turn"], target["turn_id"]);
    assert_ne!(inputs[0]["turn"], inputs[1]["turn"]);
    assert_ne!(inputs[0]["pid"], inputs[1]["pid"]);
    let interrupts: Vec<_> = events
        .iter()
        .filter(|e| e["event"] == "interrupt")
        .collect();
    assert_eq!(interrupts.len(), 1);
    assert_eq!(interrupts[0]["turn"], target["turn_id"]);
    assert_eq!(interrupts[0]["session"], target["session_id"]);
    let messages = agent(&done, "main")["messages"].as_array().unwrap();
    assert!(
        messages
            .iter()
            .any(|m| m["text"] == "wait" && m["status"] == "interrupted")
    );
    assert_eq!(
        messages
            .iter()
            .filter(|m| m["text"] == "guide" && m["status"] == "completed")
            .count(),
        1
    );
    h.quit();
    lab.no_children();
}

fn failed(marker: &str, missing: bool) {
    let lab = Lab::new();
    let (mut h, target) = active(&lab);
    lab.mark(marker);
    h.accept(follow_up(&target));
    let held = h.until(|s| {
        let a = agent(s, "main");
        a["paused"] == true
            && if missing {
                has_event(&lab, "missing-session") && a["state"] != "stopping"
            } else {
                a["state"] == "uncertain"
            }
    });
    let a = agent(&held, "main");
    assert_eq!(a["queue"].as_array().unwrap().len(), 1);
    assert_eq!(a["queue"][0]["text"], "guide");
    assert_eq!(a["target"]["session_id"], target["session_id"]);
    assert_ne!(a["can_interrupt_and_follow_up"], true);
    assert!(has_event(&lab, "interrupt"));
    assert_eq!(has_event(&lab, "terminal"), marker != "drop-cursor-cancel");
    assert!(!has_event(&lab, "resume"));
    h.quit();
    lab.no_children();
    let mut reopened = lab.launch();
    let saved = reopened.read("hello");
    assert_eq!(agent(&saved, "main")["queue"], a["queue"]);
    assert_eq!(agent(&saved, "main")["paused"], true);
    assert_eq!(main_target(&saved)["session_id"], target["session_id"]);
    assert_eq!(lab.inputs(), ["wait"]);
    reopened.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic Cursor peer"]
fn lost_cancel_reply_keeps_guidance_paused_after_restart() {
    failed("drop-cursor-cancel", false);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic Cursor peer"]
fn normal_end_instead_of_cancel_keeps_guidance_paused_after_restart() {
    failed("late-cursor-cancel", false);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic Cursor peer"]
fn missing_saved_session_never_falls_back_to_a_new_conversation() {
    failed("cursor-missing-session", true);
}
