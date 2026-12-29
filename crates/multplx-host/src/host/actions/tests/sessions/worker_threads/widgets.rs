//! Synthetic provider turns through the actual composer, coordinator,
//! application envelope, widget registry and tool receipt paths.
use super::*;

fn request_args(operation: &str, arguments: Value) -> Value {
    let action = match operation {
        "widget_stage" | "widget_edit" | "widget_chunk" | "widget_approve" => "invoke",
        _ => "inspect",
    };
    let input = json!({"action":action,"operation":operation,"arguments":arguments});
    json!({"request":input.to_string()})
}

fn widget(
    host: &mut Host,
    actor: &Target,
    call: &str,
    op: &str,
    arguments: Value,
) -> Result<Value, String> {
    host.call(actor, call, "mx_application", request_args(op, arguments))
        .map(|v| v.expect("synchronous"))
        .map_err(|e| e.1)
}

fn example() -> Value {
    include_str!(concat!(
        env!("CARGO_MANIFEST_DIR"),
        "/../../macos/Runtime/.agents/skills/multplx-extension/SKILL.md"
    ))
    .split('`')
    .filter_map(|s| serde_json::from_str::<Value>(s).ok())
    .find(|v| v["operation"] == "widget_stage")
    .unwrap()["arguments"]
        .clone()
}

fn status(host: &mut Host, actor: &Target) -> Value {
    widget(
        host,
        actor,
        "status",
        "widget_status",
        json!({"id":"tally"}),
    )
    .unwrap()
}

#[test]
fn guide_example_stages_once_and_exact_edits_are_atomic() {
    let (_tmp, mut host, main) = fixture_with_message("Build a counter I can keep on Home");
    let guide = widget(&mut host, &main, "guide", "widget_guide", json!({})).unwrap();
    assert!(
        guide["guide"]
            .as_str()
            .unwrap()
            .contains("multplx.initialize")
    );
    assert!(
        widget(
            &mut host,
            &main,
            "forged",
            "widget_guide",
            json!({"actor":"other"})
        )
        .is_err()
    );
    let staged = replay(
        &mut host,
        &main,
        "create",
        "mx_application",
        request_args("widget_stage", example()),
    );
    assert_eq!(staged["state"], "staging");
    assert_eq!(staged["candidate"]["version"], 1);
    assert_eq!(
        widget(&mut host, &main, "retry", "widget_stage", example()).unwrap(),
        staged
    );
    let mut changed = example();
    changed["html"] = json!("different");
    assert!(widget(&mut host, &main, "reuse", "widget_stage", changed.clone()).is_err());
    changed["request_id"] = json!("new");
    assert!(widget(&mut host, &main, "create", "widget_stage", changed.clone()).is_err());
    assert!(widget(&mut host, &main, "stale", "widget_stage", changed).is_err());
    for invalid in [
        "actor",
        "request_digest",
        "shared",
        "grants",
        "project_id",
        "enabled",
    ] {
        let mut args = example();
        args["request_id"] = json!("bad");
        args["manifest"]["id"] = json!("bad");
        args[invalid] = json!(true);
        assert!(widget(&mut host, &main, "forged", "widget_stage", args).is_err());
    }
    assert!(
        widget(
            &mut host,
            &main,
            "approve",
            "widget_approve",
            json!({"id":"tally"})
        )
        .is_err()
    );
    let mut edit = json!({"id":"tally","version":1,"expected_revision":staged["revision"],"request_id":"edit","edits":[
        {"field":"html","old":"padding:1em","new":"padding:1.2em"},
        {"field":"html","old":"missing","new":"bad"}
    ]});
    assert!(widget(&mut host, &main, "bad", "widget_edit", edit.clone()).is_err());
    assert_eq!(status(&mut host, &main)["revision"], staged["revision"]);
    edit["edits"].as_array_mut().unwrap().pop();
    let next = replay(
        &mut host,
        &main,
        "edit",
        "mx_application",
        request_args("widget_edit", edit.clone()),
    );
    assert_eq!(next["candidate"]["version"], 2);
    assert_eq!(
        widget(&mut host, &main, "again", "widget_edit", edit.clone()).unwrap(),
        next
    );
    edit["request_id"] = json!("stale");
    assert!(widget(&mut host, &main, "late", "widget_edit", edit).is_err());
    for (version, padding) in [(1, "1em"), (2, "1.2em")] {
        let page = widget(
            &mut host,
            &main,
            "read",
            "widget_read",
            json!({"id":"tally","version":version}),
        )
        .unwrap();
        assert!(
            page["text"]
                .as_str()
                .unwrap()
                .contains(&format!("padding:{padding}"))
        );
        assert!(page.get("grants").is_none() && page.get("storage").is_none());
    }
}

