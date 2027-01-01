//! Deterministic bidirectional v2 traces. No account or binary needed.
use multplx_host::{
    attachments::Attachment,
    providers::{codex::Adapter, *},
};
use serde_json::{Value, json};

fn config() -> Config {
    Config {
        provider: "codex".into(),
        version: "0.174.0".into(),
        cwd: "/checkout".into(),
        home: "/provider".into(),
        writable: true,
        instructions: "Work only on the assigned checkout".into(),
        tools: vec![
            json!({"name":"mx_inspect","description":"Inspect","inputSchema":{"type":"object"}}),
        ],
        ..Default::default()
    }
}
fn auth() -> Value {
    json!({"account":{"type":"chatgpt","planType":"plus","email":"private@example.invalid"},"userId":"user1","workspaceRouting":{"chatgptAccountId":"personal-1"},"requiresOpenaiAuth":true})
}
fn empty() -> Value {
    json!({"data":[],"nextCursor":null})
}
fn history() -> Value {
    json!({"data":[{"id":"previous","status":"interrupted","itemsView":"full","items":[{"type":"commandExecution","status":"declined","id":"item0"}]}],"nextCursor":null})
}
fn thread(loaded: bool) -> Value {
    json!({"id":"thread","modelProvider":"openai","status":{"type":if loaded{"idle"}else{"notLoaded"}},"cwd":"/checkout","turns":[]})
}
fn defaults(method: &str, loaded: bool) -> Value {
    match method {
        "initialize" => json!({"userAgent":"multplx/0.174.0 (test)","codexHome":"/provider"}),
        "config/read" => json!({"config":{"model_provider":"openai","agents":{"enabled":false},
            "features":{"multi_agent":false,"multi_agent_v2":false,"apps":false,"plugins":false,"hooks":false,"goals":false,"skill_mcp_dependency_install":false},
            "skills":{"include_instructions":false},
            "forced_login_method":"chatgpt","cli_auth_credentials_store":"file",
            "approval_policy":"on-request","approvals_reviewer":"user","sandbox_mode":null,"default_permissions":"multplx-workspace-write",
            "permissions":{"multplx-workspace-write":{"network":{"enabled":false},"filesystem":{
             ":minimal":"read","/checkout":"write","/checkout/.git":"read","/checkout/.agents":"read",
             "/checkout/.codex":"read","/checkout/.aws":"read"}}},
            "projects":{"/checkout":{"trust_level":"untrusted"}},"mcp_servers":{}}}),
        "configRequirements/read" => json!({"requirements":{"allowedLoginMethods":["chatgpt"]}}),
        "account/read" => auth(),
        "account/rateLimits/read" => {
            json!({"ordinaryUsageAllowed":true,"accountId":"personal-1","rateLimits":{"primary":{"usedPercent":20}}})
        }
        "model/list" => {
            json!({"data":[{"model":"fixture","inputModalities":["image"],"isDefault":true,
            "supportedReasoningEfforts":[{"reasoningEffort":"high"},{"reasoningEffort":"ultra"}]}],"nextCursor":null})
        }
        "skills/list" => json!({"data":[{"cwd":"/checkout","errors":[],"skills":[]}]}),
        "thread/start" | "thread/resume" => {
            json!({"thread":thread(true),"modelProvider":"openai","model":"fixture","approvalPolicy":"on-request",
            "approvalsReviewer":"user","runtimeWorkspaceRoots":["/checkout"],"cwd":"/checkout","instructionSources":["/checkout/AGENTS.md"],
            "activePermissionProfile":{"id":"multplx-workspace-write","extends":null},"sandbox":{"type":"workspaceWrite","networkAccess":false,"writableRoots":[],"excludeTmpdirEnvVar":true,"excludeSlashTmp":true}})
        }
        "thread/read" => json!({"thread":thread(loaded)}),
        "thread/loaded/list" | "thread/queue/list" | "thread/backgroundTerminals/list" => empty(),
        "thread/turns/list" => history(),
        _ => panic!("unexpected method {method}"),
    }
}
struct Peer {
    adapter: Adapter,
    sent: Vec<Value>,
    // Discovery requests may be outstanding simultaneously. Answer newest
    // first by default, including any cursor returned by that category.
    pending: Option<Vec<usize>>,
    events: Vec<Event>,
}
impl Peer {
    fn new(c: Config) -> Self {
        let mut peer = Self {
            adapter: codex::new(&c).unwrap(),
            sent: vec![],
            pending: c.discovery.then(Vec::new),
            events: vec![],
        };
        peer.apply(Input::Open).unwrap();
        peer
    }
    fn apply(&mut self, i: Input) -> Result<(), Error> {
        if let Some(pending) = &mut self.pending
            && let Input::Frame(frame) = &i
            && frame.get("method").is_none()
        {
            pending.retain(|&index| self.sent[index]["id"] != frame["id"]);
        }
        for out in self.adapter.handle(i)? {
            match out {
                Output::Event(e) => self.events.push(e),
                Output::Send(v) => {
                    if let Some(pending) = &mut self.pending
                        && v.get("id").is_some()
                    {
                        pending.push(self.sent.len());
                    }
                    self.sent.push(v);
                }
                _ => panic!("unexpected close"),
            }
        }
        Ok(())
    }
    fn current(&self) -> &Value {
        if let Some(index) = self.pending.as_ref().and_then(|p| p.last()) {
            return &self.sent[*index];
        }
        self.sent.last().unwrap()
    }
    fn method(&self) -> &str {
        self.current()["method"].as_str().unwrap()
    }
    fn result(&mut self, v: Value) -> Result<(), Error> {
        self.apply(Input::Frame(json!({"id":self.current()["id"],"result":v})))
    }
    fn until(&mut self, method: &str) {
        for _ in 0..24 {
            if self.method() == method {
                return;
            }
            let loaded = self
                .sent
                .iter()
                .any(|v| matches!(v["method"].as_str(), Some("thread/resume" | "thread/start")));
            self.result(defaults(self.method(), loaded)).unwrap();
        }
        panic!("never reached {method}")
    }
    fn notify(&mut self, method: &str, params: Value) -> Result<(), Error> {
        self.apply(Input::Frame(json!({"method":method,"params":params})))
    }
    fn active() -> Self {
        Self::active_with(config())
    }
    fn active_with(c: Config) -> Self {
        let tools = json!(c.tools);
        let mut p = Self::new(c);
        p.until("thread/start");
        assert_eq!(p.current()["params"]["dynamicTools"], tools);
        p.result(defaults("thread/start", true)).unwrap();
        p.apply(start()).unwrap();
        assert_eq!(p.method(), "turn/start");
        let turn = json!({"id":"t","status":"inProgress"});
        p.result(json!({"turn":turn})).unwrap();
        assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
        p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
            .unwrap();
        assert!(matches!(p.events.last(),Some(Event::Started{turn}) if turn=="t"));
        p
    }
    fn resume() -> Self {
        let mut initial = Self::new(config());
        initial.until("thread/start");
        let Event::Account(account) = &initial.events[0] else {
            panic!()
        };
        let mut c = config();
        c.account = Some(account.clone());
        c.resume = Some("thread".into());
        Self::new(c)
    }
}
fn start() -> Input {
    Input::Start {
        id: "msg".into(),
        text: "hello".into(),
    }
}
fn stop() -> Input {
    Input::Interrupt {
        session: "thread".into(),
        turn: "t".into(),
    }
}
fn request(id: Value, method: &str, mut p: Value) -> Input {
    p["threadId"] = json!("thread");
    p["turnId"] = json!("t");
    Input::Frame(json!({"id":id,"method":method,"params":p}))
}
fn approval() -> Input {
    request(
        json!(0),
        "item/commandExecution/requestApproval",
        json!({"command":"echo fixture","itemId":"cmd","cwd":"/checkout","availableDecisions":["accept","cancel"]}),
    )
}

#[path = "codex_protocol/steering.rs"]
mod steering;

#[path = "codex_protocol/compact.rs"]
mod compact;

