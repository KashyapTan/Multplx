//! Real pipes and helper, synthetic vendor executable. Never use installed
//! providers, real accounts, an operational home, or a network connection.
use multplx_host::{protocol::Target, providers::*};
use serde_json::json;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::{Path, PathBuf},
    sync::mpsc::{self, Receiver},
    time::Duration,
};

const GUARD: &str = env!("CARGO_BIN_EXE_multplx-host");
const PEER: &str = r#"#!/usr/bin/python3 -I
import json, os, sys
assert os.environ["HOME"] == os.getcwd() == os.environ["CODEX_HOME"]
assert "OPENAI_API_KEY" not in os.environ
assert sys.argv[1:4] == ["app-server", "--listen", "stdio://"]
scenario = open("scenario").read().strip()
account = scenario != "login"
session = "saved"
loaded = scenario not in ("resume","queued","large-history","large-next","large-drift","long-history","oversized-history")
turn = "turn-1" if loaded else ("turn-3" if scenario=="large-next" else "turn-2")
ctx = dict(threadId=session,turnId=turn)
def emit(**fields):
    line=json.dumps(fields,ensure_ascii=False).encode()+b"\n"
    if len(line) > 1048576:
        for i in range(0,len(line),8191):
            os.write(1,line[i:i+8191])
        return
    # Split even a multi-byte codepoint. The guard must return the whole line.
    os.write(1,line[:-5])
    os.write(1,line[-5:])
def notify(method, **params):
    emit(method=method,params=params)
def results():
    # A valid synthetic PNG plus text and a large secondary dataset.
    import base64,struct,zlib
    def chunk(kind,body):
        return struct.pack(">I",len(body))+kind+body+struct.pack(">I",zlib.crc32(kind+body))
    png=b"\x89PNG\r\n\x1a\n"
    png+=chunk(b"IHDR",struct.pack(">IIBBBBB",640,480,8,2,0,0,0))
    png+=chunk(b"IDAT",zlib.compress((b"\0"+bytes(range(256))*7+b"x"*128)*480,0))
    png+=chunk(b"IEND",b"")
    image=base64.b64encode(png).decode()
    assert len(image)>1048576
    suffix="b" if loaded and scenario=="large-drift" else "a"
    content=[
        dict(content=[dict(type="image",data=image,mimeType="image/png")]),
        dict(content=[dict(type="text",text="x"*1048576+suffix)],structuredContent=[12]*12000)]
    return [dict(type="mcpToolCall",id=name,server="example",tool=name,
                arguments={},status="completed",result=value) for name,value in zip(("screenshot","dataset"),content)]
def thread():
    return dict(id=session,status=dict(type="idle" if loaded else "notLoaded"),modelProvider="openai",cwd=cwd,turns=[])
