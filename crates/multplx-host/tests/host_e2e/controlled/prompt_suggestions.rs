//! Public app wire and disposable peers only.
use super::*;

const SAMPLE: &str = "Which checks should I run next?";
const CLAUDE: &str = "Review the pending changes";

fn change(enabled: bool) -> Value {
    json!({"op":"settings","action":{"kind":"set_prompt_suggestions","enabled":enabled,"expected":!enabled}})
}

fn toggle(h: &mut Host, enabled: bool) -> Value {
    let snapshot = h.read("snapshot");
    toggle_at(h, main_target(&snapshot), enabled)
}

fn toggle_at(h: &mut Host, target: &Value, enabled: bool) -> Value {
    let mut request = change(enabled);
    request["target"] = target.clone();
    assert_eq!(h.accept(request)["status"], "saved");
    let snapshot = h.read("snapshot");
    assert_eq!(snapshot["prompt_suggestions_enabled"], enabled);
    snapshot
}

fn optional_read(h: &mut Host) -> Value {
    let snapshot = h.until(|s| agent(s, "main")["turn_verification"] == "awaiting_exit");
    let a = agent(&snapshot, "main");
    assert_eq!(a["state"], "idle");
    assert!(a["reason"].is_null());
    assert!(a["target"]["turn_id"].is_string());
    assert_eq!(a["has_pending_effects"], true);
    assert_ne!(a["can_steer"], true);
    assert_ne!(a["can_compact"], true);
    assert!(offer(&snapshot).is_null());
    snapshot
}

fn offer(snapshot: &Value) -> &Value {
    &agent(snapshot, "main")["prompt_suggestion"]
}

fn count(lab: &Lab, event: &str) -> usize {
    lab.events()
        .iter()
        .filter(|row| row["event"] == event)
        .count()
}

fn held_sample(h: &mut Host, lab: &Lab) -> Value {
    let live =
        h.until(|s| agent(s, "main")["state"] == "busy" && main_target(s)["turn_id"].is_string());
    assert!(
        !lab.events()
            .iter()
            .any(|row| row["event"] == "thread/sample"
                && row["session"] == main_target(&live)["session_id"]
                && row["turn"] == main_target(&live)["turn_id"])
    );
    assert!(offer(&live).is_null());
    live
}

fn release(lab: &Lab, marker: &str) {
    fs::remove_file(lab.controls.join(marker)).unwrap();
}