#[test]
fn probe_login_correlates_and_never_submits() {
    let mut c = config();
    c.probe = true;
    let mut p = Peer::new(c);
    assert_eq!(p.adapter.env(), [("CODEX_HOME".into(), "/provider".into())]);
    let flags = p.adapter.args();
    assert_eq!(&flags[..3], ["app-server", "--listen", "stdio://"]);
    for f in [
        "agents.enabled=false",
        "features.goals=false",
        "forced_login_method=\"chatgpt\"",
    ] {
        assert!(flags.contains(&f.into()));
    }
    assert!(!flags.iter().any(|f| f.starts_with("features.hooks=")));
    p.until("account/read");
    assert_eq!(p.sent[1]["method"], "initialized");
    p.result(json!({"account":null})).unwrap();
    assert_eq!(p.events, [Event::SignedOut]);
    p.apply(Input::Login).unwrap();
    assert_eq!(p.current()["params"], json!({"type":"chatgpt"}));
    let login = json!({"type":"chatgpt","loginId":"login","authUrl":"https://auth.openai.com/oauth/authorize?code=secret"});
    p.result(login.clone()).unwrap();
    assert!(matches!(p.events.last(), Some(Event::LoginUrl(_))));
    assert!(!format!("{:?}", p.events).contains("secret"));
    p.apply(Input::CancelLogin).unwrap();
    assert_eq!(p.current()["params"], json!({"loginId":"login"}));
    p.result(json!({"status":"canceled"})).unwrap();
    p.apply(Input::Login).unwrap();
    p.result(login).unwrap();
    p.notify(
        "account/login/completed",
        json!({"success":true,"loginId":"login"}),
    )
    .unwrap();
    p.notify("account/updated", json!({"authMode":"chatgpt"}))
        .unwrap();
    p.until("model/list");
    p.result(json!({"data":[{"model":"hidden","hidden":true}],"nextCursor":"next"}))
        .unwrap();
    assert_eq!(p.current()["params"]["cursor"], "next");
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert!(p.events.contains(&Event::Efforts {
        model: "fixture".into(),
        efforts: vec!["high".into()]
    }));
    assert_eq!(p.events.last(), Some(&Event::Probed));
    assert_eq!(p.apply(start()), Err(Error::Busy));
    assert!(
        !p.sent
            .iter()
            .any(|v| v["method"].as_str().unwrap().starts_with("thread/"))
    );
}

#[test]
fn cancel_before_login_response_and_deny_stale_or_untrusted_url() {
    for case in 0..3 {
        let mut p = Peer::new(config());
        p.until("account/read");
        p.result(json!({"account":null})).unwrap();
        p.apply(Input::Login).unwrap();
        if case == 0 {
            p.apply(Input::CancelLogin).unwrap()
        }
        let result=p.result(json!({"type":"chatgpt","loginId":"x","authUrl":if case==1{"https://auth.openai.com.example.invalid/"}else{"https://auth.openai.com/login"}}));
        match case {
            0 => {
                result.unwrap();
                assert_eq!(p.method(), "account/login/cancel");
                assert_eq!(p.events, [Event::SignedOut]);
            }
            1 => assert_eq!(result, Err(Error::Auth)),
            _ => {
                result.unwrap();
                assert_eq!(
                    p.notify(
                        "account/login/completed",
                        json!({"success":true,"loginId":"y"})
                    ),
                    Err(Error::Stale)
                );
            }
        }
    }
}

#[test]
fn global_marketplace_warning_does_not_pause_new_or_resumed_turns() {
    for (mut peer, method) in [
        (Peer::new(config()), "thread/start"),
        (Peer::resume(), "thread/resume"),
    ] {
        peer.until("account/read");
        let before = peer.events.clone();
        let warning =
            json!({"threadId":null,"message":"Could not update marketplace: git ls-remote failed"});
        peer.notify("warning", warning.clone()).unwrap();
        assert!(peer.events == before);
        assert_eq!(peer.method(), "account/read");
        peer.until(method);
        peer.notify("warning", warning).unwrap();
        peer.result(defaults(method, true)).unwrap();
        if method == "thread/resume" {
            peer.until("thread/backgroundTerminals/list");
            peer.result(empty()).unwrap();
        }
        peer.apply(start()).unwrap();
        assert_eq!(peer.method(), "turn/start");
    }
}

#[test]
fn global_warning_exception_does_not_accept_foreign_or_unowned_activity() {
    for (method, params) in [
        ("warning", json!({"threadId":"other","message":"foreign"})),
        (
            "warning",
            json!({"threadId":null,"message":"extra","turnId":"t"}),
        ),
        ("turn/started", json!({"threadId":null,"turn":{"id":"t"}})),
        ("error", json!({"threadId":null,"message":"failed"})),
    ] {
        assert_eq!(Peer::active().notify(method, params), Err(Error::Stale));
    }
}

#[test]
fn routing_ready_after_login_is_same_owner_metadata_only() {
    let ready = json!({"authMode":"chatgpt","planType":"plus","reason":"workspaceRoutingReady"});
    let mut p = Peer::new(config());
    p.until("model/list");
    let events = p.events.clone();
    p.notify("account/updated", ready.clone()).unwrap();
    assert!(p.events == events);
    assert_eq!(p.method(), "model/list");
    p.until("thread/start");
    p.result(defaults("thread/start", true)).unwrap();
    p.notify("account/updated", ready.clone()).unwrap();
    p.apply(start()).unwrap();
    assert_eq!(p.method(), "turn/start");
    for (key, value) in [
        ("reason", json!("unknown")),
        ("reason", Value::Null),
        ("authMode", json!("apikey")),
        ("authMode", Value::Null),
        ("userId", json!("different")),
    ] {
        let mut p = Peer::active();
        let mut changed = ready.clone();
        changed[key] = value;
        assert_eq!(p.notify("account/updated", changed), Err(Error::Auth));
    }
}

#[test]
fn fail_closed_on_policy_auth_model_and_binding_mismatch() {
    for (method, pointer, bad, expected) in [
        (
            "initialize",
            "/codexHome",
            json!("/different"),
            Error::Unsupported,
        ),
        (
            "config/read",
            "/config/features/goals",
            json!(true),
            Error::Policy,
        ),
        (
            "config/read",
            "/config/agents/enabled",
            json!(true),
            Error::Policy,
        ),
        (
            "configRequirements/read",
            "/requirements/allowedLoginMethods",
            json!(["apiKey"]),
            Error::CodexLoginPolicy,
        ),
        (
            "account/read",
            "/account/type",
            json!("apiKey"),
            Error::CodexLoginPolicy,
        ),
        (
            "model/list",
            "/data/0/isDefault",
            json!(false),
            Error::Model,
        ),
        ("thread/start", "/model", json!("reroute"), Error::Model),
        (
            "thread/start",
            "/thread/cwd",
            json!("/changed"),
            Error::Resume,
        ),
        (
            "thread/start",
            "/sandbox/networkAccess",
            json!(true),
            Error::Policy,
        ),
        (
            "thread/start",
            "/instructionSources/0",
            json!("/foreign/AGENTS.md"),
            Error::Policy,
        ),
        (
            "thread/start",
            "/runtimeWorkspaceRoots/0",
            json!("/"),
            Error::Policy,
        ),
        (
            "thread/start",
            "/thread/turns",
            json!([{}]),
            Error::Uncertain,
        ),
    ] {
        let mut p = Peer::new(config());
        p.until(method);
        let mut r = defaults(method, true);
        *r.pointer_mut(pointer).unwrap() = bad;
        assert_eq!(p.result(r), Err(expected), "{pointer}");
        assert_eq!(p.apply(start()), Err(Error::Busy));
    }
    let mut p = Peer::resume();
    p.until("account/read");
    let mut a = auth();
    a["workspaceRouting"] = json!({"chatgptAccountId":"other"});
    assert_eq!(p.result(a), Err(Error::Auth));
    let mut c = config();
    c.version = "unverified".into();
    assert_eq!(codex::new(&c).err(), Some(Error::Unsupported));
    c = config();
    c.resume = Some("thread".into());
    assert_eq!(codex::new(&c).err(), Some(Error::Resume));
    c = config();
    c.effort = Some("ultra".into());
    assert_eq!(codex::new(&c).err(), Some(Error::Model));
    c.effort = Some("unknown".into());
    let mut p = Peer::new(c);
    p.until("model/list");
    assert_eq!(p.result(defaults("model/list", false)), Err(Error::Model));
}