#[test]
fn direct_thread_chunk_isolation_utf8_reads_and_nested_author() {
    let (_tmp, mut host, main) = fixture();
    // New workspaces allow ordinary worker preferences. Explicitly opt out
    // through the native route before exercising either authoring role.
    let opt_out = crate::application::Request::Set {
        revision: host.store.state().application.revision,
        values: [(crate::application::WORKERS.to_owned(), json!(false))].into(),
    };
    apply(
        &mut host,
        &request(
            "opt-out",
            Command::Settings {
                target: main.clone(),
                action: crate::protocol::SettingsAction::Application {
                    request: Box::new(opt_out),
                },
            },
        ),
    );
    apply(&mut host, &thread("mine", &main, None));
    let worker = host.snapshot().agents.remove(1).target;
    apply(
        &mut host,
        &send("user", &worker, "Build an interactive scoreboard"),
    );
    let worker = start(&mut host, worker);
    let first = "a".repeat(16383);
    let second = "🏀".repeat(5000);
    let mut chunks = vec![];
    for part in [&first, &second] {
        let result = widget(
            &mut host,
            &worker,
            "piece",
            "widget_chunk",
            json!({"text":part}),
        )
        .unwrap();
        chunks.push(result["chunk"].clone());
    }
    let mut args = example();
    args["source"] = json!({"chunks":chunks});
    let stolen = widget(&mut host, &main, "steal", "widget_stage", args.clone());
    assert!(stolen.is_err());
    let staged = widget(&mut host, &worker, "direct", "widget_stage", args.clone()).unwrap();
    assert_eq!(staged["state"], "staging");
    let child = delegate(&mut host, &worker);
    let child = start(&mut host, child);
    let mut query = json!({"id":"tally","version":1,"field":"source"});
    let mut source = String::new();
    loop {
        let page = widget(&mut host, &child, "page", "widget_read", query.clone()).unwrap();
        source.push_str(page["text"].as_str().unwrap());
        let Some(offset) = page["next_offset"].as_u64() else {
            break;
        };
        assert_eq!(source.len() as u64, offset);
        query["offset"] = json!(offset);
    }
    assert_eq!(source, first + &second);
    query["offset"] = json!(16384);
    assert!(widget(&mut host, &child, "split", "widget_read", query).is_err());
    let mut nested = example();
    nested["manifest"]["id"] = json!("lineup");
    nested["manifest"]["permissions"] = json!(["storage", "nba.liveScores"]);
    assert_eq!(
        widget(&mut host, &child, "nested", "widget_stage", nested).unwrap()["state"],
        "pending"
    );
    assert!(
        host.call(
            &child,
            "settings",
            "mx_application",
            json!({"request":"{\"action\":\"read\"}"})
        )
        .is_err()
    );
    assert!(
        widget(
            &mut host,
            &child,
            "oversize",
            "widget_chunk",
            json!({"text":"A".repeat(32768)})
        )
        .is_err()
    );
}