fn private(lab: &Lab, snapshot: &Value, text: &str) {
    assert_eq!(snapshot.to_string().matches(text).count(), 1);
    let image = fs::read_to_string(lab.path.join("Workspace/host.state")).unwrap();
    assert!(!image.contains(text));
    assert!(!image.contains("\"prompt_suggestion\""));
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn opted_in_codex_offer_is_live_stable_private_and_metered_once() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    toggle(&mut h, false);
    h.queue("suggestion fixture");
    let titled = h.idle();
    assert!(offer(&titled).is_null());
    assert_eq!(agent(&titled, "main")["name"], "Orchestrator");
    assert_eq!(
        agent(&titled, "main")["chat_reference"]["session_title"],
        "Suggestion workflow"
    );
    let result = h.ask(
        json!({"op":"search_workspace","target":main_target(&titled),
        "query":"Suggestion workflow","limit":12}),
    );
    let hit = &result["value"]["rows"][0];
    assert_eq!(hit["kind"], "session");
    assert_eq!(hit["session_title"], "Suggestion workflow");
    assert_eq!(
        titled["workspace_sessions"][0]["title"],
        "Suggestion workflow"
    );
    assert_eq!(count(&lab, "thread/sample"), 1);
    let report = extensions::read(&mut h, json!({"kind":"usage_summary","days":30}));
    assert_eq!(report["providers"][0]["sample_daily"][0]["responses"], 1);
    let enabled = toggle(&mut h, true);
    let mut stale = change(true);
    stale["target"] = main_target(&enabled).clone();
    assert_eq!(h.reject(stale)["code"], "conflict");

    lab.mark("hold-suggestion-end");
    h.queue("suggestion fixture");
    held_sample(&mut h, &lab);
    release(&lab, "hold-suggestion-end");
    let settled = h.idle();
    assert_eq!(offer(&settled)["text"], SAMPLE);
    assert!(offer(&settled)["id"].is_string());
    assert_eq!(offer(&h.read("snapshot")), offer(&settled));
    private(&lab, &settled, SAMPLE);
    assert_eq!(count(&lab, "turn/start"), 2);
    assert_eq!(count(&lab, "thread/sample"), 2);
    assert_eq!(count(&lab, "turn/interrupt"), 0);
    let report = extensions::read(&mut h, json!({"kind":"usage_summary","days":30}));
    let sample = &report["providers"][0]["sample_daily"][0];
    assert_eq!(sample["responses"], 2);
    assert_eq!(sample["total_input_tokens"], 440);
    assert_eq!(sample["known_cached_input_tokens"], 100);
    assert_eq!(sample["output_tokens"], 48);
    assert!(!report.to_string().contains(SAMPLE));
    h.quit();
    lab.no_children();
    let mut resumed = lab.launch();
    let restored = resumed.read("hello");
    assert_eq!(restored["prompt_suggestions_enabled"], true);
    assert!(offer(&restored).is_null());
    assert_eq!(
        restored["workspace_sessions"][0]["title"],
        "Suggestion workflow"
    );
    assert_eq!(count(&lab, "thread/sample"), 2);
    resumed.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn individual_chat_samples_only_a_title_and_keeps_its_title_after_opt_out_and_restart() {
    let lab = Lab::new();
    let mut h = lab.connected();
    let owner = individual::independent(&mut h, "worker");
    assert_eq!(count(&lab, "thread/sample"), 0);
    individual::send(&mut h, &owner, "suggestion fixture");
    let first = h.until(|s| peers::idle(s, &owner));
    assert_eq!(agent(&first, &owner)["name"], "Suggestion workflow");
    assert!(agent(&first, &owner)["prompt_suggestion"].is_null());
    let picker = h.ask(
        json!({"op":"search_chat_references","target":main_target(&first),
        "query":"Suggestion workflow","limit":12}),
    );
    let chosen = &picker["value"]["chat_references"][0];
    assert_eq!(chosen["name"], "Suggestion workflow");
    assert_eq!(chosen["id"], agent(&first, &owner)["chat_reference"]["id"]);
    let result = h.ask(json!({"op":"search_workspace","target":main_target(&first),
        "query":"Suggestion workflow","limit":12}));
    let hit = &result["value"]["rows"][0];
    assert_eq!(hit["kind"], "agent");
    assert_eq!(hit["agent_name"], "Suggestion workflow");
    assert_eq!(
        hit["conversation_id"],
        agent(&first, &owner)["target"]["conversation_id"]
    );
    assert_eq!(count(&lab, "turn/start"), 1);
    assert_eq!(count(&lab, "thread/sample"), 1);
    let report = extensions::read(&mut h, json!({"kind":"usage_summary","days":30}));
    assert_eq!(report["providers"][0]["sample_daily"][0]["responses"], 1);
    assert!(!first.to_string().contains(SAMPLE));
    toggle(&mut h, false);
    individual::send(&mut h, &owner, "Measure suggestions.");
    let next = h.until(|s| peers::idle(s, &owner));
    assert_eq!(agent(&next, &owner)["name"], "Suggestion workflow");
    assert!(agent(&next, &owner)["prompt_suggestion"].is_null());
    assert_eq!(count(&lab, "turn/start"), 2);
    assert_eq!(count(&lab, "thread/sample"), 1);
    h.quit();
    lab.no_children();
    let mut resumed = lab.launch();
    assert_eq!(
        agent(&resumed.read("hello"), &owner)["name"],
        "Suggestion workflow"
    );
    assert_eq!(count(&lab, "thread/sample"), 1);
    resumed.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn optional_title_read_keeps_a_first_transcript_private_until_verified() {
    let lab = Lab::new();
    let mut h = lab.connected();
    toggle(&mut h, false);
    let owner = individual::independent(&mut h, "worker");
    lab.mark("measured-suggestion");
    individual::send(&mut h, &owner, "suggestion fixture");
    let reading = h.until(|s| agent(s, &owner)["turn_verification"] == "awaiting_exit");
    let lookup = |h: &mut Host, s: &Value| {
        h.ask(json!({"op":"search_chat_references","target":main_target(s),"query":"","limit":12}))
    };
    assert_eq!(agent(&reading, &owner)["state"], "idle");
    assert!(agent(&reading, &owner)["chat_reference"].is_null());
    assert_eq!(
        lookup(&mut h, &reading)["value"]["chat_references"],
        json!([])
    );
    let settled =
        h.until(|s| peers::idle(s, &owner) && agent(s, &owner)["target"]["turn_id"].is_null());
    assert_eq!(agent(&settled, &owner)["name"], "Suggestion workflow");
    let picker = lookup(&mut h, &settled);
    assert_eq!(
        picker["value"]["chat_references"][0]["name"],
        "Suggestion workflow"
    );
    assert_eq!(count(&lab, "thread/sample"), 1);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn turning_off_cancels_a_pending_offer_and_never_resurrects_one() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    lab.mark("hold-suggestion-end");
    h.queue("suggestion fixture");
    let live = held_sample(&mut h, &lab);
    let disabled = toggle_at(&mut h, main_target(&live), false);
    assert!(offer(&disabled).is_null());
    release(&lab, "hold-suggestion-end");
    let settled = h.idle();
    assert!(offer(&settled).is_null());
    assert!(offer(&toggle(&mut h, true)).is_null());
    let previous = count(&lab, "thread/sample");
    h.queue("suggestion fixture");
    let offered = h.idle();
    assert_eq!(offer(&offered)["text"], SAMPLE);
    assert!(offer(&toggle(&mut h, false)).is_null());
    assert!(offer(&toggle(&mut h, true)).is_null());
    assert_eq!(count(&lab, "thread/sample"), previous + 1);
    assert_eq!(count(&lab, "turn/interrupt"), 0);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn worker_messages_wait_for_the_visible_composer() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    h.main(batch("suggestion fixture"));
    let idle = h.until(|s| {
        find(s, "leaf").is_some_and(|a| {
            a["state"] == "idle" && a["target"]["session_id"].is_string() && a["queue"] == json!([])
        })
    });
    assert_eq!(count(&lab, "thread/sample"), 0);
    let mut unauthorized = change(false);
    unauthorized["target"] = agent(&idle, "leaf")["target"].clone();
    h.reject(unauthorized);
    h.accept(json!({"op":"send","mode":"queue","text":"suggestion fixture","target":agent(&idle,"leaf")["target"]}));
    let worker = h.until(|s| peers::idle(s, "leaf") && count(&lab, "turn/start") == 2);
    assert!(agent(&worker, "leaf")["prompt_suggestion"].is_null());
    assert_eq!(count(&lab, "thread/sample"), 0);
    let a = agent(&worker, "leaf");
    let answer = a["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .unwrap();
    let read = h
        .ask(json!({"op":"read_prompt_suggestion", "target":a["target"],"answer_id":answer["id"]}));
    assert_eq!(read["value"]["text"], SAMPLE);
    assert_eq!(count(&lab, "thread/sample"), 1);
    let fresh = sessions::create(&mut h, &worker);
    assert!(offer(&fresh).is_null());
    h.accept(
        json!({"op":"select_workspace_session","target":main_target(&fresh),
        "expected_workspace_session_id":fresh["workspace_session_id"],
        "workspace_session_id":worker["workspace_session_id"]}),
    );
    assert!(agent(&h.read("snapshot"), "leaf")["prompt_suggestion"].is_null());
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn new_input_disarms_a_live_offer_without_stopping_the_source_turn() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    lab.mark("hold-suggestion-end");
    h.queue("suggestion fixture");
    let live = held_sample(&mut h, &lab);
    let receipt = h.main(json!({"op":"send","mode":"steer","text":"One more check."}));
    let steered = h.read("snapshot");
    assert_eq!(main_target(&live), main_target(&steered));
    assert!(offer(&steered).is_null());
    // Saving the input clears the offer before the provider receives it.
    // Keep this turn open until the peer acknowledges this exact request.
    let accepted = h.until(|s| steer_status(s, &receipt, "steer_accepted"));
    assert_eq!(main_target(&live), main_target(&accepted));
    assert_eq!(agent(&accepted, "main")["state"], "busy");
    assert!(offer(&accepted).is_null());
    release(&lab, "hold-suggestion-end");
    let settled = h.idle();
    assert!(steer_status(&settled, &receipt, "steer_accepted"));
    assert!(offer(&settled).is_null());
    assert_eq!(count(&lab, "turn/start"), 1);
    assert_eq!(count(&lab, "turn/steer"), 1);
    assert_eq!(count(&lab, "turn/interrupt"), 0);
    assert_eq!(count(&lab, "thread/sample"), 0);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn claude_can_deliver_before_or_after_result_and_late_hints_cannot_cross_turns() {
    let lab = Lab::new();
    let mut h = accounts::adopt(&lab, "claude");
    let setup = accounts::verified(&mut h, &lab, "claude");
    h.accept(accounts::select(&setup, "claude"));
    toggle(&mut h, false);
    h.queue("suggestion fixture");
    let local = h.idle();
    assert!(offer(&local).is_null());
    assert_eq!(
        local["workspace_sessions"][0]["title"],
        "Suggestion discussion"
    );
    assert_eq!(count(&lab, "thread/sample"), 0);
    toggle(&mut h, true);
    let mut previous = Value::Null;
    for text in [
        "suggestion fixture before",
        "suggestion fixture",
        "suggestion fixture late",
    ] {
        h.queue(text);
        let settled = h.idle();
        assert_eq!(offer(&settled)["text"], CLAUDE);
        assert_ne!(offer(&settled)["id"], previous);
        previous = offer(&settled)["id"].clone();
        private(&lab, &settled, CLAUDE);
    }
    h.queue("suggestion fixture late");
    optional_read(&mut h);
    h.queue("continue");
    assert!(offer(&h.idle()).is_null());
    assert_eq!(
        lab.inputs(),
        [
            "suggestion fixture",
            "suggestion fixture before",
            "suggestion fixture",
            "suggestion fixture late",
            "suggestion fixture late",
            "continue"
        ]
    );
    let opt_ins: Vec<_> = lab
        .events()
        .iter()
        .filter(|row| row["event"] == "suggestions_enabled")
        .map(|row| row["data"].as_bool().unwrap())
        .collect();
    assert_eq!(opt_ins, [false, true, true, true, true]);
    assert_eq!(count(&lab, "thread/sample"), 0);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn codex_late_metered_reply_and_missing_reply_preserve_the_ordinary_answer() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    lab.mark("measured-suggestion");
    h.queue("suggestion fixture");
    let active = optional_read(&mut h);
    assert_eq!(count(&lab, "sample-replied"), 0);
    assert_eq!(
        active["workspace_sessions"][0]["title"],
        "Suggestion discussion"
    );
    h.reject(json!({"op":"compact","target":main_target(&active)}));
    let settled = h.idle();
    assert_eq!(offer(&settled)["text"], SAMPLE);
    assert_eq!(
        settled["workspace_sessions"][0]["title"],
        "Suggestion workflow"
    );
    let trace = lab.events();
    assert!(
        trace.iter().position(|e| e["event"] == "terminal").unwrap()
            < trace
                .iter()
                .position(|e| e["event"] == "sample-replied")
                .unwrap()
    );
    let report = extensions::read(&mut h, json!({"kind":"usage_summary","days":30}));
    assert_eq!(report["providers"][0]["sample_daily"][0]["responses"], 1);
    release(&lab, "measured-suggestion");
    lab.mark("omit-suggestion");
    h.queue("suggestion fixture");
    let absent = h.idle();
    assert!(offer(&absent).is_null());
    assert_eq!(
        agent(&absent, "main")["messages"]
            .as_array()
            .unwrap()
            .last()
            .unwrap()["text"],
        "Received: suggestion fixture"
    );
    assert_eq!(count(&lab, "turn/start"), 2);
    assert_eq!(count(&lab, "thread/sample"), 2);
    assert_eq!(count(&lab, "turn/interrupt"), 0);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn queued_input_preempts_a_late_sample_without_releasing_the_previous_turn_early() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    lab.mark("measured-suggestion");
    h.queue("suggestion fixture");
    let pending = optional_read(&mut h);
    let original = main_target(&pending);
    h.accept(json!({"op":"send","target":original,"mode":"queue","text":"continue"}));
    let settled = h.idle();
    assert_eq!(main_target(&settled)["session_id"], original["session_id"]);
    assert_eq!(
        settled["workspace_sessions"][0]["title"],
        pending["workspace_sessions"][0]["title"]
    );
    assert_ne!(
        main_target(&settled)["execution_id"],
        original["execution_id"]
    );
    assert!(offer(&settled).is_null());
    assert_eq!(
        count(&lab, "sample-replied"),
        0,
        "optional wait blocked the next turn"
    );
    assert_eq!(count(&lab, "turn/interrupt"), 0);
    assert_eq!(count(&lab, "thread/sample"), 1);
    let order: Vec<_> = lab
        .events()
        .iter()
        .filter_map(|row| {
            let kind = row["event"].as_str()?;
            matches!(kind, "input" | "terminal").then(|| kind.to_owned())
        })
        .collect();
    assert_eq!(order, ["input", "terminal", "input", "terminal"]);
    assert_eq!(lab.inputs(), ["suggestion fixture", "continue"]);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn explicit_stop_of_an_active_turn_with_a_sample_never_becomes_idle() {
    let lab = Lab::new();
    let mut h = lab.connected();
    assert_eq!(h.read("snapshot")["prompt_suggestions_enabled"], true);
    lab.mark("hold-suggestion-end");
    h.queue("suggestion fixture");
    let live = held_sample(&mut h, &lab);
    h.accept(json!({"op":"stop","target":main_target(&live)}));
    let stopped = h.until(|s| {
        let a = agent(s, "main");
        assert_ne!(a["state"], "idle");
        assert!(offer(s).is_null());
        a["state"] == "interrupted" && a["paused"] == true
    });
    assert!(main_target(&stopped)["turn_id"].is_null());
    assert_eq!(count(&lab, "turn/interrupt"), 1);
    assert_eq!(count(&lab, "turn/start"), 1);
    assert_eq!(count(&lab, "sample-replied"), 0);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn opened_worker_samples_the_completed_thread_once_without_a_turn() {
    let lab = Lab::new();
    let mut h = lab.connected();
    let owner = individual::independent(&mut h, "worker");
    individual::send(&mut h, &owner, "suggestion fixture");
    let first = h.until(|s| peers::idle(s, &owner));
    let a = agent(&first, &owner);
    let answer = a["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .unwrap();
    let request =
        json!({"op":"read_prompt_suggestion","target":a["target"],"answer_id":answer["id"]});
    let mut stale = request.clone();
    stale["answer_id"] = json!("superseded");
    assert!(h.ask(stale)["value"]["text"].is_null());
    assert_eq!(count(&lab, "thread/sample"), 1); // title only
    let response = h.ask(request.clone());
    assert_eq!(
        response["value"]["text"],
        SAMPLE,
        "{response} {:?}",
        lab.events().iter().map(|e| &e["event"]).collect::<Vec<_>>()
    );
    assert!(h.ask(request)["value"]["text"].is_null());
    assert_eq!(count(&lab, "thread/sample"), 2);
    assert_eq!(count(&lab, "turn/start"), 1);
    assert_eq!(
        agent(&h.read("snapshot"), &owner)["messages"],
        a["messages"]
    );
    h.quit();
    lab.no_children();
}

fn opened_prediction(provider: &str) {
    let lab = Lab::new();
    if provider == "cursor" {
        lab.mark("enterprise");
        lab.mark("advertise-low");
    }
    let mut h = accounts::adopt(&lab, provider);
    let setup = accounts::verified(&mut h, &lab, provider);
    let mut choice = accounts::select(&setup, provider);
    if provider == "cursor" {
        choice["effort"] = json!("high");
        choice["options"] = json!({"thinking":"true"});
    }
    h.accept(choice);
    // The provider was subscribed during the turn but sent no native
    // suggestion. Subscription must not consume the single on-demand read.
    h.queue("invoice testing");
    let first = h.idle();
    assert!(offer(&first).is_null());
    toggle(&mut h, false);
    let a = agent(&first, "main");
    let answer = a["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .unwrap();
    let request =
        json!({"op":"read_prompt_suggestion","target":a["target"],"answer_id":answer["id"]});
    assert!(h.ask(request.clone())["value"]["text"].is_null());
    toggle(&mut h, true);
    lab.mark("predict-only");
    let response = h.ask(request.clone());
    if provider == "claude" {
        assert!(response["value"]["text"].is_null());
        assert_eq!(lab.inputs(), ["invoice testing"]);
        assert_eq!(count(&lab, "selection"), 1);
        h.quit();
        lab.no_children();
        return;
    }
    assert_eq!(
        response["value"]["text"],
        "How should we test the invoice totals?",
        "{response} {:?}",
        lab.events().iter().map(|e| &e["event"]).collect::<Vec<_>>()
    );
    if provider == "cursor" {
        let selections: Vec<_> = lab
            .events()
            .into_iter()
            .filter(|row| row["event"] == "selection")
            .map(|row| row["data"].clone())
            .collect();
        // The fixture advertises Low but the active account selected High.
        assert_eq!(selections, vec![json!(["test-model", "high", "true"]); 2]);
    }
    assert!(h.ask(request)["value"]["text"].is_null());
    assert_eq!(
        agent(&h.read("snapshot"), "main")["messages"],
        a["messages"]
    );
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn opened_claude_without_native_event_never_sends_a_fallback() {
    opened_prediction("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn opened_cursor_prediction_preserves_the_selected_effort_even_if_low_is_advertised() {
    opened_prediction("cursor");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn cursor_prepares_once_without_opening_a_session_or_sending_text_until_reply() {
    let lab = Lab::new();
    lab.mark("enterprise");
    lab.mark("trace-cursor-setup");
    let mut h = accounts::adopt(&lab, "cursor");
    let setup = accounts::verified(&mut h, &lab, "cursor");
    h.accept(accounts::select(&setup, "cursor"));
    lab.mark("hold-cursor-turn");
    h.queue("invoice testing");
    let live = held_sample(&mut h, &lab);
    let before = count(&lab, "cursor/list_available_models");
    let opened = count(&lab, "open");
    let prepare = json!({"op":"prepare_prompt_suggestion","target":main_target(&live)});
    for _ in 0..2 {
        let reply = h.ask(prepare.clone());
        assert_eq!(reply["value"], json!({}), "{reply}");
    }
    h.until(|_| count(&lab, "cursor/list_available_models") > before);
    assert_eq!(count(&lab, "open"), opened);
    assert_eq!(lab.inputs(), ["invoice testing"]);

    lab.mark("predict-only");
    release(&lab, "hold-cursor-turn");
    let idle = h.idle();
    let a = agent(&idle, "main");
    let answer = a["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rev()
        .find(|m| m["role"] == "assistant")
        .unwrap();
    let request =
        json!({"op":"read_prompt_suggestion","target":a["target"],"answer_id":answer["id"]});
    let predicted = h.ask(request.clone());
    assert_eq!(
        predicted["value"]["text"], "How should we test the invoice totals?",
        "{predicted}"
    );
    assert!(h.ask(request)["value"]["text"].is_null());
    assert_eq!(count(&lab, "open"), opened + 1);
    assert_eq!(
        count(&lab, "cursor/list_available_models"),
        before + 1,
        "no second setup"
    );
    assert_eq!(lab.inputs().len(), 2);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic peers"]
fn cursor_native_hint_or_explicit_withdrawal_prevents_an_extra_prediction() {
    let lab = Lab::new();
    lab.mark("enterprise");
    lab.mark("trace-cursor-setup");
    let mut h = accounts::adopt(&lab, "cursor");
    let setup = accounts::verified(&mut h, &lab, "cursor");
    h.accept(accounts::select(&setup, "cursor"));
    for (n, text) in ["native offer", "native withdrawal"]
        .into_iter()
        .enumerate()
    {
        h.queue(text);
        let idle = h.idle();
        let a = agent(&idle, "main");
        if n == 0 {
            assert_eq!(offer(&idle)["text"], "Inspect the latest patch.");
        } else {
            assert!(offer(&idle).is_null());
        }
        let answer = a["messages"]
            .as_array()
            .unwrap()
            .iter()
            .rev()
            .find(|m| m["role"] == "assistant")
            .unwrap();
        let request =
            json!({"op":"read_prompt_suggestion","target":a["target"],"answer_id":answer["id"]});
        let before = count(&lab, "initialize");
        assert!(before > 0, "the original session must have initialized");
        assert!(h.ask(request)["value"]["text"].is_null());
        assert_eq!(count(&lab, "initialize"), before);
        assert_eq!(lab.inputs().len(), n + 1);
    }
    h.quit();
    lab.no_children();
}