#[test]
fn stream_tools_permissions_and_final_transcript() {
    let mut p = Peer::active();
    assert_eq!(p.apply(start()), Err(Error::Busy));
    p.notify(
        "item/agentMessage/delta",
        json!({"threadId":"thread","turnId":"t","itemId":"m","delta":"Hi"}),
    )
    .unwrap();
    p.notify("item/completed",json!({"threadId":"thread","turnId":"t","item":{"id":"m","type":"agentMessage","text":"Hi there"}})).unwrap();
    assert!(p.events.contains(&Event::Delta {
        item: "m".into(),
        text: "Hi".into()
    }));
    assert!(p.events.contains(&Event::Final {
        item: "m".into(),
        text: "Hi there".into()
    }));
    p.notify("thread/tokenUsage/updated",json!({"threadId":"thread","turnId":"t","tokenUsage":{"total":{"inputTokens":20,"outputTokens":4}}})).unwrap();
    assert!(p.events.contains(&Event::Usage {
        input: 20,
        output: 4,
        detail: UsageDetail {
            cache_write: Some(0),
            ..Default::default()
        }
    }));
    for m in [
        "turn/diff/updated",
        "turn/plan/updated",
        "error",
        "item/mcpToolCall/progress",
    ] {
        p.notify(
            m,
            json!({"threadId":"thread","turnId":"t","willRetry":true}),
        )
        .unwrap();
        assert!(matches!(p.events.last(), Some(Event::Progress(_))));
    }
    let mut tool = json!({"threadId":"thread","turnId":"t","item":{"type":"dynamicToolCall","id":"call","tool":"mx_inspect"}});
    p.notify("item/started", tool.clone()).unwrap();
    p.apply(request(
        json!(1),
        "item/tool/call",
        json!({"callId":"call","arguments":{},"tool":"mx_inspect"}),
    ))
    .unwrap();
    assert_eq!(
        p.events.last(),
        Some(&Event::Call {
            id: "call".into(),
            name: "mx_inspect".into(),
            args: json!({})
        })
    );
    let result = Input::ToolResult {
        id: "call".into(),
        result: json!({"ok":true}),
        error: false,
    };
    p.apply(result.clone()).unwrap();
    assert_eq!(p.current()["id"], 1);
    assert_eq!(p.current()["result"]["success"], true);
    assert_eq!(p.apply(result), Err(Error::Stale));
    tool["item"]["status"] = json!("completed");
    p.notify("item/completed", tool).unwrap();
    p.apply(approval()).unwrap();
    let deny = Input::Decide {
        id: "n0".into(),
        allow: false,
    };
    p.apply(deny.clone()).unwrap();
    assert_eq!(p.current()["result"]["decision"], "cancel");
    assert_eq!(p.apply(deny), Err(Error::Stale));
    p.notify("item/started", json!({"threadId":"thread","turnId":"t","item":{"id":"patch","type":"fileChange","changes":[{"path":"notes.md","kind":{"type":"add"},"diff":"+sample"}]}})).unwrap();
    p.apply(request(
        json!("0"),
        "item/fileChange/requestApproval",
        json!({"itemId":"patch"}),
    ))
    .unwrap();
    p.apply(Input::Decide {
        id: "s0".into(),
        allow: true,
    })
    .unwrap();
    assert_eq!(p.current()["result"]["decision"], "accept");
    p.notify("item/completed", json!({"threadId":"thread","turnId":"t","item":{"id":"patch","type":"fileChange","status":"completed"}})).unwrap();
    p.apply(request(
        json!(2),
        "item/tool/call",
        json!({"tool":"not_scoped","callId":"other","arguments":{}}),
    ))
    .unwrap();
    assert_eq!(p.current()["result"]["success"], false);
    p.apply(request(json!(3), "unknown", json!({}))).unwrap();
    assert_eq!(p.current()["error"]["code"], -32601);
    p.notify(
        "turn/completed",
        json!({"threadId":"thread","turn":{"id":"t","status":"completed"}}),
    )
    .unwrap();
    p.until("thread/backgroundTerminals/list");
    p.result(empty()).unwrap();
    assert_eq!(
        p.events.last(),
        Some(&Event::Ended {
            turn: "t".into(),
            status: End::Completed
        })
    );
}

#[test]
fn interrupt_is_targeted_and_waits_for_resolution_idle_and_no_background_commands() {
    for unresolved in [true, false] {
        let mut p = Peer::active();
        p.apply(approval()).unwrap();
        assert_eq!(
            p.apply(Input::Interrupt {
                session: "different".into(),
                turn: "t".into()
            }),
            Err(Error::Stale)
        );
        p.apply(stop()).unwrap();
        assert_eq!(p.method(), "turn/interrupt");
        assert_eq!(
            p.current()["params"],
            json!({"threadId":"thread","turnId":"t"})
        );
        p.result(json!({})).unwrap();
        assert_eq!(p.apply(stop()), Err(Error::Stale));
        assert_eq!(p.apply(start()), Err(Error::Busy));
        p.notify(
            "turn/completed",
            json!({"threadId":"thread","turn":{"id":"t","status":"interrupted"}}),
        )
        .unwrap();
        if !unresolved {
            p.notify(
                "serverRequest/resolved",
                json!({"threadId":"thread","requestId":0}),
            )
            .unwrap();
        }
        p.until("thread/backgroundTerminals/list");
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ended { .. })));
        let r = p.result(empty());
        if unresolved {
            assert_eq!(r, Err(Error::Uncertain))
        } else {
            r.unwrap();
            assert_eq!(
                p.events.last(),
                Some(&Event::Ended {
                    turn: "t".into(),
                    status: End::Interrupted
                })
            );
        }
        assert_eq!(
            p.sent
                .iter()
                .filter(|v| v["method"] == "turn/start")
                .count(),
            1
        );
    }
}

#[test]
fn inspect_before_resume_and_compare_full_history_after() {
    for changed in [false, true] {
        let mut p = Peer::resume();
        p.until("thread/turns/list");
        let page = json!({"data":[],"nextCursor":"next"});
        p.result(page.clone()).unwrap();
        assert_eq!(p.current()["params"]["cursor"], "next");
        p.until("thread/resume");
        assert_eq!(
            p.current()["params"],
            json!({"threadId":"thread","excludeTurns":true})
        );
        p.until("thread/turns/list");
        p.result(page).unwrap();
        let mut h = history();
        if changed {
            h["data"][0]["id"] = json!("different")
        }
        let r = p.result(h);
        if changed {
            assert_eq!(r, Err(Error::Resume));
            continue;
        }
        r.unwrap();
        p.until("thread/backgroundTerminals/list");
        p.result(empty()).unwrap();
        assert!(matches!(p.events.last(), Some(Event::Ready { .. })));
        assert!(!p.sent.iter().any(|v| v["method"] == "turn/start"));
        p.apply(start()).unwrap();
        assert_eq!(p.method(), "turn/start");
        p.notify(
            "turn/started",
            json!({"threadId":"thread","turn":{"id":"fresh","status":"inProgress"}}),
        )
        .unwrap();
        p.result(json!({"turn":{"id":"fresh","status":"inProgress"}}))
            .unwrap();
        assert!(matches!(p.events.last(),Some(Event::Started{turn}) if turn=="fresh"));
    }
}
#[test]
fn never_use_resume_as_an_idle_probe() {
    for (method, bad) in [
        (
            "thread/loaded/list",
            json!({"data":["thread"],"nextCursor":null}),
        ),
        ("thread/read", json!({"thread":thread(true)})),
        (
            "thread/queue/list",
            json!({"data":[],"nextCursor":"second-page"}),
        ),
        (
            "thread/turns/list",
            json!({"data":[{"id":"old","status":"inProgress","itemsView":"full"}],"nextCursor":null}),
        ),
        (
            "thread/turns/list",
            json!({"data":[{"id":"old","status":"interrupted","itemsView":"full","items":[{"type":"commandExecution","status":"inProgress"}]}],"nextCursor":null}),
        ),
    ] {
        let mut p = Peer::resume();
        p.until(method);
        assert!(p.result(bad).is_err());
        assert!(!p.sent.iter().any(|r| r["method"] == "thread/resume"));
    }
    let mut p = Peer::resume();
    p.until("thread/resume");
    assert_eq!(
        p.notify(
            "turn/started",
            json!({"threadId":"thread","turn":{"id":"auto","status":"inProgress"}})
        ),
        Err(Error::Uncertain)
    );
    assert_eq!(p.apply(start()), Err(Error::Busy));
}

