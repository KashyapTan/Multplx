//! Workspace-defined servers have no external profile. The reviewed stdio
//! payload is their definition. Re-open and pin it on every normal refresh.
use super::*;
use crate::protocol::LocalServer;
use multplx_core::mcp::visible;

pub(super) const SOURCE: &str = "multplx";

pub(super) fn candidate(server: &LocalServer) -> LibraryResult<Candidate> {
    let name = &server.name;
    if !visible(name) || name.len() > 64 || name.starts_with(['.', '-']) {
        return Err("Choose a short server name using letters, numbers, dots, underscores or hyphens. Start with a letter, number or underscore.".into());
    }
    if server.env_vars.len() > 64
        || server
            .env_vars
            .iter()
            .any(|s| !s.bytes().all(|b| b.is_ascii_alphanumeric() || b == b'_'))
    {
        return Err("Enter up to 64 environment variable names. Supply values separately after adding the server.".into());
    }
    let mut entry = json!({
        "command": server.command,
        "args": server.args,
        "env_vars": server.env_vars,
    });
    if let Some(dir) = &server.cwd {
        entry["cwd"] = json!(dir);
    }
    let mut item = discovery::server_candidate(SOURCE, name, &entry, false, false);
    item.origin = digest(name)?;
    // Commands and directories can resolve through aliases. The workspace
    // owns the resolved paths and sorted bindings displayed during review.
    item.fingerprint = digest(&item.payload)?;
    Ok(item)
}

