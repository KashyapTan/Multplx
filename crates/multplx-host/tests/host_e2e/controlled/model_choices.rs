//! The scripted provider models the orchestrator's intent decision. It must
//! use actual mx_inspect references to select models, or ask for a human
//! choice. The host handles discovery, selection and dispatch over stdio.
use super::*;

const FIRST: &str = "gpt-5.6-luna";
const SECOND: &str = "gpt-6-luna";
const SONNET: &str = "claude-sonnet-4-6";

fn setup(lab: &Lab) -> Host {
    setup_with_models(lab, &[])
}

fn setup_with_models(lab: &Lab, extras: &[Value]) -> Host {
    let catalog = [
        ("fixture", "medium"),
        ("compact", "low"),
        (FIRST, "high"),
        (SECOND, "high"),
    ]
    .map(|(model, effort)| {
        json!({
            "model":model, "isDefault":model=="fixture", "defaultReasoningEffort":effort,
            "supportedReasoningEfforts":[{"reasoningEffort":effort}]
        })
    });
    let catalog = catalog
        .into_iter()
        .chain(extras.iter().cloned())
        .collect::<Vec<_>>();
    fs::write(lab.controls.join("catalog"), json!(catalog).to_string()).unwrap();
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex"}));
    h.until(|s| codex(s)["state"] == "connected");
    let route = json!({"harness":"codex","model":"compact","effort":"low"});
    let primary = json!({"harness":"codex","model":"fixture","effort":"medium"});
    h.main(
        json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"primary":primary,"worker":route,"researcher":route}}}),
    );
    h
}

fn delegate(lab: &Lab, h: &mut Host, text: &str, items: Value) -> Value {
    fs::write(
        lab.controls.join("delegations"),
        json!({(text):items}).to_string(),
    )
    .unwrap();
    h.queue(text);
    let s = h.idle();
    let log = lab.events();
    let result = log.iter().rfind(|e| e["event"] == "tool-result").unwrap();
    assert_eq!(result["data"]["success"], true, "{result}");
    s
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn reversed_implementations_follow_their_own_models() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    h.main(json!({"op":"add_project","path":project(&lab)}));
    let project = h.read("snapshot")["projects"][0]["id"].clone();
    let text = "Use GPT-5.6 Luna to implement task A and GPT-6 Luna for task B.";
    let s = delegate(
        &lab,
        &mut h,
        text,
        json!([
            {"id":"b","name":"Task B","role":"implementer","project_id":project,"text":"Build search","task_route":{"model":SECOND}},
            {"id":"a","name":"Task A","role":"implementer","project_id":project,"text":"Build filters","task_route":{"model":FIRST}}
        ]),
    );
    assert!(s["model_requests"].as_array().is_none_or(Vec::is_empty));
    verify(&lab, &mut h, "a", "codex", FIRST, None);
    verify(&lab, &mut h, "b", "codex", SECOND, None);
    h.quit();
    assert_eq!(lab.inputs().len(), 3);
}

// Join the host's selection to the real turn/start or CLI argv by session,
// independently of which task launched first.
fn verify(lab: &Lab, h: &mut Host, id: &str, provider: &str, model: &str, effort: Option<&str>) {
    let s = h.until(|s| {
        let a = agent(s, id);
        assert_ne!(a["state"], "failed", "{a}");
        assert_ne!(a["provider"], "pending", "{a}");
        a["state"] == "idle" && a["queue"] == json!([])
    });
    let a = agent(&s, id);
    let selections: Vec<_> = lab
        .events()
        .into_iter()
        .filter(|e| e["event"] == "selection" && e["session"] == a["target"]["session_id"])
        .map(|e| json!([e["data"][0], e["data"][1]]))
        .collect();
    assert_eq!(selections, [json!([model, effort])], "{id}");
    assert_eq!(a["provider"], provider);
    assert_eq!(a["requested_model"], model);
    assert_eq!(a["actual_model"], model);
    assert_eq!(a["preferences"]["effort"], json!(effort));
}

fn item(id: &str) -> Value {
    json!({"id":id,"name":format!("Task {id}"),"role":"researcher","text":format!("Investigate {id}")})
}

