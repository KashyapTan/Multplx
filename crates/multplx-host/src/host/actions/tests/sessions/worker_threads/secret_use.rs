//! Synthetic provider ingress, real application dispatch, private review and
//! one-use provider reply route. Never launches an app, agent or local program.
use super::*;
use crate::providers::{Event, Execution, Observation};
use std::sync::atomic::Ordering;

const VIEWER: &str = "01234567-89ab-cdef-0123-456789abcdef";
const OTHER: &str = "11234567-89ab-cdef-0123-456789abcdef";
const ALIAS: &str = "temp-secret-1234abcd";

fn live(host: &mut Host, actor: &Target, calls: &[&str]) -> impl Fn() -> Option<Control> + use<> {
    let chat = &host.store.state().chats[&actor.conversation_id];
    let (execution, replies) = Execution::pending_tool_fixture(actor, calls);
    let run = Run {
        markdown: Default::default(),
        prompt_suggestions: false,
        thread_title: false,
        suggestion_cancelled: false,
        started: Instant::now(),
        target: actor.clone(),
        provider: chat.agent.provider.clone(),
        execution,
        probe: None,
        seen_account: chat.account.clone(),
        cursor_profile: None,
    };
    host.runs.insert(actor.execution_id.clone(), run);
    host.schedule = false;
    replies
}

fn checked<T>(result: Result<T, Fault>) -> T {
    result.unwrap_or_else(|e| panic!("{} {}", e.0, e.1))
}

fn args(arguments: Value) -> Value {
    json!({"request":json!({"action":"invoke","operation":"use_secret","arguments":arguments}).to_string()})
}

fn invoke(host: &mut Host, actor: &Target, id: &str) -> SecretReview {
    let event = Event::Call {
        id: id.into(),
        name: "mx_application".into(),
        args: args(json!({"alias":ALIAS})),
    };
    assert!(
        host.updates
            .send(Update::Observed(
                actor.execution_id.clone(),
                Observation::Event(event)
            ))
            .is_ok()
    );
    checked(host.pump());
    assert!(
        host.snapshot_for(&actor.conversation_id)
            .secret_requests
            .is_empty()
    );
    let requests = host.snapshot().secret_requests;
    let review = requests
        .into_iter()
        .find(|r| r.target == *actor)
        .expect("pending review");
    assert_eq!(review.phase, SecretPhase::Pending);
    assert_eq!(review.alias, ALIAS);
    assert_eq!(review.principal.len(), 64);
    assert!(review.deadline_ms > now());
    review
}

fn review(host: &mut Host, r: &SecretReview, viewer: &str, mut op: Value) -> Result<Value, Fault> {
    op["actor"] = json!(r.target);
    op["id"] = json!(r.id);
    let frame = json!({
        "v":VERSION, "id":"action", "op":"settings", "target":current(host),
        "action":{"kind":"secret_use","request":op,"viewer":viewer}
    });
    let native = Request::decode(&serde_json::to_vec(&frame).unwrap())?;
    let Reply::Settings { value, .. } = host.handle(&native)? else {
        panic!("unexpected private reply")
    };
    Ok(value)
}

fn claim_review(host: &mut Host, r: &SecretReview, route: &str) -> String {
    let result = checked(review(host, r, VIEWER, json!({"op":"claim","route":route})));
    let claim_id = result["claim_id"].as_str().unwrap();
    assert_eq!(claim_id.len(), 32);
    let snapshot = host.snapshot();
    assert!(
        snapshot
            .secret_requests
            .iter()
            .any(|s| s.id == r.id && s.phase == SecretPhase::Claimed)
    );
    assert!(!serde_json::to_string(&snapshot).unwrap().contains(claim_id));
    claim_id.into()
}

fn assert_status(control: Option<Control>, expected_call: &str, status: &str) {
    let Some(Control::ToolResult { id, result, error }) = control else {
        panic!("missing tool response")
    };
    assert!(!error);
    assert_eq!(id, expected_call);
    assert_eq!(result, json!({"status":status}));
}

