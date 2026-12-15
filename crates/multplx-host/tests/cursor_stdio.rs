//! Real guard and provider driver, synthetic ACP stdio process.
//! No vendor install, credential files, terminal or network.
use multplx_host::providers::*;
use sha2::{Digest, Sha256};
use std::{
    fs,
    os::unix::fs::PermissionsExt,
    path::Path,
    process::Command,
    time::{Duration, Instant},
};

const PEER: &str = r#"#!/usr/bin/python3 -I
import json,os,sys
assert not any(k in os.environ for k in ['XAI_API_KEY','CURSOR_API_KEY','OPENAI_API_KEY','GROK_HOME','XDG_CONFIG_HOME'])
assert sys.argv[-2:]==['agent','stdio']
assert '--no-subagents' in sys.argv and '--no-auto-update' in sys.argv
assert sys.argv[sys.argv.index('--sandbox')+1]=='read-only'
assert 'private context' not in sys.argv
def receive(method):
  obj=json.loads(input())
  assert obj.get('method')==method
  return obj
def send(**kw):
  data=(json.dumps(dict(jsonrpc="2.0",**kw),ensure_ascii=False)+"\n").encode()
  # Split the multi-byte codepoint, and write unrelated data to stderr.
  ix=data.index(b'\xf0')+1 if b'\xf0' in data else 2
  os.write(1,data[:ix]); os.write(2,b'diagnostic\n'); os.write(1,data[ix:])
def update(event,**kw):
  send(method="session/update",params=dict(sessionId="saved",update=dict(sessionUpdate=event,**kw)))
home=os.environ['HOME']
assert home==os.path.join(os.path.dirname(__file__),'profile')
session=os.path.join(home,'sent')
resume=os.path.exists(session)
h=receive('initialize')
send(id=h['id'],result=dict(protocolVersion=1,agentCapabilities=dict(sessionCapabilities=dict(resume={},close={})),authMethods=[dict(id=k) for k in ['xai.api_key','oauth','cached_token']]))
h=receive('authenticate')
assert h['params']==dict(methodId='cached_token',_meta=dict(headless=True))
if os.getcwd()==home:
  assert '--model' not in sys.argv and '--effort' not in sys.argv
  if os.path.exists('expired'):
    send(id=h['id'],error=dict(code=-32000,message='expired'))
  else:
    send(id=h['id'],result={})
  assert not sys.stdin.read()
  sys.exit(0)
assert sys.argv[sys.argv.index('--model')+1]=='test-model'
send(id=h['id'],result={})
h=receive('session/resume' if resume else 'session/new')
assert h['params']['cwd']==os.getcwd()!=home and not h['params']['mcpServers']
assert h['params'].get('sessionId')==('saved' if resume else None)
send(id=h['id'],result=dict(sessionId='saved',configOptions=[dict(category="model",type="select",currentValue="test-model",options=[dict(value="test-model")])]))
h=receive('session/prompt')
assert h['params']['sessionId']=='saved'
assert h['params']['prompt'][0]['text']=='private context'
with open(session,'a') as f: f.write(h['params']['prompt'][1]['text']+'\n')
update("agent_message_chunk",content=dict(type="text",text="🌱"))
if not resume:
  update("tool_call",toolCallId="tool",kind="read",title="Read",status="pending")
  send(method="session/request_permission",id=7,params=dict(sessionId="saved",toolCall=dict(toolCallId="tool"),options=[
    dict(kind="allow_once",name="Once",optionId="yes"),dict(kind="reject_once",name="Deny",optionId="no")]))
  assert receive("session/cancel")['params']==dict(sessionId='saved')
  p=receive(None)
  assert p['id']==7 and p['result']==dict(outcome=dict(outcome="cancelled"))
  update("tool_call_update",toolCallId="tool",status="failed")
send(id=h['id'],result=dict(stopReason="end_turn" if resume else "cancelled"))
h=receive('session/close')
assert h['params']==dict(sessionId='saved')
send(id=h['id'],result={})
assert not sys.stdin.read()
"#;

fn poll(driver: &mut Driver) -> Vec<Event> {
    let deadline = Instant::now() + Duration::from_secs(5);
    loop {
        assert!(Instant::now() < deadline, "ACP peer did not respond");
        let events = driver.poll(Duration::from_millis(250)).unwrap();
        if !events.is_empty() {
            return events;
        }
    }
}

