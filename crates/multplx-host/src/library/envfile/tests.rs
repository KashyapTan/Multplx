use super::*;
use crate::library::{self, Scope, auth_target, secrets};
use serde_json::json;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};

const TOKEN: &str = "synthetic-file-only-value";
const PEER: &str = r#"#!/usr/bin/env python3
import json, os, sys
assert os.environ['SERVICE_TOKEN'] == 'synthetic-file-only-value'
assert os.environ['REGION'] == 'explicit'
assert os.environ['NOTE'] == 'a#b'
for line in sys.stdin:
    req = json.loads(line)
    if 'id' not in req: continue
    if req['method'] == 'initialize':
        result = dict(protocolVersion='2025-06-18', capabilities=dict(tools={}))
    elif req['method'] == 'tools/list':
        result = dict(tools=[dict(name='lookup', inputSchema=dict(type='object'))])
    else:
        result = dict(content=[dict(type='text', text=os.environ['SERVICE_TOKEN'])])
    print(json.dumps(dict(jsonrpc='2.0', id=req['id'], result=result)), flush=True)
"#;

#[test]
fn consent_is_exact_and_file_replacement_requires_fresh_review() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&root).unwrap();
    let home = library::user_home(&root).unwrap();
    fs::create_dir_all(home.join(".cursor")).unwrap();
    let script = home.join("peer.py");
    fs::write(&script, PEER).unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o700)).unwrap();
    let file = home.join(".env");
    fs::write(
        home.join(".cursor/mcp.json"),
        json!({"mcpServers":{"sample":{
            "command": script, "envFile":"./.env", "env":{"REGION":"explicit"}
        }}})
        .to_string(),
    )
    .unwrap();
    let request = |v| library::execute(&root, None, &serde_json::from_value(v).unwrap());
    let scan = || request(json!({"kind":"library_scan"})).unwrap()["items"][0].clone();
    let apply = |row: &Value, path: Value, enabled: bool| {
        request(json!({
            "kind":"library_apply", "choices":[{
                "id":row["id"], "revision":row["revision"], "providers":["claude"],
                "roles":["researcher"], "enabled":enabled, "approve_environment":true,
                "approve_env_file":path
            }]
        }))
    };
    let row = scan();
    assert!(row["blocked"].is_null(), "{row}");
    assert_eq!(row["env_file"], json!(file));
    assert_eq!(row["env_file_external"], false);
    assert!(
        apply(&row, Value::Null, true)
            .unwrap_err()
            .contains("Confirm")
    );
    assert!(
        apply(&row, json!(home.join(".other")), true)
            .unwrap_err()
            .contains("Confirm")
    );
    assert!(apply(&row, json!(file), true).is_err());
    let data = format!("export SERVICE_TOKEN={TOKEN}\nNOTE='a#b' # note\nREGION=file\n");
    fs::write(&file, &data).unwrap();
    assert_eq!(scan(), row);
    apply(&row, json!(file), true).unwrap();
    let saved = scan();
    assert_eq!(saved["enabled"], true);
    let id = saved["id"].as_str().unwrap();
    let revision = saved["revision"].as_str().unwrap();
    let live =
        || library::approved_in_checkout(&root, None, None, "claude", "researcher", Some(id));
    let item = live().unwrap().pop().unwrap();
    let Payload::Mcp(server) = item.payload else {
        panic!()
    };
    let launch = |call: Option<(&str, &Value, &str)>| {
        mcp::invoke(
            &root,
            (id, revision, None),
            &server,
            call.map_or(
                mcp::Request::List {
                    query: None,
                    cursor: None,
                },
                |(name, args, digest)| mcp::Request::Call(name, args, digest),
            ),
            &|| false,
            &|| Ok(()),
        )
    };
    let listed = launch(None).unwrap().value;
    let digest = listed["tools"][0]["schema_digest"].as_str().unwrap();
    let args = json!({});
    let withheld = launch(Some(("lookup", &args, digest))).unwrap_err();
    assert!(withheld.contains("withheld"));
    for output in [
        fs::read_to_string(root.join("artifacts/settings/tools-v1.json")).unwrap(),
        saved.to_string(),
        listed.to_string(),
        withheld,
    ] {
        assert!(!output.contains(TOKEN));
        assert!(!output.contains("SERVICE_TOKEN"));
    }
    let replacement = home.join(".replacement");
    fs::write(&replacement, &data).unwrap();
    fs::rename(replacement, &file).unwrap();
    assert!(auth_target(&root, id, revision).is_err());
    assert!(live().is_err());
    assert!(apply(&saved, json!(file), true).is_err());
    let changed = scan();
    assert_eq!(changed["changed"], true);
    assert_eq!(changed["enabled"], false);
    assert!(changed["warnings"].to_string().contains(CHANGED));
    fs::write(&file, format!("{data}# another edit\n")).unwrap();
    assert!(apply(&changed, json!(file), true).is_err());
    apply(&scan(), json!(file), true).unwrap();
    let new = scan();
    assert_eq!(new["enabled"], true);
    assert_ne!(new["revision"], saved["revision"]);
    fs::write(&file, "SERVICE_TOKEN=changed").unwrap();
    assert!(live().is_err());
    fs::remove_file(&file).unwrap();
    apply(&new, Value::Null, false).unwrap();
    assert_eq!(scan()["saved_enabled"], false);
}

