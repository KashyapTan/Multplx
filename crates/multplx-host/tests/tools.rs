//! Typed calls from authenticated synthetic sessions. No provider or live home.
use multplx_host::protocol::{Agent, Evidence, Snapshot};
use multplx_host::store::{Domain, Home, Store, StoreError};
use multplx_host::tools::{Action, dispatch, instructions, request_id, schemas};
use serde::{Deserialize, Serialize};
use serde_json::{Value, json};

fn agent(id: &str, parent: Option<&str>, role: &str, project: Option<&str>) -> Agent {
    serde_json::from_value(json!({
        "target":{"home_id":format!("home-{id}"),"owner_id":"private-owner","epoch":1,
          "conversation_id":id,"task_id":id,"attempt_id":"attempt","generation":2,"revision":3,
          "execution_id":"private-execution","session_id":"private-session","turn_id":"private-turn"},
        "name":id,"parent_id":parent,"role":role,"project_id":project,
        "provider":"codex","state":"busy","messages":[{"id":"1","role":"user","status":"sent","text":"private-transcript"}]
    })).unwrap()
}

fn fixture() -> Snapshot {
    let agents = [
        agent("main", None, "orchestrator", None),
        agent("lead", Some("main"), "coordinator", Some("p")),
        agent("task", Some("lead"), "researcher", Some("p")),
        agent("sibling", Some("main"), "implementer", Some("q")),
    ];
    serde_json::from_value(json!({
        "owner_id":"private-owner","home_id":"home-main","cursor":1,"service":"foreground","read_only":false,
        "observed_at_ms":17,"agents":agents,
        "providers":[{"id":"codex","models":["supported"],"state":"connected","account":"private-account","login_url":"private-url"}],
        "projects":[{"id":"p","name":"Assigned","path":"private-path"},{"id":"q","name":"Other","path":"private-path"}],
        "questions":[
            {"id":"q1","text":"Need scope","kind":"question","target":agents[2].target,"status":"pending"},
            {"id":"q2","text":"private-approval","kind":"permission","target":agents[2].target,"status":"pending"},
            {"id":"q3","text":"private-question","kind":"question","target":agents[3].target,"status":"pending"}
        ],
        "evidence":[{"id":"ev1","summary":"Research artifact","target":agents[2].target,"path":"private-path","verified":true}]
    })).unwrap()
}

fn call(s: &Snapshot, index: usize, name: &str, args: Value) -> Result<Action, String> {
    dispatch(s, &s.agents[index].target, "provider-call", name, args).map(|i| i.action)
}

fn inspect(s: &Snapshot, actor: usize) -> Value {
    let Action::Inspect(view) = call(s, actor, "mx_inspect", json!({})).unwrap() else {
        panic!()
    };
    view
}
fn child(s: &Snapshot, actor: usize, id: &str) -> Value {
    inspect(s, actor)["agents"]
        .as_array()
        .unwrap()
        .iter()
        .find(|a| a["task"] == id)
        .unwrap()["binding"]
        .clone()
}

#[test]
fn side_chat_is_not_a_delegation_role_or_a_child_binding() {
    let mut s = fixture();
    let mut side = agent("side-123", Some("main"), "side_chat", None);
    side.target.task_id = "side_chat".into();
    side.target.home_id = s.home_id.clone();
    let before = inspect(&s, 0);
    // Even an incorrectly mixed UI projection must not confer a binding.
    s.agents.push(side);
    assert_eq!(inspect(&s, 0), before);
    assert!(call(&s, 4, "mx_inspect", json!({})).is_err());
    assert!(
        call(
            &s,
            0,
            "mx_delegate",
            json!({"items":[{
                "id":"extra","role":"side_chat","name":"Side","text":"Read"
            }]})
        )
        .is_err()
    );
    let tools = schemas("side_chat");
    assert_eq!(tools.len(), 1);
    assert_eq!(tools[0]["name"], "mx_application");
    let help = tools[0]["description"].as_str().unwrap();
    assert!(help.contains("read_chat_reference"));
    assert!(!help.contains("peer") && !help.contains("discover"));
}

#[test]
fn role_scoped_bootstrap_and_inspection_share_only_needed_data() {
    let mut s = fixture();
    for (i, expected) in [
        "main orchestrator",
        "assigned domain",
        "Research",
        "Implement",
    ]
    .iter()
    .enumerate()
    {
        let boot = instructions(&s, &s.agents[i].target, "accepted work").unwrap();
        assert!(
            boot.contains(expected)
                && boot.contains("accepted work")
                && boot.contains("Only humans merge")
        );
        assert!(
            boot.contains("When delegating and accepting results, check the full current request")
        );
        assert!(
            boot.contains("keep applicable choices and drop earlier filters that no longer apply")
        );
        for secret in [
            "private-session",
            "private-turn",
            "private-owner",
            "private-execution",
            "private-account",
            "private-url",
            "private-approval",
            "private-path",
            "private-transcript",
        ] {
            assert!(!boot.contains(secret));
        }
    }
    s.agents[2].role = "reviewer".into();
    let view = inspect(&s, 1);
    assert_eq!(view["agents"].as_array().unwrap().len(), 2);
    assert_eq!(view["questions"].as_array().unwrap().len(), 1);
    assert_eq!(view["recent_evidence"][0]["id"], "ev1");
    assert_eq!(view["projects"].as_array().unwrap().len(), 1);
    assert!(!view.to_string().contains("private-question"));
    assert!(child(&s, 0, "task").is_null());
    assert!(child(&s, 1, "task").is_string());
    s.agents[2].target.session_id = None;
    s.agents[2].target.turn_id = None;
    s.agents[2].state = "starting".into();
    assert!(
        instructions(&s, &s.agents[2].target, "review")
            .unwrap()
            .contains("Review the assigned")
    );
    assert!(call(&s, 2, "mx_inspect", json!({})).is_err());
}