#[test]
fn normal_turn_local_claim_is_exclusive_one_use_and_never_journaled() {
    let (_tmp, mut host, main) = fixture();
    let replies = live(&mut host, &main, &["action-one"]);
    let cursor = host.store.cursor();
    let r = invoke(&mut host, &main, "action-one");
    assert_eq!(r.permission, FileAccess::FullAccess);
    assert!(host.bridge_pending(&main));
    assert!(replies().is_none());
    assert!(
        checked(host.call(
            &main,
            "action-one",
            "mx_application",
            args(json!({"alias":ALIAS}))
        ))
        .is_none()
    );
    assert_eq!(host.snapshot().secret_requests.len(), 1);
    let claim = claim_review(&mut host, &r, "local");
    let begin = json!({"op":"begin_local","claim_id":claim});
    let finish = json!({"op":"finish","claim_id":claim,"status":"succeeded"});
    for op in [
        json!({"op":"claim","route":"https"}),
        json!({"op":"decline"}),
        finish.clone(),
    ] {
        assert!(review(&mut host, &r, VIEWER, op).is_err());
    }
    assert!(
        host.take_secret_execution(&main, &r.id, &main, &claim, Some(VIEWER))
            .is_err()
    );
    assert!(review(&mut host, &r, OTHER, begin.clone()).is_err());
    checked(review(&mut host, &r, VIEWER, begin.clone()));
    assert!(host.snapshot().secret_requests[0].deadline_ms > now() + 120_000);
    assert!(review(&mut host, &r, VIEWER, begin).is_err());
    assert!(review(&mut host, &r, OTHER, finish.clone()).is_err());
    assert!(
        review(
            &mut host,
            &r,
            VIEWER,
            json!({"op":"finish","claim_id":claim,"status":"other"})
        )
        .is_err()
    );
    assert_eq!(
        checked(review(&mut host, &r, VIEWER, finish.clone())),
        json!({})
    );
    assert!(review(&mut host, &r, VIEWER, finish).is_err());
    assert_status(replies(), "action-one", "succeeded");
    assert!(replies().is_none());
    assert!(host.snapshot().secret_requests.is_empty());
    assert!(!host.bridge_pending(&main));
    assert!(
        host.call(
            &main,
            "action-one",
            "mx_application",
            args(json!({"alias":ALIAS}))
        )
        .is_err()
    );
    assert!(
        host.call(&main, "action-one", "mx_inspect", json!({}))
            .is_err()
    );
    assert_eq!(host.store.cursor(), cursor);
    let state = serde_json::to_string(host.store.state()).unwrap();
    for text in [ALIAS, &r.id, &claim, &r.principal] {
        assert!(!state.contains(text));
    }
}

#[test]
fn direct_worker_and_delegated_child_require_the_exact_requester() {
    for delegated in [false, true] {
        let (_tmp, mut host, main) = fixture();
        let worker = if delegated {
            delegate(&mut host, &main)
        } else {
            apply(&mut host, &thread("one", &main, None));
            let worker = host.snapshot().agents.remove(1).target;
            apply(&mut host, &send("go", &worker, "Check my saved action"));
            worker
        };
        let worker = start(&mut host, worker);
        let replies = live(&mut host, &worker, &["one", "two"]);
        let r = invoke(&mut host, &worker, "one");
        let mut stale = r.clone();
        stale.target = main.clone();
        assert!(
            review(
                &mut host,
                &stale,
                VIEWER,
                json!({"op":"claim","route":"https"})
            )
            .is_err()
        );
        stale.target = worker.clone();
        stale.target.revision += 1;
        assert!(review(&mut host, &stale, VIEWER, json!({"op":"decline"})).is_err());
        checked(review(&mut host, &r, VIEWER, json!({"op":"decline"})));
        assert_status(replies(), "one", "declined");
        let again = invoke(&mut host, &worker, "two");
        assert_eq!(r.principal, again.principal);
        assert_ne!(r.id, again.id);
        checked(review(
            &mut host,
            &again,
            VIEWER,
            json!({"op":"unavailable"}),
        ));
        assert_status(replies(), "two", "unavailable");
    }
}