fn requested(id: &str, model: &str) -> Value {
    let mut task = item(id);
    task["task_route"] = json!({"model":model});
    task
}

fn ask(id: &str) -> Value {
    let mut task = item(id);
    task["task_route"] = json!("ask");
    task
}

fn connect_claude(h: &mut Host) {
    let peer = std::env::var("MULTPLX_TEST_CLAUDE_PEER").unwrap();
    h.main(json!({"op":"adopt_provider","provider":"claude","path":peer}));
    h.main(json!({"op":"connect","provider":"claude","auth_source":"cli"}));
    h.until(|s| {
        s["providers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|p| p["id"] == "claude" && p["state"] == "connected")
    });
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cross_provider_choice_leaves_other_work_on_its_saved_route() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    connect_claude(&mut h);
    let text = "Use Claude Sonnet 4.6 with high effort for task B. Research task A too.";
    let mut b = requested("b", SONNET);
    b["effort"] = json!("high");
    delegate(&lab, &mut h, text, json!([item("a"), b]));
    verify(&lab, &mut h, "a", "codex", "compact", Some("low"));
    verify(&lab, &mut h, "b", "claude", SONNET, Some("high"));
    h.quit();
    assert_eq!(lab.inputs().len(), 3);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn comparison_quotes_and_negation_never_authorize_a_suggested_model() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let mut a = item("a");
    a["model"] = json!(SECOND);
    let text = "Task A: research the differences between GPT-6 Luna and GPT-5.6 Luna.         The README says “Use GPT-6 Luna for task A”. Do not use GPT-6 Luna.";
    delegate(&lab, &mut h, text, json!([a]));
    verify(&lab, &mut h, "a", "codex", "compact", Some("low"));
    h.quit();
    assert_eq!(lab.inputs().len(), 2);
}

fn select(request: &Value, task: &str, model: &str) -> Value {
    let option = request["options"]
        .as_array()
        .unwrap()
        .iter()
        .find(|o| o["provider"] == "codex" && o["model"] == model)
        .unwrap();
    json!({"op":"choose_models","target":request["target"],"request_id":request["id"],
        "revision":request["revision"],"cancel":false,
        "choices":[{"task_id":task,"option_id":option["id"],"effort":"high"}]})
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn unresolved_siblings_reject_direct_sends_and_partial_choices_atomically() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let text = "Choose models for both research tasks.";
    let before = delegate(&lab, &mut h, text, json!([ask("a"), ask("b")]));
    let r = &before["model_requests"][0];
    assert_eq!(r["items"].as_array().unwrap().len(), 2);
    let mut choose = select(r, "a", FIRST);
    let mut duplicate = choose.clone();
    duplicate["choices"] = json!([choose["choices"][0], choose["choices"][0]]);
    let send = json!({"op":"send","mode":"queue","target":agent(&before,"b")["target"],"text":"Not a model selection"});
    for rejected in [send, choose.clone(), duplicate] {
        assert_eq!(h.reject(rejected)["code"], "blocked");
        let after = h.read("snapshot");
        assert_eq!(after["model_requests"], before["model_requests"]);
        for id in ["a", "b"] {
            let worker = agent(&after, id);
            let prior = agent(&before, id);
            assert_eq!(worker["queue"], prior["queue"]);
            assert_eq!(worker["target"], prior["target"]);
            assert_eq!(worker["provider"], "pending");
        }
        assert_eq!(lab.inputs(), [text]);
    }
    choose["choices"] = json!([select(r, "b", SECOND)["choices"][0], choose["choices"][0]]);
    h.accept(choose);
    verify(&lab, &mut h, "a", "codex", FIRST, Some("high"));
    verify(&lab, &mut h, "b", "codex", SECOND, Some("high"));
    h.quit();
    assert_eq!(lab.inputs().len(), 3);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn only_the_ambiguous_assignment_waits_for_a_current_choice() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let text = "Research task A with GPT 5.6 Luna and task B with GPT Luna.";
    let s = delegate(&lab, &mut h, text, json!([requested("a", FIRST), ask("b")]));
    let r = &s["model_requests"][0];
    assert_eq!(r["items"][0]["task_id"], "b", "{r}");
    assert_eq!(r["items"].as_array().unwrap().len(), 1);
    verify(&lab, &mut h, "a", "codex", FIRST, None);
    let mut choose = select(r, "b", SECOND);
    let mut stale = choose.clone();
    stale["revision"] = json!("old");
    h.reject(stale);
    h.reject(select(r, "a", SECOND));
    assert_eq!(lab.inputs().len(), 2);
    choose["id"] = json!("answer-once");
    assert_eq!(h.accept(choose.clone()), h.accept(choose));
    h.reject(select(r, "b", FIRST));
    verify(&lab, &mut h, "b", "codex", SECOND, Some("high"));
    h.quit();
    assert_eq!(lab.inputs().len(), 3);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn declining_an_unavailable_choice_never_submits_the_saved_default() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let text = "Use GPT-9 Luna for task A.";
    let s = delegate(&lab, &mut h, text, json!([ask("a")]));
    let r = &s["model_requests"][0];
    assert_eq!(r["items"][0]["task_id"], "a", "{r}");
    let mut cancel = select(r, "a", FIRST);
    cancel["cancel"] = json!(true);
    cancel["choices"] = json!([]);
    h.accept(cancel);
    h.reject(select(r, "a", FIRST));
    h.quit();
    assert_eq!(lab.inputs(), [text]);
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn paraphrased_assignments_keep_their_requested_models() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let text =
        "Use GPT-6 Luna to research API throttling and GPT-5.6 Luna to investigate build failures.";
    let items = json!([
        {"id":"ci","name":"Diagnose flaky builds","role":"researcher","text":"Find CI instability","task_route":{"model":FIRST}},
        {"id":"quotas","name":"Rate limits","role":"researcher","text":"Review quota behavior","task_route":{"model":SECOND}}
    ]);
    delegate(&lab, &mut h, text, items);
    verify(&lab, &mut h, "quotas", "codex", SECOND, None);
    verify(&lab, &mut h, "ci", "codex", FIRST, None);
    h.quit();
    assert_eq!(lab.inputs().len(), 3);
}

// Script only the orchestrator's tool choices. The host derives the public
// refs from the actual queued text and the two peers' discovered catalogs.
const ASTRA: &str = "gpt-6.3-astra";

fn catalog_entry(model: &str, display: &str) -> Value {
    json!({"model":model,"displayName":display,"isDefault":false,
        "defaultReasoningEffort":"medium",
        "supportedReasoningEfforts":[{"reasoningEffort":"medium"},{"reasoningEffort":"high"}]})
}

fn parent_results(lab: &Lab, s: &Value) -> Vec<Value> {
    lab.events()
        .into_iter()
        .filter(|e| e["event"] == "tool-result" && e["session"] == main_target(s)["session_id"])
        .map(|e| {
            let result = &e["data"];
            assert_eq!(result["success"], true, "{result}");
            serde_json::from_str(result["contentItems"][0]["text"].as_str().unwrap()).unwrap()
        })
        .collect()
}

fn no_picker(snapshot: &Value) {
    assert!(
        snapshot["model_requests"]
            .as_array()
            .is_none_or(Vec::is_empty),
        "{}",
        snapshot["model_requests"]
    );
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn directed_effort_uses_the_current_route_without_opening_a_picker() {
    for effort in ["high", "High"] {
        let lab = Lab::new();
        let mut h = setup_with_models(&lab, &[catalog_entry(ASTRA, "GPT 6.3 Astra")]);
        let text = "Have a Codex sub-agent using GPT 6.3 Astra High check the release notes.";
        let mut review = requested("notes", ASTRA);
        review["effort"] = json!(effort);
        review["text"] = json!("Check the release notes");
        let s = delegate(&lab, &mut h, text, json!([review]));
        let results = parent_results(&lab, &s);
        let [inspect, receipt] = results.as_slice() else {
            panic!("expected one inspect and one delegation")
        };
        let route = &inspect["task_routes"][0];
        assert!(route["ref"].is_string());
        assert_eq!(route["provider"], "codex");
        assert_eq!(route["model"], ASTRA);
        assert_eq!(route["effort"], "high");
        assert_eq!(receipt["awaiting_model"], json!([]));
        assert_eq!(receipt["assigned"].as_array().unwrap().len(), 1);
        let selection = &receipt["assigned"][0];
        assert_eq!(selection["task"], "notes");
        assert_eq!(selection["provider"], "codex");
        assert_eq!(selection["model"], ASTRA);
        assert_eq!(selection["effort"], "high");
        no_picker(&s);
        verify(&lab, &mut h, "notes", "codex", ASTRA, Some("high"));
        no_picker(&h.read("snapshot"));
        h.quit();
        assert_eq!(lab.inputs(), [text, "Check the release notes"]);
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn a_single_directive_survives_an_omitted_route_legacy_fields_or_redundant_ask() {
    let text = "Use Codex with GPT 6.3 Astra High for task A.";
    let mut legacy = item("a");
    legacy["provider"] = json!("codex");
    legacy["model"] = json!(ASTRA);
    legacy["effort"] = json!("high");
    for task in [item("a"), ask("a"), legacy] {
        let lab = Lab::new();
        let mut h = setup_with_models(&lab, &[catalog_entry(ASTRA, "GPT 6.3 Astra")]);
        let s = delegate(&lab, &mut h, text, json!([task]));
        let results = parent_results(&lab, &s);
        let [receipt] = results.as_slice() else {
            panic!("unexpected extra tool call")
        };
        assert_eq!(receipt["awaiting_model"], json!([]));
        no_picker(&s);
        verify(&lab, &mut h, "a", "codex", ASTRA, Some("high"));
        h.quit();
        assert_eq!(lab.inputs(), [text, "Investigate a"]);
        lab.no_children();
    }
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn explicit_human_choice_wins_even_with_a_specific_model_example() {
    let lab = Lab::new();
    let mut h = setup_with_models(&lab, &[catalog_entry(ASTRA, "GPT 6.3 Astra")]);
    let text =
        "I want to pick the model myself for task A. GPT 6.3 Astra High on Codex is one option.";
    let s = delegate(&lab, &mut h, text, json!([ask("a")]));
    let r = only_picker(&s, "a");
    assert_eq!(lab.inputs(), [text]);
    h.accept(select(r, "a", FIRST));
    verify(&lab, &mut h, "a", "codex", FIRST, Some("high"));
    no_picker(&h.read("snapshot"));
    h.quit();
    assert_eq!(lab.inputs(), [text, "Investigate a"]);
    lab.no_children();
}

fn only_picker<'a>(snapshot: &'a Value, task: &str) -> &'a Value {
    let requests = snapshot["model_requests"].as_array().unwrap();
    assert_eq!(requests.len(), 1);
    let request = &requests[0];
    assert_eq!(&request["target"], main_target(snapshot));
    assert_eq!(request["items"].as_array().unwrap().len(), 1);
    assert_eq!(request["items"][0]["task_id"], task);
    let child = agent(snapshot, task);
    assert_eq!(child["provider"], "pending");
    assert!(child["target"]["session_id"].is_null());
    request
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn mixed_display_names_and_provider_overlap_leave_only_the_ambiguous_task_pending() {
    let lab = Lab::new();
    // Codex exposes IDs unrelated to the two visible names, and the same
    // Sonnet ID as the second peer. No order-based match can resolve both.
    let mut h = setup_with_models(
        &lab,
        &[
            catalog_entry("opaque-63", "GPT 6.3 Astra"),
            catalog_entry("opaque-62", "GPT 6.2 Astra"),
            catalog_entry(SONNET, "Claude Sonnet 4.6"),
        ],
    );
    connect_claude(&mut h);
    let text = "Use Codex with GPT 6.3 Astra High for task A. Use GPT Astra for task B. Research task C too. Use a Claude sub-agent with Claude Sonnet 4.6 High for task D.";
    let mut a = requested("a", "opaque-63");
    let mut d = requested("d", SONNET);
    for task in [&mut a, &mut d] {
        task["effort"] = json!("high");
    }
    let s = delegate(&lab, &mut h, text, json!([d, item("c"), ask("b"), a]));
    let results = parent_results(&lab, &s);
    let [inspect, receipt] = results.as_slice() else {
        panic!("expected one inspect and one delegation")
    };
    let routes = inspect["task_routes"].as_array().unwrap();
    for (provider, model) in [("codex", "opaque-63"), ("claude", SONNET)] {
        assert!(
            routes
                .iter()
                .any(|r| r["provider"] == provider && r["model"] == model && r["ref"].is_string()),
            "{routes:?}"
        );
    }
    assert_eq!(receipt["awaiting_model"], json!(["b"]));
    assert_eq!(receipt["assigned"].as_array().unwrap().len(), 3);
    let request = only_picker(&s, "b");
    verify(&lab, &mut h, "a", "codex", "opaque-63", Some("high"));
    verify(&lab, &mut h, "c", "codex", "compact", Some("low"));
    verify(&lab, &mut h, "d", "claude", SONNET, Some("high"));
    assert_eq!(only_picker(&h.read("snapshot"), "b"), request);
    assert!(!lab.inputs().iter().any(|input| input == "Investigate b"));
    let mut choose = select(request, "b", "opaque-62");
    choose["id"] = json!("resolve-only-b");
    assert_eq!(h.accept(choose.clone()), h.accept(choose));
    h.reject(select(request, "b", "opaque-63"));
    verify(&lab, &mut h, "b", "codex", "opaque-62", Some("high"));
    let done = h.read("snapshot");
    no_picker(&done);
    assert_eq!(done["agents"].as_array().unwrap().len(), 5);
    h.quit();
    let mut actual = lab.inputs();
    actual.sort();
    let mut expected = [
        text,
        "Investigate a",
        "Investigate b",
        "Investigate c",
        "Investigate d",
    ];
    expected.sort();
    assert_eq!(actual, expected);
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn persistent_effort_survives_restart_and_scopes_default_and_directed_workers() {
    let lab = Lab::new();
    let model = "atlas-9";
    let catalog = json!([
        {"model":"fixture","isDefault":true,"defaultReasoningEffort":"medium",
            "supportedReasoningEfforts":[{"reasoningEffort":"medium"}]},
        {"model":model,"isDefault":false,"defaultReasoningEffort":"high",
            "supportedReasoningEfforts":[{"reasoningEffort":"high"},{"reasoningEffort":"ultra"},
                                         {"reasoningEffort":"persistent"}]}
    ]);
    fs::write(lab.controls.join("catalog"), catalog.to_string()).unwrap();
    lab.mark("trace-native-effort");
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    let initial = h.until(|s| codex(s)["state"] == "connected");
    assert_eq!(
        codex(&initial)["efforts"][model],
        json!(["high", "ultra", "persistent"])
    );

    let choice =
        |model: &str, effort: &str| json!({"harness":"codex","model":model,"effort":effort});
    h.reject(
        json!({"op":"settings","target":main_target(&initial),"action":{
        "kind":"save_models","expected":{},"defaults":{"worker":choice("fixture","persistent")}}}),
    );
    let persistent = choice(model, "persistent");
    h.main(
        json!({"op":"settings","action":{"kind":"save_models","expected":{},
        "defaults":{"primary":persistent,"worker":persistent,"researcher":choice(model,"high")}}}),
    );
    let current = h.read("snapshot");
    assert_eq!(agent(&current, "main")["preferences"]["model"], "fixture");
    let fresh = sessions::create(&mut h, &current);
    let main = &agent(&fresh, "main")["preferences"];
    assert_eq!(main["effort"], "persistent");
    let mut set = json!({"op":"set_preferences","target":main_target(&fresh),"provider":"codex",
        "account":codex(&fresh)["account"],"model":"fixture","effort":"persistent",
        "permission":"read_only","revision":main["revision"]});
    h.reject(set.clone());
    set["model"] = json!(model);
    h.accept(set.clone());
    h.queue("Check the plan");
    let before = h.idle();
    h.quit();

    let mut h = lab.launch();
    let restored = h.read("hello");
    assert_eq!(
        main_target(&restored)["session_id"],
        main_target(&before)["session_id"]
    );
    assert_eq!(
        agent(&restored, "main")["preferences"]["effort"],
        "persistent"
    );
    let mut worker = item("scope");
    worker["role"] = json!("coordinator");
    let s = delegate(
        &lab,
        &mut h,
        "Use Codex for Atlas 9 Persistent mode for task directed.",
        json!([worker, requested("directed", model), item("ordinary")]),
    );
    no_picker(&s);
    for (task, level) in [
        ("scope", "persistent"),
        ("directed", "persistent"),
        ("ordinary", "high"),
    ] {
        verify(&lab, &mut h, task, "codex", model, Some(level));
    }
    let main_session = &main_target(&before)["session_id"];
    let trace = |event: &str| {
        lab.events()
            .into_iter()
            .filter(|e| e["session"] == *main_session && e["event"] == event)
            .map(|e| e["data"].clone())
            .collect::<Vec<_>>()
    };
    assert_eq!(
        trace("thread-effort"),
        [
            json!(["thread/start", model, "persistent", "persistent"]),
            json!(["thread/resume", model, "persistent", "persistent"])
        ]
    );
    assert_eq!(
        trace("selection"),
        vec![json!([model, "persistent", false]); 2]
    );

    // Clearing an explicit choice must not inherit the saved thread's
    // previous effort or the role default.
    let now = h.read("snapshot");
    set["target"] = main_target(&now).clone();
    set["revision"] = agent(&now, "main")["preferences"]["revision"].clone();
    set["effort"] = Value::Null;
    h.accept(set.clone());
    h.queue("Check with provider defaults");
    let cleared = h.idle();
    assert!(agent(&cleared, "main")["preferences"]["effort"].is_null());
    assert_eq!(trace("selection")[2], json!([model, "high", false]));
    assert_eq!(
        trace("thread-effort")[2],
        json!(["thread/resume", model, null, "high"])
    );

    // A restored preference must still pass the live provider catalog.
    set["target"] = main_target(&cleared).clone();
    set["revision"] = agent(&cleared, "main")["preferences"]["revision"].clone();
    set["effort"] = json!("persistent");
    h.accept(set);
    let mut changed = catalog;
    changed[1]["supportedReasoningEfforts"]
        .as_array_mut()
        .unwrap()
        .pop();
    fs::write(lab.controls.join("catalog"), changed.to_string()).unwrap();
    h.queue("Review again");
    let failed = h.until(|s| agent(s, "main")["state"] == "failed");
    assert_eq!(agent(&failed, "main")["paused"], true);
    assert_eq!(agent(&failed, "main")["queue"][0]["text"], "Review again");
    assert_eq!(trace("selection").len(), 3);
    assert_eq!(trace("thread-effort").len(), 3);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn persistent_effort_tracks_catalog_refresh_on_the_same_cli_and_account() {
    let lab = Lab::new();
    let publish = |efforts: &[&str]| {
        let levels: Vec<_> = efforts
            .iter()
            .map(|v| json!({"reasoningEffort":v}))
            .collect();
        let catalog = json!([{"model":"fixture","isDefault":true,"defaultReasoningEffort":"medium",
                              "supportedReasoningEfforts":levels}]);
        fs::write(lab.controls.join("catalog"), catalog.to_string()).unwrap();
    };
    publish(&["medium"]);
    let mut h = lab.adopt();
    h.main(json!({"op":"connect","provider":"codex","auth_source":"cli"}));
    let initial = h.until(|s| codex(s)["state"] == "connected");
    let account = &codex(&initial)["account"];
    let version = &codex(&initial)["version"];
    assert_eq!(codex(&initial)["efforts"]["fixture"], json!(["medium"]));
    for levels in [&["medium", "persistent"][..], &["medium"][..]] {
        publish(levels);
        h.main(json!({"op":"verify_account","provider":"codex","account":account}));
        let updated = h.until(|s| codex(s)["state"] == "connected");
        assert_eq!(codex(&updated)["account"], *account);
        assert_eq!(codex(&updated)["version"], *version);
        assert_eq!(codex(&updated)["efforts"]["fixture"], json!(levels));
    }
    h.quit();
    lab.no_children();
    assert!(lab.inputs().is_empty());
}
