//! A direct status request is ordinary queued input. The worker must
//! account for it and report with evidence from the new turn.
use super::*;

fn prepare(lab: &Lab, host: &mut Host) -> Value {
    let path = project(lab);
    let git = Command::new("git")
        .env_clear()
        .env("HOME", lab.path.join("home"))
        .env("PATH", "/usr/bin:/bin")
        .env("GIT_CONFIG_NOSYSTEM", "1")
        .current_dir(&path)
        .args(["rev-parse", "HEAD"])
        .output()
        .unwrap();
    assert!(git.status.success());
    fs::write(
        lab.controls.join("deferred-commit"),
        String::from_utf8(git.stdout).unwrap().trim(),
    )
    .unwrap();
    lab.mark("deliver-leaf");
    host.main(json!({"op":"add_project","path":path}));
    let project = host.read("snapshot")["projects"][0]["id"].clone();
    host.queue("wait");
    host.busy();
    host.main(
        json!({"op":"batch","items":[{"id":"leaf","name":"Worker","role":"implementer",
        "project_id":project,"provider":"codex","model":"fixture","text":"investigate"}]}),
    );
    host.until(|s| find(s, "leaf").is_some_and(|a| a["state"] == "busy"))
}

fn queue_edits(host: &mut Host, target: &Value) {
    host.queue("status");
    host.queue("deleted");
    let saved = host.read("snapshot");
    let items = &agent(&saved, "main")["queue"];
    host.main(json!({"op":"hold","item_id":items[0]["id"]}));
    let held = host.read("snapshot");
    host.main(
        json!({"op":"edit","item_id":agent(&held,"main")["queue"][0]["id"],"text":"test status"}),
    );
    host.main(json!({"op":"delete","item_id":items[1]["id"]}));
    host.accept(json!({"op":"send","mode":"queue","target":target,"text":"worker status only"}));
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn direct_follow_up_requires_new_evidence_and_one_parent_notice() {
    for after_saved in [false, true] {
        let lab = Lab::new();
        let mut host = lab.connected();
        let busy = prepare(&lab, &mut host);
        let target = &agent(&busy, "leaf")["target"];
        if after_saved {
            lab.mark("hold-leaf-after-done");
            lab.mark("finish-leaf");
            host.until(|_| lab.events().iter().any(|e| e["event"] == "leaf-held"));
        }
        queue_edits(&mut host, target);
        lab.mark("finish-wait");
        host.idle();
        assert_eq!(lab.inputs(), ["wait", "investigate", "test status"]);
        if after_saved {
            fs::remove_file(lab.controls.join("hold-leaf-after-done")).unwrap();
            lab.mark("settle-leaf");
        } else {
            lab.mark("finish-leaf");
        }
        let done = host.until(|s| {
            agent(s, "leaf")["state"] == "completed"
                && agent(s, "main")["state"] == "idle"
                && lab.events().iter().any(|e| e["event"] == "delivery")
        });
        let evidence = done["evidence"].as_array().unwrap();
        assert_eq!(evidence.len(), 2);
        assert_ne!(evidence[0]["id"], evidence[1]["id"]);
        assert_ne!(
            evidence[0]["target"]["execution_id"],
            evidence[1]["target"]["execution_id"]
        );
        assert_eq!(
            agent(&done, "leaf")["target"]["session_id"],
            target["session_id"]
        );
        assert_eq!(done["questions"], json!([]));
        assert!(agent(&done, "leaf")["reason"].is_null());
        host.quit();
        lab.no_children();
        let inputs = lab.inputs();
        assert_eq!(inputs.len(), 5);
        assert_eq!(inputs[3], "worker status only");
        assert!(inputs[4].contains(evidence[1]["id"].as_str().unwrap()));
        assert!(!inputs[4].contains(evidence[0]["id"].as_str().unwrap()));
        let events = lab.events();
        assert_eq!(
            events
                .iter()
                .filter(|e| e["event"] == "completion-deferred")
                .count(),
            usize::from(!after_saved)
        );
        assert_eq!(
            events
                .iter()
                .filter(|e| e["event"] == "delivery")
                .map(|e| &e["data"])
                .collect::<Vec<_>>(),
            [true]
        );
    }
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn withdrawing_the_last_input_leaves_a_passive_notice_across_restart() {
    let lab = Lab::new();
    let mut host = lab.connected();
    let busy = prepare(&lab, &mut host);
    let target = &agent(&busy, "leaf")["target"];
    host.accept(json!({"op":"send","mode":"queue","target":target,"text":"draft"}));
    let queued = host.read("snapshot");
    let draft = &agent(&queued, "leaf")["queue"][0]["id"];
    host.accept(json!({"op":"hold","target":target,"item_id":draft}));
    lab.mark("finish-wait");
    host.idle();
    lab.mark("finish-leaf");
    let waiting = host.until(|s| {
        agent(s, "leaf")["target"]["turn_id"].is_null()
            && lab
                .events()
                .iter()
                .any(|e| e["event"] == "completion-deferred")
    });
    let leaf = agent(&waiting, "leaf");
    let held = &leaf["queue"][0]["id"];
    host.accept(json!({"op":"delete","target":leaf["target"],"item_id":held}));
    let check_pending = |s: &Value| {
        let leaf = agent(s, "leaf");
        assert_eq!(leaf["state"], "idle");
        assert_eq!(
            leaf["reason"],
            "Evidence recorded. Completion is still pending."
        );
        assert_eq!(s["evidence"].as_array().unwrap().len(), 1);
        assert_eq!(lab.inputs(), ["wait", "investigate"]);
    };
    check_pending(&host.read("snapshot"));
    host.quit();
    lab.no_children();
    let mut next = lab.launch();
    let reopened = next.read("hello");
    check_pending(&reopened);
    let reopened_target = &agent(&reopened, "leaf")["target"];
    assert_ne!(reopened_target["owner_id"], target["owner_id"]);
    next.accept(
        json!({"op":"send","mode":"queue","target":reopened_target,"text":"worker status only"}),
    );
    next.until(|s| {
        agent(s, "leaf")["state"] == "completed"
            && agent(s, "main")["state"] == "idle"
            && lab.events().iter().any(|e| e["event"] == "delivery")
    });
    next.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
    assert_eq!(lab.inputs()[2], "worker status only");
}