#[test]
fn schemas_reject_authority_and_operator_fields_even_for_the_main_agent() {
    assert!(schemas("unknown").is_empty());
    let s = fixture();
    for (i, a) in s.agents.iter().enumerate() {
        for spec in schemas(&a.role) {
            let name = spec["name"].as_str().unwrap();
            let shape = &spec["inputSchema"];
            assert_eq!(shape["additionalProperties"], false);
            for key in [
                "actor",
                "target",
                "session_id",
                "role",
                "owner_id",
                "parent_id",
                "attempt_id",
                "token",
                "verified",
                "allow",
                "mode",
                "path",
            ] {
                assert!(shape["properties"].get(key).is_none());
            }
            assert!(call(&s, i, name, json!({"actor":"main"})).is_err());
        }
    }
    for op in [
        "mx_answer",
        "mx_decide",
        "mx_merge",
        "mx_steer",
        "mx_native_delegate",
        "mx_shell",
        "mx_report_status",
        "mx_start_hold",
    ] {
        assert!(call(&s, 0, op, json!({})).is_err());
    }
    for args in [
        json!({"text":"q","revision":1}),
        json!({"text":"q","parent_id":"sibling"}),
        json!({"text":"  "}),
        json!({"text":"x".repeat(2049)}),
        json!([]),
    ] {
        assert!(call(&s, 2, "mx_ask", args).is_err());
    }
}

#[test]
fn lineage_and_exact_execution_fence_calls() {
    let actor = fixture().agents[2].target.clone();
    for change in 0..15 {
        let mut s = fixture();
        match change {
            0 => s.read_only = true,
            1 => s.owner_id = "replacement".into(),
            2 => s.agents[2].target.turn_id = Some("another".into()),
            3 => s.agents[2].target.execution_id = "other".into(),
            4 => s.agents[1].parent_id = Some("task".into()),
            5 => s.agents[1].parent_id = None,
            6 => s.agents[0].role = "researcher".into(),
            7 => s.agents[2].role = "orchestrator".into(),
            8 => s.agents[1].target.epoch += 1,
            9 => s.agents[2].archived = true,
            10 => s.agents[2].paused = true,
            11 => s.agents[2].state = "uncertain".into(),
            12 => s.agents[2].target.revision += 1,
            13 => s.agents.push(s.agents[2].clone()),
            _ => s.agents[3].target.conversation_id = "task".into(),
        }
        assert!(
            dispatch(&s, &actor, "call", "mx_inspect", json!({})).is_err(),
            "case {change}"
        );
    }
}

#[test]
fn recipient_is_an_exact_current_direct_child() {
    let mut s = fixture();
    let token = child(&s, 1, "task");
    let args = json!({"binding":token,"text":"message"});
    assert_eq!(
        call(&s, 1, "mx_send", args.clone()).unwrap(),
        Action::Send {
            target: s.agents[2].target.clone(),
            text: "message".into()
        }
    );
    for i in [0, 2, 3] {
        assert!(call(&s, i, "mx_send", args.clone()).is_err());
    }
    for change in 0..6 {
        let mut next = s.clone();
        let t = &mut next.agents[2].target;
        match change {
            0 => t.turn_id = Some("turn-b".into()),
            1 => t.generation += 1,
            2 => t.revision += 1,
            3 => t.execution_id = "e2".into(),
            4 => t.session_id = Some("different".into()),
            _ => next.agents[2].parent_id = Some("sibling".into()),
        }
        assert!(call(&next, 1, "mx_send", args.clone()).is_err());
    }
    assert!(call(&s, 1, "mx_revise", args.clone()).is_err());
    assert!(call(&s, 1, "mx_cleanup", json!({"binding":token})).is_err());
    s.agents[2].target.turn_id = None;
    s.agents[2].state = "idle".into();
    assert!(matches!(
        call(
            &s,
            1,
            "mx_revise",
            json!({"binding":child(&s,1,"task"),"text":"change"})
        ),
        Ok(Action::Revise { .. })
    ));
    s.agents[2].state = "completed".into();
    let token = child(&s, 1, "task");
    assert!(matches!(
        call(&s, 1, "mx_cleanup", json!({"binding":token})),
        Ok(Action::Cleanup { .. })
    ));
    assert!(matches!(
        call(
            &s,
            1,
            "mx_deliver",
            json!({"binding":token,"text":"accepted"})
        ),
        Ok(Action::Deliver { .. })
    ));
    assert!(call(&s, 1, "mx_send", json!({"binding":token,"text":"nudge"})).is_err());
    s.agents[2].state = "uncertain".into();
    assert!(call(&s, 1, "mx_cleanup", json!({"binding":child(&s,1,"task")})).is_err());
}

