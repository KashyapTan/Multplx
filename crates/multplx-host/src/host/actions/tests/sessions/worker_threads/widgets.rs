//! Synthetic provider turns through the actual composer, coordinator,
//! application envelope, widget registry and tool receipt paths.
use super::*;

fn request_args(operation: &str, arguments: Value) -> Value {
    let action = match operation {
        "widget_stage" | "widget_edit" | "widget_chunk" | "widget_approve" | "widget_call" => {
            "invoke"
        }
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

const GUIDE_ID: &str = "widget-id";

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
        json!({"id":GUIDE_ID}),
    )
    .unwrap()
}

#[test]
fn guide_example_stages_once_and_exact_edits_are_atomic() {
    let (_tmp, mut host, main) =
        fixture_with_message("Build a custom interface I can keep on Home");
    let guide = widget(&mut host, &main, "guide", "widget_guide", json!({})).unwrap();
    let instructions = guide["guide"].as_str().unwrap();
    // The same document must fit the bounded skill reader too.
    assert!(instructions.len() <= 8192);
    assert!(instructions.contains("multplx.initialize"));
    assert!(instructions.contains("multplx.storage.onChange"));
    assert!(instructions.contains("multplx.data.subscribe"));
    assert!(instructions.contains(r#""permissions":["workspace.summary"]"#));
    assert!(instructions.contains("{agents,active,projects,pending}"));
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
    assert_eq!(staged["id"], GUIDE_ID);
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
            json!({"id":GUIDE_ID})
        )
        .is_err()
    );
    let mut edit = json!({"id":GUIDE_ID,"version":1,"expected_revision":staged["revision"],"request_id":"edit","edits":[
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
            json!({"id":GUIDE_ID,"version":version}),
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
        &send("user", &worker, "Build an interactive view in the sidebar"),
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
    let mut query = json!({"id":GUIDE_ID,"version":1,"field":"source"});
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
    nested["manifest"]["permissions"] = json!(["agent.draft", "workspace.summary"]);
    assert_eq!(
        widget(&mut host, &child, "nested", "widget_stage", nested).unwrap()["state"],
        "staging"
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

// Simulate successful renderer callbacks through the real native protocol.
// Neither a native token nor a document is part of the authoring API.
fn native(host: &mut Host, body: Value) -> Value {
    let command = Command::Settings {
        target: current(host),
        action: crate::protocol::SettingsAction::Widgets {
            request: Box::new(serde_json::from_value(body).unwrap()),
            viewer: None,
        },
    };
    let Reply::Settings { value, .. } = apply(host, &request("native-widget", command)) else {
        panic!("expected widget settings")
    };
    assert_eq!(value["ok"], true, "{}", value["error"]);
    value["value"].clone()
}

fn activate(host: &mut Host, item: &Value) -> Value {
    assert_eq!(item["state"], "staging");
    let mount = |item: &Value, preview: bool| {
        json!({"action":"mount", "preview":preview,
        "id":item["id"],"revision":item["revision"],"surface":"widget"})
    };
    let preview = native(host, mount(item, true));
    let active = native(
        host,
        json!({"action":"preview_result","token":preview["token"],"ok":true}),
    );
    let live = native(host, mount(&active, false));
    native(host, json!({"action":"live_ready","token":live["token"]}));
    live["token"].clone()
}

#[test]
fn sessions_share_widget_source_only_and_side_chat_stays_read_only() {
    let (_tmp, mut host, main) = fixture_with_message("A private prompt");
    let mut code = example();
    code["manifest"]["permissions"] = json!(["workspace.summary"]);
    code["source"] = json!("const label = 'Example'");
    let initial = widget(&mut host, &main, "create", "widget_stage", code.clone()).unwrap();
    let token = activate(&mut host, &initial);
    native(
        &mut host,
        json!({"action":"call","method":"storage.write","token":token,
        "args_json":json!({"expected_revision":0,"value":"Saved document"}).to_string()}),
    );
    // The next session must be able to inspect the old code and replace
    // its retired source through the normal authoring tools.
    host.widgets
        .author(&host.home)
        .unwrap()
        .0
        .retire_source_fixture(GUIDE_ID, "legacy.metrics");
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
    let catalog = widget(&mut host, &other, "list", "widget_list", json!({})).unwrap();
    assert_eq!(catalog["items"][0]["id"], GUIDE_ID);
    let live = status(&mut host, &other);
    assert_eq!(live["active"]["version"], 1);
    assert_eq!(
        live["active"]["manifest"]["permissions"],
        json!(["legacy.metrics", "storage"])
    );
    assert_eq!(live["provisional"], false);
    assert!(live.get("shared").is_none());
    let source = widget(
        &mut host,
        &other,
        "read",
        "widget_read",
        json!({"id":GUIDE_ID,"version":1,"field":"source"}),
    )
    .unwrap();
    assert_eq!(source["text"], code["source"]);
    let exposed = json!([catalog, live, source]).to_string();
    assert!(!exposed.contains("Saved document") && !exposed.contains("A private prompt"));
    assert!(!exposed.contains(token.as_str().unwrap()));
    assert!(
        widget(
            &mut host,
            &other,
            "document",
            "widget_read",
            json!({"id":GUIDE_ID,"version":1,"field":"storage"})
        )
        .is_err()
    );
    assert!(
        widget(
            &mut host,
            &other,
            "call",
            "widget_call",
            json!({"method":"storage.read","token":token})
        )
        .is_err()
    );

    // A reused ID belongs to this session's own request namespace.
    assert!(widget(&mut host, &other, "duplicate", "widget_stage", code.clone()).is_err());
    code["expected_revision"] = live["revision"].clone();
    code["source"] = json!("const label = 'Total'");
    code["html"] = json!("<p>Total</p>");
    let updated = widget(&mut host, &other, "replace", "widget_stage", code).unwrap();
    let next = activate(&mut host, &updated);
    let repaired = status(&mut host, &main);
    assert_eq!(repaired["active"]["version"], 2);
    assert_eq!(
        repaired["active"]["manifest"]["permissions"],
        json!(["workspace.summary", "storage"])
    );
    let saved = native(
        &mut host,
        json!({"action":"call","method":"storage.read","token":next,"args_json":"{}"}),
    );
    let document: Value = serde_json::from_str(saved["result_json"].as_str().unwrap()).unwrap();
    assert_eq!(document["value"], "Saved document");

    let (_dir, mut unrelated, root) = fixture();
    let external = widget(&mut unrelated, &root, "list", "widget_list", json!({})).unwrap();
    assert_eq!(external["items"], json!([]));
    assert!(
        widget(
            &mut unrelated,
            &root,
            "read",
            "widget_read",
            json!({"id":GUIDE_ID,"version":1})
        )
        .is_err()
    );
}

#[test]
fn assignment_roles_can_stage_workspace_widgets_without_broadening_their_scope() {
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
        assert_eq!(items["items"][0]["id"], GUIDE_ID);
    }
}

#[test]
fn editing_from_a_second_project_does_not_switch_the_git_source() {
    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "first");
    let other = reports::project(&tmp, &mut host, "second");
    let begin = |host: &mut Host, id: &str, project: &str| {
        apply(host, &thread(id, &main, Some(project)));
        let target = host.store.state().chats[&format!("thread-{id}")]
            .agent
            .target
            .clone();
        apply(
            host,
            &send(
                &format!("send-{id}"),
                &target,
                "Update the Git summary widget",
            ),
        );
        start(host, target)
    };
    let author = begin(&mut host, "author", &project);
    let mut args = example();
    args["manifest"]["permissions"] = json!(["git.changes"]);
    args["html"] = json!("<p>Changes</p>");
    let staged = widget(&mut host, &author, "create", "widget_stage", args).unwrap();
    activate(&mut host, &staged);
    settle(&mut host, &author);

    let editor = begin(&mut host, "editor", &other);
    let current = status(&mut host, &editor);
    assert!(current.get("project_id").is_none());
    let read = widget(
        &mut host,
        &editor,
        "html",
        "widget_read",
        json!({"id":GUIDE_ID,"version":1}),
    )
    .unwrap();
    assert_eq!(read["text"], "<p>Changes</p>");
    let mut change = json!({"id":GUIDE_ID,"version":1,"expected_revision":current["revision"],
        "request_id":"rename","edits":[{"field":"html","old":"Changes","new":"Files"}],"project_id":other});
    assert!(widget(&mut host, &editor, "forged", "widget_edit", change.clone()).is_err());
    change.as_object_mut().unwrap().remove("project_id");
    let revised = widget(&mut host, &editor, "edit", "widget_edit", change).unwrap();
    assert!(revised.get("project_id").is_none());
    activate(&mut host, &revised);
    let item = host
        .widgets
        .author(&host.home)
        .unwrap()
        .0
        .status(GUIDE_ID)
        .unwrap();
    assert_eq!(item["project_id"], project);
    assert_eq!(item["active"]["version"], 2);
    let view = call(&mut host, &editor, "inspect", "mx_inspect", json!({}));
    assert_eq!(view["projects"].as_array().unwrap().len(), 1);
    assert_eq!(view["projects"][0]["id"], other);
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
    let style = json!({"id":GUIDE_ID,"request_id":"style","version":first["candidate"]["version"],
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
        let args = json!({"id":GUIDE_ID,"version":version,"field":field});
        widget(host, &actor, "read", "widget_read", args).unwrap()["text"].clone()
    };
    let source = read(&mut host, version, "source");
    assert_eq!(source, "const title: string = 'Morning'");
    assert_eq!(
        read(&mut host, version, "html"),
        "<p class='title'>Morning</p>"
    );

    let mut edit = json!({"id":GUIDE_ID,"version":first["candidate"]["version"],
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
    let mut edit = json!({"id":GUIDE_ID,"request_id":"empty","expected_revision":item["revision"],
        "version":version,"edits":[]});
    assert!(widget(&mut host, &main, "empty", "widget_edit", edit.clone()).is_err());
    edit["request_id"] = json!("grow");
    edit["edits"] = json!([
        {"field":"html","old":"Before","new":"After"},
        {"field":"source","old":"!","new":"!!"}]);
    assert!(widget(&mut host, &main, "grow", "widget_edit", edit).is_err());
    assert_eq!(status(&mut host, &main)["revision"], item["revision"]);
    let query = json!({"id":GUIDE_ID,"version":version});
    let original = widget(&mut host, &main, "html", "widget_read", query).unwrap();
    assert_eq!(original["text"], "<p>Before</p>");
    let tail = json!({"id":GUIDE_ID,"version":version,"field":"source","offset":192*1024-1});
    assert_eq!(
        widget(&mut host, &main, "tail", "widget_read", tail).unwrap()["text"],
        "!"
    );
}

#[test]
fn private_source_authors_can_declare_fields_but_never_invoke_or_supply_a_grant() {
    let (_tmp, mut host, main) = fixture_with_message("Build a private metric widget");
    let mut args = example();
    args["manifest"]["permissions"] = json!(["storage", "private.metrics"]);
    args["manifest"]["privateSources"] = json!([{"name":"private.metrics","fields":["count"]}]);
    for (field, value) in [
        ("url", json!("https://example.org/")),
        ("alias", json!("work")),
        ("credential_revision", json!("revision")),
    ] {
        let mut forged = args.clone();
        forged["manifest"]["privateSources"][0][field] = value;
        assert!(widget(&mut host, &main, "forged", "widget_stage", forged).is_err());
    }
    let staged = widget(&mut host, &main, "stage", "widget_stage", args.clone()).unwrap();
    assert_eq!(
        staged["candidate"]["manifest"]["privateSources"],
        args["manifest"]["privateSources"]
    );
    assert!(staged["candidate"].get("release_digest").is_none());
    for operation in [
        "widget_private_read",
        "widget_private_poll",
        "widget_resolve",
    ] {
        for action in ["inspect", "invoke"] {
            let input = json!({"action":action,"operation":operation,"arguments":{"name":"private.metrics"}});
            let result = host.call(
                &main,
                "attempt",
                "mx_application",
                json!({"request":input.to_string()}),
            );
            assert!(result.is_err());
        }
    }
}