#[test]
fn attachment_bytes_only_with_supported_type_and_modality() {
    let mut p = Peer::new(config());
    p.until("thread/start");
    p.result(defaults("thread/start", true)).unwrap();
    let file = |mime: &str| Attachment {
        name: "file".into(),
        mime: mime.into(),
        bytes: b"hello".to_vec(),
    };
    let attached = |attachments| Input::StartAttached {
        id: "m".into(),
        text: "inspect".into(),
        attachments,
    };
    assert_eq!(
        p.apply(attached(vec![file("application/pdf")])),
        Err(Error::Unsupported)
    );
    p.apply(attached(vec![file("image/png"), file("text/plain")]))
        .unwrap();
    let input = &p.current()["params"]["input"];
    assert_eq!(input[1]["url"], "data:image/png;base64,aGVsbG8=");
    assert!(input[2]["text"].as_str().unwrap().contains("hello"));
}

#[test]
fn failed_and_lost_receipts_do_not_release_a_busy_session() {
    for (method, error) in [
        ("initialize", Error::Protocol),
        ("account/read", Error::Auth),
        ("model/list", Error::Model),
        ("thread/queue/list", Error::Resume),
        ("thread/resume", Error::Uncertain),
    ] {
        let mut p = Peer::resume();
        p.until(method);
        assert_eq!(
            p.apply(Input::Frame(
                json!({"id":p.current()["id"],"error":{"message":"private vendor details"}})
            )),
            Err(error)
        );
        assert_eq!(p.apply(start()), Err(Error::Busy));
    }
    let mut p = Peer::active();
    p.apply(stop()).unwrap();
    let interrupt = p.current()["id"].clone();
    p.notify(
        "turn/completed",
        json!({"threadId":"thread","turn":{"id":"t","status":"completed"}}),
    )
    .unwrap();
    p.apply(Input::Frame(
        json!({"id":interrupt,"error":{"code":-32600}}),
    ))
    .unwrap();
    p.until("thread/backgroundTerminals/list");
    assert_eq!(
        p.result(json!({"data":[{"id":"work"}],"nextCursor":null})),
        Err(Error::Uncertain)
    );
    assert_eq!(p.apply(start()), Err(Error::Busy));
}

#[test]
fn stale_turns_and_unsafe_notifications_cannot_advance_the_execution() {
    for (method, params, error) in [
        ("item/started", json!({"threadId":"other"}), Error::Stale),
        (
            "item/completed",
            json!({"threadId":"thread","turnId":"other"}),
            Error::Stale,
        ),
        (
            "item/completed",
            json!({"threadId":"thread","turnId":"t","item":{"id":"child","type":"collabAgentToolCall"}}),
            Error::Policy,
        ),
        (
            "account/updated",
            json!({"authMode":"chatgpt"}),
            Error::Auth,
        ),
        (
            "account/rateLimits/updated",
            json!({"rateLimits":{"spendControlReached":true}}),
            Error::Quota,
        ),
        ("model/rerouted", json!({}), Error::Model),
        (
            "thread/goal/updated",
            json!({"threadId":"thread"}),
            Error::Uncertain,
        ),
        (
            "thread/status/changed",
            json!({"status":{"type":"systemError"}}),
            Error::Uncertain,
        ),
        (
            "turn/completed",
            json!({"threadId":"thread","turn":{"id":"t","status":"inProgress"}}),
            Error::Uncertain,
        ),
        (
            "turn/completed",
            json!({"threadId":"thread","turn":{"id":"another","status":"completed"}}),
            Error::Stale,
        ),
        (
            "turn/completed",
            json!({"turn":{"id":"t","status":"completed"}}),
            Error::Stale,
        ),
    ] {
        let mut p = Peer::active();
        assert_eq!(p.notify(method, params), Err(error));
        assert_eq!(p.apply(start()), Err(Error::Busy));
    }
}

#[test]
fn scope_restrictions_and_expired_tool_requests() {
    let mut p = Peer::active();
    p.apply(Input::Frame(
        json!({"method":"item/tool/call","id":0,"params":{"threadId":"other","turnId":"t"}}),
    ))
    .unwrap();
    assert_eq!(p.current()["error"]["code"], -32600);
    for (method, reply) in [
        (
            "item/permissions/requestApproval",
            json!({"permissions":{},"scope":"turn"}),
        ),
        ("mcpServer/elicitation/request", json!({"action":"decline"})),
        ("item/tool/requestUserInput", json!({"answers":{}})),
        (
            "item/fileChange/requestApproval",
            json!({"decision":"decline"}),
        ),
    ] {
        p.apply(request(
            json!(method),
            method,
            json!({"itemId":"item","grantRoot":"/"}),
        ))
        .unwrap();
        assert_eq!(p.current()["result"], reply);
    }
    p.apply(request(
        json!(2),
        "item/tool/call",
        json!({"tool":"mx_inspect","callId":"call","arguments":{}}),
    ))
    .unwrap();
    assert_eq!(
        p.notify(
            "serverRequest/resolved",
            json!({"threadId":"thread","requestId":2})
        ),
        Err(Error::Uncertain)
    );
    assert_eq!(
        p.apply(Input::ToolResult {
            id: "call".into(),
            result: json!({}),
            error: false
        }),
        Err(Error::Stale)
    );
    let mut p = Peer::active();
    p.apply(approval()).unwrap();
    assert_eq!(p.apply(approval()), Err(Error::Stale));
}

fn active_read_only() -> Peer {
    let mut c = config();
    c.writable = false;
    c.effort = Some("high".into());
    c.model = Some("fixture".into());
    let mut p = Peer::new(c);
    assert!(
        p.adapter
            .args()
            .contains(&"default_permissions=\"multplx-read-only\"".into())
    );
    p.until("config/read");
    let mut policy = defaults("config/read", false);
    policy["config"]["default_permissions"] = json!("multplx-read-only");
    policy["config"]["permissions"] = json!({"multplx-read-only":{"network":{"enabled":false},"filesystem":{":minimal":"read","/checkout":"read"}}});
    p.result(policy).unwrap();
    p.until("model/list");
    let mut m = defaults("model/list", false);
    m["data"]
        .as_array_mut()
        .unwrap()
        .push(json!({"model":"before-default","supportedReasoningEfforts":[]}));
    p.result(m).unwrap();
    assert!(p.events.contains(&Event::Models(vec![
        "fixture".into(),
        "before-default".into()
    ])));
    p.until("thread/start");
    let mut opened = defaults("thread/start", true);
    opened["reasoningEffort"] = json!("high");
    opened["sandbox"] = json!({"type":"readOnly","networkAccess":false});
    opened["activePermissionProfile"]["id"] = json!("multplx-read-only");
    p.result(opened).unwrap();
    p.notify("thread/started", json!({"thread":thread(true)}))
        .unwrap();
    p.apply(start()).unwrap();
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("thread/status/changed", json!({"status":{"type":"active"}}))
        .unwrap();
    p.notify("turn/started", json!({"turn":turn,"threadId":"thread"}))
        .unwrap();
    p
}