#[test]
fn detach_timeout_and_session_switch_invalidate_only_authorized_requests() {
    let (_tmp, mut host, main) = fixture();
    let replies = live(&mut host, &main, &["first", "second", "third", "fourth"]);
    let r = invoke(&mut host, &main, "first");
    host.secrets.expire_fixture(&r.id);
    assert!(review(&mut host, &r, VIEWER, json!({"op":"claim","route":"https"})).is_err());
    host.last_tick = Instant::now() - Duration::from_secs(1);
    checked(host.timers());
    assert_status(replies(), "first", "unavailable");
    let r = invoke(&mut host, &main, "second");
    let claim = claim_review(&mut host, &r, "https");
    let finish = json!({"op":"finish","status":"succeeded","claim_id":claim});
    let (active, attested) =
        checked(host.take_secret_execution(&main, &r.id, &main, &claim, Some(VIEWER)));
    assert!(active.load(Ordering::Acquire) && !attested.load(Ordering::Acquire));
    assert!(review(&mut host, &r, VIEWER, finish.clone()).is_err());
    for viewer in [OTHER, VIEWER] {
        apply(
            &mut host,
            &request(
                "close",
                Command::ReleaseWidgetViewer {
                    viewer: Some(viewer.into()),
                },
            ),
        );
        assert_eq!(active.load(Ordering::Acquire), viewer != VIEWER);
    }
    assert_status(replies(), "second", "unavailable");
    attested.store(true, Ordering::Release);
    assert!(review(&mut host, &r, VIEWER, finish).is_err());
    let r = invoke(&mut host, &main, "third");
    claim_review(&mut host, &r, "local");
    host.secrets.expire_fixture(&r.id);
    checked(host.reconcile_secrets());
    assert_status(replies(), "third", "unavailable");
    let r = invoke(&mut host, &main, "fourth");
    let id = claim_review(&mut host, &r, "local");
    apply(&mut host, &create("other", &main));
    assert_status(replies(), "fourth", "unavailable");
    assert!(host.snapshot().secret_requests.is_empty());
    assert!(
        review(
            &mut host,
            &r,
            VIEWER,
            json!({"op":"begin_local","claim_id":id})
        )
        .is_err()
    );
}

#[test]
fn role_mode_and_account_are_rechecked_before_dispatch_and_completion() {
    let (_tmp, mut host, main) = fixture();
    let replies = live(&mut host, &main, &["one", "two"]);
    let r = invoke(&mut host, &main, "one");
    let id = claim_review(&mut host, &r, "local");
    let run = host.runs.get_mut(&main.execution_id).unwrap();
    let original = run.seen_account.replace("different".into());
    assert!(
        review(
            &mut host,
            &r,
            VIEWER,
            json!({"op":"begin_local","claim_id":id})
        )
        .is_err()
    );
    checked(host.reconcile_secrets());
    assert_status(replies(), "one", "unavailable");
    host.runs.get_mut(&main.execution_id).unwrap().seen_account = original;
    let r = invoke(&mut host, &main, "two");
    let id = claim_review(&mut host, &r, "local");
    checked(review(
        &mut host,
        &r,
        VIEWER,
        json!({"op":"begin_local","claim_id":id}),
    ));
    let mut state = host.store.state().clone();
    state.chat(&main).unwrap().assigned_permission = Some(FileAccess::ReadOnly);
    host.store.commit(state).unwrap();
    assert!(
        review(
            &mut host,
            &r,
            VIEWER,
            json!({"op":"finish","claim_id":id,"status":"succeeded"})
        )
        .is_err()
    );
    checked(host.reconcile_secrets());
    assert_status(replies(), "two", "unavailable");
    let reply = checked(host.call(
        &main,
        "readonly",
        "mx_application",
        args(json!({"alias":ALIAS})),
    ));
    assert_eq!(reply, Some(json!({"status":"unavailable"})));
    assert!(host.snapshot().secret_requests.is_empty());
}

