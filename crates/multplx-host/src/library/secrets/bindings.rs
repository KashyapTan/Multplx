use super::*;
use crate::library::execute;
use serde_json::{Value, json};
use std::fs;

const SOURCE: &str = "synthetic-inline-service-token";
const SESSION: &str = "synthetic-header-only-input";

fn row(root: &Path, action: Value) -> Value {
    execute(root, None, &serde_json::from_value(action).unwrap()).unwrap()["items"][0].clone()
}

#[test]
fn source_values_never_serialize_and_need_authorization_even_without_named_inputs() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&root).unwrap();
    let user = root.join("test-user/.codex");
    fs::create_dir_all(&user).unwrap();
    let file = user.join("config.toml");
    let config = format!(
        "[mcp_servers.files]\nurl='https://example.org/mcp'\nhttp_headers={{Authorization='Bearer {SOURCE}'}}\n"
    );
    fs::write(&file, &config).unwrap();
    let initial = row(&root, json!({"kind":"library_scan"}));
    let id = initial["id"].as_str().unwrap();
    assert_eq!(initial["environment"], json!([]));
    assert_eq!(initial["source_values"], true);
    assert!(!initial.to_string().contains(SOURCE));
    let save = |approve| {
        let action = json!({"kind":"library_apply","choices":[{
            "id":id,"revision":initial["revision"],"providers":["claude"],"roles":["researcher"],
            "enabled":true,"approve_environment":approve
        }]});
        execute(&root, None, &serde_json::from_value(action).unwrap())
    };
    assert!(save(false).is_err());
    save(true).unwrap();
    let saved = row(&root, json!({"kind":"library_list"}));
    let rev = saved["revision"].as_str().unwrap();
    assert!(saved["authentication"].is_null());
    assert!(saved["service_auth"].is_null());
    let catalog = fs::read_to_string(root.join("artifacts/settings/tools-v1.json")).unwrap();
    assert!(!catalog.contains(SOURCE));
    let server = auth_target(&root, id, rev).unwrap();
    let persisted: Server = serde_json::from_value(serde_json::to_value(&server).unwrap()).unwrap();
    assert!(credentials(&root, id, rev, &persisted).is_err());
    let load = || credentials(&root, id, rev, &auth_target(&root, id, rev)?);
    let values = load().unwrap();
    assert!(values.get("@authorization").is_some_and(|v| v == SOURCE));
    assert!(Arc::ptr_eq(&values, &load().unwrap()));
    forget(&root, id);
    assert!(!Arc::ptr_eq(&values, &load().unwrap()));
    fs::write(file, config.replace(SOURCE, "other")).unwrap();
    assert!(load().is_err());
    forget(&root, id);
}

#[test]
fn literal_header_and_bearer_and_named_headers_are_bound_together() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap().join("workspace");
    crate::store::private_directory(&root).unwrap();
    let user = root.join("test-user/.codex");
    fs::create_dir_all(&user).unwrap();
    fs::write(user.join("config.toml"), format!(
        "[mcp_servers.files]\nurl='https://example.org/mcp'\nbearer_token_env_var='FILES_TOKEN'\nhttp_headers={{'X-Account'='{SOURCE}'}}\nenv_http_headers={{'X-Label'='ORG_NAME'}}\n"
    )).unwrap();
    let initial = row(&root, json!({"kind":"library_scan"}));
    let id = initial["id"].as_str().unwrap();
    assert_eq!(initial["environment"], json!(["FILES_TOKEN", "ORG_NAME"]));
    let saved = json!({"kind":"library_apply","choices":[{
        "id":id,"revision":initial["revision"],"providers":["claude"],"roles":["researcher"],
        "enabled":true,"approve_environment":true
    }]});
    execute(&root, None, &serde_json::from_value(saved).unwrap()).unwrap();
    let item = row(&root, json!({"kind":"library_list"}));
    let rev = item["revision"].as_str().unwrap();
    let server = auth_target(&root, id, rev).unwrap();
    let read = || credentials(&root, id, rev, &server);
    assert!(read().unwrap_err().contains("FILES_TOKEN"));
    let values = || {
        SessionCredentials(BTreeMap::from([
            ("FILES_TOKEN".into(), SESSION.into()),
            ("ORG_NAME".into(), "Example Team".into()),
        ]))
    };
    let mut forged = values();
    forged.0.insert("@x-account".into(), SESSION.into());
    assert!(prepare(&root, id.into(), rev.into(), forged, vec![]).unwrap()().is_err());
    prepare(&root, id.into(), rev.into(), values(), vec![]).unwrap()().unwrap();
    let resolved = read().unwrap();
    assert!(resolved.get("@x-account").is_some_and(|v| v == SOURCE));
    assert!(resolved.get("FILES_TOKEN").is_some_and(|v| v == SESSION));
    assert_eq!(resolved.sensitive().len(), 3);
    assert!(credentials(&root, "wrong", rev, &server).is_err());
    let view = row(&root, json!({"kind":"library_list"}));
    assert!(view["authentication"].is_null());
    assert!(!view.to_string().contains(SOURCE));
    assert!(!view.to_string().contains(SESSION));
    revoke(&root, id, rev);
    assert!(read().is_err());
}

#[test]
fn obvious_mode_and_locale_settings_do_not_mask_short_credential_echoes() {
    let values = SessionCredentials(BTreeMap::from([
        ("LANG".into(), "es".into()),
        ("DEBUG".into(), "1".into()),
        ("@APP_MODE".into(), "dev".into()),
        ("@OUTPUT_FORMAT".into(), "text".into()),
        ("MODE".into(), "read".into()),
        ("RESPONSE_TYPE".into(), "string".into()),
        ("@DB_PASSWORD".into(), "42".into()),
        ("@API_KEY".into(), "on".into()),
        ("CREDENTIAL".into(), "es".into()),
    ]));
    assert_eq!(
        values
            .sensitive()
            .into_iter()
            .map(String::as_str)
            .collect::<Vec<_>>(),
        ["on", "42", "es"]
    );
}