#[test]
fn readonly_policy_preserves_account_default_and_does_not_expand_access() {
    let mut p = active_read_only();
    p.apply(approval()).unwrap();
    assert_eq!(p.current()["result"]["decision"], "cancel");
    p.notify(
        "item/started",
        json!({"threadId":"thread","turnId":"t","item":{"id":"i","type":"userMessage"}}),
    )
    .unwrap();
    p.notify("thread/status/changed", json!({"status":{"type":"idle"}}))
        .unwrap();
    p.notify(
        "turn/completed",
        json!({"threadId":"thread","turn":{"id":"t","status":"failed"}}),
    )
    .unwrap();
    p.until("thread/backgroundTerminals/list");
    p.result(empty()).unwrap();
    assert_eq!(
        p.events.last(),
        Some(&Event::Ended {
            turn: "t".into(),
            status: End::Failed
        })
    );
}

#[test]
fn recovery_rejects_replayed_requests_and_missing_end_evidence() {
    let mut p = Peer::resume();
    p.until("thread/resume");
    assert_eq!(p.apply(approval()), Err(Error::Uncertain));
    assert_eq!(p.apply(start()), Err(Error::Busy));
    let mut p = Peer::resume();
    p.until("thread/turns/list");
    let mut h = history();
    h["data"][0]["completedAt"] = Value::Null;
    assert_eq!(p.result(h), Err(Error::Resume));
    let mut p = Peer::active();
    let pending = json!({"threadId":"thread","turnId":"t","item":{"type":"commandExecution","id":"cmd","status":"inProgress"}});
    p.notify("item/started", pending.clone()).unwrap();
    assert_eq!(p.notify("item/completed", pending), Err(Error::Uncertain));
}

#[test]
fn conflicting_turn_and_item_ids_fail_without_replay() {
    let mut p = Peer::new(config());
    p.until("thread/start");
    p.result(defaults("thread/start", true)).unwrap();
    p.apply(start()).unwrap();
    p.result(json!({"turn":{"id":"t","status":"inProgress"}}))
        .unwrap();
    assert_eq!(
        p.notify(
            "turn/started",
            json!({"threadId":"thread","turn":{"id":"another","status":"inProgress"}})
        ),
        Err(Error::Uncertain)
    );
    let mut p = Peer::active();
    let response = json!({"threadId":"thread","turnId":"t","item":{"id":"m","type":"agentMessage","text":"one"}});
    p.notify("item/completed", response.clone()).unwrap();
    assert_eq!(p.notify("item/completed", response), Err(Error::Stale));
    let mut p = Peer::active();
    p.notify("item/completed",json!({"threadId":"thread","turnId":"t","item":{"id":"m","type":"agentMessage","text":"one"}})).unwrap();
    assert_eq!(
        p.notify(
            "item/agentMessage/delta",
            json!({"threadId":"thread","turnId":"t","itemId":"m","delta":"late"})
        ),
        Err(Error::Stale)
    );
}

fn session_response() -> Value {
    json!({"activeSessionId":"login-1","sessions":[{
        "sessionId":"login-1","isActive":true,"userId":"user1","email":"private@example.invalid",
        "selectedWorkspaceAccountId":"personal-1","workspaces":[
            {"accountId":"org-1","name":"Company Secret","kind":"workspace"},
            {"accountId":"personal-1","name":null,"kind":"personal"}
        ]
    }]})
}

fn session_peer() -> Peer {
    let mut p = Peer::new(Config {
        probe: true,
        ..config()
    });
    p.until("account/read");
    let mut identity = auth();
    identity["workspaceRouting"] = Value::Null;
    identity["account"]["email"] = Value::Null;
    p.result(identity).unwrap();
    assert_eq!(p.method(), "accountSession/list");
    assert_eq!(p.current()["params"]["refreshWorkspaceMetadata"], false);
    p
}

#[test]
fn personal_and_work_accounts_have_distinct_stable_bindings_and_masked_labels() {
    let mut personal = session_peer();
    personal.result(session_response()).unwrap();
    personal.until("account/rateLimits/read");
    personal
        .result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert!(
        personal
            .events
            .contains(&Event::AccountDisplay("pr…@ex… · Personal · plus".into()))
    );
    let mut work = session_peer();
    let mut org = session_response();
    org["sessions"][0]["selectedWorkspaceAccountId"] = json!("org-1");
    work.result(org).unwrap();
    work.until("account/rateLimits/read");
    let mut limits = defaults("account/rateLimits/read", false);
    limits["accountId"] = json!("org-1");
    work.result(limits).unwrap();
    assert!(
        work.events
            .contains(&Event::AccountDisplay("pr…@ex… · Comp… · plus".into()))
    );
    assert_ne!(work.events.first(), personal.events.first());
    let mut renamed = Peer::new(config());
    renamed.until("account/read");
    let mut auth = auth();
    auth["account"]["workspaceName"] = json!("Renamed");
    auth["account"]["email"] = json!("new@example.invalid");
    renamed.result(auth).unwrap();
    assert_eq!(personal.events.first(), renamed.events.first());
}

#[test]
fn account_names_never_supply_missing_or_conflicting_ids() {
    for (path, value) in [
        ("/activeSessionId", json!("wrong")),
        ("/sessions/0/isActive", json!(false)),
        ("/sessions/0/userId", json!("changed")),
        ("/sessions/0/selectedWorkspaceAccountId", Value::Null),
        ("/sessions/0/selectedWorkspaceAccountId", json!("")),
    ] {
        let mut p = session_peer();
        let mut session = session_response();
        *session.pointer_mut(path).unwrap() = value;
        assert_eq!(p.result(session), Err(Error::Auth));
        assert!(!p.sent.iter().any(|v| v["method"] == "thread/start"));
    }
    let mut p = session_peer();
    let mut sessions = session_response();
    let duplicate = sessions["sessions"][0].clone();
    sessions["sessions"].as_array_mut().unwrap().push(duplicate);
    assert_eq!(p.result(sessions), Err(Error::Auth));
    let mut p = session_peer();
    assert_eq!(
        p.notify("account/updated", json!({"authMode":"chatgpt"})),
        Err(Error::Auth)
    );
}

#[test]
fn usage_must_belong_to_selected_workspace_and_allow_included_usage() {
    for (allowed, account, error) in [
        (Value::Null, "personal-1", Error::Billing),
        (json!(false), "personal-1", Error::Quota),
        (json!(true), "different", Error::Auth),
    ] {
        let mut p = Peer::new(config());
        p.until("account/rateLimits/read");
        let result=p.result(json!({"accountId":account,"rateLimits":{"primary":{"usedPercent":5}},"ordinaryUsageAllowed":allowed}));
        if error == Error::Auth {
            assert_eq!(result, Err(error));
        } else {
            result.unwrap();
            assert_eq!(p.events.last(), Some(&Event::Blocked(error)));
        }
        assert_eq!(p.apply(start()), Err(Error::Busy));
        assert!(!p.sent.iter().any(|v| v["method"] == "thread/start"));
    }
    let mut p = Peer::new(Config {
        probe: true,
        ..config()
    });
    p.until("account/read");
    let mut identity = auth();
    identity["account"]["planType"] = json!("private_name");
    identity["account"]["email"] = Value::Null;
    p.result(identity).unwrap();
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert!(p.events.contains(&Event::AccountDisplay(
        "ChatGPT · Workspace · private name".into()
    )));
}