#[test]
fn project_names_in_a_brief_never_bind_a_project_free_coordinator() {
    let mut s = fixture();
    s.agents.truncate(2);
    s.agents[1].project_id = None;
    s.questions.clear();
    s.evidence.clear();
    let brief = "Arrange independent checks for p and q.";
    let boot = instructions(&s, &s.agents[1].target, brief).unwrap();
    assert!(boot.contains(brief));
    assert_eq!(inspect(&s, 1)["projects"], json!([]));
    let check = |id: &str| json!({"id":id,"role":"researcher","name":"Check","text":"Verify","project_id":id});
    for id in ["p", "q", "unknown"] {
        let denied = call(&s, 1, "mx_delegate", json!({"items":[check(id)]})).unwrap_err();
        assert_eq!(
            denied,
            "This assignment has no project. Ask your parent to delegate the project work separately."
        );
    }
    assert!(boot.contains("A project-free coordinator cannot delegate project work"));
    let main = instructions(&s, &s.agents[0].target, brief).unwrap();
    assert!(main.contains("separate worker or coordinator for each project"));
    assert!(main.contains("project-free dependent with depends_on"));
    let tools = schemas("orchestrator");
    let delegate = tools.iter().find(|t| t["name"] == "mx_delegate").unwrap();
    let project =
        &delegate["inputSchema"]["properties"]["items"]["items"]["properties"]["project_id"];
    assert!(
        project["description"]
            .as_str()
            .unwrap()
            .contains("mx_inspect.projects")
    );
    let combine = json!({"id":"summary","role":"researcher","name":"Summary","text":"Combine","depends_on":["p","q"]});
    let Action::ScheduleBatch { items, schedule } = call(
        &s,
        0,
        "mx_delegate",
        json!({"items":[check("p"),check("q"),combine]}),
    )
    .unwrap() else {
        panic!()
    };
    assert_eq!(items[0].project_id.as_deref(), Some("p"));
    assert_eq!(items[1].project_id.as_deref(), Some("q"));
    assert!(items[2].project_id.is_none());
    assert!(schedule[0].prerequisites.is_empty() && schedule[1].prerequisites.is_empty());
    assert_eq!(schedule[2].prerequisites, [0, 1]);
}

#[test]
fn delegation_keeps_timers_separate_from_worker_results() {
    let s = fixture();
    for (index, agent) in s.agents.iter().enumerate() {
        let tools = schemas(&agent.role);
        let delegate = tools.iter().find(|t| t["name"] == "mx_delegate").unwrap();
        let item = &delegate["inputSchema"]["properties"]["items"]["items"];
        let help = item["properties"]["hold_seconds"]["description"]
            .as_str()
            .unwrap();
        assert!(help.contains("elapsed time only") && help.contains("worker result"));
        let Action::Batch(items) = call(
            &s,
            index,
            "mx_delegate",
            json!({"items":[
                {"id":"read","name":"Read","role":"researcher","text":"Report an observation after a pause"},
                {"id":"timer","name":"Timer","role":"researcher","text":"Measure elapsed time","hold_seconds":5}
            ]}),
        ).unwrap() else {
            panic!()
        };
        assert_eq!(items[0].hold_seconds, 0);
        assert_eq!(items[1].hold_seconds, 5);
    }
}

#[test]
fn nested_batches_keep_scope_and_provider_and_reject_identity_injection() {
    let s = fixture();
    let mut item = json!({"id":"facts","name":"Research","role":"researcher","provider":"codex","model":"supported","text":"Find dates","hold_seconds":120});
    for i in 0..4 {
        let Action::Batch(items) = call(&s, i, "mx_delegate", json!({"items":[item]})).unwrap()
        else {
            panic!()
        };
        assert_eq!(items[0].model, "supported");
        assert_eq!(items[0].hold_seconds, 120);
        assert!(items[0].project_id.is_none());
    }
    assert!(call(&s, 1, "mx_delegate", json!({"items":[item,item]})).is_err());
    for (k, v) in [
        ("hold_seconds", json!(86401)),
        ("id", json!("../path")),
        ("id", json!("main")),
        ("role", json!("orchestrator")),
        ("parent_id", json!("main")),
        ("native", json!(true)),
        ("provider", json!(["codex"])),
        ("role", json!("coordinator")),
        ("project_id", json!("q")),
    ] {
        let mut bad = item.clone();
        bad[k] = v;
        assert!(call(&s, 1, "mx_delegate", json!({"items":[bad]})).is_err());
    }
    item["role"] = json!("implementer");
    item["hold_seconds"] = json!(0);
    assert!(call(&s, 1, "mx_delegate", json!({"items":[item]})).is_err());
    item["project_id"] = json!("p");
    assert!(call(&s, 1, "mx_delegate", json!({"items":[item]})).is_ok());
    assert!(call(&s, 3, "mx_delegate", json!({"items":[item]})).is_err());
}