for line in sys.stdin:
    req=json.loads(line)
    method=req.get("method","reply")
    with open("log","a") as f: print(method,file=f)
    p=req.get("params",{})
    def reply(**result): emit(id=req["id"],result=result)
    if method=="initialize":
        print("secret stderr",file=sys.stderr)
        if scenario=="malformed":
            print("not-json",flush=True)
            break
        if scenario=="oversize":
            print("x"*1048577,flush=True)
            break
        reply(userAgent="multplx/0.174.0 (fixture)",codexHome=os.environ["CODEX_HOME"])
    elif method=="initialized": pass
    elif method=="config/read":
        cwd=p["cwd"]
        config=dict(agents=dict(enabled=False),features=dict(hooks=False,apps=False,plugins=False,goals=False,multi_agent=False,multi_agent_v2=False,skill_mcp_dependency_install=False),skills=dict(include_instructions=False),
            model_provider="openai",forced_login_method="chatgpt",cli_auth_credentials_store="file",approval_policy="on-request",
            approvals_reviewer="user",sandbox_mode=None,default_permissions="multplx-read-only",
            permissions={"multplx-read-only":dict(network={"enabled":False},filesystem={":minimal":"read",cwd:"read"})},mcp_servers={},projects={cwd:dict(trust_level="untrusted")})
        if scenario=="large":
            config["mcp_oauth_credentials_store"]="file"
            config["features"].update(mcp_connection_sharing=False,mcp_lazy_stdio_startup=False)
            config["mcp_servers"]["example"]=dict(url="https://example.invalid/mcp",enabled=True,environment_id="local",tool_timeout_sec=None)
        reply(config=config)
    elif method=="mcpServerStatus/list" and scenario=="large":
        reply(data=[dict(name="example",runtimeStatus="connected",httpOrigin="https://example.invalid",
            authStatus="unsupported",toolsError=None,tools={name:dict(name=name) for name in ("screenshot","dataset")})],nextCursor=None)
    elif method=="configRequirements/read": reply(requirements=None)
    elif method=="skills/list": reply(data=[dict(cwd=cwd,errors=[],skills=[])])
    elif method=="account/read":
        if account: reply(account=dict(type="chatgpt",email="test@example.invalid",planType="plus"),userId="u1",workspaceRouting=dict(chatgptAccountId="personal-1"),requiresOpenaiAuth=True)
        else: reply(account=None,requiresOpenaiAuth=True)
    elif method=="account/logout":
        account=False
        reply()
        notify("account/updated",authMode=None,planType=None)
    elif method=="account/login/start":
        assert p["type"]=="chatgpt"
        reply(type="chatgpt",loginId="login",authUrl="https://auth.openai.com/oauth/authorize?private")
        account=True
        notify("account/login/completed",loginId="login",success=True)
    elif method=="model/list":
        reply(data=[dict(model="fixture",hidden=False,isDefault=True,supportedReasoningEfforts=[dict(reasoningEffort="medium")])],nextCursor=None)
    elif method=="account/rateLimits/read": reply(ordinaryUsageAllowed=True,rateLimits=dict(primary=dict(usedPercent=10)))
    elif method=="thread/loaded/list": reply(data=[],nextCursor=None)
    elif method=="thread/turns/list" and scenario in ("large-history","large-next","large-drift","long-history","oversized-history"):
        assert p["limit"]==1 and p["itemsView"]=="full" and p["threadId"]==session
        index=int(p["cursor"] or 0)
        count=3 if scenario=="large-next" else 2
        previous=["turn-1","adjacent","turn-2"][min(index,2)]
        if scenario=="long-history":
            count=5000
            previous="ordinary-"+str(index)
            items=[dict(type="agentMessage",id="reply",text="A normal message")]
        elif scenario=="oversized-history":
            items=[dict(type="agentMessage",id="reply",text="x"*1048576)]
        elif index < 2:
            # Two adjacent turns each contain an attachment that fit when
            # submitted, plus a capture and a dataset kept by the provider.
            image=dict(type="image",url="data:image/png;base64,"+"A"*(600*1024))
            items=[dict(type="userMessage",id="user",content=[image])]+results()
        else:
            items=[dict(type="agentMessage",id="reply",text="Confirmed")]
        cursor=str(index+1) if index+1<count else None
        reply(data=[dict(id=previous,status="completed",itemsView="full",items=items)],nextCursor=cursor)
    elif method=="thread/turns/list":
        reply(data=[dict(id="turn-1",status="interrupted",itemsView="full",items=[dict(type="agentMessage",id="i",text="Hello 🌱")])],nextCursor=None)
    elif method in ("thread/start","thread/resume"):
        if method=="thread/resume":
            assert not loaded and p=={"threadId":session,"excludeTurns":True}
            loaded=True
        else: assert p["cwd"]==cwd
        reply(thread=thread(),model="fixture",modelProvider="openai",cwd=cwd,runtimeWorkspaceRoots=[cwd],instructionSources=[],
            approvalPolicy="on-request",approvalsReviewer="user",activePermissionProfile=dict(id="multplx-read-only",extends=None),sandbox=dict(type="readOnly",networkAccess=False))
    elif method=="turn/start":
        assert p["threadId"]==session
        if scenario=="lost": break
        running=dict(id=turn,status="inProgress")
        reply(turn=running)
        notify("turn/started",threadId=session,turn=running)
        if scenario=="large":
            items=results()
            for item in items:
                notify("item/started",**ctx,item=dict(item,status="inProgress",result=None))
                notify("item/completed",**ctx,item=item)
            notify("item/completed",**ctx,item=dict(type="agentMessage",id="done",text="Ready",phase="final_answer"))
            notify("turn/completed",threadId=session,turn=dict(id=turn,status="completed",items=items))
            continue
        notify("item/started",**ctx,item=dict(type="agentMessage",id="i",text=""))
        notify("item/agentMessage/delta",**ctx,itemId="i",delta="Hello 🌱")
        notify("item/completed",**ctx,item=dict(type="agentMessage",id="i",text="Hello 🌱"))
        emit(id=81,method="item/tool/call",params=dict(**ctx,callId="call",tool="mx_inspect",arguments={}))
    elif method=="reply":
        assert req["id"]==81 and req["result"]["success"]
        if scenario=="resume": notify("item/completed",**ctx,item=dict(type="agentMessage",id="reply",text="Confirmed",phase="final_answer"))
        if scenario in ("complete","resume","large-history","large-next","long-history"): notify("turn/completed",threadId=session,turn=dict(id=turn,status="completed"))
    elif method=="turn/interrupt":
        assert p==ctx
        reply()
        if scenario=="uncertain": break
        notify("turn/completed",threadId=session,turn=dict(id=turn,status="interrupted"))
    elif method=="thread/read": reply(thread=thread())
    elif method=="thread/queue/list" and scenario=="queued": reply(data=[{"id":"unsafe"}],nextCursor=None)
    elif method in ("thread/queue/list","thread/backgroundTerminals/list"): reply(data=[],nextCursor=None)
    else: raise Exception(method)