#[test]
fn logout_pins_existing_account_and_requires_positive_signed_out_confirmation() {
    let mut login = Peer::new(config());
    login.until("model/list");
    let Event::Account(pin) = &login.events[0] else {
        panic!()
    };
    let mut c = Config {
        logout: true,
        probe: true,
        ..config()
    };
    assert_eq!(codex::new(&c).err(), Some(Error::InvalidConfig));
    c.account = Some(pin.clone());
    let mut changed = Peer::new(c.clone());
    changed.until("account/read");
    let mut wrong = auth();
    wrong["workspaceRouting"]["chatgptAccountId"] = json!("another");
    assert_eq!(changed.result(wrong), Err(Error::Auth));
    assert!(!changed.sent.iter().any(|v| v["method"] == "account/logout"));
    for confirmed in [false, true] {
        let mut p = Peer::new(c.clone());
        p.until("account/logout");
        p.result(json!({})).unwrap();
        assert_eq!(p.method(), "account/read");
        assert!(p.events.is_empty());
        p.notify("account/updated", json!({"authMode":null}))
            .unwrap();
        if confirmed {
            p.result(json!({"account":null})).unwrap();
            assert_eq!(p.events, [Event::LoggedOut]);
        } else {
            assert_eq!(p.result(auth()), Err(Error::Auth))
        }
        assert!(!p.sent.iter().any(|v| matches!(
            v["method"].as_str(),
            Some("account/login/start" | "model/list" | "thread/start")
        )));
    }
}

#[test]
fn usage_refresh_is_read_only_bound_and_never_opens_a_login_or_turn() {
    let mut login = Peer::new(config());
    login.until("model/list");
    let Event::Account(pin) = &login.events[0] else {
        panic!()
    };
    let c = Config {
        probe: true,
        usage_only: true,
        account: Some(pin.clone()),
        ..config()
    };
    let mut p = Peer::new(c.clone());
    p.until("account/rateLimits/read");
    assert_eq!(p.current()["params"]["supportsLunaReserve"], false);
    p.result(
        json!({"accountId":"personal-1","ordinaryUsageAllowed":true,"rateLimits":{
            "primary":{"usedPercent":12.25,"windowDurationMins":306,"resetsAt":1797290100},
            "secondary":{"usedPercent":47,"windowDurationMins":9000,"resetsAt":1797299988}
        }}),
    )
    .unwrap();
    assert!(
        matches!(p.events.as_slice(),[Event::Account(_),Event::AccountUsage{
        account,observed_at_ms,allowed:Some(true),primary:Some(13),secondary:Some(47),
        primary_minutes:Some(306),secondary_minutes:Some(9000),primary_reset_at:Some(1797290100),
        secondary_reset_at:Some(1797299988),..
    },Event::Probed] if account==pin && *observed_at_ms>0)
    );
    assert!(!p.sent.iter().any(|v| matches!(
        v["method"].as_str(),
        Some("thread/start" | "turn/start" | "model/list" | "account/login/start")
    )));
    let mut p = Peer::new(c.clone());
    p.until("account/read");
    assert_eq!(p.result(json!({"account":null})), Err(Error::Auth));
    assert_eq!(p.apply(Input::Login), Err(Error::Stale));
    let mut p = Peer::new(c);
    p.until("account/rateLimits/read");
    p.apply(Input::Frame(
        json!({"id":p.current()["id"],"error":{"message":"no backend"}}),
    ))
    .unwrap();
    assert!(matches!(
        p.events[1],
        Event::AccountUsage {
            allowed: None,
            primary: None,
            secondary: None,
            ..
        }
    ));
}

#[test]
fn exhausted_active_limit_blocks_dispatch_even_when_plan_is_present() {
    let mut p = Peer::new(config());
    p.until("account/rateLimits/read");
    p.result(json!({"ordinaryUsageAllowed":true,"rateLimits":{"primary":{"usedPercent":100}}}))
        .unwrap();
    assert!(matches!(
        p.events.last(),
        Some(Event::Blocked(Error::Quota))
    ));
    assert_eq!(p.apply(start()), Err(Error::Busy));
}

fn patch_request(id: u64, item: &str) -> Input {
    request(
        json!(id),
        "item/fileChange/requestApproval",
        json!({"itemId":item,"reason":"Generic reason"}),
    )
}
fn patch(p: &mut Peer, changes: Value) {
    p.notify("item/started",json!({"threadId":"thread","turnId":"t","item":{"id":"edit","type":"fileChange","changes":changes}})).unwrap();
}
fn diff() -> Value {
    json!([{"path":"/checkout/src/old.rs","kind":{"type":"update","move_path":"src/new.rs"},"diff":"-before\n+after"},
        {"path":"remove.txt","kind":{"type":"delete"},"diff":"-old"}])
}
fn approve(id: &str) -> Input {
    Input::Decide {
        id: id.into(),
        allow: true,
    }
}

#[test]
fn simultaneous_approvals_keep_numeric_and_string_rpc_ids_distinct() {
    let mut p = Peer::active();
    p.apply(approval()).unwrap();
    assert!(
        matches!(p.events.last(), Some(Event::Permission {id, summary, ..})
        if id == "n0" && summary.contains("echo fixture"))
    );
    patch(&mut p, diff());
    p.apply(request(
        json!("0"),
        "item/fileChange/requestApproval",
        json!({"itemId":"edit"}),
    ))
    .unwrap();
    assert!(
        matches!(p.events.last(), Some(Event::Permission {id, summary, ..})
        if id == "s0" && summary.contains("Delete remove.txt"))
    );

    p.apply(Input::Decide {
        id: "s0".into(),
        allow: false,
    })
    .unwrap();
    assert_eq!(
        p.current(),
        &json!({"id":"0","result":{"decision":"decline"}})
    );
    assert_eq!(p.events.last(), Some(&Event::Resolved("s0".into())));
    assert_eq!(p.apply(approve("s0")), Err(Error::Stale));

    p.apply(approve("n0")).unwrap();
    assert_eq!(p.current(), &json!({"id":0,"result":{"decision":"accept"}}));
    assert_eq!(p.events.last(), Some(&Event::Resolved("n0".into())));
    assert_eq!(p.apply(approve("n0")), Err(Error::Stale));
}

#[test]
fn command_scopes_that_cannot_be_approved_once_never_open_a_prompt() {
    let mut p = Peer::active();
    let before = p.events.len();
    for (i, (key, value)) in [
        ("cwd", json!("/other")),
        ("kind", json!("writeStdin")),
        ("grantRoot", json!("/other")),
        ("networkApprovalContext", json!({"host":"example.invalid"})),
        ("additionalPermissions", json!({"network":{"enabled":true}})),
        ("availableDecisions", json!(["acceptForSession", "decline"])),
    ]
    .into_iter()
    .enumerate()
    {
        let mut args = json!({"command":"echo fixture","cwd":"/checkout","itemId":format!("cmd-{i}"),"availableDecisions":["accept","decline"]});
        args[key] = value;
        p.apply(request(
            json!(i),
            "item/commandExecution/requestApproval",
            args,
        ))
        .unwrap();
        assert_eq!(
            p.current(),
            &json!({"id":i,"result":{"decision":"decline"}})
        );
        assert_eq!(
            &p.events[before + i..],
            &[Event::CommandRefused(CommandRefusal::UnsupportedScope)]
        );
        assert_eq!(p.apply(approve(&format!("n{i}"))), Err(Error::Stale));
    }
}

#[test]
fn file_approval_binds_exact_paths_and_expires_when_the_patch_changes() {
    let mut p = Peer::active();
    patch(&mut p, diff());
    p.apply(patch_request(1, "edit")).unwrap();
    let Some(Event::Permission { summary, .. }) = p.events.last() else {
        panic!()
    };
    for part in [
        "/checkout",
        "Update src/old.rs → src/new.rs",
        "Delete remove.txt",
        "-before",
        "+after",
        "-old",
    ] {
        assert!(summary.contains(part));
    }
    let update =
        |changes| json!({"threadId":"thread","turnId":"t","itemId":"edit","changes":changes});
    p.notify("item/fileChange/patchUpdated", update(diff()))
        .unwrap();
    assert!(matches!(p.events.last(), Some(Event::Permission { .. })));
    let mut revised = diff();
    revised[0]["diff"] = json!("+different");
    p.notify("item/fileChange/patchUpdated", update(revised))
        .unwrap();
    assert_eq!(p.current()["result"]["decision"], "decline");
    assert_eq!(p.current()["id"], 1);
    assert!(p.events.contains(&Event::Resolved("n1".into())));
    assert_eq!(p.apply(approve("n1")), Err(Error::Stale));
    p.apply(patch_request(2, "edit")).unwrap();
    assert!(
        matches!(p.events.last(),Some(Event::Permission{summary,..}) if summary.contains("+different"))
    );
    p.notify("item/completed",json!({"threadId":"thread","turnId":"t","item":{"id":"edit","type":"fileChange","status":"declined"}})).unwrap();
    assert_eq!(p.apply(approve("n2")), Err(Error::Stale));
    p.apply(patch_request(3, "edit")).unwrap();
    assert_eq!(p.current()["result"]["decision"], "decline");
}

