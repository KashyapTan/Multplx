//! Exercise the host, subprocesses and role-scoped transports end to end.
//! Only the CLI endpoints, account data and network settings are synthetic.
use super::*;
use std::collections::BTreeSet;

const WORKERS: [(&str, &str, &str, &str); 3] = [
    ("alpha", "codex", "fixture", "medium"),
    ("beta", "claude", "claude-sonnet-4-6", "high"),
    ("gamma", "cursor", "test-model", "high"),
];

fn provider<'a>(s: &'a Value, name: &str) -> &'a Value {
    s["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == name)
        .unwrap()
}

fn setup(lab: &Lab) -> Host {
    lab.mark("network");
    lab.mark("enterprise");
    let mut host = lab.adopt();
    host.main(json!({"op":"connect","provider":"codex","auth_source":"cli","approve_codex_workspace":true}));
    let connected = host.until(|s| {
        assert_ne!(codex(s)["state"], "failed", "{}", codex(s));
        codex(s)["state"] == "connected"
    });
    assert!(codex(&connected)["usage"]["allowed"].is_null());
    assert_eq!(
        codex(&connected)["usage"]["details"]["remaining_percent"],
        68
    );
    host
}

fn requested(s: &Value) -> Value {
    let request = &s["model_requests"][0];
    assert_eq!(request["items"].as_array().unwrap().len(), 3);
    let choices = WORKERS.map(|(id, provider, model, effort)| {
        let option = request["options"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["provider"] == provider && row["model"] == model)
            .unwrap();
        let mut choice = json!({"task_id":id,"option_id":option["id"],"effort":effort});
        if provider == "cursor" {
            choice["options"] = json!({"thinking":"true"});
        }
        choice
    });
    json!({"op":"choose_models","target":request["target"],"request_id":request["id"],
        "revision":request["revision"],"cancel":false,"choices":choices})
}

fn ownership(s: &Value, id: &str, previous: &Value) {
    let a = agent(s, id);
    let before = agent(previous, id);
    for key in ["provider", "parent_id", "role", "requested_model"] {
        assert_eq!(a[key], before[key], "{id} {key}");
    }
    for key in ["conversation_id", "session_id", "task_id", "attempt_id"] {
        assert_eq!(a["target"][key], before["target"][key], "{id} {key}");
    }
}

fn replied(s: &Value, id: &str, text: &str) -> bool {
    let a = agent(s, id);
    // Wait for verified exit before checking assignment completion.
    a["state"] == "idle"
        && a["queue"] == json!([])
        && a["target"]["turn_id"].is_null()
        && a["messages"]
            .as_array()
            .unwrap()
            .iter()
            .any(|m| m["role"] == "assistant" && m["text"].as_str().unwrap().ends_with(text))
}

// Hold all three worker prompts open at once. A provider swap, a stale
// selection or a sequential scheduler cannot satisfy the turn assertions.
fn start_matrix(lab: &Lab, parent: &str) -> (Host, Value, Value) {
    let mut h = setup(lab);
    for (name, var) in [
        ("claude", "MULTPLX_TEST_CLAUDE_PEER"),
        ("cursor", "MULTPLX_TEST_CURSOR_PEER"),
    ] {
        h.main(json!({"op":"adopt_provider","provider":name,"path":std::env::var(var).unwrap()}));
        accounts::connect(&mut h, lab, name, "cli");
    }
    let s = h.read("snapshot");
    h.accept(accounts::consent(&s, true));
    let connected = h.read("snapshot");
    let accounts = WORKERS.map(|(_, p, _, _)| {
        let row = provider(&connected, p);
        assert_eq!(row["auth_source"], "cli");
        row["account"].as_str().unwrap()
    });
    assert_eq!(accounts.iter().collect::<BTreeSet<_>>().len(), 3);
    assert_eq!(provider(&connected, "cursor")["plan_approved"], true);
    h.accept(accounts::select(&connected, parent));
    assert!(lab.inputs().is_empty());
    h.queue("Choose models for three reviews.");
    if parent == "claude" {
        accounts::decide(&mut h, "main", "mx_delegate", true);
    }
    let pending = h.idle();
    assert_eq!(agent(&pending, "main")["provider"], parent);
    assert!(replied(&pending, "main", "Requested three reviews"));
    let choice = requested(&pending);
    let mut stale = choice.clone();
    stale["choices"][2]["options"]["thinking"] = json!("unsupported");
    h.reject(stale);
    assert_eq!(lab.inputs().len(), 1);
    let mut choice = choice;
    choice["id"] = json!("start-all");
    let receipt = h.accept(choice.clone());
    let active = h.until(|s| {
        WORKERS.iter().all(|(id, _, _, _)| {
            let a = agent(s, id);
            assert_ne!(a["state"], "failed", "{a}");
            a["state"] == "busy" && a["target"]["turn_id"].is_string()
        })
    });
    assert!(active["model_requests"].is_null());
    assert_eq!(h.accept(choice.clone()), receipt);
    choice["id"] = json!("second-start");
    h.reject(choice);
    (h, connected, active)
}