pub(super) fn refresh(selected: &[&Candidate], scan: &mut Scan) {
    for item in selected.iter().filter(|item| item.source == SOURCE) {
        let Some(Server::Stdio {
            command,
            args,
            cwd,
            env,
            ..
        }) = item.server()
        else {
            continue;
        };
        let definition = LocalServer {
            name: item.name.clone(),
            command: command.clone(),
            args: args.clone(),
            cwd: cwd.clone(),
            env_vars: env.keys().cloned().collect(),
        };
        if let Ok(current) = candidate(&definition) {
            scan.items.push(current);
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::SessionCredentials;
    use std::fs;

    fn run(root: &Path, action: Value) -> LibraryResult<Value> {
        execute(root, None, &serde_json::from_value(action).unwrap())
    }

    fn choice(row: &Value) -> Value {
        json!({"id":row["id"], "revision":row["revision"], "providers":PROVIDERS,
            "roles":["reviewer"], "enabled":true, "autostart":true, "approve_environment":true})
    }

    #[test]
    fn review_binds_exact_script_and_environment_across_reload_and_revoke() {
        let dir = tempfile::tempdir().unwrap();
        let base = dir.path().canonicalize().unwrap();
        let root = base.join("workspace");
        let cwd = base.join("server files");
        crate::store::private_directory(&root).unwrap();
        crate::store::private_directory(&cwd).unwrap();
        fs::create_dir(user_home(&root).unwrap()).unwrap();
        let script = cwd.join("serve.sh");
        let catalog = root.join("artifacts/settings/tools-v1.json");
        let server = json!({"name":"nebula-42", "command":"sh", "cwd":cwd,
            "args":["serve.sh", "--mode=stdio"], "env_vars":["ZONE","OBS_KEY"]});
        let preview = || {
            run(
                &root,
                json!({"kind":"library_preview_local","server":server}),
            )
            .unwrap()["items"][0]
                .clone()
        };
        let save = |choice: Value| {
            run(
                &root,
                json!({"kind":"library_add_local","server":server,"choice":choice}),
            )
        };
        let list = || run(&root, json!({"kind":"library_list"})).unwrap()["items"][0].clone();
        fs::write(&script, "echo started > launched\n").unwrap();
        let row = preview();
        assert!(row["blocked"].is_null(), "{row}");
        assert_eq!(row["source"], SOURCE);
        assert_eq!(row["environment"], json!(["OBS_KEY", "ZONE"]));
        assert_eq!(row["local_stdio"], true);
        assert_eq!(row["autostart"], false);
        assert_eq!(row["manual"], false);
        let mut incomplete = choice(&row);
        incomplete["approve_environment"] = false.into();
        assert!(save(incomplete).is_err());
        fs::write(&script, "echo updated > launched\n").unwrap();
        assert!(save(choice(&row)).is_err());
        assert!(!catalog.exists());
        assert!(!cwd.join("launched").exists());

        let reviewed = preview();
        save(choice(&reviewed)).unwrap();
        assert!(save(choice(&reviewed)).is_err());
        let saved = list();
        assert_eq!(saved["enabled"], true);
        assert_eq!(saved["autostart"], true);
        assert_eq!(saved["changed"], false);
        assert_eq!(saved["id"], reviewed["id"]);
        assert_eq!(
            run(&root, json!({"kind":"library_scan"})).unwrap()["items"][0]["revision"],
            saved["revision"]
        );
        assert!(!root.join("artifacts/providers").exists());
        assert!(!root.join("artifacts/settings/config").exists());
        for provider in PROVIDERS {
            let grants =
                approved_in_checkout(&root, Some(&base), Some(&cwd), provider, "reviewer", None)
                    .unwrap();
            assert_eq!(grants.len(), 1);
            assert!(grants[0].autostart);
            assert!(
                approved(&root, None, provider, "implementer")
                    .unwrap()
                    .is_empty()
            );
        }
        let id = saved["id"].as_str().unwrap();
        let revision = saved["revision"].as_str().unwrap();
        let transport = auth_target(&root, id, revision).unwrap();
        let value = "synthetic-private-binding";
        let credentials = SessionCredentials(BTreeMap::from([
            ("ZONE".into(), "west".into()),
            ("OBS_KEY".into(), value.into()),
        ]));
        secrets::prepare(&root, id.into(), revision.into(), credentials, vec![]).unwrap()()
            .unwrap();
        assert!(secrets::credentials(&root, id, revision, &transport).is_ok());
        assert!(!fs::read_to_string(&catalog).unwrap().contains(value));
        assert!(!list().to_string().contains(value));

        fs::write(&script, "exit 0\n").unwrap();
        assert!(auth_target(&root, id, revision).is_err());
        let changed = list();
        assert_eq!(changed["changed"], true);
        assert_eq!(changed["enabled"], false);
        run(
            &root,
            json!({"kind":"library_apply","choices":[choice(&changed)]}),
        )
        .unwrap();
        assert!(secrets::credentials(&root, id, revision, &transport).is_err());
        let current = list();
        assert_eq!(current["enabled"], true);
        fs::remove_file(&script).unwrap();
        let mut disable = choice(&current);
        disable["enabled"] = false.into();
        disable["autostart"] = false.into();
        run(&root, json!({"kind":"library_apply","choices":[disable]})).unwrap();
        let disabled = list();
        assert_eq!(disabled["saved_enabled"], false);
        assert_eq!(disabled["autostart"], false);
        run(
            &root,
            json!({"kind":"library_remove","id":id,"revision":disabled["revision"]}),
        )
        .unwrap();
        assert!(list().is_null());
    }

    #[test]
    fn default_is_on_demand_and_checks_destinations_again_after_preview() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let preview = |name: &str| {
            let definition = json!({"name":name,"command":"cat"});
            let action = json!({"kind":"library_preview_local","server":definition});
            let row = run(&root, action).unwrap()["items"][0].clone();
            json!({"kind":"library_add_local","server":definition,"choice":{
                "id":row["id"],"revision":row["revision"],"enabled":true,
                "roles":["reviewer"],"providers":["cursor"]
            }})
        };
        let first = preview("alpha");
        let mut other = preview("beta");
        run(&root, first).unwrap();
        assert!(run(&root, other.clone()).is_err());
        other["choice"]["providers"] = json!(["claude"]);
        run(&root, other).unwrap();
        let view = run(&root, json!({"kind":"library_list"})).unwrap();
        let items = view["items"].as_array().unwrap();
        assert_eq!(items.len(), 2);
        assert!(
            items
                .iter()
                .all(|item| item["autostart"] == false && item["enabled"] == true)
        );
        for (provider, name) in [("cursor", "alpha"), ("claude", "beta")] {
            let grants = approved(&root, None, provider, "reviewer").unwrap();
            assert_eq!(grants.len(), 1);
            assert_eq!(grants[0].name, name);
        }
        assert!(
            approved(&root, None, "codex", "reviewer")
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn reject_inline_values_and_forged_revocations() {
        let dir = tempfile::tempdir().unwrap();
        let root = dir.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let server = json!({"name":"orbit","command":"cat"});
        let action = |v: &Value| json!({"kind":"library_preview_local","server":v});
        let mut bad = server.clone();
        let value = "synthetic-private-binding";
        bad["env"] = json!({"OBS_KEY":value});
        assert!(serde_json::from_value::<SettingsAction>(action(&bad)).is_err());
        let mut unsafe_command = server.clone();
        unsafe_command["args"] = json!(["--token", value]);
        let request: SettingsAction = serde_json::from_value(action(&unsafe_command)).unwrap();
        assert!(!format!("{request:?}").contains(value));
        let blocked = execute(&root, None, &request).unwrap();
        assert!(blocked["items"][0]["blocked"].is_string());
        assert!(!blocked.to_string().contains(value));
        let reviewed = run(&root, action(&server)).unwrap()["items"][0].clone();
        let selected = choice(&reviewed);
        run(
            &root,
            json!({"kind":"library_add_local","server":server,"choice":selected}),
        )
        .unwrap();
        let list = || run(&root, json!({"kind":"library_list"})).unwrap()["items"][0].clone();
        let existing = list();
        let mut forged = choice(&existing);
        forged["enabled"] = false.into();
        forged["autostart"] = false.into();
        assert!(run(&root, json!({"kind":"library_add_local","server":{"name":"different","command":"cat"},"choice":forged})).is_err());
        assert_eq!(list()["revision"], existing["revision"]);
        assert_eq!(list()["enabled"], true);
    }
}