"#;

struct Fixture {
    _temp: tempfile::TempDir,
    config: Config,
}

impl Fixture {
    fn new(scenario: &str) -> Self {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let home = root.join("private");
        let cwd = root.join("checkout");
        fs::create_dir(&home).unwrap();
        fs::create_dir(&cwd).unwrap();
        fs::write(home.join("scenario"), scenario).unwrap();
        let executable = root.join("peer");
        // macOS /usr/bin/python3 is an xcrun launcher. Resolve the real
        // interpreter before launch so the guard never observes an exec.
        let interpreter = std::process::Command::new("/usr/bin/python3")
            .env_clear()
            .args(["-I", "-c", "import sys; print(sys.prefix + '/Resources/Python.app/Contents/MacOS/Python' if sys.platform == 'darwin' else sys.executable)"])
            .output()
            .unwrap();
        let script = PEER.replacen(
            "/usr/bin/python3",
            std::str::from_utf8(&interpreter.stdout).unwrap().trim(),
            1,
        );
        fs::write(&executable, &script).unwrap();
        fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
        let config = Config {
            home,
            cwd,
            executable,
            provider: "codex".into(),
            version: "0.174.0".into(),
            role: "worker".into(),
            instructions: "Synthetic request".into(),
            model: Some("fixture".into()),
            sha256: format!("{:x}", Sha256::digest(&script)),
            tools: vec![
                json!({"name":"mx_inspect","description":"test","inputSchema":{"type":"object"}}),
            ],
            ..Config::default()
        };
        Self {
            _temp: temp,
            config,
        }
    }

    fn log(&self) -> String {
        fs::read_to_string(self.config.home.join("log")).unwrap_or_default()
    }

