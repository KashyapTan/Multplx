use super::*;

fn assert_pending(host: &mut Host, snapshot: &Value, before: &Value) {
    let main = agent(snapshot, "main");
    assert!(matches!(
        main["state"].as_str(),
        Some("failed" | "interrupted")
    ));
    assert_eq!(main["paused"], true);
    assert_eq!(main["queue"].as_array().unwrap().len(), 1);
    assert_eq!(main["queue"][0]["text"], "held before submission");
    assert_eq!(main["messages"], agent(before, "main")["messages"]);
    assert_eq!(
        main_target(snapshot)["session_id"],
        main_target(before)["session_id"]
    );
    assert!(main_target(snapshot)["turn_id"].is_null());
    let slots = host.ask(json!({"op":"settings","target":main_target(snapshot),
        "action":{"kind":"concurrency"}}));
    assert_eq!(slots["value"]["active"], 0);
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn account_change_after_thread_open_keeps_one_unsent_input_across_restart() {
    for resume in [false, true] {
        let lab = Lab::new();
        let mut host = lab.adopt();
        connect(&mut host);
        host.select_model();
        if resume {
            host.queue("first");
            host.idle();
        }
        let before = host.read("snapshot");
        let offset = lab.events().len();
        lab.mark("observe-shutdown");
        lab.mark("recheck-account");
        let request = json!({"id":"held","op":"send","text":"held before submission",
            "mode":"queue","target":main_target(&before)});
        let receipt = host.accept(request.clone());
        let paused = host.until(|s| agent(s, "main")["paused"] == true);
        assert_pending(&mut host, &paused, &before);
        lab.no_children();
        host.quit();

        let mut next = lab.launch();
        let recovered = next.read("hello");
        assert_pending(&mut next, &recovered, &before);
        assert_eq!(
            agent(&paused, "main")["queue"],
            agent(&recovered, "main")["queue"]
        );
        assert_eq!(next.accept(request), receipt);
        next.quit();
        lab.no_children();
        no_auth_changes(&lab);
        let log = lab.events();
        let events = &log[offset..];
        let method = if resume {
            "thread/resume"
        } else {
            "thread/start"
        };
        let methods = events
            .iter()
            .map(|e| e["event"].as_str().unwrap())
            .collect::<Vec<_>>();
        let opened = methods.iter().position(|&e| e == method).unwrap();
        assert!(methods[opened + 1..].ends_with(&[
            "account/read",
            "accountSession/list",
            "stdin-closed"
        ]));
        assert_eq!(
            events.last().unwrap()["session"],
            events[opened + 1]["session"]
        );
        assert!(!methods.iter().any(|e| matches!(*e, "turn/start" | "input")));
    }
}
