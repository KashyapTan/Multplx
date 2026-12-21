//! Controlled app-server replies across supported Codex builds.
use super::*;

fn full() -> Config {
    let mut probe = Peer::new(config());
    probe.until("thread/start");
    let Event::Account(id) = &probe.events[0] else {
        panic!()
    };
    Config {
        account: Some(id.clone()),
        role: "orchestrator".into(),
        full_access: true,
        writable: false,
        ..config()
    }
}

fn granular() -> Value {
    json!({"granular":{"sandbox_approval":false,"skill_approval":false,
        "request_permissions":false,"rules":false,"mcp_elicitations":true}})
}

fn open(c: Config) -> Peer {
    let version = c.version.clone();
    let mut p = Peer::new(c);
    for arg in p.adapter.args() {
        assert!(
            ![
                "permissions.",
                "default_permissions=",
                "sandbox_mode=",
                "approval_policy="
            ]
            .iter()
            .any(|k| arg.starts_with(k))
        );
    }
    p.result(json!({"userAgent":format!("multplx/{version} (test)"),"codexHome":"/provider"}))
        .unwrap();
    assert_eq!(p.method(), "config/read");
    p
}

fn profile() -> Value {
    let mut v = defaults("config/read", false);
    for key in [
        "default_permissions",
        "permissions",
        "approval_policy",
        "approvals_reviewer",
    ] {
        v["config"][key] = Value::Null;
    }
    v
}

fn response() -> Value {
    let mut v = defaults("thread/start", true);
    v["sandbox"] = json!({"type":"dangerFullAccess"});
    v["approvalPolicy"] = granular();
    v["activePermissionProfile"] = Value::Null;
    v
}

#[test]
fn approved_thread_load_and_turn_apply_the_same_policy_on_both_pins() {
    for version in ["0.174.0", "0.177.4", "0.179.0", "2.0.0+mac"] {
        for resume in [false, true] {
            let mut p = open(Config {
                version: version.into(),
                resume: resume.then(|| "thread".into()),
                ..full()
            });
            p.result(profile()).unwrap();
            p.result(
                json!({"requirements":{"allowedSandboxModes":["danger-full-access"],
                "allowedApprovalPolicies":[granular()],"allowedApprovalsReviewers":["user"]}}),
            )
            .unwrap();
            p.until(if resume {
                "thread/resume"
            } else {
                "thread/start"
            });
            let load = &p.current()["params"];
            assert_eq!(load["sandbox"], "danger-full-access");
            assert!(load.get("permissions").is_none());
            assert_eq!(load["approvalPolicy"], granular());
            assert_eq!(load["approvalsReviewer"], "user");
            p.result(response()).unwrap();
            if resume {
                p.until("thread/backgroundTerminals/list");
                p.result(empty()).unwrap();
            }
            p.apply(start()).unwrap();
            let turn = &p.current()["params"];
            assert_eq!(turn["sandboxPolicy"], json!({"type":"dangerFullAccess"}));
            assert_eq!(turn["approvalPolicy"], granular());
            assert_eq!(turn["approvalsReviewer"], "user");
        }
    }
}

#[test]
fn full_access_never_answers_a_server_decision_or_question_on_the_users_behalf() {
    let mut p = open(full());
    p.result(profile()).unwrap();
    p.until("thread/start");
    p.result(response()).unwrap();
    p.apply(start()).unwrap();
    let t = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":t})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":t}))
        .unwrap();
    let sent = p.sent.len();
    p.apply(approval()).unwrap();
    assert_eq!(p.sent.len(), sent);
    assert!(matches!(p.events.last(), Some(Event::Permission { .. })));
    p.apply(Input::Decide {
        id: "n0".into(),
        allow: false,
    })
    .unwrap();
    assert_eq!(p.current()["result"]["decision"], "cancel");
    for (method, reply) in [
        (
            "item/permissions/requestApproval",
            json!({"permissions":{},"scope":"turn"}),
        ),
        ("mcpServer/elicitation/request", json!({"action":"decline"})),
        ("item/tool/requestUserInput", json!({"answers":{}})),
    ] {
        p.apply(request(json!(method), method, json!({"itemId":"x"})))
            .unwrap();
        assert_eq!(p.current()["result"], reply);
    }
}

#[test]
fn checkpoint_validation_never_changes_policy_or_submits_a_turn() {
    for drift in [true, false] {
        let mut p = open(Config {
            verify_checkpoint: true,
            resume: Some("thread".into()),
            ..full()
        });
        p.result(profile()).unwrap();
        p.until("thread/resume");
        assert_eq!(
            p.current()["params"],
            json!({"threadId":"thread","excludeTurns":true})
        );
        if drift {
            assert_eq!(
                p.result(defaults("thread/resume", true)),
                Err(Error::Policy)
            );
        } else {
            p.result(response()).unwrap();
            p.until("thread/backgroundTerminals/list");
            p.result(empty()).unwrap();
            assert_eq!(p.apply(start()), Err(Error::Policy));
        }
    }
}

#[test]
fn profile_and_managed_restrictions_or_readback_drift_stop_before_submission() {
    for c in [
        Config {
            probe: true,
            ..full()
        },
        Config {
            account: None,
            ..full()
        },
    ] {
        assert_eq!(codex::new(&c).err(), Some(Error::Policy));
    }
    for (key, value) in [
        ("default_permissions", json!("restricted")),
        ("sandbox_mode", json!("read-only")),
        ("approval_policy", json!("on-request")),
        ("approvals_reviewer", json!("auto_review")),
    ] {
        let mut v = profile();
        v["config"][key] = value;
        assert_eq!(open(full()).result(v), Err(Error::Policy));
    }
    for policy in [
        json!({"allowedSandboxModes":["read-only","workspace-write"]}),
        json!({"allowedApprovalPolicies":["never"]}),
        json!({"allowedApprovalsReviewers":["auto_review"]}),
        json!({"defaultPermissions":"managed"}),
        json!({"allowedPermissionProfiles":{"restricted":true}}),
        json!({"allowLocal":false}),
        json!({"network":{"enabled":true}}),
    ] {
        let mut p = open(full());
        p.result(profile()).unwrap();
        let expected = if policy["allowLocal"] == false {
            Error::CodexLocalPolicy
        } else {
            Error::Policy
        };
        assert_eq!(p.result(json!({"requirements":policy})), Err(expected));
        assert_eq!(p.method(), "configRequirements/read");
    }
    for (key, value) in [
        ("approvalPolicy", json!("never")),
        ("sandbox", json!({"type":"workspaceWrite"})),
        ("activePermissionProfile", json!({"id":"unexpected"})),
    ] {
        let mut p = open(full());
        p.result(profile()).unwrap();
        p.until("thread/start");
        let mut v = response();
        v[key] = value;
        assert_eq!(p.result(v), Err(Error::Policy));
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
    }
}