    fn launch(&self, execution: &str) -> Peer {
        let before = self.log();
        let target = Target {
            home_id: "h".into(),
            owner_id: "o".into(),
            epoch: 1,
            conversation_id: self.config.home.to_string_lossy().into_owned(),
            task_id: "same".into(),
            attempt_id: "attempt".into(),
            generation: 1,
            revision: 1,
            execution_id: execution.into(),
            session_id: self.config.resume.clone(),
            turn_id: None,
        };
        let (tx, rx) = mpsc::channel();
        let handle = Execution::launch_with(
            PathBuf::from(GUARD),
            self.config.clone(),
            target.clone(),
            "root".into(),
            "lease".into(),
            Some("worktree".into()),
            move |o| tx.send(o).is_ok(),
        )
        .unwrap();
        let mut peer = Peer {
            handle,
            target,
            rx,
            account: None,
        };
        assert!(matches!(peer.next(), Observation::Launched(_)));
        assert_eq!(self.log(), before);
        peer.send(Control::Open);
        peer
    }
}
struct Peer {
    handle: Execution,
    target: Target,
    rx: Receiver<Observation>,
    account: Option<String>,
}
impl Peer {
    fn next(&mut self) -> Observation {
        let obs = self.rx.recv_timeout(Duration::from_secs(15)).unwrap();
        match &obs {
            Observation::Event(Event::Account(account)) => self.account = Some(account.clone()),
            Observation::Event(Event::Ready { session, .. }) => {
                self.target.session_id = Some(session.clone())
            }
            Observation::Event(Event::Started { turn }) => self.target.turn_id = Some(turn.clone()),
            _ => (),
        }
        obs
    }
    fn send(&self, c: Control) {
        self.handle.send(&self.target, c).unwrap();
    }
    fn event(&mut self) -> Event {
        match self.next() {
            Observation::Event(e) => e,
            o => panic!("expected event, received {o:?}"),
        }
    }
    fn begin(&mut self) {
        assert!(matches!(self.event(), Event::Account(_)));
        assert_eq!(self.event(), Event::Models(vec!["fixture".into()]));
        assert!(matches!(self.event(), Event::Efforts { .. }));
        assert!(matches!(
            self.event(),
            Event::AccountUsage {
                allowed: Some(true),
                ..
            }
        ));
        assert!(matches!(self.event(), Event::Ready { .. }));
        self.send(Control::Start {
            id: self.target.execution_id.clone(),
            text: format!("Request for {}", self.target.execution_id),
        });
        assert_eq!(self.handle.send(&self.target, start()), Err(Error::Stale));
    }
    fn active(&mut self) {
        self.begin();
        assert!(matches!(self.event(), Event::Started { .. }));
        assert!(matches!(self.event(),Event::Delta{text,..} if text=="Hello 🌱"));
        assert!(matches!(self.event(),Event::Final{text,..} if text=="Hello 🌱"));
        assert!(matches!(self.event(),Event::Call{id,..} if id=="call"));
        let reply = || Control::ToolResult {
            id: "call".into(),
            result: json!({"ok":true}),
            error: false,
        };
        self.send(reply());
        assert_eq!(self.handle.send(&self.target, reply()), Err(Error::Stale));
    }
    fn exited(&mut self) {
        assert!(matches!(self.next(),Observation::Exited(exit) if exit.output_closed));
    }
}
fn start() -> Control {
    Control::Start {
        id: "message".into(),
        text: "Hello".into(),
    }
}