#[test]
fn private_widget_stays_in_its_session_and_side_chat_stays_read_only() {
    let (_tmp, mut host, main) = fixture();
    widget(&mut host, &main, "create", "widget_stage", example()).unwrap();
    apply(
        &mut host,
        &request(
            "side",
            Command::StartSideChat {
                target: main.clone(),
                text: "What changed?".into(),
            },
        ),
    );
    let side = host.snapshot().side_chats.remove(0).target;
    let side = start(&mut host, side);
    assert!(widget(&mut host, &side, "read", "widget_guide", json!({})).is_err());
    assert!(widget(&mut host, &side, "write", "widget_stage", example()).is_err());
    settle(&mut host, &side);
    apply(&mut host, &create("separate", &main));
    let other = current(&host);
    apply(&mut host, &send("new", &other, "Show my widgets"));
    let other = start(&mut host, other);
    assert_eq!(
        widget(&mut host, &other, "list", "widget_list", json!({})).unwrap()["items"],
        json!([])
    );
    assert!(
        widget(
            &mut host,
            &other,
            "read",
            "widget_read",
            json!({"id":"tally","version":1})
        )
        .is_err()
    );
    assert!(
        widget(
            &mut host,
            &other,
            "status",
            "widget_status",
            json!({"id":"tally"})
        )
        .is_err()
    );
    let mut args = example();
    args["expected_revision"] = status(&mut host, &main)["revision"].clone();
    assert!(widget(&mut host, &other, "replace", "widget_stage", args).is_err());
    assert_eq!(status(&mut host, &main)["id"], "tally");
}

#[test]
fn assignment_roles_can_stage_without_settings_or_cross_project_access() {
    for role in ["reviewer", "coordinator", "sub-orchestrator", "implementer"] {
        let (tmp, mut host, main) = fixture();
        let mut item =
            json!({"id":"counter","name":"Counter","role":role,"text":"Build the counter widget"});
        if role == "implementer" {
            item["project_id"] = json!(reports::project(&tmp, &mut host, "repo"));
        }
        call(
            &mut host,
            &main,
            "delegate",
            "mx_delegate",
            json!({"items":[item]}),
        );
        let child = host.store.state().tree.children(&main).unwrap().remove(0);
        let child = start(&mut host, child);
        let stage = request_args("widget_stage", example());
        assert!(matches!(
            tools::sdk_submission(role, "mx_application", &stage),
            Some(tools::SdkSubmission::Standard)
        ));
        assert_eq!(
            replay(&mut host, &child, "create", "mx_application", stage.clone())["state"],
            "staging"
        );
        let mut stale = child.clone();
        stale.revision += 1;
        assert!(
            host.call(&stale, "create", "mx_application", stage)
                .is_err()
        );
        let items = widget(&mut host, &main, "list", "widget_list", json!({})).unwrap();
        assert_eq!(
            items["items"].as_array().unwrap().is_empty(),
            role == "implementer"
        );
    }
}

#[test]
fn live_list_pages_all_scoped_widgets_and_rejects_invalid_offsets() {
    let (_tmp, mut host, main) = fixture();
    let list = |host: &mut Host, args| widget(host, &main, "list", "widget_list", args);
    assert_eq!(list(&mut host, json!({})).unwrap()["items"], json!([]));
    let mut args = example();
    let mut ids = Vec::new();
    for i in 0..17 {
        let id = format!("counter-{i:02}");
        args["manifest"]["id"] = json!(id);
        args["request_id"] = json!(id);
        widget(&mut host, &main, &id, "widget_stage", args.clone()).unwrap();
        ids.push(id);
    }
    let first = list(&mut host, json!({})).unwrap();
    assert_eq!(first["next_offset"], 16);
    let last = list(&mut host, json!({"offset":first["next_offset"]})).unwrap();
    assert!(last.get("next_offset").is_none());
    let actual = [&first, &last]
        .into_iter()
        .flat_map(|page| page["items"].as_array().unwrap())
        .map(|row| row["id"].as_str().unwrap())
        .collect::<Vec<_>>();
    assert_eq!(actual, ids);
    assert!(list(&mut host, json!({"offset":18})).is_err());
}