fn matrix(parent: &str) {
    let lab = Lab::new();
    let (mut h, connected, active) = start_matrix(&lab, parent);
    for (id, p, model, effort) in WORKERS {
        let a = agent(&active, id);
        assert_eq!(a["parent_id"], main_target(&active)["conversation_id"]);
        assert_eq!(a["role"], "researcher");
        assert_eq!(a["provider"], p);
        assert_eq!(a["actual_model"], model);
        assert_eq!(a["preferences"]["effort"], effort);
        assert_eq!(a["preferences"]["permission"], "read_only");
        h.accept(
            json!({"op":"send","target":a["target"],"mode":"queue","text":format!("recover {id}")}),
        );
        h.accept(json!({"op":"stop","target":a["target"]}));
    }
    let stopped = h.until(|s| {
        WORKERS.iter().all(|(id, _, _, _)| {
            let a = agent(s, id);
            a["target"]["turn_id"].is_null() && a["paused"] == true && a["state"] != "stopping"
        })
    });
    h.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 4);
    let mut h = lab.launch();
    let reopened = h.read("hello");
    ownership(&reopened, "main", &active);
    let failure = match parent {
        "codex" => Some(("beta", "claude-spend-denied")),
        "cursor" => Some(("alpha", "offline")),
        _ => None,
    };
    if let Some((_, marker)) = failure {
        lab.mark(marker);
    }
    for (id, p, _, _) in WORKERS {
        ownership(&reopened, id, &active);
        assert_eq!(agent(&reopened, id)["queue"], agent(&stopped, id)["queue"]);
        assert_eq!(
            provider(&reopened, p)["account"],
            provider(&connected, p)["account"]
        );
        h.accept(json!({"op":"resume","target":agent(&reopened,id)["target"]}));
    }
    if let Some((failed, marker)) = failure {
        // A provider spending denial or timeout must not contaminate its
        // siblings. Keep the exact unsubmitted input until explicit retry.
        let held = h.until(|s| {
            WORKERS.iter().all(|(id, _, _, _)| {
                if *id == failed {
                    let a = agent(s, id);
                    a["paused"] == true && a["state"] != "starting" && a["reason"].is_string()
                } else {
                    replied(s, id, &format!("recover {id}"))
                }
            })
        });
        let blocked = agent(&held, failed);
        let message = format!("recover {failed}");
        assert_eq!(blocked["queue"][0]["text"], message);
        assert!(!lab.inputs().contains(&message));
        fs::remove_file(lab.controls.join(marker)).unwrap();
        h.accept(json!({"op":"resume","target":blocked["target"]}));
    }
    let done = h.until(|s| {
        WORKERS
            .iter()
            .all(|(id, _, _, _)| replied(s, id, &format!("recover {id}")))
    });
    assert_eq!(done["agents"].as_array().unwrap().len(), 4);
    for (id, p, model, effort) in WORKERS {
        ownership(&done, id, &active);
        let session = &agent(&done, id)["target"]["session_id"];
        let events = lab.events();
        let trace = |event: &str| {
            events
                .iter()
                .filter(|row| row["session"] == *session && row["event"] == event)
                .map(|r| r["data"].clone())
                .collect::<Vec<_>>()
        };
        assert_eq!(
            trace("input"),
            [json!("wait"), json!(format!("recover {id}"))]
        );
        let selections = trace("selection");
        assert_eq!(selections.len(), 2);
        for selected in selections {
            assert_eq!(selected[0], model);
            assert_eq!(selected[1], effort);
            if p == "cursor" {
                assert_eq!(selected[2], "true");
            }
        }
    }
    // Idle after a provider reply does not imply delivery. Verify the
    // explicit user acceptance path and the parent's durable result feed.
    if parent == "codex" {
        for (id, _, _, _) in WORKERS {
            let worker = agent(&done, id);
            assert_eq!(worker["parent_delivered"], false);
            assert!(worker["retirement_blocker"].is_string());
            assert!(worker["completion_blocker"].is_null(), "{worker}");
            let complete =
                json!({"op":"complete","id":format!("review-{id}"),"target":worker["target"]});
            assert_eq!(h.accept(complete.clone()), h.accept(complete));
        }
        let accepted = h.read("snapshot");
        let events = h.ask(json!({"op":"read_events","target":main_target(&accepted),"scoped":false,"category":"result"}));
        for (id, _, _, _) in WORKERS {
            let worker = agent(&accepted, id);
            assert_eq!(worker["state"], "completed");
            assert_eq!(worker["parent_delivered"], true);
            let rows = events["page"]["events"]
                .as_array()
                .unwrap()
                .iter()
                .filter(|r| r["origin"]["task_id"] == id && r["kind"] == "result")
                .collect::<Vec<_>>();
            assert_eq!(rows.len(), 1);
            assert_eq!(rows[0]["status"], "delivered");
            assert_eq!(rows[0]["verified"], true);
            assert_eq!(
                rows[0]["parent_id"],
                main_target(&accepted)["conversation_id"]
            );
        }
    }
    h.queue("resume parent");
    let final_state = h.idle();
    ownership(&final_state, "main", &active);
    assert!(replied(&final_state, "main", "resume parent"));
    h.quit();
    lab.no_children();
    assert_eq!(lab.inputs().len(), 8);
    assert!(!lab.events().iter().any(|e| matches!(
        e["event"].as_str(),
        Some("login" | "account/login/start" | "account/logout")
    )));
}

