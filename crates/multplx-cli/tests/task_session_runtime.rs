//! Managed hook provenance and read-only inspection with an inert provider.
use multplx_domain::lifecycle::{
    spawn::task_temp_path_for_record,
    subagent_model::{ArtifactKind, AssignmentRole, TaskRecord, write_meta},
};
use std::{fs, process::Command};
#[test]
fn exact_native_hook_owner_registers_and_nested_provider_cannot_replace_it() {
    let root = tempfile::tempdir().unwrap();
    let state = root.path().join("state");
    fs::create_dir(&state).unwrap();
    let mut task = TaskRecord::new(
        "worker".into(),
        AssignmentRole::Implementer,
        ArtifactKind::Implementation,
        false,
        "primary".into(),
        "primary".into(),
        root.path().to_str().unwrap().into(),
    );
    task.briefs[0].scope = "inert native hook fixture".into();
    task.runtime.provider = "tmux".into();
    task.runtime.endpoint = Some("fixture:worker".into());
    let meta = write_meta(
        &format!("harness=codex\nworktree={}\n", root.path().display()),
        &task,
    )
    .unwrap();
    fs::write(state.join("worker.meta"), &meta).unwrap();
    let tmp = task_temp_path_for_record(&task).unwrap();
    fs::create_dir_all(&tmp).unwrap();
    let attempt = task.attempt.as_ref().unwrap();
    let identity = serde_json::json!({"task":"worker","attempt":attempt,"endpoint":task.runtime.endpoint,"brief_revision":task.accepted_brief_revision,"nonce":"inert-fixture"});
    let provider = root.path().join("codex");
    fs::write(&provider,r#"import os,sys,json,pathlib,subprocess
mx,root,tmp,identity=sys.argv[1:]
root=pathlib.Path(root); tmp=pathlib.Path(tmp)
cmd=[mx,'supervision','mx-native-observe.sh','--provider','codex','--event','reconcile']
session='12345678-1234-1234-1234-123456789abc'
rollout=root/'rollout.jsonl'
payload={'session_id':session,'cwd':str(root),'transcript_path':str(rollout)}
def hook(value):
 p=subprocess.run(cmd,input=json.dumps(value),text=True,capture_output=True)
 return {'exit':p.returncode,'stderr':p.stderr}
if os.environ.get('NESTED'):
 (root/'nested-result.json').write_text(json.dumps(hook(payload)));sys.exit()
(tmp/'launch-started').write_text(identity+'\n'+str(os.getpid())+'\n')
rollout.write_text(json.dumps({'type':'session_meta','payload':{'id':session,'cwd':str(root)}})+'\n')
results=[hook(payload)]
results.append(hook({'session_id':session,'cwd':str(root)}))
results.append(hook(dict(payload,cwd=str(root/'state'))))
results.append(hook(dict(payload,session_id='22345678-1234-1234-1234-123456789abc')))
results.append(hook(dict(payload,transcript_path=7)))
e=dict(os.environ,NESTED='1'); subprocess.run([sys.executable,__file__,mx,str(root),str(tmp),identity],env=e,check=True)
(root/'results.json').write_text(json.dumps(results))
"#).unwrap();
    let binary = env!("CARGO_BIN_EXE_mx");
    let output = Command::new("python3")
        .arg(&provider)
        .args([
            binary,
            root.path().to_str().unwrap(),
            tmp.to_str().unwrap(),
            &identity.to_string(),
        ])
        .env("MX_ROOT_OVERRIDE", root.path())
        .env("MX_HOME", root.path())
        .env("MX_STATE_OVERRIDE", &state)
        .env("MX_REPORT_STATE_OVERRIDE", &state)
        .env("MX_TASK_ID", "worker")
        .env("MX_ATTEMPT_ID", &attempt.id)
        .env("MX_ATTEMPT_GENERATION", attempt.generation.to_string())
        .env("MX_BRIEF_REVISION", attempt.brief_revision.to_string())
        .env("MX_REAL_CODEX", &provider)
        .output()
        .unwrap();
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    let results: serde_json::Value =
        serde_json::from_slice(&fs::read(root.path().join("results.json")).unwrap()).unwrap();
    assert_eq!(results[0]["exit"], 0, "{results}");
    assert_eq!(results[1]["exit"], 0, "{results}");
    for i in 2..5 {
        assert_eq!(results[i]["exit"], 0, "{results}");
        assert!(
            results[i]["stderr"]
                .as_str()
                .unwrap()
                .contains("identity unavailable")
        );
    }
    let nested: serde_json::Value =
        serde_json::from_slice(&fs::read(root.path().join("nested-result.json")).unwrap()).unwrap();
    assert_eq!(nested["exit"], 0);
    assert!(
        nested["stderr"]
            .as_str()
            .unwrap()
            .contains("exact launched provider process")
    );
    let inspect = |verb: &str| {
        Command::new(binary)
            .args(["task-session", verb, "worker"])
            .env("MX_STATE_OVERRIDE", &state)
            .env("MX_MULTICALL_EXPLICIT", "1")
            .output()
            .unwrap()
    };
    let observed = inspect("inspect");
    assert!(observed.status.success());
    let value: serde_json::Value = serde_json::from_slice(&observed.stdout).unwrap();
    assert_eq!(value["transcript_available"], true);
    assert_eq!(
        value["provider_session"]["session_id"],
        "12345678-1234-1234-1234-123456789abc"
    );
    fs::remove_file(root.path().join("rollout.jsonl")).unwrap();
    let unavailable = inspect("inspect");
    assert!(unavailable.status.success());
    assert_eq!(
        serde_json::from_slice::<serde_json::Value>(&unavailable.stdout).unwrap()["transcript_available"],
        false
    );
    // Matching historical metadata and a provider receipt establish history
    // only. Even an exact old task/attempt/endpoint match cannot imply authority.
    let path = std::path::Path::new(value["retained_receipt"].as_str().unwrap());
    let mut receipt = value["provider_session"].clone();
    receipt["backend"] = serde_json::json!("herdr");
    let bytes = serde_json::to_vec(&receipt).unwrap();
    fs::write(path, &bytes).unwrap();
    task.runtime.provider = "herdr".into();
    let retired = write_meta(&meta, &task).unwrap();
    fs::write(state.join("worker.meta"), &retired).unwrap();
    let observation: serde_json::Value =
        serde_json::from_slice(&inspect("inspect").stdout).unwrap();
    assert_eq!(observation["binding"], "retained-after-retirement");
    assert_eq!(observation["provider_session"], receipt);
    assert_eq!(observation["resumability_proven"], false);
    let history: serde_json::Value = serde_json::from_slice(&inspect("history").stdout).unwrap();
    let item = &history["retained_sessions"][0];
    assert_eq!(item["binding"], "retained-historical-or-retired");
    assert_eq!(item["current_attempt_bound"], false);
    assert_eq!(item["live_execution_proven"], false);
    assert_eq!(item["resumability_proven"], false);
    assert_eq!(fs::read(path).unwrap(), bytes);
    assert_eq!(
        fs::read_to_string(state.join("worker.meta")).unwrap(),
        retired
    );
    fs::remove_file(state.join("worker.meta")).unwrap();
    let history = inspect("history");
    assert!(history.status.success());
    let value: serde_json::Value = serde_json::from_slice(&history.stdout).unwrap();
    assert_eq!(
        value["retained_sessions"][0]["current_attempt_bound"],
        false
    );
    assert_eq!(
        value["retained_sessions"][0]["live_execution_proven"],
        false
    );
    assert!(!inspect("inspect").status.success());
    fs::remove_dir_all(&tmp).unwrap();
    let help = Command::new(binary)
        .args(["task-session", "--help"])
        .output()
        .unwrap();
    assert!(help.status.success());
    assert!(String::from_utf8_lossy(&help.stdout).contains("multplx task-session"));
}

#[test]
fn nested_worker_activity_is_private_current_and_provider_bound() {
    use serde_json::{Value, json};
    for (harness, executable) in [("claude", "claude"), ("pi", "pi"), ("cursor", "agent")] {
        let dir = tempfile::tempdir().unwrap();
        let root = fs::canonicalize(dir.path()).unwrap();
        let owner = root.join("nested");
        let state = owner.join("state");
        fs::create_dir_all(&state).unwrap();
        fs::create_dir(root.join("state")).unwrap();
        let root_id = format!("root-home:{}", root.display());
        let mut parent = TaskRecord::new(
            "coordinator".into(),
            AssignmentRole::SubOrchestrator,
            ArtifactKind::Report,
            true,
            root_id.clone(),
            root_id.clone(),
            root.display().to_string(),
        );
        parent.persistent_home = Some(owner.display().to_string());
        fs::write(
            root.join("state/coordinator.meta"),
            write_meta("", &parent).unwrap(),
        )
        .unwrap();
        let mut task = TaskRecord::new(
            "worker".into(),
            AssignmentRole::Researcher,
            ArtifactKind::Report,
            false,
            parent.task_id,
            root_id,
            owner.display().to_string(),
        );
        task.parent_home = parent.owner_home;
        task.parent_state = parent.owner_state;
        task.runtime.provider = "tmux".into();
        task.runtime.endpoint = Some("fixture:worker".into());
        let meta = format!("harness={harness}\nworktree={}\n", owner.display());
        fs::write(state.join("worker.meta"), write_meta(&meta, &task).unwrap()).unwrap();
        let tmp = task_temp_path_for_record(&task).unwrap();
        fs::create_dir_all(&tmp).unwrap();
        let identity = json!({"task":"worker", "attempt":task.attempt, "endpoint":task.runtime.endpoint, "brief_revision":1});
        let script = root.join(executable);
        fs::write(&script, r#"import json,os,pathlib,subprocess,sys
mx,provider,identity,tmp = sys.argv[1:]
home=pathlib.Path.cwd()
session='12345678-1234-1234-1234-123456789abc'
path=home/(session+'.jsonl')
def inspect():
 return json.loads(subprocess.check_output([mx,'task-session','inspect','worker']))
def hook(event, data, reject=False):
 cmd=[mx,'supervision','mx-native-observe.sh','--provider',provider,'--event',event]
 result=subprocess.run(cmd, input=json.dumps(data),capture_output=True,text=True,check=True)
 assert ('identity unavailable' in result.stderr)==reject,(provider,event,result.stderr)
(pathlib.Path(tmp)/'launch-started').write_text(identity+'\n'+str(os.getpid())+'\n')
payload=dict(session_id=session, cwd=str(home), transcript_path=str(path))
if provider=='cursor':
 payload=dict(workspace_roots=[str(home)],conversation_id=session,generation_id='turn',transcript_path=str(path))
assert inspect()['provider_session'] is None
if provider!='claude': hook('activity',payload,True)
if provider!='cursor': hook('reconcile',dict(payload,transcript_path='relative'),True)
hook('reconcile',dict(payload,parent_tool_call_id='nested'),True)
hook('reconcile',dict(payload,is_background_agent=True),True)
hook('reconcile',payload)
assert not inspect()['transcript_available']
if provider=='claude':
 hook('reconcile',dict(payload,transcript_path='/tmp/wrong.jsonl'),True)
 hook('reconcile',dict(payload,transcript_path=str(home/'other'/path.name)),True)
 path.write_text(json.dumps(dict(type='queue-operation',sessionId=session))+'\n')
 assert not inspect()['transcript_available']
 path.write_text(json.dumps(dict(sessionId='foreign',cwd=str(home)))+'\n')
 assert not inspect()['transcript_available']
 path.write_text(json.dumps(dict(type='queue-operation',sessionId=session))+'\n'+json.dumps(dict(sessionId=session,cwd=str(home)))+'\n')
elif provider=='pi':
 path.write_text(json.dumps(dict(type='session',id=session,cwd=str(home)))+'\n')
 assert not inspect()['transcript_available']
 for leaf in ('first','second'):
  with path.open('a') as f: print(json.dumps(dict(type='message',id=leaf)),file=f)
  hook('activity',dict(payload,leaf_id=leaf))
  assert inspect()['provider_session']['leaf_id']==leaf
else:
 hook('activity',dict(payload,conversation_id='22345678-1234-1234-1234-123456789abc'),True)
 hook('activity',dict(payload,hook_event_name='beforeSubmitPrompt',prompt='MULTPLX_OP: do not display'))
 for name in ['beforeSubmitPrompt','preToolUse','postToolUse','postToolUseFailure','afterAgentThought','afterAgentResponse','stop']:
  hook('activity',dict(payload,hook_event_name=name,tool_name='Shell',tool_input={'command':'pwd'},tool_output='api_key=hidden',tool_use_id='a',prompt='Hello',text='private' if name=='afterAgentThought' else 'Done',thinking='private'))
 assert not path.exists()
 log=pathlib.Path(inspect()['provider_session']['transcript_path'])
 assert log.parent==home/'state' and log.stat().st_mode & 0o077 == 0
 text=log.read_text()
 assert len(text.splitlines())==6 and 'private' not in text and 'api_key' not in text and 'Done' in text
 log.chmod(0o644)
 hook('activity',dict(payload,hook_event_name='afterAgentResponse',text='tamper'))
 assert log.read_text()==text and not inspect()['transcript_available']
 log.chmod(0o600)
assert inspect()['transcript_available']
"#).unwrap();
        let attempt = task.attempt.as_ref().unwrap();
        let binary = env!("CARGO_BIN_EXE_mx");
        let mut command = Command::new("python3");
        let result = command
            .arg(&script)
            .args([
                binary,
                harness,
                &identity.to_string(),
                tmp.to_str().unwrap(),
            ])
            .current_dir(&owner)
            .env("MX_HOME", &owner)
            .env("MX_ROOT_OVERRIDE", &owner)
            .env("MX_STATE_OVERRIDE", &state)
            .env("MX_REPORT_STATE_OVERRIDE", &state)
            .env("MX_MULTICALL_EXPLICIT", "1")
            .env("MX_TASK_ID", "worker")
            .env("MX_ATTEMPT_ID", &attempt.id)
            .env("MX_ATTEMPT_GENERATION", "1")
            .env("MX_BRIEF_REVISION", "1")
            .output()
            .unwrap();
        fs::remove_dir_all(&tmp).unwrap();
        assert!(
            result.status.success(),
            "{harness}: {}",
            String::from_utf8_lossy(&result.stderr)
        );
        let inspect = || {
            let mut cmd = Command::new(binary);
            cmd.args(["task-session", "inspect", "worker"])
                .env("MX_MULTICALL_EXPLICIT", "1")
                .env_remove("MX_TASK_ID")
                .env("MX_HOME", &root)
                .env("MX_STATE_OVERRIDE", &state);
            cmd
        };
        let actual = inspect().output().unwrap();
        assert!(
            actual.status.success(),
            "{}",
            String::from_utf8_lossy(&actual.stderr)
        );
        let value: Value = serde_json::from_slice(&actual.stdout).unwrap();
        assert_eq!(value["binding"], "current-task-attempt");
        assert_eq!(value["provider_session"]["provider"], harness);
        assert_eq!(value["provider_session"]["endpoint"], "fixture:worker");
        assert_eq!(value["transcript_available"], true);
        for (id, reported) in [("sibling", &state), ("worker", &root), ("worker", &state)] {
            let denied = inspect()
                .env("MX_TASK_ID", id)
                .env("MX_REPORT_STATE_OVERRIDE", reported)
                .env("MX_ATTEMPT_ID", "stale")
                .output()
                .unwrap();
            assert!(!denied.status.success() && denied.stdout.is_empty());
        }
        assert!(
            !inspect()
                .env("MX_HOME", &state)
                .output()
                .unwrap()
                .status
                .success()
        );
        let path = std::path::Path::new(
            value["provider_session"]["transcript_path"]
                .as_str()
                .unwrap(),
        );
        let alias = owner.join("alias");
        fs::rename(path, &alias).unwrap();
        std::os::unix::fs::symlink(&alias, path).unwrap();
        let unavailable: Value =
            serde_json::from_slice(&inspect().output().unwrap().stdout).unwrap();
        assert_eq!(unavailable["transcript_available"], false);
        let retained = std::path::Path::new(value["retained_receipt"].as_str().unwrap());
        let saved = fs::read(retained).unwrap();
        let mut wrong = value["provider_session"].clone();
        wrong["owner_state"] = json!(root);
        fs::write(retained, wrong.to_string()).unwrap();
        assert!(!inspect().output().unwrap().status.success());
        fs::write(retained, saved).unwrap();
        task.runtime.endpoint = Some("other".into());
        fs::write(state.join("worker.meta"), write_meta(&meta, &task).unwrap()).unwrap();
        assert!(!inspect().output().unwrap().status.success());
    }
}