#[test]
fn only_an_exact_alias_enters_native_review_and_side_chat_has_no_route() {
    let (_tmp, mut host, main) = fixture();
    let _replies = live(&mut host, &main, &["one"]);
    for value in [
        json!({}),
        json!({"alias":"coo-kie"}),
        json!({"alias":"work "}),
        json!({"alias":"secret-1234ABCD"}),
        json!({"alias":"temp-temp-test"}),
        json!({"alias":"work-02"}),
        json!({"alias":"work-130"}),
        json!({"alias":"work-1"}),
        json!({"alias":"work","url":"other"}),
        json!({"alias":"work","program":"other"}),
        json!({"alias":"work","arguments":[]}),
        json!({"alias":"work","bearer":"other"}),
    ] {
        assert!(
            host.call(&main, "malformed", "mx_application", args(value))
                .is_err()
        );
    }
    assert!(host.snapshot().secret_requests.is_empty());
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
    let body = args(json!({"alias":"temp-work-129"}));
    assert!(tools::sdk_submission("side_chat", "mx_application", &body).is_none());
    assert!(
        host.call(&side, "side", "mx_application", body.clone())
            .is_err()
    );
    for role in [
        "worker",
        "researcher",
        "coordinator",
        "sub-orchestrator",
        "implementer",
        "orchestrator",
        "reviewer",
    ] {
        assert!(matches!(
            tools::sdk_submission(role, "mx_application", &body),
            Some(tools::SdkSubmission::Standard)
        ));
    }
    assert!(checked(host.call(&main, "one", "mx_application", body)).is_none());
    assert_eq!(host.snapshot().secret_requests[0].alias, "temp-work-129");
    checked(host.submit(&main, Control::Interrupt));
    assert!(host.snapshot().secret_requests.is_empty());
}

// Under cfg(test), private_feed substitutes only the final socket exchange.
#[test]
fn private_https_executes_one_approved_request_and_releases_only_attested_status() {
    let (_tmp, mut host, main) = fixture();
    let replies = live(&mut host, &main, &["one", "two"]);
    let cursor = host.store.cursor();
    for (call, path, expected) in [("one", "status", "succeeded"), ("two", "denied", "failed")] {
        let r = invoke(&mut host, &main, call);
        let claim = claim_review(&mut host, &r, "https");
        assert!(
            review(
                &mut host,
                &r,
                VIEWER,
                json!({"op":"begin_local","claim_id":claim})
            )
            .is_err()
        );
        let wire = |viewer: &str, claim_id: &str| {
            let frame = json!({"v":VERSION,"op":"private_https_execute","id":"run","target":main,
                "request":{"id":r.id, "actor":main,"claim_id":claim_id,
                    "credential_revision":VIEWER,"url":format!("https://api.example.org/v1/{path}"),"bearer":"x".repeat(23)},
                "viewer":viewer});
            Request::decode(&serde_json::to_vec(&frame).unwrap()).unwrap()
        };
        let req = wire(VIEWER, &claim);
        assert!(serde_json::to_vec(&req).is_err());
        assert!(host.handle(&wire(OTHER, &claim)).is_err());
        assert!(host.handle(&wire(VIEWER, &"0".repeat(32))).is_err());
        assert!(host.readers.is_empty());
        let reply = checked(host.handle(&req));
        assert!(matches!(reply,Reply::Receipt{status,..} if status=="pending"));
        assert!(host.handle(&req).is_err());
        let Update::Inspection(id, mcp, result) =
            host.inbox.recv_timeout(Duration::from_secs(3)).unwrap()
        else {
            panic!("missing synthetic result")
        };
        checked(host.finish_inspection(id, mcp, result));
        assert!(
            matches!(host.results.pop(),Some(Reply::Settings{value,..}) if value==json!({"status":expected}))
        );
        if expected == "failed" {
            assert!(
                review(
                    &mut host,
                    &r,
                    VIEWER,
                    json!({"op":"finish","claim_id":claim,"status":"succeeded"})
                )
                .is_err()
            );
        }
        checked(review(
            &mut host,
            &r,
            VIEWER,
            json!({"op":"finish","claim_id":claim,"status":expected}),
        ));
        assert_status(replies(), call, expected);
        assert!(host.handle(&req).is_err());
    }
    assert!(replies().is_none());
    assert_eq!(host.store.cursor(), cursor);
}