#[test]
fn interrupt_is_scoped_and_requires_terminal_evidence() {
    let (a, b) = (Fixture::new("interrupt"), Fixture::new("complete"));
    let (mut selected, mut sibling) = (a.launch("a"), b.launch("b"));
    selected.active();
    sibling.active();
    assert_eq!(
        selected.handle.send(&sibling.target, Control::Interrupt),
        Err(Error::Stale)
    );
    selected.send(Control::Interrupt);
    assert_eq!(
        selected.handle.send(&selected.target, Control::Interrupt),
        Err(Error::Stale)
    );
    assert!(matches!(
        selected.event(),
        Event::Ended {
            status: End::Interrupted,
            ..
        }
    ));
    assert!(matches!(
        sibling.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    selected.exited();
    sibling.exited();
    assert_eq!(a.log().matches("turn/start").count(), 1);
    assert_eq!(a.log().matches("turn/interrupt").count(), 1);
    assert!(!a.log().contains("steer"));
    assert!(!b.log().contains("interrupt"));
}

#[test]
fn login_is_explicit_probe_only_and_private() {
    let mut f = Fixture::new("login");
    f.config.probe = true;
    let mut peer = f.launch("login");
    assert_eq!(peer.event(), Event::SignedOut);
    assert!(!f.log().contains("login/start"));
    peer.send(Control::Login);
    let url = peer.event();
    assert!(matches!(url, Event::LoginUrl(_)));
    assert!(!format!("{url:?}").contains("private"));
    assert!(matches!(peer.event(), Event::Account(_)));
    assert!(matches!(peer.event(), Event::Models(_)));
    assert!(matches!(peer.event(), Event::Efforts { .. }));
    assert!(matches!(
        peer.event(),
        Event::AccountUsage {
            allowed: Some(true),
            ..
        }
    ));
    assert!(matches!(peer.event(),Event::AccountDisplay(label) if label.contains("te…@ex…")));
    assert_eq!(peer.event(), Event::Probed);
    peer.exited();
    assert!(!f.log().contains("thread/start"));
}

#[test]
fn lost_send_and_lost_stop_never_release_or_retry() {
    for mode in ["lost", "uncertain"] {
        let f = Fixture::new(mode);
        let mut peer = f.launch(mode);
        if mode == "lost" {
            peer.begin()
        } else {
            peer.active();
            peer.send(Control::Interrupt);
        }
        assert!(matches!(peer.next(), Observation::Failure(_)));
        peer.exited();
        assert_eq!(f.log().matches("turn/start").count(), 1);
    }
}

#[test]
fn rejects_invalid_frames_auth_drift_and_unverified_executables() {
    for mode in ["malformed", "oversize", "account"] {
        let mut f = Fixture::new(mode);
        if mode == "account" {
            f.config.account = Some("other".into());
        }
        let mut peer = f.launch(mode);
        let obs = peer.next();
        assert!(matches!(obs, Observation::Failure(_)));
        if mode == "oversize" {
            assert!(matches!(obs, Observation::Failure(Error::Oversize)));
        }
        if mode == "account" {
            assert!(matches!(obs, Observation::Failure(Error::Auth)));
        }
        peer.exited();
        assert!(!f.log().contains("thread/start"));
    }
    let mut f = Fixture::new("untrusted");
    f.config.sha256 = "0".repeat(64);
    assert!(Driver::spawn_with(Path::new(GUARD), f.config.clone()).is_err());
    f.config.provider = "unknown".into();
    assert!(matches!(
        Driver::spawn_with(Path::new(GUARD), f.config),
        Err(Error::Unsupported)
    ));
}

#[test]
fn verified_interrupt_then_exact_resume_and_fresh_turn() {
    let mut f = Fixture::new("interrupt");
    let mut original = f.launch("first");
    original.active();
    original.send(Control::Interrupt);
    assert!(matches!(
        original.event(),
        Event::Ended {
            status: End::Interrupted,
            ..
        }
    ));
    original.exited();
    f.config.account = original.account;
    f.config.resume = original.target.session_id;

    // A queued provider prompt cannot be overheard by loading the thread.
    fs::write(f.config.home.join("scenario"), "queued").unwrap();
    let mut blocked = f.launch("blocked");
    assert!(matches!(blocked.event(), Event::Account(_)));
    assert!(matches!(blocked.event(), Event::Models(_)));
    assert!(matches!(blocked.event(), Event::Efforts { .. }));
    assert!(matches!(
        blocked.event(),
        Event::AccountUsage {
            allowed: Some(true),
            ..
        }
    ));
    assert!(matches!(
        blocked.next(),
        Observation::Failure(Error::Uncertain)
    ));
    blocked.exited();
    assert!(!f.log().contains("thread/resume"));
    assert_eq!(f.log().matches("turn/start").count(), 1);

    fs::write(f.config.home.join("scenario"), "resume").unwrap();
    let mut fresh = f.launch("replacement");
    fresh.active();
    assert_eq!(fresh.target.turn_id.as_deref(), Some("turn-2"));
    assert!(
        matches!(fresh.event(), Event::FinalAnswer { item, text } if item == "reply" && text == "Confirmed")
    );
    assert!(matches!(
        fresh.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    fresh.exited();
    let log = f.log();
    assert_eq!(log.matches("thread/start").count(), 1);
    assert_eq!(log.matches("thread/resume").count(), 1);
    assert_eq!(log.matches("turn/start").count(), 2);
    assert!(!log.contains("steer"));
}

#[test]
fn replaced_executable_cannot_accept_input_or_redirect_stop() {
    let f = Fixture::new("changed");
    let mut driver = Driver::spawn_with(Path::new(GUARD), f.config.clone()).unwrap();
    let pinned = driver.proof().clone();
    assert!(driver.try_exit().unwrap().is_none());
    driver.open().unwrap();
    assert_eq!(driver.open(), Err(Error::Stale));
    let deadline = std::time::Instant::now() + Duration::from_secs(15);
    while !driver
        .poll(Duration::from_millis(200))
        .unwrap()
        .iter()
        .any(|e| matches!(e, Event::Ready { .. }))
    {
        assert!(std::time::Instant::now() < deadline);
    }
    let previous = f.config.executable.with_extension("previous");
    fs::rename(&f.config.executable, &previous).unwrap();
    fs::copy(previous, &f.config.executable).unwrap();
    let message = || Input::Start {
        id: "one".into(),
        text: "do not send".into(),
    };
    assert_eq!(driver.input(message()), Err(Error::Transport));
    assert_eq!(driver.input(message()), Err(Error::Busy));
    assert_eq!(driver.stop().unwrap().process, pinned);
    assert_eq!(driver.try_exit().unwrap().unwrap().process, pinned);
    assert!(!f.log().contains("turn/start"));
}

#[test]
fn explicit_logout_rechecks_bound_account_and_exits_without_login_or_turn() {
    let mut fixture = Fixture::new("verified");
    fixture.config.probe = true;
    let mut probe = fixture.launch("probe");
    while probe.event() != Event::Probed {}
    probe.exited();
    fixture.config.account = probe.account;
    fixture.config.logout = true;
    let mut logout = fixture.launch("out");
    assert_eq!(logout.event(), Event::LoggedOut);
    logout.exited();
    let log = fixture.log();
    assert_eq!(log.matches("account/logout").count(), 1);
    assert_eq!(log.matches("account/read").count(), 3);
    assert!(!log.contains("account/login/start"));
    assert!(!log.contains("turn/start"));
}

#[test]
fn large_tool_results_settle_once_then_resume_with_full_history_checks() {
    let mut fixture = Fixture::new("verified");
    fixture.config.probe = true;
    let mut probe = fixture.launch("probe");
    while probe.event() != Event::Probed {}
    probe.exited();

    fixture.config.probe = false;
    fixture.config.account = probe.account;
    fixture.config.mcp_servers = vec![ApprovedServer {
        name: "example".into(),
        revision: "f".repeat(32),
        entry: json!({"url":"https://example.invalid/mcp"}),
        executable_sha256: None,
    }];
    let scenario = fixture.config.home.join("scenario");
    fs::write(&scenario, "large").unwrap();
    let mut original = fixture.launch("original");
    assert!(matches!(original.event(), Event::Account(_)));
    assert!(matches!(original.event(), Event::Models(_)));
    assert!(matches!(original.event(), Event::Efforts { .. }));
    assert!(matches!(original.event(), Event::AccountUsage { .. }));
    assert!(matches!(original.event(), Event::McpStatus(rows) if rows[0].status == "active"));
    assert!(matches!(original.event(), Event::Ready { .. }));
    original.send(start());
    assert!(matches!(original.event(), Event::Started { .. }));
    for tool in ["screenshot", "dataset"] {
        for expected in [true, false] {
            assert!(matches!(
                original.event(),
                Event::Tool { id, name, active, .. }
                if id == tool && name == format!("example/{tool}") && active == expected
            ));
        }
    }
    assert!(matches!(original.event(), Event::FinalAnswer { text, .. } if text == "Ready"));
    assert!(matches!(
        original.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    original.exited();

    fixture.config.mcp_servers.clear();
    fixture.config.resume = original.target.session_id;
    fs::write(&scenario, "large-history").unwrap();
    let mut fresh = fixture.launch("fresh");
    fresh.active();
    assert_eq!(fresh.target.turn_id.as_deref(), Some("turn-2"));
    assert!(matches!(
        fresh.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    fresh.exited();

    fs::write(&scenario, "large-next").unwrap();
    let mut next = fixture.launch("next");
    next.active();
    assert_eq!(next.target.session_id, fixture.config.resume);
    assert_eq!(next.target.turn_id.as_deref(), Some("turn-3"));
    assert!(matches!(
        next.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    next.exited();

    // The second read differs only in a projected-away result byte.
    fs::write(&scenario, "large-drift").unwrap();
    let mut changed = fixture.launch("changed");
    assert!(matches!(changed.event(), Event::Account(_)));
    assert!(matches!(changed.event(), Event::Models(_)));
    assert!(matches!(changed.event(), Event::Efforts { .. }));
    assert!(matches!(changed.event(), Event::AccountUsage { .. }));
    assert!(matches!(
        changed.next(),
        Observation::Failure(Error::Resume)
    ));
    changed.exited();
    let log = fixture.log();
    assert_eq!(log.matches("thread/start").count(), 1);
    assert_eq!(log.matches("turn/start").count(), 3);
    assert_eq!(log.matches("thread/resume").count(), 3);
    assert_eq!(log.matches("thread/turns/list").count(), 14);
}

#[test]
fn long_history_reaches_the_last_cursor_and_unreadable_history_is_recoverable() {
    let mut fixture = Fixture::new("verified");
    fixture.config.probe = true;
    let mut probe = fixture.launch("probe");
    while probe.event() != Event::Probed {}
    probe.exited();

    fixture.config.probe = false;
    fixture.config.account = probe.account;
    fixture.config.resume = Some("saved".into());
    let scenario = fixture.config.home.join("scenario");
    fs::write(&scenario, "long-history").unwrap();
    let started = std::time::Instant::now();
    let mut long = fixture.launch("long");
    long.active();
    eprintln!(
        "Two verified history passes over 5,000 turns in {:?}",
        started.elapsed()
    );
    assert!(matches!(
        long.event(),
        Event::Ended {
            status: End::Completed,
            ..
        }
    ));
    long.exited();
    assert_eq!(fixture.log().matches("thread/turns/list").count(), 10000);

    fs::write(&scenario, "oversized-history").unwrap();
    let mut blocked = fixture.launch("blocked");
    assert!(matches!(blocked.event(), Event::Account(_)));
    assert!(matches!(blocked.event(), Event::Models(_)));
    assert!(matches!(blocked.event(), Event::Efforts { .. }));
    assert!(matches!(blocked.event(), Event::AccountUsage { .. }));
    assert!(matches!(
        blocked.next(),
        Observation::Failure(Error::ResumeOversize)
    ));
    blocked.exited();
    assert_eq!(fixture.log().matches("turn/start").count(), 1);
    assert_eq!(fixture.log().matches("thread/resume").count(), 1);
}