#[test]
fn human_questions_waits_holds_and_answers_are_distinct() {
    let s = fixture();
    assert!(matches!(
        call(&s, 2, "mx_ask", json!({"text":"Which project?"})),
        Ok(Action::Ask { .. })
    ));
    assert!(matches!(
        call(
            &s,
            2,
            "mx_reply",
            json!({"answer_message_id":"a","text":"Received"})
        ),
        Ok(Action::Reply { .. })
    ));
    assert_eq!(
        call(&s, 2, "mx_wait", json!({"trigger":"q","deadline_ms":120})).unwrap(),
        Action::Wait {
            trigger: "q".into(),
            deadline_ms: Some(120)
        }
    );
    assert!(call(&s, 2, "mx_wait", json!({"trigger":"q","deadline_ms":-1})).is_err());
    assert_eq!(
        call(&s, 2, "mx_start_hold", json!({})).unwrap(),
        Action::StartHold
    );
    assert!(call(&s, 2, "mx_start_hold", json!({"seconds":1})).is_err());
    assert!(call(&s, 3, "mx_start_hold", json!({})).is_err());
}

#[test]
fn completion_requires_the_owners_verified_current_evidence() {
    let mut s = fixture();
    let done = json!({"status":"done","text":"Ready","evidence_id":"ev1"});
    assert!(matches!(
        call(&s, 2, "mx_report_status", done.clone()),
        Ok(Action::Report { .. })
    ));
    for bad in [
        json!({"status":"done","text":"Ready"}),
        json!({"status":"progress","text":"bad\ntext"}),
        json!({"status":"failed","text":"Failed","evidence_id":"ev1"}),
        json!({"status":"merged","text":"Ready"}),
    ] {
        assert!(call(&s, 2, "mx_report_status", bad).is_err());
    }
    assert!(call(&s, 1, "mx_report_status", done.clone()).is_err());
    s.evidence[0].verified = false;
    assert!(call(&s, 2, "mx_report_status", done.clone()).is_err());
    s.evidence[0].verified = true;
    let Evidence {
        target: Some(t), ..
    } = &mut s.evidence[0]
    else {
        panic!()
    };
    t.turn_id = Some("old".into());
    assert!(call(&s, 2, "mx_report_status", done).is_err());
    let evidence =
        json!({"summary":"Changed file","checks":["passed: cargo test"],"commit":"a".repeat(40)});
    assert!(matches!(
        call(&s, 3, "mx_record_evidence", evidence.clone()),
        Ok(Action::Record { .. })
    ));
    assert!(call(&s, 2, "mx_record_evidence", evidence).is_err());
    let report = json!({"summary":"Findings","artifact":"Original findings"});
    assert!(matches!(
        call(&s, 2, "mx_record_evidence", report.clone()),
        Ok(Action::Record { .. })
    ));
    assert!(call(&s, 3, "mx_record_evidence", report).is_err());
}

#[derive(Clone, Serialize, Deserialize)]
struct Writes {
    root: String,
    questions: Vec<String>,
}
impl Domain for Writes {
    fn homes(&self) -> Vec<Home> {
        vec![Home {
            id: self.root.clone(),
            generation: 1,
            parent: None,
        }]
    }
}

#[test]
fn restart_resolves_receipt_without_repeating_the_effect() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("isolated");
    let mut store = Store::open(&path, |lease| Writes {
        root: lease.root_id.clone(),
        questions: vec![],
    })
    .unwrap();
    let mut s = fixture();
    s.home_id = store.lease().root_id.clone();
    s.owner_id = store.lease().owner_id.clone();
    s.agents.truncate(1);
    s.agents[0].target.home_id = s.home_id.clone();
    s.agents[0].target.owner_id = s.owner_id.clone();
    let actor = &s.agents[0].target;
    let args = json!({"text":"Need scope"});
    let intent = ("mx_ask", &args);
    let key = request_id(actor, "stable-id");
    assert_eq!(store.lookup(&key, &intent).unwrap(), None);
    let request = dispatch(&s, actor, "stable-id", "mx_ask", args.clone()).unwrap();
    assert_eq!(request.id, key);
    let Action::Ask { text, choices } = request.action else {
        panic!()
    };
    let mut next = store.state().clone();
    assert!(choices.is_empty());
    next.questions.push(text);
    let receipt = store
        .accept(&key, &intent, next, "saved", "accepted")
        .unwrap();
    drop(store);
    let store = Store::<Writes>::open(&path, |_| panic!()).unwrap();
    let mut resumed = actor.clone();
    resumed.owner_id = store.lease().owner_id.clone();
    resumed.epoch = store.lease().epoch;
    resumed.execution_id = "next-execution".into();
    resumed.turn_id = Some("next-turn".into());
    let key = request_id(&resumed, "stable-id");
    assert_eq!(store.lookup(&key, &intent).unwrap(), Some(receipt));
    assert!(matches!(
        store.lookup(&key, &("mx_ask", json!({"text":"Changed"}))),
        Err(StoreError::Conflict)
    ));
    assert_eq!(store.state().questions, ["Need scope"]);
    resumed.revision += 1;
    assert_ne!(key, request_id(&resumed, "stable-id"));
}