#[test]
fn html_edit_preserves_source_for_a_combined_revision_after_reopen() {
    let (tmp, mut host, main) = fixture_with_message("Create a greeting for my Home screen");
    let mut args = example();
    args["html"] = json!("<p>Morning</p>");
    args["source"] = json!("const title: string = 'Morning'");
    let first = widget(&mut host, &main, "greeting", "widget_stage", args).unwrap();
    let style = json!({"id":"tally","request_id":"style","version":first["candidate"]["version"],
        "expected_revision":first["revision"],"edits":[{"field":"html","old":"<p>","new":"<p class='title'>"}]});
    let styled = widget(&mut host, &main, "style", "widget_edit", style).unwrap();
    settle(&mut host, &main);
    drop(host);

    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("reconnect", Command::Hello));
    let owner = current(&host);
    apply(
        &mut host,
        &send("follow", &owner, "Use Evening in the greeting"),
    );
    let actor = start(&mut host, owner);
    assert!(widget(&mut host, &main, "old", "widget_list", json!({})).is_err());
    let current = status(&mut host, &actor);
    assert_eq!(current["revision"], styled["revision"]);
    let version = &current["candidate"]["version"];
    let read = |host: &mut Host, version: &Value, field: &str| {
        let args = json!({"id":"tally","version":version,"field":field});
        widget(host, &actor, "read", "widget_read", args).unwrap()["text"].clone()
    };
    let source = read(&mut host, version, "source");
    assert_eq!(source, "const title: string = 'Morning'");
    assert_eq!(
        read(&mut host, version, "html"),
        "<p class='title'>Morning</p>"
    );

    let mut edit = json!({"id":"tally","version":first["candidate"]["version"],
        "expected_revision":current["revision"],"request_id":"obsolete","edits":[
        {"field":"source","old":"Morning","new":"Evening"},
        {"field":"html","old":"Morning","new":"Evening"}]});
    assert!(widget(&mut host, &actor, "stale", "widget_edit", edit.clone()).is_err());
    edit["version"] = version.clone();
    edit["request_id"] = json!("rename");
    let next = widget(&mut host, &actor, "rename", "widget_edit", edit).unwrap();
    let updated = &next["candidate"]["version"];
    assert_eq!(
        read(&mut host, updated, "source"),
        "const title: string = 'Evening'"
    );
    assert_eq!(
        read(&mut host, updated, "html"),
        "<p class='title'>Evening</p>"
    );
    assert_eq!(read(&mut host, version, "source"), source);
}

#[test]
fn oversized_edit_cannot_publish_half_a_change() {
    let (_tmp, mut host, main) = fixture();
    let chunk = |host: &mut Host, text: String| {
        widget(host, &main, "chunk", "widget_chunk", json!({"text":text})).unwrap()["chunk"].clone()
    };
    // Reuse one piece to reach the 192 KiB source limit in two uploads.
    let mut chunks = vec![chunk(&mut host, "x".repeat(24 * 1024)); 7];
    chunks.push(chunk(&mut host, "x".repeat(24 * 1024 - 1) + "!"));
    let mut args = example();
    args["html"] = json!("<p>Before</p>");
    args["source"] = json!({"chunks":chunks});
    let item = widget(&mut host, &main, "create", "widget_stage", args).unwrap();
    let version = &item["candidate"]["version"];
    let mut edit = json!({"id":"tally","request_id":"empty","expected_revision":item["revision"],
        "version":version,"edits":[]});
    assert!(widget(&mut host, &main, "empty", "widget_edit", edit.clone()).is_err());
    edit["request_id"] = json!("grow");
    edit["edits"] = json!([
        {"field":"html","old":"Before","new":"After"},
        {"field":"source","old":"!","new":"!!"}]);
    assert!(widget(&mut host, &main, "grow", "widget_edit", edit).is_err());
    assert_eq!(status(&mut host, &main)["revision"], item["revision"]);
    let query = json!({"id":"tally","version":version});
    let original = widget(&mut host, &main, "html", "widget_read", query).unwrap();
    assert_eq!(original["text"], "<p>Before</p>");
    let tail = json!({"id":"tally","version":version,"field":"source","offset":192*1024-1});
    assert_eq!(
        widget(&mut host, &main, "tail", "widget_read", tail).unwrap()["text"],
        "!"
    );
}