#[test]
fn file_approval_rejects_missing_malformed_external_and_mismatched_items() {
    let mut p = Peer::active();
    p.apply(patch_request(1, "missing")).unwrap();
    assert_eq!(p.current()["result"]["decision"], "decline");
    assert!(
        matches!(p.events.last(),Some(Event::Progress(reason)) if reason.contains("Declined file approval"))
    );
    patch(&mut p, diff());
    p.apply(patch_request(2, "another")).unwrap();
    assert_eq!(p.current()["result"]["decision"], "decline");
    p.apply(request(
        json!(3),
        "item/fileChange/requestApproval",
        json!({"itemId":"edit","changes":[]}),
    ))
    .unwrap();
    assert_eq!(p.current()["result"]["decision"], "decline");
    for (pointer, value) in [
        ("/0/path", "/other/path"),
        ("/0/path", "../../other"),
        ("/0/path", "bad\nname"),
        ("/0/kind/move_path", "/outside"),
        ("/0/kind/type", "unknown"),
        ("/0/diff", ""),
    ] {
        let mut p = Peer::active();
        let mut changes = diff();
        *changes.pointer_mut(pointer).unwrap() = json!(value);
        patch(&mut p, changes);
        p.apply(patch_request(4, "edit")).unwrap();
        assert_eq!(p.current()["result"]["decision"], "decline");
        assert_eq!(p.apply(approve("n4")), Err(Error::Stale));
    }
}

#[path = "codex_protocol/mcp.rs"]
mod mcp;

#[path = "codex_protocol/existing.rs"]
mod existing;

#[test]
fn requested_effort_cannot_be_dropped_or_changed_before_ready() {
    for effort in [Value::Null, json!("medium")] {
        let mut c = config();
        c.effort = Some("high".into());
        let mut p = Peer::new(c);
        p.until("thread/start");
        assert_eq!(
            p.current()["params"]["config"]["model_reasoning_effort"],
            "high"
        );
        let mut opened = defaults("thread/start", true);
        opened["reasoningEffort"] = effort;
        assert_eq!(p.result(opened), Err(Error::Model));
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ready { .. })));
    }
}

#[test]
fn reviewed_resume_requires_the_original_account_and_an_advertised_default() {
    let mut first = Peer::new(config());
    first.until("thread/start");
    let Event::Account(bound) = &first.events[0] else {
        panic!()
    };
    let mut c = config();
    c.account = Some(bound.clone());
    c.resume = Some("thread".into());
    c.model = Some("fixture".into());
    c.apply_preferences = true;
    let mut wrong = Peer::new(c.clone());
    wrong.until("account/read");
    let mut identity = auth();
    identity["workspaceRouting"]["chatgptAccountId"] = json!("other");
    assert_eq!(wrong.result(identity), Err(Error::Auth));
    assert!(wrong.sent.iter().all(|m| m["method"] != "thread/resume"));
    for choice in [Value::Null, json!("ultra"), json!("absent")] {
        let mut p = Peer::new(c.clone());
        p.until("model/list");
        let mut catalog = defaults("model/list", false);
        catalog["data"][0]["defaultReasoningEffort"] = choice;
        assert!(p.result(catalog).is_err());
        assert!(p.sent.iter().all(|m| m["method"] != "thread/resume"));
    }
}

#[test]
fn cancellation_requires_matching_acknowledgement_decline_and_interruption() {
    for case in [
        "confirmed",
        "other-request",
        "missing-ack",
        "other-item",
        "ran",
        "stop",
        "allow",
        "failed",
        "completed",
        "unsettled",
    ] {
        let mut p = Peer::active();
        let mut command = json!({"threadId":"thread","turnId":"t","item":{"id":"cmd",
            "type":"commandExecution","status":"inProgress"}});
        if case == "confirmed" {
            // An earlier one-time approval must have no bearing on the
            // independently scoped denial or the final interruption.
            let mut prior = command.clone();
            prior["item"]["id"] = json!("first");
            p.notify("item/started", prior.clone()).unwrap();
            p.apply(request(json!(5), "item/commandExecution/requestApproval",
                json!({"command":"echo first","itemId":"first","cwd":"/checkout","availableDecisions":["accept","cancel"]}))).unwrap();
            p.apply(Input::Decide {
                id: "n5".into(),
                allow: true,
            })
            .unwrap();
            assert_eq!(p.current()["result"]["decision"], "accept");
            p.notify(
                "serverRequest/resolved",
                json!({"threadId":"thread","requestId":5}),
            )
            .unwrap();
            prior["item"]["status"] = json!("completed");
            prior["item"]["exitCode"] = json!(0);
            p.notify("item/completed", prior).unwrap();
        }
        if case == "other-item" {
            command["item"]["id"] = json!("another");
        }
        p.notify("item/started", command.clone()).unwrap();
        p.apply(approval()).unwrap();
        p.apply(Input::Decide {
            id: "n0".into(),
            allow: case == "allow",
        })
        .unwrap();
        assert_eq!(
            p.current()["result"]["decision"],
            if case == "allow" { "accept" } else { "cancel" }
        );
        if case != "missing-ack" {
            p.notify(
                "serverRequest/resolved",
                json!({"threadId":"thread","requestId":if case == "other-request" {1} else {0}}),
            )
            .unwrap();
        }
        if case == "stop" {
            p.apply(stop()).unwrap();
            p.result(json!({})).unwrap();
        }
        command["item"]["status"] = json!("declined");
        if case == "ran" {
            command["item"]["exitCode"] = json!(0);
        }
        p.notify("item/completed", command).unwrap();
        assert!(
            !p.events
                .iter()
                .any(|e| matches!(e, Event::CommandRefused(_)))
        );
        let status = match case {
            "completed" | "failed" => case,
            _ => "interrupted",
        };
        p.notify(
            "turn/completed",
            json!({"threadId":"thread","turn":{"id":"t","status":status}}),
        )
        .unwrap();
        p.until("thread/backgroundTerminals/list");
        assert!(!p.events.iter().any(|e| matches!(e, Event::Ended { .. })));
        if case == "unsettled" {
            assert!(p.result(json!({"data":[{"id":"unknown"}]})).is_err());
            continue;
        }
        p.result(empty()).unwrap();
        let expected = match case {
            "confirmed" => End::PermissionDenied,
            "completed" => End::Completed,
            "failed" => End::Failed,
            _ => End::Interrupted,
        };
        assert_eq!(
            p.events.last(),
            Some(&Event::Ended {
                turn: "t".into(),
                status: expected
            }),
            "{case}"
        );
    }
}

#[test]
fn side_chat_dynamic_tools_admit_only_the_application_envelope() {
    let mut p = Peer::active_with(Config {
        role: "side_chat".into(),
        tools: multplx_host::tools::schemas("side_chat"),
        ..config()
    });
    let before = p.events.len();
    p.apply(request(
        json!(1),
        "item/tool/call",
        json!({
            "callId":"blocked","tool":"mx_delegate","arguments":{}
        }),
    ))
    .unwrap();
    assert_eq!(p.events.len(), before);
    assert_eq!(p.current()["result"]["success"], false);
    let read = json!({"action":"inspect","operation":"read_chat_reference","arguments":{"handle":"source"}});
    p.apply(request(
        json!(2),
        "item/tool/call",
        json!({
            "callId":"live","tool":"mx_application","arguments":{"request":read.to_string()}
        }),
    ))
    .unwrap();
    assert!(
        matches!(p.events.last(), Some(Event::Call { id, name, .. }) if id == "live" && name == "mx_application")
    );
}