#[test]
fn cancel_and_read_evidence_are_separate_direct_child_actions() {
    let mut s = fixture();
    let token = child(&s, 1, "task");
    let cancel = json!({"binding":token});
    let read = json!({"binding":token,"evidence_id":"ev1"});
    assert_eq!(
        call(&s, 1, "mx_cancel", cancel.clone()).unwrap(),
        Action::Cancel {
            target: s.agents[2].target.clone()
        }
    );
    assert!(matches!(
        call(&s, 1, "mx_read_evidence", read.clone()),
        Ok(Action::ReadEvidence { .. })
    ));
    assert!(call(&s, 0, "mx_cancel", cancel).is_err());
    assert!(call(&s, 0, "mx_read_evidence", read.clone()).is_err());
    s.evidence[0].target.as_mut().unwrap().revision += 1;
    assert!(call(&s, 1, "mx_read_evidence", read).is_err());
    let batch =
        json!({"items":[{"id":"dates","name":"dates","role":"researcher","text":"Check date"}]});
    let Action::Batch(items) = call(&s, 1, "mx_delegate", batch).unwrap() else {
        panic!()
    };
    assert!(items[0].provider.is_empty() && items[0].model.is_empty());
}

#[test]
fn invalid_call_identity_or_oversized_context_is_refused() {
    let mut s = fixture();
    let actor = s.agents[2].target.clone();
    for id in ["", " ", "line\nfeed", &"a".repeat(513)] {
        assert!(dispatch(&s, &actor, id, "mx_inspect", json!({})).is_err());
    }
    assert!(instructions(&s, &actor, &"a".repeat(128 * 1024 + 1)).is_err());
    s.questions[0].text = "a".repeat(128 * 1024);
    assert!(call(&s, 2, "mx_inspect", json!({})).is_err());
}

#[test]
fn schedule_edges_can_only_reference_this_batch() {
    let s = fixture();
    let mut args = json!({"items":[
        {"id":"write","name":"write","role":"researcher","text":"Summarize","priority":-1,"depends_on":["read"]},
        {"id":"read","name":"read","role":"researcher","text":"Read inputs","priority":32}
    ]});
    let Action::ScheduleBatch { items, schedule } =
        call(&s, 1, "mx_delegate", args.clone()).unwrap()
    else {
        panic!()
    };
    assert_eq!(items.len(), schedule.len());
    assert_eq!(schedule[0].prerequisites, [1]);
    assert_eq!(schedule[0].priority, -1);
    assert_eq!(schedule[1].priority, 32);
    for bad in [
        json!(["write"]),
        json!(["read", "read"]),
        json!(["sibling"]),
        json!([0]),
    ] {
        args["items"][0]["depends_on"] = bad;
        assert!(call(&s, 1, "mx_delegate", args.clone()).is_err());
    }
    args["items"][0]["depends_on"] = json!([]);
    args["items"][1]["priority"] = json!(33);
    assert!(call(&s, 1, "mx_delegate", args).is_err());
}

#[test]
fn question_choices_are_optional_bounded_text_for_every_role() {
    let s = fixture();
    for (index, agent) in s.agents.iter().enumerate() {
        let inventory = schemas(&agent.role);
        let spec = &inventory.iter().find(|v| v["name"] == "mx_ask").unwrap()["inputSchema"];
        assert_eq!(spec["required"], json!(["text"]));
        let labels = &spec["properties"]["choices"];
        assert_eq!(labels["minItems"], 2);
        assert_eq!(labels["maxItems"], 6);
        assert_eq!(labels["items"]["type"], "string");
        let choices = vec!["Yes".to_owned(), "é".repeat(64)];
        assert_eq!(
            call(
                &s,
                index,
                "mx_ask",
                json!({"text":"Which?","choices":choices})
            )
            .unwrap(),
            Action::Ask {
                text: "Which?".into(),
                choices
            }
        );
        assert!(
            instructions(&s, &agent.target, "Resolve dates")
                .unwrap()
                .contains("custom answer")
        );
    }
    for bad in [
        json!(null),
        json!("A"),
        json!([]),
        json!(["A"]),
        json!(["A", "B", "C", "D", "E", "F", "G"]),
        json!(["A",{"label":"B","command":"approve"}]),
        json!(["A", 42]),
        json!(["A", ""]),
        json!(["A", "a"]),
        json!(["One Day", "one  day"]),
        json!(["A", " B"]),
        json!(["A", "B\nC"]),
        json!(["A", "B\u{202e}C"]),
        json!(["A", "é".repeat(65)]),
    ] {
        assert!(
            call(&s, 2, "mx_ask", json!({"text":"Which?","choices":bad})).is_err(),
            "{bad}"
        );
    }
    assert!(
        call(
            &s,
            2,
            "mx_ask",
            json!({"text":"Which?","choices":["A","B"],"allow_custom":false})
        )
        .is_err()
    );
}

