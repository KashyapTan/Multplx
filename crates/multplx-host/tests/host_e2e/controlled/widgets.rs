//! Use the same pinned peer and private pipes as the native UI fixtures.
//! The test acts as the trusted preview client. It never executes widget code.
use super::*;

fn widget(host: &mut Host, request: Value) -> Value {
    extensions::read(host, json!({"kind":"widgets","request":request}))
}

fn value(host: &mut Host, request: Value) -> Value {
    let reply = widget(host, request);
    assert_eq!(reply["ok"], true, "{}", reply["error"]);
    reply["value"].clone()
}

fn catalog(host: &mut Host) -> Value {
    let items = value(host, json!({"action":"catalog"}));
    assert_eq!(items["revision"], host.read("snapshot")["widget_revision"]);
    assert_eq!(items["items"][0]["id"], "orbit-counter");
    items["items"][0].clone()
}

fn mount(host: &mut Host, item: &Value, preview: bool) -> Value {
    let frame = value(
        host,
        json!({"action":"mount","preview":preview,"surface":"widget",
        "id":item["id"],"revision":item["revision"]}),
    );
    if !preview {
        value(host, json!({"action":"live_ready","token":frame["token"]}));
    }
    frame
}

fn read_document(token: &Value) -> Value {
    json!({"action":"call","method":"storage.read","token":token,"args_json":"{}"})
}

#[test]
#[ignore = "run host_e2e.sh to compile and pin the controlled peer"]
fn widgets_publish_through_the_composer_and_reopen_after_a_clean_shutdown() {
    let lab = Lab::new();
    let mut host = lab.connected();
    assert_eq!(host.read("snapshot")["widget_revision"], 0);
    host.queue("Create an orbit counter.");
    let snapshot = host.idle();
    assert!(snapshot["widget_revision"].as_u64().unwrap() > 0);
    assert!(!snapshot.to_string().contains("const step = 1"));
    let item = catalog(&mut host);
    assert_eq!(item["state"], "staging");
    let preview = mount(&mut host, &item, true);
    let before = host.read("snapshot");
    let release = value(
        &mut host,
        json!({"action":"preview_result","token":preview["token"],"ok":true}),
    );
    // The registry write has its own revision. It still wakes the existing
    // native event reader even though the conversation cursor hasn't advanced.
    let line = host.rx.recv_timeout(LIMIT).unwrap();
    let event: Value = serde_json::from_str(&line).unwrap();
    assert_eq!(event["type"], "event");
    assert_eq!(event["kind"], "changed");
    assert_eq!(event["owner_id"], before["owner_id"]);
    assert_eq!(event["cursor"], before["cursor"]);
    let visible = mount(&mut host, &release, false);
    let token = &visible["token"];
    let write = json!({"expected_revision":0,"value":{"orbit_count":8,"orbitCount":3}});
    let saved = value(
        &mut host,
        json!({"action":"call","method":"storage.write",
        "token":token,"args_json":write.to_string()}),
    );
    let document: Value = serde_json::from_str(saved["result_json"].as_str().unwrap()).unwrap();
    assert_eq!(document["value"], write["value"]);

    // A new main turn invalidates chat settings submitted with the prior
    // target. Hiding one surface must still release that mount immediately.
    let hidden = mount(&mut host, &release, false);
    let prior = host.read("snapshot");
    host.queue("wait");
    let next = host.busy();
    assert_ne!(main_target(&prior), main_target(&next));
    let stale = host.reject(json!({"op":"settings","target":main_target(&prior),
        "action":{"kind":"widgets","request":{"action":"unmount","token":hidden["token"]}}}));
    assert_eq!(stale["code"], "stale_target");
    let discard = json!({"op":"release_widget_mount","token":hidden["token"]});
    for _ in 0..2 {
        let reply = host.ask(discard.clone());
        assert_eq!(reply["type"], "settings");
        assert_eq!(reply["value"], Value::Null);
    }
    assert_eq!(
        widget(&mut host, read_document(&hidden["token"]))["ok"],
        false
    );
    assert_eq!(value(&mut host, read_document(token)), saved);
    lab.mark("finish-wait");
    host.idle();

    host.queue("Break the orbit counter.");
    host.idle();
    let broken = catalog(&mut host);
    let preview = mount(&mut host, &broken, true);
    let failed = value(
        &mut host,
        json!({"action":"preview_result","token":preview["token"],"ok":false}),
    );
    assert_eq!(failed["active"], release["active"]);
    assert_eq!(value(&mut host, read_document(token)), saved);

    host.queue("Update the orbit counter.");
    host.idle();
    let staged = catalog(&mut host);
    let preview = mount(&mut host, &staged, true);
    assert_eq!(value(&mut host, read_document(&preview["token"])), saved);
    let updated = value(
        &mut host,
        json!({"action":"preview_result","token":preview["token"],"ok":true}),
    );
    assert_eq!(widget(&mut host, read_document(token))["ok"], false);
    let mounted = mount(&mut host, &updated, false);
    assert!(mounted["html"].as_str().unwrap().contains("const step = 2"));
    let latest = host.read("snapshot");
    host.quit();
    lab.no_children();

    let mut resumed = lab.launch();
    let hello = resumed.read("hello");
    assert_ne!(hello["owner_id"], latest["owner_id"]);
    assert_eq!(hello["widget_revision"], latest["widget_revision"]);
    assert_eq!(
        widget(&mut resumed, read_document(&mounted["token"]))["ok"],
        false
    );
    let retained = catalog(&mut resumed);
    assert_eq!(retained, updated);
    let reopened = mount(&mut resumed, &retained, false);
    assert_eq!(
        value(&mut resumed, read_document(&reopened["token"])),
        saved
    );
    resumed.quit();
    lab.no_children();
}