#[test]
#[ignore = "run host_e2e.sh to pin all provider peers"]
fn codex_orchestrator() {
    matrix("codex")
}

#[test]
#[ignore = "run host_e2e.sh to pin all provider peers"]
fn claude_orchestrator() {
    matrix("claude")
}

#[test]
#[ignore = "run host_e2e.sh to pin all provider peers"]
fn cursor_orchestrator() {
    matrix("cursor")
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn timeout_before_submission_retries_the_saved_input_once() {
    let lab = Lab::new();
    lab.mark("offline");
    let mut h = setup(&lab);
    h.select_model();
    let initial = h.read("snapshot");
    let request = json!({"op":"send","id":"first","target":main_target(&initial),"mode":"queue","text":"queued offline"});
    let receipt = h.accept(request.clone());
    let failed = h.until(|s| agent(s, "main")["paused"] == true);
    let chat = agent(&failed, "main");
    assert!(
        chat["reason"].as_str().unwrap().contains("timed out"),
        "{chat}"
    );
    assert_eq!(chat["queue"][0]["text"], request["text"]);
    assert_eq!(chat["messages"], agent(&initial, "main")["messages"]);
    assert_eq!(h.accept(request.clone()), receipt);
    assert!(lab.inputs().is_empty());
    let before = lab.events();
    let diagnostics = extensions::read(
        &mut h,
        json!({"kind":"provider_diagnostics","provider":"codex"}),
    );
    let failure = &diagnostics["last_failure"];
    assert_eq!(failure["operation"], "execution");
    assert_eq!(failure["category"], "timeout");
    assert_eq!(failure["retryable"], true);
    assert_eq!(diagnostics["custom_certificate"], true);
    assert_eq!(diagnostics["proxy"], true);
    for private in [
        "fixture.pem",
        "proxy.invalid",
        "queued offline",
        "fixture-only",
    ] {
        assert!(!diagnostics.to_string().contains(private));
    }
    assert_eq!(lab.events(), before);
    lab.mark("restore");
    h.main(json!({"op":"resume","account":codex(&initial)["account"]}));
    let done = h.idle();
    assert!(replied(&done, "main", "queued offline"));
    assert_eq!(h.accept(request), receipt);
    assert_eq!(lab.inputs(), ["queued offline"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn first_message_finishes_while_installed_discovery_is_pending() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    h.select_model();
    let s = h.read("snapshot");
    lab.mark("hold-catalog");
    let scan = json!({"op":"refresh_usage","id":"catalog","v":VERSION,"target":main_target(&s),
        "provider":"codex","account":codex(&s)["account"],"discovery":true,"installed_only":true});
    writeln!(h.child.stdin.as_mut().unwrap(), "{scan}").unwrap();
    let start = Instant::now();
    while !lab.events().iter().any(|v| v["event"] == "catalog-held") {
        assert!(
            start.elapsed() < LIMIT,
            "catalog probe did not reach app/installed"
        );
        thread::sleep(STEP);
    }
    h.queue("hello while scanning");
    let done = h.idle();
    assert!(replied(&done, "main", "hello while scanning"));
    assert_eq!(lab.inputs(), ["hello while scanning"]);
    lab.mark("release-catalog");
    finish_discovery(&mut h);
    h.quit();
    lab.no_children();
}

fn finish_discovery(h: &mut Host) {
    let start = Instant::now();
    loop {
        let line =
            h.rx.recv_timeout(LIMIT.saturating_sub(start.elapsed()))
                .unwrap();
        let reply: Value = serde_json::from_str(&line).unwrap();
        if reply["type"] == "event" {
            continue;
        }
        assert_eq!(reply["id"], "catalog", "{reply}");
        assert_eq!(reply["type"], "receipt", "{reply}");
        break;
    }
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn full_directory_is_verified_with_a_large_update_after_the_last_reply() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let s = h.read("snapshot");
    lab.mark("directory-tail");
    for installed in [true, false] {
        h.main(
            json!({"op":"refresh_usage","provider":"codex","account":codex(&s)["account"],
            "discovery":true,"installed_only":installed}),
        );
    }
    assert!(
        lab.events()
            .iter()
            .any(|e| e["event"] == "directory-tail-written")
    );
    let mut page = extensions::read(&mut h, json!({"kind":"library_list"}));
    assert_eq!(page["native_full_catalog"]["codex"], true);
    assert_eq!(page["native_discovery"]["codex"], "available");
    let mut names = BTreeSet::new();
    let mut cursors = BTreeSet::new();
    loop {
        for item in page["items"].as_array().unwrap() {
            if let Some(name) = item["name"]
                .as_str()
                .filter(|s| s.starts_with("Directory "))
            {
                assert_eq!(item["native"]["provider"], "codex");
                assert_ne!(item["native"]["preview"], true);
                assert_eq!(item["native"]["installed"], false);
                assert!(names.insert(name.to_owned()));
            }
        }
        let Some(cursor) = page["native_cursor"].as_str() else {
            break;
        };
        assert!(cursors.insert(cursor.to_owned()));
        page = extensions::read(&mut h, json!({"kind":"native_page","cursor":cursor}));
    }
    assert!(!cursors.is_empty());
    assert_eq!(names.len(), 5120);
    assert!(lab.inputs().is_empty());
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn native_apps_are_discovered_then_assigned_only_to_their_owner() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    h.select_model();
    let s = h.read("snapshot");
    h.main(json!({"op":"refresh_usage","provider":"codex","account":codex(&s)["account"],"discovery":true}));
    let library = extensions::read(&mut h, json!({"kind":"library_list"}));
    let list = library["items"].as_array().unwrap();
    let row = |name: &str| {
        list.iter()
            .find(|r| r["name"] == name && r["native"]["provider"] == "codex")
            .unwrap_or_else(|| panic!("missing {name} in {library}"))
    };
    for name in ["docs", "lookup", "oncall", "handbook"] {
        assert_eq!(row(name)["native"]["installed"], true);
    }
    let choices = ["Slack", "Google Drive"].map(|name| {
        let item = row(name);
        for field in ["installed", "accessible", "enabled", "authenticated"] {
            assert_eq!(item["native"][field], true, "{item}");
        }
        json!({"id":item["id"],"revision":item["revision"],
            "providers":["codex"],"roles":["orchestrator"],"enabled":true})
    });
    let mut request = json!({"op":"settings","target":main_target(&s),"action":{"kind":"native_apply","choices":choices}});
    request["action"]["choices"][1]["providers"] = json!(["claude"]);
    h.reject(request.clone());
    request["action"]["choices"][1]["providers"] = json!(["codex"]);
    h.accept(request);
    assert!(lab.inputs().is_empty());
    h.quit();
    lab.mark("assigned-apps");
    let mut h = lab.launch();
    h.read("hello");
    let apps = [("Slack", "slack_search"), ("Google Drive", "drive_search")];
    let before = extensions::read(&mut h, json!({"kind":"mcp"}));
    for (name, _) in apps {
        let saved = server(&before, name);
        assert_eq!(saved["id"], row(name)["id"]);
        assert_eq!(saved["saved_only"], true);
        assert!(saved["last_used_at"].is_null());
    }
    h.queue("search assigned apps");
    let done = h.idle();
    assert!(replied(&done, "main", "two provider results"));
    // A cold host only has the saved rules. Exact connector IDs can
    // establish use without verifying current access or catalog contents.
    let cold = extensions::read(&mut h, json!({"kind":"mcp"}));
    for (name, _) in apps {
        let saved = server(&cold, name);
        assert_eq!(saved["id"], row(name)["id"]);
        assert_eq!(saved["origin"], "application");
        assert_eq!(saved["saved_only"], true);
        assert_eq!(saved["harnesses"][0]["status"], "unknown");
        assert!(saved["authenticated"].is_null());
        assert_eq!(saved["tools"], json!([]));
        assert!(
            saved["last_used_at"].as_u64().is_some_and(|ms| ms > 0),
            "{saved}"
        );
    }
    h.queue("$oncall details");
    let skill = h.idle();
    assert!(replied(&skill, "main", "$oncall details"));
    ownership(&skill, "main", &done);
    assert!(
        lab.events()
            .iter()
            .any(|e| e["event"] == "native-skill" && e["data"] == "oncall")
    );
    h.main(
        json!({"op":"refresh_usage","provider":"codex","account":codex(&skill)["account"],
        "discovery":true,"installed_only":true}),
    );
    let refreshed = extensions::read(&mut h, json!({"kind":"mcp"}));
    for (name, _) in apps {
        let current = server(&refreshed, name);
        assert_eq!(current["id"], row(name)["id"]);
        assert_eq!(current["saved_only"], false);
        assert_eq!(current["last_used_at"], server(&cold, name)["last_used_at"]);
    }
    h.queue("search assigned apps");
    let again = h.idle();
    ownership(&again, "main", &done);
    assert_eq!(
        agent(&again, "main")["messages"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|m| m["role"] == "assistant"
                && m["text"]
                    .as_str()
                    .unwrap()
                    .ends_with("two provider results"))
            .count(),
        2
    );
    for (name, tool) in apps {
        let used = integration(&mut h, name);
        assert_eq!(used["id"], row(name)["id"]);
        assert_eq!(used["origin"], "application");
        assert_usage(&used, tool);
        assert!(
            used["last_used_at"].as_u64().unwrap()
                > server(&cold, name)["last_used_at"].as_u64().unwrap()
        );
    }
    h.quit();
    lab.no_children();
    let log = lab.events();
    assert_eq!(
        log.iter().filter(|row| row["event"] == "app/list").count(),
        2
    );
    assert_eq!(
        log.iter()
            .filter(|e| e["event"] == "native-call")
            .map(|e| e["data"].clone())
            .collect::<Vec<_>>(),
        [
            json!("slack"),
            json!("drive"),
            json!("slack"),
            json!("drive")
        ]
    );
    assert_eq!(
        lab.inputs(),
        [
            "search assigned apps",
            "$oncall details",
            "search assigned apps"
        ]
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the Cursor peer"]
fn cursor_workspace_trust_applies_only_to_the_reviewed_launch() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "cursor");
    let s = accounts::verified(&mut h, &lab, "cursor");
    h.accept(accounts::select(&s, "cursor"));
    let s = h.read("snapshot");
    let review = extensions::read(
        &mut h,
        json!({"kind":"review_workspace","provider":"cursor","conversation_id":"main"}),
    );
    assert_eq!(review["scratch"], true);
    assert_eq!(review["account"], provider(&s, "cursor")["account"]);
    let path = PathBuf::from(review["path"].as_str().unwrap());
    assert!(path.starts_with(lab.path.join("Workspace/artifacts/scratch")));
    let mut grant = json!({"op":"settings","target":main_target(&s),"action":{
        "kind":"trust_workspace","provider":"cursor","conversation_id":"main","token":"0".repeat(64)}});
    h.reject(grant.clone());
    grant["action"]["token"] = review["token"].clone();
    lab.mark("trust-requested");
    h.accept(grant);
    h.main(json!({"op":"verify_account","provider":"cursor","account":review["account"]}));
    assert!(lab.inputs().is_empty());
    for message in ["first", "second"] {
        h.queue(message);
        assert!(replied(&h.idle(), "main", message));
    }
    h.quit();
    lab.no_children();
    let trusted = lab
        .events()
        .into_iter()
        .filter(|event| event["event"] == "trusted")
        .map(|event| event["data"].clone())
        .collect::<Vec<_>>();
    assert_eq!(trusted, [json!(path)]);
}

#[test]
#[ignore = "run host_e2e.sh to pin the Claude peer"]
fn claude_discovery_does_not_authorize_a_connector_or_invoke_an_unassigned_command() {
    let lab = Lab::new();
    lab.mark("enterprise");
    let mut h = accounts::adopt(&lab, "claude");
    let s = accounts::verified(&mut h, &lab, "claude");
    h.accept(accounts::select(&s, "claude"));
    for discovery in [true, false] {
        h.main(json!({"op":"refresh_usage","provider":"claude","account":provider(&s,"claude")["account"],"discovery":discovery}));
    }
    let ready = h.read("snapshot");
    let usage = &provider(&ready, "claude")["usage"];
    assert!(usage["primary"].is_null() && usage["secondary"].is_null());
    let details = &usage["details"];
    assert_eq!(details["extra_usage_enabled"], true);
    assert_eq!(details["spending_limit"], "100.00");
    assert_eq!(details["consumed"], "15.00");
    assert_eq!(details["remaining"], "85.00");
    assert_eq!(details["currency"], "USD");
    let library = extensions::read(&mut h, json!({"kind":"library_list"}));
    let item = |name: &str| {
        library["items"]
            .as_array()
            .unwrap()
            .iter()
            .find(|row| row["name"] == name && row["native"]["provider"] == "claude")
            .unwrap_or_else(|| panic!("missing {name} in {library}"))
    };
    assert_eq!(item("fixture-service")["kind"], "mcp");
    assert_eq!(item("PreToolUse")["kind"], "hook");
    assert_eq!(item("fixture-connector")["kind"], "connector");
    assert_eq!(item("example")["native"]["invocation"], "/example");
    assert!(lab.inputs().is_empty());
    // The CLI reports a native tool request even before assignment.
    // The adapter must deny it locally and keep the command literal.
    h.queue("/example check");
    let first = h.idle();
    assert!(replied(&first, "main", "/example check"));
    let decisions = || {
        lab.events()
            .into_iter()
            .filter(|e| e["event"] == "permission")
            .map(|e| e["data"].clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(decisions(), [json!("deny")]);
    let denied = integration(&mut h, "fixture-connector");
    assert_eq!(denied["id"], item("fixture-connector")["id"]);
    assert!(denied["last_used_at"].is_null());
    let choices = ["fixture-connector", "example"].map(|name| {
        let row = item(name);
        json!({"id":row["id"],"revision":row["revision"],"providers":["claude"],
               "roles":["orchestrator"],"enabled":true})
    });
    h.main(json!({"op":"settings","action":{"kind":"native_apply","choices":choices}}));
    h.queue("/example check");
    accounts::decide(&mut h, "main", "mcp__fixture-connector__lookup", true);
    let done = h.idle();
    ownership(&done, "main", &first);
    assert_eq!(decisions(), [json!("deny"), json!("allow")]);
    let used = integration(&mut h, "fixture-connector");
    assert_eq!(used["id"], denied["id"]);
    assert_usage(&used, "lookup");
    assert_eq!(lab.inputs(), ["/example check", "/example check"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the Cursor peer"]
fn cursor_ambiguous_store_is_preserved_before_any_provider_process_runs() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "cursor");
    let dir = lab
        .path
        .join("Workspace/artifacts/providers/cursor/cli-profile/.cursor");
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(&dir)
        .unwrap();
    // The pinned fixture treats any existing file as an ambiguous store.
    // No actual credential or valid login material belongs in this test.
    let path = dir.join("auth.json");
    let contents = r#"{"marker":"fixture-should-remain-private"}"#;
    fs::write(&path, contents).unwrap();
    h.main(json!({"op":"connect","provider":"cursor","auth_source":"cli"}));
    let blocked = h.until(|s| provider(s, "cursor")["state"] == "failed");
    assert!(
        provider(&blocked, "cursor")["reason"]
            .as_str()
            .unwrap()
            .contains("credential mode")
    );
    assert!(
        !blocked
            .to_string()
            .contains("fixture-should-remain-private")
    );
    assert_eq!(fs::read_to_string(&path).unwrap(), contents);
    assert!(lab.events().is_empty());
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin all provider peers"]
fn mid_turn_peer_loss_fences_only_the_uncertain_worker_even_after_restart() {
    let lab = Lab::new();
    let (mut h, _, active) = start_matrix(&lab, "cursor");
    let target = &agent(&active, "alpha")["target"];
    let queued = json!({"op":"send","mode":"queue","id":"saved-alpha","target":target,
        "text":"pending after loss"});
    let receipt = h.accept(queued.clone());
    let saved = agent(&h.read("snapshot"), "alpha")["queue"].clone();
    assert_eq!(saved[0]["text"], "pending after loss");
    lab.mark("drop-active");
    let lost = h.until(|s| agent(s, "alpha")["state"] == "uncertain");
    fs::remove_file(lab.controls.join("drop-active")).unwrap();
    assert!(lab.events().iter().any(|e| e["event"] == "peer-loss"
        && e["session"] == target["session_id"]
        && e["turn"] == target["turn_id"]));
    assert_eq!(agent(&lost, "alpha")["queue"], saved);
    for id in ["beta", "gamma"] {
        let sibling = agent(&lost, id);
        assert_eq!(sibling["state"], "busy");
        assert_eq!(
            sibling["target"]["turn_id"],
            agent(&active, id)["target"]["turn_id"]
        );
        h.accept(json!({"op":"send","target":sibling["target"],"mode":"queue","text":format!("finish {id}")}));
        h.accept(json!({"op":"stop","target":sibling["target"]}));
        let stopped = h.until(|s| {
            agent(s, id)["target"]["turn_id"].is_null() && agent(s, id)["paused"] == true
        });
        h.accept(json!({"op":"resume","target":agent(&stopped, id)["target"]}));
    }
    let done =
        h.until(|s| replied(s, "beta", "finish beta") && replied(s, "gamma", "finish gamma"));
    for id in ["beta", "gamma"] {
        ownership(&done, id, &active);
    }
    assert_eq!(agent(&done, "alpha")["state"], "uncertain");
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    let reopened = h.read("hello");
    ownership(&reopened, "alpha", &active);
    let alpha = agent(&reopened, "alpha");
    assert_eq!(alpha["state"], "uncertain");
    assert_eq!(h.accept(queued), receipt);
    h.reject(json!({"op":"resume","target":alpha["target"]}));
    assert_eq!(agent(&h.read("snapshot"), "alpha")["queue"], saved);
    h.quit();
    lab.no_children();
    let inputs = lab.inputs();
    assert_eq!(inputs.len(), 6);
    assert_eq!(inputs.iter().filter(|text| *text == "wait").count(), 3);
    assert!(!inputs.iter().any(|text| text == "pending after loss"));
    assert!(
        !lab.events()
            .iter()
            .any(|event| event["session"] == target["session_id"]
                && matches!(
                    event["event"].as_str(),
                    Some("terminal" | "turn/interrupt" | "thread/resume")
                ))
    );
}

fn authentication_failure(revoked: bool) {
    let lab = Lab::new();
    let mut h = setup(&lab);
    h.select_model();
    h.queue("initial request");
    let before = h.idle();
    let account = &codex(&before)["account"];
    let session = &main_target(&before)["session_id"];
    assert!(account.is_string() && session.is_string());
    let (marker, category, state, capability) = if revoked {
        (
            "auth-revoked",
            "invalid_auth",
            "verification_required",
            "Credentials",
        )
    } else {
        ("auth-outage", "outage", "connected", "Service")
    };
    let check_diagnostics = |h: &mut Host, operation: &str| {
        let report = extensions::read(h, json!({"kind":"provider_diagnostics","provider":"codex"}));
        let failure = &report["last_failure"];
        assert_eq!(failure["operation"], operation);
        assert_eq!(failure["category"], category);
        assert_eq!(failure["capability"], capability);
        assert_eq!(failure["retryable"], !revoked);
        assert!(
            failure["recommendation"]
                .as_str()
                .is_some_and(|s| !s.trim().is_empty())
        );
        let public = report.to_string();
        assert!(!public.contains("fixture-detail"));
        assert!(!public.contains("retain this exact request"));
    };
    lab.mark(marker);
    let request = json!({"op":"send","id":"held","target":main_target(&before),"mode":"queue","text":"retain this exact request"});
    let receipt = h.accept(request.clone());
    let blocked = h.until(|s| agent(s, "main")["paused"] == true);
    let chat = agent(&blocked, "main");
    let queue = &chat["queue"];
    assert_eq!(queue.as_array().unwrap().len(), 1);
    assert_eq!(queue[0]["text"], request["text"]);
    assert_eq!(chat["messages"], agent(&before, "main")["messages"]);
    assert_eq!(codex(&blocked)["state"], state);
    assert_eq!(codex(&blocked)["account"], *account);
    assert_eq!(main_target(&blocked)["session_id"], *session);
    assert_eq!(
        codex(&blocked)["execution_blocked"]
            .as_bool()
            .unwrap_or(false),
        revoked
    );
    let reason = chat["reason"].as_str().unwrap();
    if revoked {
        assert!(reason.contains("original account") && reason.contains("CLI login"));
        assert!(reason.contains("verify"));
        assert_eq!(codex(&blocked)["reason"], reason);
    } else {
        assert!(reason.contains("temporarily unavailable"));
        assert!(!reason.contains("login"));
    }
    assert_eq!(h.accept(request.clone()), receipt);
    assert!(!blocked.to_string().contains("fixture-detail"));
    check_diagnostics(&mut h, "execution");
    if revoked {
        assert!(codex(&blocked)["usage"].is_null());
        h.reject(json!({"op":"resume","target":main_target(&blocked),"account":account}));
    }
    let verify = json!({"op":"verify_account","provider":"codex","target":main_target(&blocked),"account":account});
    let declined = h.reject(verify.clone());
    assert_eq!(declined["code"], "invalid_state");
    assert!(
        declined["message"]
            .as_str()
            .is_some_and(|s| !s.trim().is_empty())
    );
    assert!(!declined.to_string().contains("fixture-detail"));
    check_diagnostics(&mut h, "verification");
    let still_blocked = h.read("snapshot");
    assert_eq!(codex(&still_blocked)["state"], state);
    assert_eq!(codex(&still_blocked)["account"], *account);
    assert_eq!(main_target(&still_blocked)["session_id"], *session);
    assert_eq!(agent(&still_blocked, "main")["paused"], true);
    assert_eq!(agent(&still_blocked, "main")["queue"], *queue);
    assert_eq!(lab.inputs(), ["initial request"]);
    assert!(!lab.events().iter().any(|e| e["event"] == "thread/resume"));
    fs::remove_file(lab.controls.join(marker)).unwrap();
    if revoked {
        // The original CLI account has renewed its sign-in externally.
        // A different account must never inherit the paused message.
        lab.mark("switch-org");
        h.reject(verify.clone());
        let wrong = h.read("snapshot");
        assert_ne!(agent(&wrong, "main")["reason"], reason);
        assert_ne!(codex(&wrong)["reason"], reason);
        assert_eq!(codex(&wrong)["account"], *account);
        assert_eq!(main_target(&wrong)["session_id"], *session);
        assert_eq!(agent(&wrong, "main")["queue"], *queue);
        assert_eq!(lab.inputs(), ["initial request"]);
        fs::remove_file(lab.controls.join("switch-org")).unwrap();
        h.accept(verify);
    }
    let restored = h.read("snapshot");
    assert_eq!(codex(&restored)["account"], *account);
    assert_eq!(codex(&restored)["state"], "connected");
    assert_eq!(agent(&restored, "main")["queue"], *queue);
    assert_eq!(lab.inputs(), ["initial request"]);
    let retry =
        json!({"op":"resume","id":"resume-held","target":main_target(&restored),"account":account});
    let retry_receipt = h.accept(retry.clone());
    let done = h.idle();
    assert_eq!(h.accept(request), receipt);
    assert_eq!(h.accept(retry), retry_receipt);
    assert!(replied(&done, "main", "retain this exact request"));
    assert_eq!(codex(&done)["account"], *account);
    assert_eq!(main_target(&done)["session_id"], *session);
    h.quit();
    lab.no_children();
    cli::no_auth_changes(&lab);
    assert_eq!(
        lab.inputs(),
        ["initial request", "retain this exact request"]
    );
    assert_eq!(
        lab.events()
            .iter()
            .filter(|e| e["event"] == "thread/resume")
            .count(),
        1
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn revoked_login_requires_original_account_verification_before_retry() {
    authentication_failure(true);
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn temporary_auth_outage_preserves_verified_identity_and_retries_once() {
    authentication_failure(false);
}

fn server<'a>(inventory: &'a Value, name: &str) -> &'a Value {
    let mut matches = inventory["servers"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|r| r["name"] == name);
    let row = matches.next().unwrap_or_else(|| panic!("missing {name}"));
    assert!(matches.next().is_none(), "duplicate {name}");
    row
}

fn integration(h: &mut Host, name: &str) -> Value {
    server(&extensions::read(h, json!({"kind":"mcp"})), name).clone()
}

fn assert_usage(row: &Value, tool: &str) {
    assert!(row["last_used_at"].as_u64().is_some_and(|t| t > 0), "{row}");
    assert!(row["tools"].as_array().unwrap().contains(&json!(tool)));
    assert_ne!(
        row["harnesses"][0]["status"], "connected",
        "turn already ended"
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the Codex peer"]
fn paged_discovery_isolates_slow_failed_and_malformed_sources() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    h.select_model();
    let s = h.read("snapshot");
    let count = 1025;
    fs::write(lab.controls.join("catalog-size"), count.to_string()).unwrap();
    lab.mark("hold-mcp-page");
    let scan = json!({"op":"refresh_usage","provider":"codex",
        "account":codex(&s)["account"],"discovery":true});
    let mut held = scan.clone();
    held["id"] = json!("catalog");
    held["v"] = json!(VERSION);
    held["target"] = main_target(&s).clone();
    writeln!(h.child.stdin.as_mut().unwrap(), "{held}").unwrap();
    let start = Instant::now();
    while !lab.controls.join("mcp-page-waiting").exists() {
        assert!(start.elapsed() < LIMIT, "did not follow MCP cursor");
        thread::sleep(STEP);
    }
    // The gate cannot open until these operations have all completed on
    // the same pipe. No wall-clock race with the slow provider.
    let health = h.ask(json!({"op":"health"}));
    assert_eq!(health["value"]["owner_id"], s["owner_id"]);
    assert_eq!(health["value"]["home_id"], s["home_id"]);
    // The adapter requests page two before publishing its first preview.
    // The peer's marker proves the request arrived, not that the host has
    // finished validating and indexing all 1,025 labels.
    let preview = loop {
        let inventory = extensions::read(&mut h, json!({"kind":"mcp"}));
        if inventory["servers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|r| r["name"] == "reports")
        {
            break inventory;
        }
        assert!(
            start.elapsed() < LIMIT,
            "reports preview missing while page two is held"
        );
        thread::sleep(STEP);
    };
    let reports = server(&preview, "reports");
    assert_eq!(reports["harnesses"][0]["status"], "discovering");
    assert!(reports["library_id"].is_null());
    assert!(
        preview["servers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|r| r["name"] != "archive")
    );
    h.main(json!({"op":"settings","action":{"kind":"save_concurrency",
        "expected":multplx_host::protocol::DEFAULT_ACTIVE_TURNS,"limit":4}}));
    h.main(batch("parallel review"));
    h.queue("parallel chat");
    let done =
        h.until(|s| replied(s, "leaf", "parallel review") && replied(s, "main", "parallel chat"));
    assert_eq!(done["owner_id"], s["owner_id"]);
    assert_eq!(done["read_only"], false);
    lab.mark("release-mcp-page");
    finish_discovery(&mut h);
    let inventory = extensions::read(&mut h, json!({"kind":"mcp"}));
    assert!(!inventory.to_string().contains("fixture-private-error"));
    let verified = server(&inventory, "reports");
    assert_eq!(reports["id"], verified["id"]);
    assert_eq!(verified["origin"], "organization");
    assert_eq!(verified["harnesses"][0]["status"], "available");
    assert_eq!(verified["tool_count"], count);
    let tools = verified["tools"].as_array().unwrap();
    assert_eq!(tools.len(), count as usize);
    let expected = (0..count)
        .map(|i| format!("query_{i}"))
        .collect::<BTreeSet<_>>();
    let actual = tools
        .iter()
        .map(|v| v.as_str().unwrap().to_owned())
        .collect::<BTreeSet<_>>();
    assert_eq!(actual, expected);
    assert_eq!(server(&inventory, "guide")["origin"], "plugin");
    assert_eq!(server(&inventory, "archive")["tools"], json!(["lookup"]));
    for (name, status) in [("offline", "failed"), ("signin", "auth_required")] {
        assert_eq!(server(&inventory, name)["harnesses"][0]["status"], status);
    }

    lab.mark("malformed-mcp-page");
    h.main(scan.clone());
    let partial = extensions::read(&mut h, json!({"kind":"mcp"}));
    assert_eq!(partial["native_discovery"]["codex"], "partial");
    assert_eq!(server(&partial, "reports")["tool_count"], count);
    assert!(!partial.to_string().contains("fixture-private-error"));
    h.queue("still connected");
    assert!(replied(&h.idle(), "main", "still connected"));
    fs::remove_file(lab.controls.join("malformed-mcp-page")).unwrap();
    h.main(scan);
    assert_eq!(integration(&mut h, "archive")["tools"], json!(["lookup"]));
    assert_eq!(lab.inputs().len(), 3);
    h.quit();
    lab.no_children();
}