#[test]
fn earlier_evidence_guides_only_its_current_open_assignment() {
    let mut s = fixture();
    let guided = |s: &Snapshot| {
        instructions(s, &s.agents[2].target, "accepted work")
            .unwrap()
            .contains("completion_guidance")
    };
    assert!(!guided(&s));
    s.agents[2].target.execution_id = "new".into();
    s.agents[2].state = "starting".into();
    assert!(guided(&s));
    s.agents[2].state = "busy".into();
    let view = inspect(&s, 2);
    let hint = view["completion_guidance"].as_str().unwrap();
    assert!(hint.contains("mx_record_evidence") && hint.contains("mx_reply"));
    assert_eq!(view["questions"][0]["id"], "q1");
    assert_eq!(view["questions"][0]["status"], "pending");
    assert!(!view.to_string().contains("private-execution"));
    for i in [0, 1, 3] {
        assert!(inspect(&s, i)["completion_guidance"].is_null());
    }
    for state in ["cancelled", "failed", "completed", "blocked", "interrupted"] {
        let mut closed = s.clone();
        closed.agents[2].state = state.into();
        assert!(!guided(&closed));
        assert!(call(&closed, 2, "mx_inspect", json!({})).is_err());
    }
    for field in [
        "home_id",
        "conversation_id",
        "task_id",
        "attempt_id",
        "generation",
        "revision",
    ] {
        let mut stale = s.clone();
        let mut evidence = serde_json::to_value(&s.evidence[0]).unwrap();
        let value = &mut evidence["target"][field];
        *value = if value.is_number() {
            json!(99)
        } else {
            json!("other")
        };
        stale.evidence[0] = serde_json::from_value(evidence).unwrap();
        assert!(!guided(&stale), "{field}");
    }
    s.evidence[0].verified = false;
    assert!(!guided(&s));
}

#[test]
fn coordinator_guidance_survives_many_child_reports_and_clears_on_fresh_evidence() {
    let mut s = fixture();
    let mut previous = s.evidence[0].clone();
    previous.id = "coordinator".into();
    previous.target = Some(s.agents[1].target.clone());
    s.evidence.insert(0, previous);
    s.agents[1].target.execution_id = "new".into();
    for i in 2..=33 {
        let mut item = s.evidence[1].clone();
        item.id = format!("ev{i}");
        s.evidence.push(item);
    }
    let view = inspect(&s, 1);
    assert!(view["completion_guidance"].is_string());
    assert_eq!(view["recent_evidence"].as_array().unwrap().len(), 32);
    let mut fresh = s.evidence[0].clone();
    fresh.id = "updated".into();
    fresh.target = Some(s.agents[1].target.clone());
    s.evidence.push(fresh);
    assert!(inspect(&s, 1)["completion_guidance"].is_null());
}

#[test]
fn one_assignment_owns_each_clarification_without_matching_question_text() {
    let mut s = fixture();
    // Same words, independent assignments and projects. Neither owner can
    // inspect the other project's question or acknowledge it by proxy.
    let text = "How should a missing status be counted?";
    s.questions[0].text = text.into();
    s.questions[2].text = text.into();
    let root = inspect(&s, 0);
    let questions = root["questions"].as_array().unwrap();
    assert_eq!(questions.len(), 2);
    assert!(questions.iter().all(|q| q["answer_route"] == "descendant"));
    assert_ne!(questions[0]["project_id"], questions[1]["project_id"]);
    for (actor, id) in [(2, "q1"), (3, "q3")] {
        let view = inspect(&s, actor);
        let visible = view["questions"].as_array().unwrap();
        assert_eq!(visible.len(), 1);
        assert_eq!(visible[0]["id"], id);
        assert_eq!(visible[0]["answer_route"], "self");
        assert_eq!(visible[0]["revision"], s.agents[actor].target.revision);
    }
    let boot = instructions(&s, &s.agents[0].target, "Ask in Inbox before coding").unwrap();
    assert!(boot.contains("before delegating that work"));
    assert!(boot.contains("assign the question to that worker"));
    assert!(boot.contains("that child alone asks"));
    let tools = schemas("orchestrator");
    let delegate = tools.iter().find(|t| t["name"] == "mx_delegate").unwrap();
    assert!(
        delegate["description"]
            .as_str()
            .unwrap()
            .contains("user's choice of who asks each question")
    );
    assert!(boot.contains("Different workers may ask independent questions in parallel"));
    assert!(boot.contains("each worker ask directly"));
    s.questions[0].status = "sent".into();
    assert_eq!(inspect(&s, 1)["questions"][0]["answer_route"], "descendant");
    s.questions[0].status = "answered".into();
    assert_eq!(inspect(&s, 1)["questions"], json!([]));
    assert_eq!(inspect(&s, 0)["questions"][0]["id"], "q3");
}

#[test]
fn review_handoff_uses_one_current_direct_implementation_in_scope() {
    let mut s = fixture();
    s.agents[3].state = "completed".into();
    let token = child(&s, 0, "sibling");
    let args = |edge: &Value| {
        json!({"items":[{
        "id":"quality", "name":"Check","text":"Review edge cases",
        "role":"reviewer","depends_on":[edge]}]})
    };
    let Action::ScheduleBatch { items, schedule } =
        call(&s, 0, "mx_delegate", args(&token)).unwrap()
    else {
        panic!()
    };
    assert_eq!(items[0].project_id.as_deref(), Some("q"));
    assert!(schedule[0].prerequisites.is_empty());
    assert!(call(&s, 1, "mx_delegate", args(&token)).is_err());
    assert!(call(&s, 0, "mx_delegate", args(&json!("sibling"))).is_err());
    let mut wrong = args(&token);
    wrong["items"][0]["project_id"] = json!("p");
    assert!(call(&s, 0, "mx_delegate", wrong).is_err());
    let mut other = args(&token);
    other["items"][0]["role"] = json!("researcher");
    assert!(call(&s, 0, "mx_delegate", other).is_err());
    let mut multiple = args(&token);
    multiple["items"][0]["depends_on"] = json!([token, "more"]);
    multiple["items"].as_array_mut().unwrap().push(
        json!({"id":"more","name":"More","role":"implementer","project_id":"q","text":"Implement"}),
    );
    assert!(call(&s, 0, "mx_delegate", multiple).is_err());
    let prompt = instructions(&s, &s.agents[0].target, "Review that work.").unwrap();
    assert!(prompt.contains("direct-child binding from mx_inspect in depends_on"));
    s.agents[3].target.revision += 1;
    assert!(call(&s, 0, "mx_delegate", args(&token)).is_err());
    let token = child(&s, 0, "sibling");
    s.agents[3].archived = true;
    assert!(call(&s, 0, "mx_delegate", args(&token)).is_err());
}

