//! Instrumented runtime proof with isolated owner and queue/watch fixtures.
use std::fs;
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{Duration, Instant};

// Linux exec refuses an inode still open for writing in another process.
// Keep executable-fixture writes separate from the other fixture's fork/exec:
// a child can inherit the writable descriptor before close-on-exec runs.
static EXECUTABLE_FIXTURE: Mutex<()> = Mutex::new(());

const RECORD_INPUT: &str = r#"
import json, os, pathlib, sys, uuid
_, _, thread, _, message = sys.argv[1:]
state = pathlib.Path(os.environ['MX_STATE_OVERRIDE'])
home = pathlib.Path(os.environ['CODEX_HOME'])
with (state/'sends').open('a') as f:
    print(str(home)+'|'+' '.join(sys.argv[1:]), file=f)
with (home/'sessions'/f'{thread}.jsonl').open('a') as f:
    print(json.dumps({'type':'event_msg','payload':{'type':'item_completed',
        'thread_id':thread,'item':{'type':'UserMessage',
        'content':[{'type':'text','text':message}]}}}), file=f)
print(f'Queued message {uuid.uuid4()} for thread {thread}.')
"#;

#[test]
fn installed_idle_wrapper_uses_canonical_binary_without_release_tree() {
    let _fixture = EXECUTABLE_FIXTURE.lock().unwrap();
    use std::os::unix::fs::PermissionsExt;
    let layout = tempfile::tempdir().unwrap();
    let wrapper = layout.path().join("mx-codex-idle.sh");
    fs::write(&wrapper, include_str!("../../../bin/mx-codex-idle.sh")).unwrap();
    fs::set_permissions(&wrapper, fs::Permissions::from_mode(0o755)).unwrap();
    let output = Command::new(wrapper)
        .arg("--help")
        .env("MX_RUST_BIN", env!("CARGO_BIN_EXE_mx"))
        .env("MX_RUST_SOURCE_ROOT", layout.path())
        .output()
        .unwrap();
    assert!(output.status.success());
    assert!(
        String::from_utf8(output.stdout)
            .unwrap()
            .starts_with("Usage:")
    );
    assert!(!layout.path().join("target").exists());
}