#[test]
fn workspace_edit_allows_https_only_and_project_binding_is_part_of_principal() {
    let (tmp, mut host, main) = fixture();
    let project = reports::project(&tmp, &mut host, "repo");
    apply(&mut host, &thread("mine", &main, Some(&project)));
    let worker = host.snapshot().agents.remove(1).target;
    apply(&mut host, &send("go", &worker, "Check my saved action"));
    let worker = start(&mut host, worker);
    let mut state = host.store.state().clone();
    state.chat(&worker).unwrap().assigned_permission = Some(FileAccess::WorkspaceEdit);
    host.store.commit(state).unwrap();
    let replies = live(&mut host, &worker, &["one"]);
    let r = invoke(&mut host, &worker, "one");
    assert_eq!(r.permission, FileAccess::WorkspaceEdit);
    assert!(review(&mut host, &r, VIEWER, json!({"op":"claim","route":"local"})).is_err());
    let claim = claim_review(&mut host, &r, "https");
    let mut state = host.store.state().clone();
    state.chat(&worker).unwrap().agent.project_id = None;
    host.store.commit(state).unwrap();
    assert!(
        host.take_secret_execution(&main, &r.id, &worker, &claim, Some(VIEWER))
            .is_err()
    );
    checked(host.reconcile_secrets());
    assert_status(replies(), "one", "unavailable");
}

#[test]
fn stable_principal_survives_relaunch_but_private_approval_never_replays() {
    let (tmp, mut host, main) = fixture();
    let replies = live(&mut host, &main, &["first"]);
    let old = invoke(&mut host, &main, "first");
    let old_claim = claim_review(&mut host, &old, "local");
    checked(review(
        &mut host,
        &old,
        VIEWER,
        json!({"op":"finish","claim_id":old_claim,"status":"unavailable"}),
    ));
    assert_status(replies(), "first", "unavailable");
    settle(&mut host, &main);
    drop(host);
    let mut host = Host::open(&tmp.path().join("workspace")).unwrap();
    apply(&mut host, &request("hello-again", Command::Hello));
    assert!(host.snapshot().secret_requests.is_empty());
    let idle = current(&host);
    assert_ne!(idle.owner_id, main.owner_id);
    apply(
        &mut host,
        &send("resume", &idle, "Use my saved action again"),
    );
    let actor = start(&mut host, idle);
    let replies = live(&mut host, &actor, &["second"]);
    let fresh = invoke(&mut host, &actor, "second");
    assert_eq!(fresh.principal, old.principal);
    assert_ne!(fresh.id, old.id);
    let begin = json!({"op":"begin_local","claim_id":old_claim});
    assert!(review(&mut host, &old, VIEWER, begin.clone()).is_err());
    let id = claim_review(&mut host, &fresh, "local");
    assert_ne!(id, old_claim);
    assert!(review(&mut host, &fresh, VIEWER, begin).is_err());
    let mut state = host.store.state().clone();
    state.providers.get_mut("codex").unwrap().cli_profile = Some("b".repeat(64));
    host.store.commit(state).unwrap();
    assert!(
        review(
            &mut host,
            &fresh,
            VIEWER,
            json!({"op":"begin_local","claim_id":id})
        )
        .is_err()
    );
    checked(host.reconcile_secrets());
    assert_status(replies(), "second", "unavailable");
}

#[test]
fn two_claims_are_independent_and_one_viewer_cannot_cancel_a_sibling() {
    let (_tmp, mut host, main) = fixture();
    let child = delegate(&mut host, &main);
    let child = start(&mut host, child);
    let root_replies = live(&mut host, &main, &["root-action"]);
    let worker_replies = live(&mut host, &child, &["child-action"]);
    let root = invoke(&mut host, &main, "root-action");
    let worker = invoke(&mut host, &child, "child-action");
    assert_ne!(root.principal, worker.principal);
    assert_ne!(root.target.home_id, worker.target.home_id);
    assert_eq!(root.target.owner_id, worker.target.owner_id);
    let first = claim_review(&mut host, &root, "https");
    let second = checked(review(
        &mut host,
        &worker,
        OTHER,
        json!({"op":"claim","route":"https"}),
    ));
    assert!(
        host.take_secret_execution(&main, &worker.id, &child, &first, Some(VIEWER))
            .is_err()
    );
    apply(
        &mut host,
        &request(
            "close",
            Command::ReleaseWidgetViewer {
                viewer: Some(VIEWER.into()),
            },
        ),
    );
    assert_status(root_replies(), "root-action", "unavailable");
    assert_eq!(host.snapshot().secret_requests.len(), 1);
    assert!(worker_replies().is_none());
    checked(review(
        &mut host,
        &worker,
        OTHER,
        json!({"op":"finish","claim_id":second["claim_id"],"status":"failed"}),
    ));
    assert_status(worker_replies(), "child-action", "failed");
}