#[test]
fn resumed_thread_can_use_original_revise_schema_for_review_repair() {
    // The saved thread knows the old definitions. The current owner supplies
    // fresh instructions on the next turn without replacing the tool list.
    let mut old = config();
    old.tools.push(json!({
        "name":"mx_revise","description":"Replace an idle direct child's brief with a new revision.",
        "inputSchema":{"type":"object","additionalProperties":false,"required":["binding","text"],
            "properties":{
                "binding":{"type":"string","minLength":64,"maxLength":64,"description":"Opaque binding for a direct child from the latest mx_inspect."},
                "text":{"type":"string","minLength":1,"maxLength":32768}
            }}
    }));
    let mut initial = Peer::new(old.clone());
    initial.until("thread/start");
    let Event::Account(account) = &initial.events[0] else {
        panic!()
    };
    let mut current = config();
    current.resume = Some("thread".into());
    current.account = Some(account.clone());
    current.tools = multplx_host::tools::schemas("orchestrator");
    let revised = current
        .tools
        .iter()
        .find(|s| s["name"] == "mx_revise")
        .unwrap();
    assert_eq!(old.tools[1]["inputSchema"], revised["inputSchema"]);
    current.instructions = include_str!("../../../macos/Runtime/AGENTS.md").into();
    let mut p = Peer::new(current);
    p.until("thread/resume");
    assert!(p.current()["params"].get("dynamicTools").is_none());
    p.until("thread/backgroundTerminals/list");
    p.result(empty()).unwrap();
    p.apply(start()).unwrap();
    assert!(
        p.current()["params"]["additionalContext"]["multplx"]["value"]
            .as_str()
            .unwrap()
            .contains("review_repair.arguments")
    );
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
    let args = json!({"binding":format!("review:{}", "a".repeat(57)), "text":"Keep this review and update its prerequisite."});
    for (i, name, input, output) in [
        (
            1,
            "mx_inspect",
            json!({}),
            json!({"agents":[{"review_repair":{"arguments":args}}]}),
        ),
        (
            2,
            "mx_revise",
            args.clone(),
            json!({"status":"saved","paused":true}),
        ),
    ] {
        let id = format!("call-{i}");
        p.apply(request(
            json!(i),
            "item/tool/call",
            json!({"callId":id,"arguments":input,"tool":name}),
        ))
        .unwrap();
        assert_eq!(
            p.events.last(),
            Some(&Event::Call {
                id: id.clone(),
                name: name.into(),
                args: input
            })
        );
        p.apply(Input::ToolResult {
            id,
            result: output,
            error: false,
        })
        .unwrap();
        assert_eq!(p.current()["result"]["success"], true);
    }
}

#[path = "codex_protocol/full_access.rs"]
mod full_access;

#[test]
fn refusal_note_requires_an_automatic_reply_not_a_provider_status_or_text() {
    for automatic in [false, true] {
        let mut p = active_read_only();
        let mut command = json!({"threadId":"thread","turnId":"t","item":{"id":"cmd","type":"commandExecution","status":"inProgress"}});
        p.notify("item/started", command.clone()).unwrap();
        p.notify("item/mcpToolCall/progress",json!({"threadId":"thread","turnId":"t","message":"Multplx declined a command approval because this assignment is read-only. That request did not go to your Inbox."})).unwrap();
        if automatic {
            let out = p.adapter.handle(approval()).unwrap();
            assert_eq!(out.len(), 2);
            assert!(
                matches!(&out[0],Output::Send(v) if v == &json!({"id":0,"result":{"decision":"cancel"}}))
            );
            assert_eq!(
                out[1],
                Output::Event(Event::CommandRefused(CommandRefusal::ReadOnly))
            );
            p.notify(
                "serverRequest/resolved",
                json!({"threadId":"thread","requestId":0}),
            )
            .unwrap();
        }
        command["item"]["status"] = json!("declined");
        p.notify("item/completed", command).unwrap();
        p.notify(
            "turn/completed",
            json!({"threadId":"thread","turn":{"id":"t","status":"interrupted"}}),
        )
        .unwrap();
        p.until("thread/backgroundTerminals/list");
        p.result(empty()).unwrap();
        // The only note was in the exact reply's outputs above, never
        // synthesized by a completion, progress message or actor action.
        assert!(
            !p.events
                .iter()
                .any(|event| matches!(event, Event::Permission { .. } | Event::CommandRefused(_)))
        );
        assert_eq!(
            p.events.last(),
            Some(&Event::Ended {
                turn: "t".into(),
                status: End::Interrupted
            })
        );
    }
}

#[test]
fn only_an_explicit_completed_final_answer_carries_answer_proof() {
    let mut peer = Peer::active();
    for (i, phase) in [
        Value::Null,
        json!("commentary"),
        json!("partial_answer"),
        json!("future"),
        json!(false),
        json!({"name":"final_answer"}),
        json!("final_answer"),
    ]
    .into_iter()
    .enumerate()
    {
        let item = format!("message-{i}");
        peer.notify("item/completed",json!({"threadId":"thread","turnId":"t","item":{"id":item,"type":"agentMessage","text":"same text","phase":phase}})).unwrap();
        let text = "same text".to_owned();
        let expected = if phase == "final_answer" {
            Event::FinalAnswer { item, text }
        } else if phase.is_null() {
            Event::Final { item, text }
        } else {
            Event::DisplayOnly { item, text }
        };
        assert_eq!(peer.events.last(), Some(&expected));
    }
}

#[test]
fn context_window_uses_last_call_only_and_clears_after_compaction() {
    let mut p = Peer::active();
    let mut params = json!({"threadId":"thread","turnId":"t","tokenUsage":{
        "total":{"inputTokens":1200,"outputTokens":300,"totalTokens":1500},
        "last":{"totalTokens":37},"modelContextWindow":100
    }});
    let method = "thread/tokenUsage/updated";
    let mut idle = Peer::new(config());
    idle.until("thread/start");
    idle.result(defaults("thread/start", true)).unwrap();
    let count = idle.events.len();
    idle.notify(method, params.clone()).unwrap();
    assert_eq!(idle.events.len(), count);
    p.notify(method, params.clone()).unwrap();
    assert!(p.events.ends_with(&[
        Event::ContextWindow(Some(multplx_host::protocol::ContextWindow {
            used_tokens: 37,
            capacity_tokens: 100,
        })),
        Event::Usage {
            input: 1200,
            output: 300,
            detail: UsageDetail {
                cache_write: Some(0),
                ..Default::default()
            }
        },
    ]));
    p.notify(
        "item/completed",
        json!({"threadId":"thread","turnId":"t","item":{"id":"c","type":"contextCompaction"}}),
    )
    .unwrap();
    assert_eq!(p.events.last(), Some(&Event::ContextWindow(None)));

    for (used, capacity) in [
        (json!(0), Value::Null),
        (json!(0), json!(0)),
        (json!(101), json!(100)),
        (json!(-1), json!(100)),
        (json!(1.5), json!(100)),
        (Value::Null, json!(100)),
    ] {
        params["tokenUsage"]["last"]["totalTokens"] = used;
        params["tokenUsage"]["modelContextWindow"] = capacity;
        let count = p.events.len();
        p.notify(method, params.clone()).unwrap();
        assert_eq!(p.events[count], Event::ContextWindow(None));
    }
    for field in ["turnId", "threadId"] {
        let mut active = Peer::active();
        let count = active.events.len();
        let mut stale = params.clone();
        stale[field] = json!("prior");
        assert_eq!(active.notify(method, stale), Err(Error::Stale));
        assert_eq!(active.events.len(), count);
    }
}