#[test]
fn intentional_no_change_keeps_the_existing_record_format() {
    let s = fixture();
    let args = json!({"summary":"Verified","commit":"a".repeat(40),"checks":["passed: tests"],
       "no_change_reason":"Bereits erledigt."});
    let Action::Record { summary, .. } = call(&s, 3, "mx_record_evidence", args).unwrap() else {
        panic!()
    };
    assert_eq!(summary, "[no-change] Bereits erledigt.\nVerified");
    assert!(
        instructions(&s, &s.agents[3].target, "Check existing behavior.")
            .unwrap()
            .contains("no_change_reason")
    );
    assert!(
        call(
            &s,
            1,
            "mx_record_evidence",
            json!({"summary":"Report","artifact":"Data","no_change_reason":"Unused"})
        )
        .is_err()
    );
}

#[test]
fn library_operations_have_closed_schemas_for_every_role() {
    use multplx_host::tools::LibraryAction;
    let mut s = fixture();
    let id = "a".repeat(64);
    let digest = "b".repeat(64);
    let request =
        json!({"id":id, "tool":"query","arguments":"{\"limit\":1}", "schema_digest":digest});
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "implementer",
        "reviewer",
        "researcher",
    ] {
        let actor = usize::from(role != "orchestrator");
        s.agents[actor].role = role.to_owned();
        assert_eq!(
            call(&s, actor, "mx_list_capabilities", json!({})).unwrap(),
            Action::Library(LibraryAction::Inventory)
        );
        assert_eq!(
            call(
                &s,
                actor,
                "mx_read_skill",
                json!({"id":id,"reference":"guides/notes.md"})
            )
            .unwrap(),
            Action::Library(LibraryAction::Read {
                id: id.clone(),
                reference: Some("guides/notes.md".into())
            })
        );
        assert_eq!(
            call(&s, actor, "mx_list_mcp_tools", json!({"id":id})).unwrap(),
            Action::Library(LibraryAction::List {
                id: id.clone(),
                query: None,
                cursor: None
            })
        );
        assert_eq!(
            call(
                &s,
                actor,
                "mx_list_mcp_tools",
                json!({"id":id,"query":"lookup","cursor":"next"})
            )
            .unwrap(),
            Action::Library(LibraryAction::List {
                id: id.clone(),
                query: Some("lookup".into()),
                cursor: Some("next".into())
            })
        );
        assert_eq!(
            call(&s, actor, "mx_call_mcp", request.clone()).unwrap(),
            Action::Library(LibraryAction::Call {
                id: id.clone(),
                tool: "query".into(),
                arguments: json!({"limit":1}),
                schema_digest: digest.clone()
            })
        );
        for invalid in [
            json!("[]"),
            json!("[{}]"),
            json!("null"),
            json!("invalid"),
            json!({"limit":1}),
            json!("a".repeat(4097)),
        ] {
            let mut input = request.clone();
            input["arguments"] = invalid;
            assert!(call(&s, actor, "mx_call_mcp", input).is_err());
        }
        for field in [
            "approval",
            "url",
            "command",
            "token",
            "env",
            "server",
            "project_id",
        ] {
            let mut input = request.clone();
            input[field] = json!("unexpected");
            assert!(call(&s, actor, "mx_call_mcp", input).is_err());
        }
        assert!(call(&s, actor, "mx_read_skill", json!({"id":"name"})).is_err());
        assert!(
            call(
                &s,
                actor,
                "mx_list_mcp_tools",
                json!({"id":id,"allow":true})
            )
            .is_err()
        );
    }
}