#[test]
fn codex_idle_runtime_two_cycles_identity_retry_and_cleanup() {
    let _fixture = EXECUTABLE_FIXTURE.lock().unwrap();
    let fixture = tempfile::tempdir().unwrap();
    let script = fixture.path().join("codex.py");
    fs::write(fixture.path().join("record-input.py"), RECORD_INPUT).unwrap();
    fs::write(&script, r#"
import atexit, json, os, pathlib, subprocess, sys, time
root = pathlib.Path(sys.argv[2]); mx = sys.argv[1]
for name in ['state', 'bin', 'home']: (root/name).mkdir()
(root/'AGENTS.md').write_text('# isolated fixture\n')
(root/'.mx-daemon-home').write_text('codex-idle-fixture\n')
state = root/'state'; (state/'.lock').write_text(str(os.getpid()))
watch = root/'bin/mx-watch.sh'
watch.write_text('#!/bin/sh\ntouch "$MX_STATE_OVERRIDE/watch-live"\ntrap \'rm -f "$MX_STATE_OVERRIDE/watch-live"; exit 0\' TERM INT\nwhile [ ! -f "$MX_STATE_OVERRIDE/trigger" ]; do sleep .05; done\nrm -f "$MX_STATE_OVERRIDE/trigger" "$MX_STATE_OVERRIDE/watch-live"\n'); watch.chmod(0o755)
codex = root/'bin/codex'
def transport(mode='good'):
    text = '#!/bin/sh\n'
    if mode == 'unsupported': text += 'exit 1\n'
    else:
        text += 'if [ "$2" = --help ]; then printf "%s\\n" "--thread --message"; exit 0; fi\n'
        if mode == 'failed': text += 'echo rejected >&2; exit 1\n'
        else: text += 'exec python3 "$(dirname "$0")/../record-input.py" "$@"\n'
    codex.write_text(text); codex.chmod(0o755)
transport()
env = dict(os.environ, MX_ROOT_OVERRIDE=str(root), MX_HOME=str(root), MX_STATE_OVERRIDE=str(state), MX_RUST_SOURCE_ROOT=str(root), MX_CODEX_IDLE_CLI='1', CODEX_HOME=str(root/'home'), MX_REAL_CODEX=str(codex))
for name in ['MX_TASK_ID','MX_CURRENT_ADMISSION_ID','DEEP_REVIEW_GATE']: env.pop(name,None)
thread = '123e4567-e89b-12d3-a456-426614174000'
transcript = root/'home'/'sessions'/f'{thread}.jsonl'
transcript.parent.mkdir()
transcript.write_text(json.dumps({'type':'session_meta','payload':{'id':thread}})+'\n')
def call(args=[], payload=None, extra=None):
    config = dict(env); config.update(extra or {})
    result = subprocess.run([mx,'supervision','mx-codex-idle.sh']+args, input=json.dumps({'session_id':thread,'transcript_path':str(transcript)} if payload is None else payload) if not args or args == ['--register'] else '', text=True, capture_output=True, env=config, timeout=8)
    assert result.returncode == 0, result.stderr
    return result.stdout
def wait(test):
    until=time.monotonic()+6
    while time.monotonic()<until:
        if test(): return
        time.sleep(.03)
    raise AssertionError('condition timed out')
def sends():
    return (state/'sends').read_text().splitlines() if (state/'sends').exists() else []
def append(n):
    with (state/'.wake-queue').open('a') as f: f.write(f'1\t{n}\tsignal\tchild-{n}\tdone\n')
atexit.register(lambda: call(['--end'], extra={'CODEX_THREAD_ID':thread}))
meta = {'schema_version':2,'task_id':'standing','role':'researcher','artifact':'report','persistent':True,'private_home':True,'legacy_unknown':False,'accepted_brief_revision':1,'attempt':{'id':'attempt-1','generation':1,'brief_revision':1},'schedule':{'state':'running'}}
def task_state(value):
    meta['schedule']['state']=value
    (state/'standing.meta').write_text('schema_version=2\nkind=daemon\ncanonical_model='+json.dumps(meta)+'\n')
task_state('running')
append(1)
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['mode']=='degraded-checkpoint' and not status['native_hook_ready']
assert status['primary_scope'] and 'receipt is missing or unreadable' in status['reason']
assert 'readiness is missing' in call()
assert len(sends())==0
(state/'.lock').unlink()
assert call(['--register']).strip()=='{}'
assert json.loads((state/'.codex-idle-hook-ready.json').read_text())['thread']==thread
assert json.loads((state/'.codex-idle-hook-ready.json').read_text())['owner']['pid']==os.getpid(), (state/'.codex-idle-hook-ready.json').read_text()
(state/'.lock').write_text('99999999')
assert call(['--register']).strip()=='{}'
assert (state/'.lock').read_text()=='99999999', 'registration mutated stale lock'
(state/'.lock').write_text('malformed')
assert call(['--register']).strip()==''
assert (state/'.lock').read_text()=='malformed'
(state/'.lock').write_text(str(os.getpid()))
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['native_hook_ready'] and status['mode']=='degraded-checkpoint' and not status['bridge_live']
# A hook can register before the exact transcript is available. Until Stop
# qualifies it, the fallback is already visible, and no bridge may enqueue.
assert 'foreground checkpoint' in call(payload={'session_id':thread})
assert not (state/'.codex-idle-process.json').exists()
# Qualification can restore the missing-readiness diagnostic without
# clearing the prior failure.
assert 'readiness is missing' in call()
# Retained, settled history must not cause a watcher or model turn.
inbox=state/'wake-inbox'
inbox.mkdir()
def publish(n, settled):
    event=f'wake-{n:020}'
    item=dict(schema='mx-wake-inbox.v1',event_id=event,
        record=dict(epoch=1,sequence=n,kind='signal',key=f'child-{n}',payload='done'),
        claim=None,disposition=dict(kind='handled',recorded_at=1,detail='done') if settled else None,
        disposition_history=[],acknowledged_at=1 if settled else None)
    tmp=inbox/'.staged'
    tmp.write_text(json.dumps(item))
    tmp.replace(inbox/(event+'.json'))
publish(100, True)
# An initially quiet home parks its bridge before the first report arrives.
(state/'.wake-queue').write_text('')
task_state('completed')
first_output = call(['--retry'],extra={'CODEX_THREAD_ID':thread})
assert first_output.strip() == '{}', first_output
first = json.loads((state/'.codex-idle-process.json').read_text())
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['mode']=='idle-no-work', status
assert status['receipt_retirement']=='exact-transcript-consumption'
assert not (state/'watch-live').exists() and not sends()
# A raw append alone must wake a parked bridge with settled inbox history.
append(1)
wait(lambda:len(sends())==1 and not (state/'.codex-idle-failure').exists())
task_state('running')
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['mode']=='awaiting-wake-reconciliation' and status['outstanding_delivery']
assert json.loads((state/'.codex-idle-process.json').read_text()) == first
assert call().strip() == '{}'
assert json.loads((state/'.codex-idle-process.json').read_text())==first
assert len(sends())==1
# Completion is committed before its wake is published. Acknowledging the
# previous progress wake can leave a real no-work window between these writes.
# The exact-session bridge must park through it without another Stop callback.
wait(lambda:(state/'watch-live').exists())
(state/'.wake-queue').write_text('')
wait(lambda:json.loads((state/'.codex-idle-receipts.json').read_text())==[])
task_state('completed')
wait(lambda:not (state/'watch-live').exists())
assert json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))['mode']=='idle-no-work'
time.sleep(.25)
assert (state/'.codex-idle.lock').exists(), 'completion publication gap retired bridge'
assert json.loads((state/'.codex-idle-process.json').read_text())==first
assert len(sends())==1, 'no-work interval must not wake the model'
assert str(root/'home') in sends()[0] and '--thread '+thread in sends()[0]
assert 'MULTPLX_OP:' in sends()[0] and (state/'.wake-queue').exists()
assert 'already bound' in call(payload={'session_id':'123e4567-e89b-12d3-a456-426614174001'})
assert not (state/'.codex-idle-failure').exists(), 'other thread poisoned owner'
# A new durable report reaches the bridge while the watcher stays parked.
# Simulate a report already ingested between polls. The raw queue stays empty
# and no synthetic watcher trigger or repeated Stop can cause delivery.
publish(2, False)
assert not (state/'.wake-queue').read_text()
wait(lambda:len(sends())==2)
assert json.loads((state/'.codex-idle-process.json').read_text())==first
assert call().strip() == '{}'
time.sleep(.15); assert len(sends())==2
# Away mode retires the owned bridge; resuming the same session must not replay
# the already transported completion wake or launch another model turn.
(state/'.afk').write_text('away')
wait(lambda:not (state/'.codex-idle.lock').exists())
assert len(sends())==2
append(20)  # A new report while the bridge is away must survive recovery unmarked.
(state/'.afk').unlink()
assert call().strip()=='{}'
wait(lambda:(state/'.codex-idle.lock').exists())
time.sleep(.15); assert len(sends())==2
assert json.loads((state/'.codex-idle-receipts.json').read_text())==[thread+':2:0']
assert '20' in (state/'.wake-queue').read_text(), 'recovery lost an unsubmitted arrival'
assert 'already bound' in call(['--end'],extra={'CODEX_THREAD_ID':'123e4567-e89b-12d3-a456-426614174001'})
assert call(['--end'],extra={'CODEX_THREAD_ID':thread}).strip() == '{}'
wait(lambda:not (state/'.codex-idle.lock').exists())
assert call(['--end'],extra={'CODEX_THREAD_ID':thread}).strip() == '{}'
transport('unsupported')
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['mode']=='degraded-checkpoint' and 'lacks' in status['reason']
assert 'does not support' in call()
assert (state/'.codex-idle-failure').exists(); assert len(sends())==2
transport(); assert call(['--retry'],extra={'CODEX_THREAD_ID':thread}).strip() == '{}'
time.sleep(.15); assert len(sends())==2
call(['--end'],extra={'CODEX_THREAD_ID':thread})
# The fixture receiver acknowledges cycle two before the next fault matrix.
publish(2, True)
(state/'.wake-queue').write_text('')
transport('failed'); append(3); call()
wait(lambda:(state/'.codex-idle-failure').exists() and not (state/'.codex-idle.lock').exists())
assert 'uncertain' in call(); assert len(sends())==2
status=json.loads(call(['--status'],extra={'CODEX_THREAD_ID':thread}))
assert status['mode']=='degraded-checkpoint' and 'uncertain' in status['reason']
assert (state/'.wake-queue').exists()
transport(); call(['--retry'],extra={'CODEX_THREAD_ID':thread}); wait(lambda:len(sends())==3)
call(['--end'],extra={'CODEX_THREAD_ID':thread})
# The receiver settles cycle three; a crash in the next submission remains visible.
(state/'.wake-queue').write_text('')
append(4)
receipts=json.loads((state/'.codex-idle-receipts.json').read_text())
receipts.append(thread+':4:0')
(state/'.codex-idle-receipts.json').write_text(json.dumps(receipts))
(state/'.codex-idle-uncertain.json').write_text(json.dumps(['4:0']))
(state/'.codex-idle-failure').unlink(missing_ok=True)
assert 'Codex idle supervision failed' in call()
assert len(sends())==3
call(['--retry'],extra={'CODEX_THREAD_ID':thread}); wait(lambda:len(sends())==4)
call(['--end'],extra={'CODEX_THREAD_ID':thread})
# The receiver settles cycle four before the independent watcher failure.
(state/'.wake-queue').write_text('')
# Watcher failure wakes the ended turn through a retained canonical Check event.
task_state('running')
watch.write_text('#!/bin/sh\nexit 7\n')
call(); wait(lambda:(state/'.codex-idle-failure').exists() and not (state/'.codex-idle.lock').exists())
assert len(sends())==5 and 'codex-idle-failure-' in (state/'.wake-queue').read_text()
watch.write_text('#!/bin/sh\nwhile [ ! -f "$MX_STATE_OVERRIDE/trigger" ]; do sleep .05; done\nrm -f "$MX_STATE_OVERRIDE/trigger"\n')
call(['--retry'],extra={'CODEX_THREAD_ID':thread})
call(['--end'],extra={'CODEX_THREAD_ID':thread})
# Missing thread identity cannot make a manual recovery retarget the bridge.
env.pop('CODEX_THREAD_ID', None)
assert 'CODEX_THREAD_ID' in call(['--retry'])
assert 'exact UUID' in call(payload={'session_id':'not-a-thread'})
assert 'session_id' in call(payload={})
assert call(['--help']).startswith('Usage:')
assert call(extra={'MX_CODEX_IDLE_CLI':'0'}).strip()==''
# A lost system-lock identity retires the detached worker and watcher group.
watch.write_text('#!/bin/sh\nsleep 60\n'); call()
wait(lambda:(state/'.codex-idle.lock').exists())
(state/'.lock').write_text('99999999')
wait(lambda:not (state/'.codex-idle.lock').exists())
assert call().strip()==''
print('two wake cycles, duplicate Stop, exact thread/home, unsupported/failure recovery, owner-loss cleanup passed')
"#).unwrap();
    let mut child = Command::new("python3")
        .arg(script)
        .arg(env!("CARGO_BIN_EXE_mx"))
        .arg(fixture.path())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let deadline = Instant::now() + Duration::from_secs(45);
    while child.try_wait().unwrap().is_none() {
        if Instant::now() >= deadline {
            let _ = child.kill();
            let _ = child.wait();
            panic!("isolated Codex bridge fixture exceeded 45 seconds");
        }
        std::thread::sleep(Duration::from_millis(30));
    }
    let output = child.wait_with_output().unwrap();
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn codex_idle_starts_for_owned_queued_work_before_any_task_metadata() {
    let _fixture = EXECUTABLE_FIXTURE.lock().unwrap();
    use multplx_backend::headroom::{HeadroomPaths, QueueRecord, queue_add};
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    fs::create_dir(root.join("state")).unwrap();
    let paths = HeadroomPaths::for_root(root);
    let mut record = QueueRecord::legacy(
        "queued-worker".into(),
        root.to_string_lossy().into_owned(),
        1,
    );
    record.parent_task_id = format!("root-home:{}", paths.root_home.display());
    record.canonical_model = Some(r#"{"attempt":{"id":"queued-attempt"}}"#.into());
    assert!(queue_add(&paths, &record).unwrap().contains("queued"));
    assert!(!root.join("state/queued-worker.meta").exists());
    let script = root.join("codex.py");
    fs::write(root.join("record-input.py"), RECORD_INPUT).unwrap();
    fs::write(&script, r#"
import atexit,json,os,pathlib,subprocess,sys,time
root=pathlib.Path(sys.argv[2]);mx=sys.argv[1];state=root/'state'
for name in ['bin','home']: (root/name).mkdir()
(root/'AGENTS.md').write_text('# isolated queue fixture\n')
(root/'.mx-daemon-home').write_text('codex-queue-fixture\n')
(state/'.lock').write_text(str(os.getpid()))
codex=root/'bin/codex'
codex.write_text('#!/bin/sh\nif [ "$2" = --help ]; then echo "--thread --message"; exit 0; fi\nexec python3 "$(dirname "$0")/../record-input.py" "$@"\n');codex.chmod(0o700)
spawn=root/'bin/fake-spawn'
spawn.write_text('#!/bin/sh\nprintf "launched\\n" >> "$MX_STATE_OVERRIDE/launches"\nprintf "1\\t1\\tsignal\\tqueued-worker\\tstarted\\n" > "$MX_STATE_OVERRIDE/.wake-queue"\n');spawn.chmod(0o700)
watch=root/'bin/mx-watch.sh'
watch.write_text('#!/bin/sh\ntouch "$MX_STATE_OVERRIDE/watcher-started"\nwhile [ ! -f "$MX_STATE_OVERRIDE/capacity-available" ]; do sleep .05; done\n"$MX_RUST_BIN" headroom --queue-drain > "$MX_STATE_OVERRIDE/drain-output" 2>&1\nwhile :; do sleep .05; done\n');watch.chmod(0o700)
env=dict(os.environ,MX_ROOT_OVERRIDE=str(root),MX_HOME=str(root),MX_ROOT_HOME=str(root),MX_STATE_OVERRIDE=str(state),MX_CONFIG_OVERRIDE=str(root/'config'),MX_RUST_SOURCE_ROOT=str(root),MX_RUST_BIN=mx,MX_CODEX_IDLE_CLI='1',CODEX_HOME=str(root/'home'),MX_REAL_CODEX=str(codex),MX_HEADROOM_SPAWN_BIN=str(spawn),MX_HEADROOM_IGNORE_DISPATCH_CONFIG='1',MX_HEADROOM_IN_USE='0',MX_HEADROOM_API_CAPACITY='8')
for name in ['MX_TASK_ID','MX_CURRENT_ADMISSION_ID','MX_REPORT_STATE_OVERRIDE','MX_ADMISSION_REQUEST_ID']:env.pop(name,None)
thread='123e4567-e89b-12d3-a456-426614174000'
transcript=root/'home'/'sessions'/f'{thread}.jsonl'
transcript.parent.mkdir()
transcript.write_text(json.dumps({'type':'session_meta','payload':{'id':thread}})+'\n')
def call(args=[]):
 return subprocess.run([mx,'supervision','mx-codex-idle.sh']+args,input=json.dumps({'session_id':thread,'transcript_path':str(transcript)}) if args!=['--end'] else '',capture_output=True,text=True,env=dict(env,CODEX_THREAD_ID=thread),timeout=8)
def wait(test):
 until=time.monotonic()+6
 while time.monotonic()<until:
  if test():return
  time.sleep(.03)
 raise AssertionError('condition timed out; drain='+((state/'drain-output').read_text() if (state/'drain-output').exists() else 'absent')+'; failure='+((state/'.codex-idle-failure').read_text() if (state/'.codex-idle-failure').exists() else 'absent'))
atexit.register(lambda:call(['--end']))
assert call(['--register']).stdout.strip()=='{}'
assert not list(state.glob('*.meta'))
assert call().stdout.strip()=='{}'
wait(lambda:(state/'watcher-started').exists())
assert not (state/'launches').exists()
# Only the background watcher invokes the admission owner when capacity changes.
(state/'capacity-available').touch()
wait(lambda:(state/'launches').exists() and (state/'sends').exists() and not list((state/'.dispatch-queue').glob('*.request')))
assert (state/'launches').read_text().splitlines()==['launched']
assert not list((state/'.dispatch-queue').glob('*.request'))
assert not list(state.glob('*.meta')), 'fixture never fabricates task acceptance metadata'
time.sleep(.15)
assert len((state/'sends').read_text().splitlines())==1
assert call().stdout.strip()=='{}'
assert (state/'launches').read_text().splitlines()==['launched']
print('queued owner startup before metadata, background admission, one wake passed')
"#).unwrap();
    let output = Command::new("python3")
        .arg(script)
        .arg(env!("CARGO_BIN_EXE_mx"))
        .arg(root)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "stdout: {}\nstderr: {}",
        String::from_utf8_lossy(&output.stdout),
        String::from_utf8_lossy(&output.stderr)
    );
}

#[test]
fn offline_retirement_cli_reports_and_accepts_only_the_exact_uncertain_journal() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path();
    let state = root.join("state");
    for directory in [&state, &root.join("bin")] {
        fs::create_dir(directory).unwrap();
    }
    fs::write(root.join("AGENTS.md"), "# isolated Codex fixture\n").unwrap();
    fs::write(root.join(".mx-daemon-home"), "codex-retirement\n").unwrap();
    let pid = std::process::id();
    fs::write(state.join(".lock"), pid.to_string()).unwrap();
    fs::write(
        state.join(".codex-idle-target.json"),
        serde_json::json!({
            "thread": "123e4567-e89b-12d3-a456-426614174000",
            "codex_home": root,
            "executable": "/bin/false",
            "owner": {"pid":pid, "marker":"prior process lifetime"}
        })
        .to_string(),
    )
    .unwrap();
    fs::write(state.join(".codex-idle-uncertain.json"), r#"["1:0"]"#).unwrap();
    let wake = b"1\t1\tsignal\told\tstill needs reconciliation\n";
    fs::write(state.join(".wake-queue"), wake).unwrap();

    let call = |args: &[&str]| {
        Command::new(env!("CARGO_BIN_EXE_mx"))
            .args(["supervision", "mx-codex-idle.sh"])
            .args(args)
            .env("MX_ROOT_OVERRIDE", root)
            .env("MX_HOME", root)
            .env("MX_STATE_OVERRIDE", &state)
            .env("MX_RUST_SOURCE_ROOT", root)
            .env_remove("MX_TASK_ID")
            .env_remove("MX_CURRENT_ADMISSION_ID")
            .env_remove("DEEP_REVIEW_GATE")
            .env_remove("MX_CODEX_IDLE_CLI")
            .output()
            .unwrap()
    };

    let status: serde_json::Value = serde_json::from_slice(&call(&["--status"]).stdout).unwrap();
    let token = status["operator_retirement"]["token"].as_str().unwrap();
    assert!(token.starts_with("uncertain-"));
    assert!(status["operator_retirement"]["native_submission_id"].is_null());
    assert_eq!(
        status["operator_retirement"]["wake_keys"],
        serde_json::json!(["1:0"])
    );

    let blocked = call(&["--retire-submission", token]);
    assert_eq!(blocked.status.code(), Some(1));
    assert!(String::from_utf8_lossy(&blocked.stderr).contains("live system lock"));
    assert_eq!(
        fs::read_to_string(state.join(".lock")).unwrap(),
        pid.to_string()
    );
    fs::remove_file(state.join(".lock")).unwrap();
    assert_eq!(
        call(&["--retire-submission", "incorrect-token"])
            .status
            .code(),
        Some(1)
    );

    let retired = call(&["--retire-submission", token]);
    assert!(
        retired.status.success(),
        "{}",
        String::from_utf8_lossy(&retired.stderr)
    );
    assert!(!state.join(".codex-idle-uncertain.json").exists());
    assert_eq!(fs::read(state.join(".wake-queue")).unwrap(), wake);
    assert!(call(&["--retire-submission", token]).status.success());
    let after: serde_json::Value = serde_json::from_slice(&call(&["--status"]).stdout).unwrap();
    assert_eq!(after["retired_unfinished"], serde_json::json!(["1:0"]));
    assert!(after["operator_retirement"].is_null());
}