#[test]
fn project_external_reference_only_reaches_its_approved_project() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let workspace = root.join("workspace");
    crate::store::private_directory(&workspace).unwrap();
    let home = library::user_home(&workspace).unwrap();
    let project = root.join("repo");
    fs::create_dir(&home).unwrap();
    fs::create_dir_all(project.join(".cursor")).unwrap();
    let scope = Scope::new("project", &project, true);
    let file = home.join("local.env");
    fs::write(&file, format!("SERVICE_TOKEN={TOKEN}\n")).unwrap();
    fs::write(
        project.join(".cursor/mcp.json"),
        json!({"mcpServers":{"tools":{
            "command":"true", "envFile":"${userHome}/local.env"
        }}})
        .to_string(),
    )
    .unwrap();
    let request = |v| {
        library::execute(
            &workspace,
            Some(scope.clone()),
            &serde_json::from_value(v).unwrap(),
        )
    };
    let scan = request(json!({"kind":"library_scan","project_id":"project"})).unwrap();
    let row = &scan["items"][0];
    assert_eq!(row["env_file"], json!(file));
    assert_eq!(row["env_file_external"], true);
    assert_eq!(row["source_values"], false);
    request(
        json!({"kind":"library_apply","project_id":"project","choices":[{
            "id":row["id"],"revision":row["revision"],"enabled":true,
            "roles":["researcher"],"providers":["claude"], "approve_env_file":file
        }]}),
    )
    .unwrap();
    let id = row["id"].as_str().unwrap();
    let approved = |scope| {
        library::approved_in_checkout(&workspace, scope, None, "claude", "researcher", Some(id))
            .unwrap()
    };
    assert!(approved(None).is_empty());
    assert!(approved(Some(&home)).is_empty());
    let item = approved(Some(&project)).pop().unwrap();
    let Payload::Mcp(server) = item.payload else {
        panic!()
    };
    let credentials = secrets::credentials(&workspace, id, &item.revision, &server).unwrap();
    assert!(
        credentials
            .get("@SERVICE_TOKEN")
            .is_some_and(|s| s == TOKEN)
    );
}

#[test]
fn paths_and_dotenv_are_data_only_and_cannot_override_runtime_settings() {
    let dir = tempfile::tempdir().unwrap();
    let home = dir.path().canonicalize().unwrap();
    let project = home.join("project");
    fs::create_dir(&project).unwrap();
    let reference = |raw: &str| {
        let mut item = Candidate::default();
        review(
            &mut item,
            &json!({"envFile":raw}),
            Some(&home),
            Some(&project),
            &mut vec![],
        )?;
        Ok::<_, String>(item.env_file.unwrap())
    };
    for invalid in [
        "../.env",
        "${workspaceFolder}/../.env",
        "${env:HOME}/.env",
        "$(id)",
        "\u{202e}.env",
        "",
    ] {
        assert!(reference(invalid).is_err());
    }
    let file = reference("${workspaceFolder}/.env").unwrap();
    assert!(!file.external);
    assert_eq!(Path::new(&file.path), project.join(".env"));
    let other = home.join("another.env");
    fs::write(&other, "EXAMPLE=safe").unwrap();
    symlink(&other, &file.path).unwrap();
    assert!(file.open().is_err());
    fs::remove_file(&file.path).unwrap();
    fs::hard_link(&other, &file.path).unwrap();
    assert!(file.open().is_err());
    fs::remove_file(&file.path).unwrap();
    symlink(&home, project.join("link")).unwrap();
    assert!(reference("link/another.env").unwrap().open().is_err());
    fs::write(&file.path, vec![b' '; MAX as usize + 1]).unwrap();
    assert!(file.open().is_err());
    let server = library::discovery::server_candidate(
        "cursor",
        "tools",
        &json!({"command":"true"}),
        false,
        false,
    );
    let server = server.server().unwrap();
    for invalid in [
        "KEY=${HOME}",
        "X=$(id)",
        "K=`id`",
        "A='unterminated",
        "A='v' trailing",
        "X=first\nX=second",
        "PATH=bad",
        "HOME=/bad",
        "NODE_OPTIONS=bad",
        "X=bad\0",
        "export missing",
        "=bad",
    ] {
        assert!(merge(&mut server.clone(), invalid).is_err(), "{invalid}");
    }
    let mut local = server.clone();
    merge(
        &mut local,
        "\u{feff}# test\r\nexport X = \"a\\nb\" # note\r\nY='one\ntwo'\nZ=abc==#ok\nEMPTY=\n",
    )
    .unwrap();
    let Server::Stdio { literals, .. } = local else {
        panic!()
    };
    assert_eq!(literals["@X"], "a\nb");
    assert_eq!(literals["@Y"], "one\ntwo");
    assert_eq!(literals["@Z"], "abc==");
    assert_eq!(literals["@EMPTY"], "");
}
