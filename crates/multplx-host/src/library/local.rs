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

pub(super) fn definition(item: &Candidate) -> Option<LocalServer> {
    if item.source != SOURCE || item.project || item.kind != "mcp" {
        return None;
    }
    let Server::Stdio {
        command,
        args,
        cwd,
        env,
        ..
    } = item.server()?
    else {
        return None;
    };
    Some(LocalServer {
        name: item.name.clone(),
        command: command.clone(),
        args: args.clone(),
        cwd: cwd.clone(),
        env_vars: env.keys().cloned().collect(),
    })
}

pub(super) fn refresh(selected: &[&Candidate], scan: &mut Scan) {
    for item in selected {
        if let Some(definition) = definition(item)
            && let Ok(current) = candidate(&definition)
        {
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

#[cfg(test)]
mod edit_tests {
    use super::*;
    use crate::protocol::SessionCredentials;
    use std::fs;

    fn run(root: &Path, action: Value) -> LibraryResult<Value> {
        execute(root, None, &serde_json::from_value(action).unwrap())
    }

    fn save(root: &Path, definition: &Value) -> Value {
        let row = run(
            root,
            json!({"kind":"library_preview_local","server":definition}),
        )
        .unwrap()["items"][0]
            .clone();
        let choice = json!({"id":row["id"],"revision":row["revision"],"providers":["claude"],
            "roles":["reviewer"],"enabled":true,"autostart":true,"approve_environment":true});
        run(
            root,
            json!({"kind":"library_add_local","server":definition,"choice":choice}),
        )
        .unwrap();
        list(root)
    }

    fn list(root: &Path) -> Value {
        run(root, json!({"kind":"library_list"})).unwrap()["items"][0].clone()
    }

    fn action(row: &Value, server: &Value) -> Value {
        json!({"kind":"library_preview_edit_local","id":row["id"],"revision":row["revision"],"server":server})
    }

    fn read(root: &Path, row: &Value) -> LibraryResult<Value> {
        run(
            root,
            json!({"kind":"library_read_local","id":row["id"],"revision":row["revision"]}),
        )
    }

    fn reviewed(root: &Path, row: &Value, server: &Value) -> Value {
        let mut edit = action(row, server);
        let preview = run(root, edit.clone()).unwrap()["items"][0].clone();
        assert_eq!(preview["id"], row["id"]);
        assert_ne!(preview["revision"], row["revision"]);
        assert!(preview["blocked"].is_null(), "{preview}");
        assert_eq!(preview["imported"], false);
        assert_eq!(preview["enabled"], false);
        assert_eq!(preview["autostart"], false);
        edit["kind"] = json!("library_edit_local");
        edit["choice"] = json!({"id":row["id"],"revision":preview["revision"],
            "providers":["cursor"],"roles":["researcher"],"enabled":false});
        edit
    }

    #[test]
    fn local_edit_replaces_disabled_definition_and_revokes_credentials_without_launch() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("workspace");
        crate::store::private_directory(&root).unwrap();
        fs::create_dir(user_home(&root).unwrap()).unwrap();
        let definition = json!({"name":"orbit","command":"cat","env_vars":["OBS_KEY"]});
        let row = save(&root, &definition);
        let id = row["id"].as_str().unwrap();
        let revision = row["revision"].as_str().unwrap();
        let private = "fixture-credential";
        let inputs = SessionCredentials(BTreeMap::from([("OBS_KEY".into(), private.into())]));
        secrets::prepare(&root, id.into(), revision.into(), inputs, vec![]).unwrap()().unwrap();
        let original = read(&root, &row).unwrap();
        assert_eq!(original["env_vars"], json!(["OBS_KEY"]));
        assert_eq!(original["providers"], json!(["claude"]));
        assert_eq!(original["revision"], revision);
        assert!(!original.to_string().contains(private));

        let cwd = base.join("scripts");
        crate::store::private_directory(&cwd).unwrap();
        let script = cwd.join("serve.sh");
        fs::write(&script, "echo started > launched\n").unwrap();
        let replacement = json!({"name":"orbit","command":"sh","args":["serve.sh"],"cwd":cwd,
            "env_vars":["DATA_REGION"]});
        let edit = reviewed(&root, &row, &replacement);
        let mut renamed = replacement.clone();
        renamed["name"] = json!("different");
        assert!(run(&root, action(&row, &renamed)).is_err());
        let mut forged = edit.clone();
        forged["choice"]["id"] = json!("a".repeat(64));
        assert!(run(&root, forged).is_err());
        let mut retargeted = edit.clone();
        retargeted["choice"]["conversation_id"] = "another-chat".into();
        assert!(run(&root, retargeted).is_err());
        let mut missing = edit.clone();
        missing["choice"]["enabled"] = true.into();
        assert!(run(&root, missing).is_err());
        fs::write(&script, "echo changed > launched\n").unwrap();
        assert!(run(&root, edit).is_err());
        assert_eq!(list(&root)["revision"], revision);
        assert_ne!(secrets::generation(&root, id, revision), 0);

        let edit = reviewed(&root, &row, &replacement);
        run(&root, edit.clone()).unwrap();
        assert!(run(&root, edit).is_err());
        assert!(read(&root, &row).is_err());
        assert_eq!(secrets::generation(&root, id, revision), 0);
        let saved = list(&root);
        assert_eq!(saved["id"], id);
        assert_ne!(saved["revision"], revision);
        assert_eq!(saved["saved_enabled"], false);
        assert_eq!(saved["autostart"], false);
        assert_eq!(saved["providers"], json!(["cursor"]));
        assert_eq!(saved["roles"], json!(["researcher"]));
        let current = read(&root, &saved).unwrap();
        for field in ["args", "cwd", "env_vars"] {
            assert_eq!(current[field], replacement[field]);
        }
        assert!(!cwd.join("launched").exists());
    }

    #[test]
    fn local_edit_repairs_changed_or_missing_sources_and_rechecks_assignments() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("workspace");
        crate::store::private_directory(&root).unwrap();
        fs::create_dir(user_home(&root).unwrap()).unwrap();
        let script = base.join("serve.sh");
        fs::write(&script, "exit 0\n").unwrap();
        let definition = json!({"name":"orbit","command":"sh","args":[script]});
        let saved = save(&root, &definition);
        fs::write(&script, "exit 1\n").unwrap();
        let changed = list(&root);
        assert_ne!(saved["revision"], changed["revision"]);
        assert_eq!(read(&root, &changed).unwrap()["args"], definition["args"]);
        let replacement = json!({"name":"orbit","command":"cat"});
        let obsolete = reviewed(&root, &changed, &replacement);
        fs::remove_file(&script).unwrap();
        assert!(run(&root, obsolete).is_err());
        let missing = list(&root);
        assert!(missing["blocked"].is_string());
        assert_eq!(missing["local_stdio"], true);
        let mut edit = reviewed(&root, &missing, &replacement);
        edit["choice"]["enabled"] = true.into();
        run(&root, edit).unwrap();
        assert_eq!(list(&root)["enabled"], true);
        assert_eq!(
            approved(&root, None, "cursor", "researcher").unwrap().len(),
            1
        );
        assert!(
            approved(&root, None, "claude", "reviewer")
                .unwrap()
                .is_empty()
        );
    }

    #[test]
    fn local_edit_refuses_provider_imports_even_with_matching_ids_and_revisions() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let source = user_home(&root).unwrap().join(".codex");
        fs::create_dir_all(&source).unwrap();
        let path = source.join("config.toml");
        let original = "[mcp_servers.docs]\ncommand='cat'\n";
        fs::write(&path, original).unwrap();
        let scan = run(&root, json!({"kind":"library_scan"})).unwrap();
        let row = &scan["items"][0];
        let choice = json!({"id":row["id"],"revision":row["revision"],"providers":["claude"],
            "roles":["reviewer"],"enabled":true});
        run(&root, json!({"kind":"library_apply","choices":[choice]})).unwrap();
        let saved = list(&root);
        assert_eq!(saved["source"], "codex");
        assert!(read(&root, &saved).is_err());
        let definition = json!({"name":"docs","command":"cat"});
        let mut edit = action(&saved, &definition);
        assert!(run(&root, edit.clone()).is_err());
        edit["kind"] = json!("library_edit_local");
        edit["choice"] = choice;
        assert!(run(&root, edit).is_err());
        assert_eq!(list(&root)["revision"], saved["revision"]);
        assert_eq!(fs::read_to_string(path).unwrap(), original);
    }

    #[test]
    fn local_edit_rechecks_old_command_privacy_before_display() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        fs::create_dir(user_home(&root).unwrap()).unwrap();
        let mut row = save(&root, &json!({"name":"legacy","command":"cat"}));
        // Simulate an older, otherwise valid record from before credential
        // argument rejection. The editor must still refuse to disclose it.
        let mut catalog = disk::load(&root).unwrap();
        let id = row["id"].as_str().unwrap();
        let record = catalog.saved.get_mut(id).unwrap();
        let Some(Payload::Mcp(Server::Stdio { args, .. })) = &mut record.copy.payload else {
            unreachable!()
        };
        *args = vec!["--token".into(), "fixture-value".into()];
        record.revision = record.digest(id).unwrap();
        row["revision"] = json!(record.revision);
        disk::save(&root, &catalog).unwrap();
        let failure = read(&root, &row).unwrap_err();
        assert!(!failure.contains("fixture-value"));
    }
}
