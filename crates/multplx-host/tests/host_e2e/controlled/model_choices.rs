//! The scripted provider models the orchestrator's intent decision. It must
//! use actual mx_inspect references to select models, or ask for a human
//! choice. The host handles discovery, selection and dispatch over stdio.
use super::*;

const FIRST: &str = "gpt-5.6-luna";
const SECOND: &str = "gpt-6-luna";
const SONNET: &str = "claude-sonnet-4-6";

fn setup(lab: &Lab) -> Host {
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

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cross_provider_choice_leaves_other_work_on_its_saved_route() {
    let lab = Lab::new();
    let mut h = setup(&lab);
    let peer = std::env::var("MULTPLX_TEST_CLAUDE_PEER").unwrap();
    h.main(json!({"op":"adopt_provider","provider":"claude","path":peer}));
    h.main(json!({"op":"connect","provider":"claude","auth_source":"private"}));
    h.until(|s| {
        s["providers"]
            .as_array()
            .unwrap()
            .iter()
            .any(|p| p["id"] == "claude" && p["state"] == "connected")
    });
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
