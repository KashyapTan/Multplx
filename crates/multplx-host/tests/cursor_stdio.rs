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
    fixture_with(PEER)
}
fn fixture_with(peer: &str) -> (tempfile::TempDir, Config) {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    // /usr/bin/python3 on macOS is a launcher. Resolve the actual interpreter
    // before starting the guard so the child's executable stays the same.
    let executable = root.join("peer");
    let interpreter=Command::new("/usr/bin/python3").env_clear().args(["-I","-c",
        "import sys; print(sys.prefix + '/Resources/Python.app/Contents/MacOS/Python' if sys.platform == 'darwin' else sys.executable)"])
        .output().unwrap();
    assert!(interpreter.status.success());
    let source = peer.replacen(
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

const AGENT: &str = r#"#!/usr/bin/python3 -I
import os,sys,json
root=os.path.dirname(__file__)
home=os.path.join(root,'profile')
assert os.environ['HOME']==os.environ['CURSOR_CONFIG_DIR']==home
assert os.environ['AGENT_CLI_CREDENTIAL_STORE']=='file'
assert os.environ['CURSOR_INVOKED_AS']=='cursor-agent'
assert not any(k in os.environ for k in ['CURSOR_API_KEY','CURSOR_AUTH_TOKEN','XAI_API_KEY','OPENAI_API_KEY','GROK_HOME','NODE_OPTIONS'])
assert sys.argv[1]==os.path.join(root,'index.js')
marker=os.path.join(home,'synthetic')
def log(text):
 with open(os.path.join(home,'calls'),'a') as f: f.write(text+'\n')
if sys.argv[2:]==['status','--format','json']:
 assert sys.stdin.buffer.read(1) == b''
 assert os.getcwd()==home
 log('status')
 if os.path.exists(marker):
  with open(marker) as f: who=int(f.read())
  print(json.dumps(dict(status='authenticated',isAuthenticated=True,hasAccessToken=True,
     hasRefreshToken=True,userInfo=dict(userId=who,teamId=1,email='synthetic@test.invalid')),indent=2))
 else:
  print(json.dumps(dict(status='unauthenticated',isAuthenticated=False,hasAccessToken=False,hasRefreshToken=False)))
 sys.exit(0)
probe=os.getcwd()==home
assert sys.argv[2:]==['--sandbox','enabled']+([] if probe else ['--mode','ask'])+['--disable-codebase-ref','acp']
def recv(method):
 r=json.loads(input())
 assert r.get('method')==method
 log(method or 'decision')
 return r
def send(**kw): print(json.dumps(dict(jsonrpc='2.0',**kw)),flush=True)
def request(method,answer):
 r=recv(method); send(id=r['id'],result=answer)
request('initialize',dict(protocolVersion=1,authMethods=[dict(id='cursor_login')],
    agentCapabilities=dict(loadSession=True,sessionCapabilities=dict(list={}))))
if not os.path.exists(marker):
 assert probe
 login=recv('authenticate')
 assert login['params']==dict(methodId='cursor_login')
 with open(marker,'w') as f: f.write('1')
 send(id=login['id'],result={})
request('cursor/list_available_models',dict(models=[dict(value='test-model',configOptions=[])]))
if probe:
 assert not sys.stdin.read()
 sys.exit(0)
stored=os.path.join(home,'saved')
resume=os.path.exists(stored)
if resume:
 req=recv('session/list')
 assert req['params']==dict(cwd=os.getcwd())
 send(id=req['id'],result=dict(sessions=[dict(sessionId='owned',cwd=os.getcwd())]))
h=recv('session/load' if resume else 'session/new')
assert h['params']['cwd']==os.getcwd() and h['params']['mcpServers']==[]
assert h['params'].get('sessionId')==('owned' if resume else None)
def update(event,**kw):
 send(method='session/update',params=dict(sessionId='owned',update=dict(sessionUpdate=event,**kw)))
if resume: update('agent_message_chunk',content=dict(type='text',text='history'))
def selector(name,value):
 return dict(id=name,category=name,type='select',currentValue=value,options=[dict(value=value)])
send(id=h['id'],result=dict(sessionId='owned',configOptions=[selector('mode','ask'),selector('model','test-model')]))
prompt=recv('session/prompt')
assert prompt['params']['sessionId']=='owned'
with open(stored,'a') as f: f.write(prompt['params']['prompt'][-1]['text']+'\n')
update('agent_message_chunk',content=dict(type='text',text='fresh'))
if not resume:
 update('tool_call',toolCallId='tool',kind='read',title='Read',status='pending')
 send(id=6,method='session/request_permission',params=dict(sessionId='owned',toolCall=dict(toolCallId='tool',content=[
    dict(type='content',content=dict(type='text',text='Read README'))]),options=[
    dict(kind='allow_once',optionId='once',name='Allow once'),dict(kind='reject_once',optionId='reject',name='Reject')]))
 decision=recv(None)
 assert decision['id']==6 and decision['result']['outcome']==dict(outcome='selected',optionId='reject')
 update('tool_call_update',toolCallId='tool',status='failed')
 assert recv('session/cancel')['params']==dict(sessionId='owned')
send(id=prompt['id'],result=dict(stopReason='end_turn' if resume else 'cancelled'))
assert not sys.stdin.read()
"#;

#[test]
fn private_agent_login_recheck_interrupt_resume_and_changed_user() {
    let (_tmp, mut c) = fixture_with(AGENT);
    c.version = "2026.10.01-e373342".into();
    c.probe = true;
    c.private_login = true;
    let spawn =
        |c: &Config| Driver::spawn_with(Path::new(env!("CARGO_BIN_EXE_multplx-host")), c.clone());
    let mut d = spawn(&c).unwrap();
    assert!(d.open().unwrap().is_empty());
    assert_eq!(poll(&mut d), vec![Event::SignedOut]);
    assert!(d.input(Input::Login).unwrap().is_empty());
    let events = poll(&mut d);
    let [
        Event::Account(binding),
        Event::AccountDisplay(_),
        Event::Models(_),
        Event::Probed,
    ] = events.as_slice()
    else {
        panic!("incomplete probe")
    };
    assert_eq!(d.stop().unwrap().code, Some(0));
    // Reconnecting with a new process reuses the private vendor login.
    // Even with explicit permission it must not launch another browser.
    let mut d = spawn(&c).unwrap();
    assert!(d.open().unwrap().is_empty());
    assert_eq!(poll(&mut d), events);
    assert_eq!(d.stop().unwrap().code, Some(0));
    c.account = Some(binding.clone());
    c.private_login = false;
    c.probe = false;
    for (id, status) in [("first", End::Interrupted), ("second", End::Completed)] {
        let mut d = spawn(&c).unwrap();
        d.open().unwrap();
        assert_eq!(poll(&mut d), vec![Event::Account(binding.clone())]);
        assert!(
            matches!(&poll(&mut d)[..],[Event::Models(_),Event::Ready{session,..}] if session=="owned")
        );
        d.input(Input::Start {
            id: id.into(),
            text: id.into(),
        })
        .unwrap();
        assert!(
            matches!(&poll(&mut d)[..],[Event::Started{turn},Event::Delta{text,..}] if turn==id && text=="fresh")
        );
        if status == End::Interrupted {
            assert!(matches!(
                &poll(&mut d)[..],
                [Event::Tool { active: true, .. }]
            ));
            let ask = poll(&mut d);
            let [
                Event::Permission {
                    id: key, summary, ..
                },
            ] = ask.as_slice()
            else {
                panic!("permission absent")
            };
            assert!(summary.contains("Read README"));
            assert_eq!(
                d.input(Input::Decide {
                    id: key.clone(),
                    allow: false
                })
                .unwrap(),
                vec![Event::Resolved(key.clone())]
            );
            assert!(matches!(
                &poll(&mut d)[..],
                [Event::Tool { active: false, .. }]
            ));
            d.input(Input::Interrupt {
                session: "owned".into(),
                turn: id.into(),
            })
            .unwrap();
        }
        assert_eq!(
            poll(&mut d),
            vec![Event::Ended {
                turn: id.into(),
                status
            }]
        );
        let exit = d.stop().unwrap();
        assert_eq!(exit.code, Some(0));
        assert!(exit.output_closed && !exit.escalated);
        c.resume = Some("owned".into());
    }
    fs::write(c.home.join("synthetic"), "2").unwrap();
    assert!(matches!(spawn(&c), Err(Error::Auth)));
    assert_eq!(
        fs::read_to_string(c.home.join("saved")).unwrap(),
        "first\nsecond\n"
    );
    let calls = fs::read_to_string(c.home.join("calls")).unwrap();
    assert_eq!(calls.lines().filter(|s| *s == "authenticate").count(), 1);
    assert_eq!(calls.lines().filter(|s| *s == "status").count(), 6);
    assert_eq!(calls.lines().filter(|s| *s == "session/new").count(), 1);
    assert_eq!(calls.lines().filter(|s| *s == "session/load").count(), 1);
    assert!(calls.ends_with("status\n"));
}