fn fixture() -> (tempfile::TempDir, Config) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    // /usr/bin/python3 on macOS is a launcher. Resolve the actual interpreter
    // before starting the guard so the child's executable stays the same.
    let executable = root.join("peer");
    let interpreter=Command::new("/usr/bin/python3").env_clear().args(["-I","-c",
        "import sys; print(sys.prefix + '/Resources/Python.app/Contents/MacOS/Python' if sys.platform == 'darwin' else sys.executable)"])
        .output().unwrap();
    assert!(interpreter.status.success());
    let source = PEER.replacen(
        "/usr/bin/python3",
        std::str::from_utf8(&interpreter.stdout).unwrap().trim(),
        1,
    );
    fs::write(&executable, &source).unwrap();
    fs::set_permissions(&executable, fs::Permissions::from_mode(0o700)).unwrap();
    let config = Config {
        provider: "cursor".into(),
        executable,
        version: "2.0.1".into(),
        sha256: format!("{:x}", Sha256::digest(source.as_bytes())),
        model: Some("test-model".into()),
        instructions: "private context".into(),
        cwd: root.join("checkout"),
        home: root.join("profile"),
        ..Default::default()
    };
    fs::create_dir(&config.cwd).unwrap();
    fs::create_dir(&config.home).unwrap();
    (tmp, config)
}

#[test]
fn cache_probe_uses_only_private_home_and_stops_without_login_or_prompt() {
    let (_tmp, mut config) = fixture();
    config.probe = true;
    for expired in [false, true] {
        if expired {
            fs::write(config.home.join("expired"), []).unwrap();
        }
        let mut d = Driver::spawn_with(
            Path::new(env!("CARGO_BIN_EXE_multplx-host")),
            config.clone(),
        )
        .unwrap();
        assert!(d.open().unwrap().is_empty());
        let timeout = Duration::from_secs(5);
        assert_eq!(d.poll(timeout).unwrap(), vec![]);
        if expired {
            assert_eq!(d.poll(timeout), Err(Error::Auth));
        } else {
            assert_eq!(
                d.poll(timeout).unwrap(),
                vec![Event::Blocked(Error::Billing)]
            );
        }
        assert_eq!(d.input(Input::Login), Err(Error::Stale));
        let proof = d.stop().unwrap();
        assert_eq!(proof.code, Some(0));
        assert!(proof.output_closed && !proof.escalated);
        assert!(!config.home.join("sent").exists());
    }
}

#[test]
fn scoped_interrupt_then_new_execution_on_same_conversation() {
    let (_tmp, mut config) = fixture();
    for (turn, status) in [("first", End::Interrupted), ("replacement", End::Completed)] {
        let mut d = Driver::spawn_with(
            Path::new(env!("CARGO_BIN_EXE_multplx-host")),
            config.clone(),
        )
        .unwrap();
        assert!(d.open().unwrap().is_empty());
        let account = poll(&mut d);
        let [Event::Account(binding)] = account.as_slice() else {
            panic!("missing profile binding")
        };
        assert!(
            matches!(poll(&mut d).as_slice(),[Event::Models(_),Event::Ready{session,model}] if session=="saved" && model=="test-model")
        );
        assert!(
            d.input(Input::Start {
                id: turn.into(),
                text: turn.into()
            })
            .unwrap()
            .is_empty()
        );
        assert!(
            matches!(poll(&mut d).as_slice(),[Event::Started{turn:t},Event::Delta{text,..}] if t==turn && text=="🌱")
        );
        if status == End::Interrupted {
            assert!(matches!(
                poll(&mut d).as_slice(),
                [Event::Tool { active: true, .. }]
            ));
            assert!(matches!(
                poll(&mut d).as_slice(),
                [Event::Permission { .. }]
            ));
            let interrupt = |s: &str| Input::Interrupt {
                session: s.into(),
                turn: turn.into(),
            };
            assert_eq!(d.input(interrupt("other")), Err(Error::Stale));
            assert!(matches!(
                d.input(interrupt("saved")).unwrap().as_slice(),
                [Event::Resolved(_)]
            ));
            assert!(matches!(
                poll(&mut d).as_slice(),
                [Event::Tool { active: false, .. }]
            ));
        }
        assert_eq!(
            poll(&mut d),
            vec![Event::Ended {
                turn: turn.into(),
                status
            }]
        );
        let proof = d.stop().unwrap();
        assert_eq!(proof.process, *d.proof());
        assert_eq!(proof.code, Some(0));
        assert!(!proof.escalated && proof.output_closed);
        config.account = Some(binding.clone());
        config.resume = Some("saved".into());
    }
    assert_eq!(
        fs::read_to_string(config.home.join("sent")).unwrap(),
        "first\nreplacement\n"
    );
}