#[test]
fn all_roles_select_only_explicit_image_ids_or_relative_outputs() {
    use multplx_host::tools::{ImageInput, ImageRequest};
    let mut s = fixture();
    let id = "a".repeat(64);
    let show = json!({"action":"show","images":[{"id":id},{"path":"figures/overview.png"}]});
    let legacy = |arguments: &Value| {
        json!({
            "request":json!({"action":"invoke","operation":"chat_images","arguments":arguments}).to_string()
        })
    };
    for role in [
        "orchestrator",
        "coordinator",
        "sub-orchestrator",
        "researcher",
        "reviewer",
        "implementer",
    ] {
        let actor = usize::from(role != "orchestrator");
        s.agents[actor].role = role.into();
        assert_eq!(
            call(&s, actor, "mx_images", json!({"action":"list","offset":32})).unwrap(),
            Action::Images(ImageRequest::List { offset: 32 })
        );
        let expected = Action::Images(ImageRequest::Show(vec![
            ImageInput::Id(id.clone()),
            ImageInput::Path("figures/overview.png".into()),
        ]));
        assert_eq!(
            call(&s, actor, "mx_images", show.clone()).unwrap(),
            expected
        );
        assert!(call(&s, actor, "mx_application", legacy(&show)).is_err());
    }

    for invalid in [
        json!({}),
        json!({"action":"delete"}),
        json!({"action":"list","images":[{"id":id}]}),
        json!({"action":"show"}),
        json!({"action":"show","images":[]}),
        json!({"action":"show","images":[{}]}),
        json!({"action":"show","images":[{"id":id,"path":"output.png"}]}),
        json!({"action":"show","offset":1,"images":[{"id":id}]}),
        json!({"action":"show","images":[{"id":id,"target":"main"}]}),
        json!({"action":"show","images":[{"id":"raw-foreign-id"}]}),
        json!({"action":"show","images":[{"id":"g".repeat(64)}]}),
        json!({"action":"show","images":[{"url":"https://example.invalid"}]}),
        json!({"action":"show","images":[{"path":"/outside/file.png"}]}),
        json!({"action":"show","images":[{"path":"inside/../outside.png"}]}),
        json!({"action":"show","images":[{"path":"bad\nfile.png"}]}),
        json!({"action":"show","images":vec![json!({"id":id});17]}),
    ] {
        assert!(
            call(&s, 0, "mx_images", invalid.clone()).is_err(),
            "{invalid}"
        );
        assert!(
            call(&s, 0, "mx_application", legacy(&invalid)).is_err(),
            "{invalid}"
        );
    }
}

#[test]
fn individual_thread_delegates_only_in_its_scope_and_never_reports_to_main() {
    let mut s = fixture();
    let main = inspect(&s, 0);
    let mut worker = agent("thread-one", None, "worker", Some("p"));
    worker.target.home_id.clone_from(&s.home_id);
    s.agents.push(worker.clone());
    let mut other = agent("thread-two", None, "worker", None);
    other.target.home_id.clone_from(&s.home_id);
    s.agents.push(other);
    assert_eq!(inspect(&s, 0), main);
    let view = inspect(&s, 4);
    assert_eq!(view["agents"].as_array().unwrap().len(), 1);
    assert_eq!(view["agents"][0]["task"], "thread-one");
    assert!(view["agents"][0]["binding"].is_null());
    assert_eq!(view["questions"], json!([]));
    assert_eq!(view["recent_evidence"], json!([]));
    assert_eq!(view["projects"], json!([{"id":"p","name":"Assigned"}]));
    assert_eq!(inspect(&s, 5)["projects"], json!([]));
    assert!(call(&s, 4, "mx_ask", json!({"text":"Choose a scope?"})).is_ok());
    let project = |project| json!({"items":[{"id":"one","role":"researcher","name":"One","text":"Research","project_id":project}]});
    assert!(call(&s, 4, "mx_delegate", project("p")).is_ok());
    assert!(call(&s, 4, "mx_delegate", project("q")).is_err());
    assert!(call(&s, 5, "mx_delegate", project("p")).is_err());
    assert!(call(&s, 4, "mx_wait", json!({"trigger":"first"})).is_ok());
    for (op, args) in [
        (
            "mx_send",
            json!({"binding":child(&s,0,"lead"),"text":"New task"}),
        ),
        ("mx_cancel", json!({"binding":child(&s,0,"lead")})),
        (
            "mx_record_evidence",
            json!({"summary":"Report","artifact":"Work"}),
        ),
        (
            "mx_report_status",
            json!({"status":"progress","text":"Report"}),
        ),
    ] {
        assert!(call(&s, 4, op, args).is_err(), "{op}");
    }
    assert!(
        call(
            &s,
            0,
            "mx_delegate",
            json!({"items":[{"id":"one","role":"worker","name":"One","text":"Work"}]})
        )
        .is_err()
    );
    s.agents
        .push(agent("own", Some("thread-one"), "researcher", Some("p")));
    s.agents.push(agent("deep", Some("own"), "reviewer", None));
    let own = child(&s, 4, "own");
    assert!(own.is_string());
    assert!(child(&s, 4, "deep").is_null());
    assert!(child(&s, 6, "deep").is_string());
    assert_eq!(inspect(&s, 0), main);
    assert_eq!(inspect(&s, 5)["agents"].as_array().unwrap().len(), 1);
    let direct = json!({"binding":own,"text":"Check dates"});
    assert!(call(&s, 4, "mx_send", direct.clone()).is_ok());
    for actor in [0, 1, 5, 6, 7] {
        assert!(call(&s, actor, "mx_send", direct.clone()).is_err());
    }
    for invalid in 0..6 {
        let mut bad = s.clone();
        match invalid {
            0 => bad.agents[4].parent_id = Some("main".into()),
            1 => bad.agents[4].role = "orchestrator".into(),
            2 => bad.agents[4].target.home_id = "other".into(),
            3 => bad.agents[4].target.task_id = "main".into(),
            4 => bad.workspace_session_id = Some("other".into()),
            _ => bad.agents[0].role = "researcher".into(),
        }
        assert!(call(&bad, 4, "mx_inspect", json!({})).is_err(), "{invalid}");
    }
}
