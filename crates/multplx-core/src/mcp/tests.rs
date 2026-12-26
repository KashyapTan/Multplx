use super::*;
use std::fs;
use std::os::unix::fs::{MetadataExt, symlink};

#[test]
fn action_parsers_accept_only_the_exact_command_names() {
    for (name, action) in [
        ("list", Action::List),
        ("add", Action::Add),
        ("remove", Action::Remove),
    ] {
        assert!(name.parse::<Action>() == Ok(action));
        assert!(Action::try_from(name) == Ok(action));
    }
    for name in ["", "list ", "ADD", "delete", " remove"] {
        let error = Err("Unknown MCP action.");
        assert!(name.parse::<Action>() == error);
        assert!(Action::try_from(name) == error);
    }
}

struct Fixture {
    _home: tempfile::TempDir,
    receipt: PathBuf,
    paths: BTreeMap<Provider, PathBuf>,
}

impl Fixture {
    fn new() -> Self {
        let home = tempfile::tempdir().unwrap();
        let root = home.path().canonicalize().unwrap();
        let paths = PROVIDERS
            .into_iter()
            .map(|p| (p, root.join(format!("{p:?}/config"))))
            .collect();
        Self {
            _home: home,
            receipt: root.join("settings/mcp.json"),
            paths,
        }
    }
    fn call(&self, action: &str, input: Value) -> Result<Value> {
        manage(
            Action::try_from(action)?,
            input.to_string().as_bytes(),
            &self.receipt,
            &self.paths,
        )
    }
    fn list(&self) -> Value {
        self.call("list", Value::Null).unwrap()
    }
    fn write(&self, p: Provider, text: &str) {
        let path = &self.paths[&p];
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, text).unwrap();
    }
    fn read(&self, p: Provider) -> String {
        fs::read_to_string(&self.paths[&p]).unwrap()
    }
}

fn request() -> Value {
    json!({"name":"my-server","targets":PROVIDERS,"transport":"stdio","command":"/opt/My Tools/bin","args":["--literal","space here","' ; | & > ", "\\x", ""]})
}
fn removal(snapshot: &Value) -> Value {
    let row = &snapshot["servers"][0];
    json!({"name":row["name"],"revision":row["revision"]})
}

#[test]
fn installs_all_profiles_and_removes_only_owned_entries() {
    let home = Fixture::new();
    assert_eq!(home.list(), json!({"servers":[],"warnings":[]}));
    assert!(!home.receipt.exists());
    home.write(Provider::Codex,"# user comment\nmodel = 'saved-model'\n[mcp_servers.original]\ncommand = 'keep'\nenabled = false\n");
    home.write(Provider::Claude,r#"{"extra":123456789012345678901234567890,"projects":{"some":{"mcpServers":{"other":{"url":"keep"}}}}}"#);
    home.write(Provider::Cursor,r#"{"mcpServers":{"original":{"url":"https://example.org/secret","headers":{"Authorization":"never"}}}}"#);
    let listed = home.call("add", request()).unwrap();
    assert_eq!(listed, home.list());
    assert_eq!(listed["servers"].as_array().unwrap().len(), 3);
    assert_eq!(listed["servers"][0]["managed"], true);
    assert_eq!(listed["servers"][1]["harnesses"][0]["status"], "disabled");
    assert_eq!(listed["servers"][2]["transport"], "http");
    let rows = listed["servers"][0]["harnesses"].as_array().unwrap();
    assert_eq!(rows.len(), 4);
    for h in rows {
        assert_eq!(h["status"], "configured");
    }
    for forbidden in [
        "secret",
        "never",
        "--literal",
        "My Tools",
        "space here",
        "saved-model",
    ] {
        assert!(!listed.to_string().contains(forbidden));
        assert!(
            !fs::read_to_string(&home.receipt)
                .unwrap()
                .contains(forbidden)
        );
    }
    for p in PROVIDERS {
        let path = &home.paths[&p];
        assert_eq!(fs::metadata(path).unwrap().mode() & 0o777, 0o600);
        let saved = Config::load(p, path).unwrap();
        let entry = &saved.entries["my-server"];
        assert_eq!(entry["command"], request()["command"]);
        assert_eq!(entry["args"], request()["args"]);
        if p == Provider::Claude {
            assert_eq!(entry["type"], "stdio");
        }
    }
    assert!(home.call("add", request()).is_err());
    let remove = removal(&listed);
    let removed = home.call("remove", remove.clone()).unwrap();
    assert_eq!(removed["servers"].as_array().unwrap().len(), 2);
    assert!(
        home.read(Provider::Codex)
            .starts_with("# user comment\nmodel = 'saved-model'")
    );
    assert!(
        home.read(Provider::Claude)
            .contains("123456789012345678901234567890")
    );
    assert!(home.read(Provider::Claude).contains("other"));
    assert!(home.read(Provider::Cursor).contains("never"));
    let new = home.call("add", request()).unwrap();
    assert_ne!(removal(&new), remove);
    assert!(home.call("remove", remove).is_err());
    assert_eq!(home.list(), new);
}

#[test]
fn remote_schema_selected_targets_and_inline_table() {
    let home = Fixture::new();
    home.write(
        Provider::Codex,
        "mcp_servers = { old = {url='https://old'}}\n",
    );
    let add = json!({"name":"docs","transport":"http","url":"https://example.org/mcp","targets":["claude","codex"]});
    let result = home.call("add", add.clone()).unwrap();
    assert_eq!(result["servers"][0]["transport"], "http");
    assert_eq!(
        result["servers"][0]["harnesses"].as_array().unwrap().len(),
        2
    );
    let config: Value = serde_json::from_str(&home.read(Provider::Claude)).unwrap();
    assert_eq!(
        config["mcpServers"]["docs"],
        json!({"type":"http","url":add["url"]})
    );
    let codex = Config::load(Provider::Codex, &home.paths[&Provider::Codex]).unwrap();
    assert_eq!(codex.entries["docs"], json!({"url":add["url"]}));
    assert!(!home.paths[&Provider::Pi].exists());
    assert!(!home.paths[&Provider::Cursor].exists());
    home.call("remove", removal(&result)).unwrap();
    assert!(home.read(Provider::Codex).contains("old"));
}

#[test]
fn blocks_aliases_changed_entries_and_moved_profiles() {
    let mut home = Fixture::new();
    home.write(
        Provider::Pi,
        r#"{"mcpServers":{"MY_SERVER":{"command":"foo"}}}"#,
    );
    assert!(home.call("add", request()).is_err());
    assert!(!home.paths[&Provider::Codex].exists());
    home.write(Provider::Pi, "{}");
    let snapshot = home.call("add", request()).unwrap();
    let remove = removal(&snapshot);
    let original = home.read(Provider::Pi);
    home.write(
        Provider::Pi,
        r#"{"mcpServers":{"my-server":{"command":"other"}}}"#,
    );
    assert!(home.call("remove", remove.clone()).is_err());
    assert_eq!(
        home.list()["servers"][0]["harnesses"][3]["status"],
        "conflict"
    );
    assert!(home.read(Provider::Codex).contains("my-server"));
    let old = home
        .paths
        .insert(Provider::Pi, home.receipt.with_file_name("another"))
        .unwrap();
    assert!(home.call("remove", remove.clone()).is_err());
    home.paths.insert(Provider::Pi, old);
    home.write(Provider::Pi, &original);
    fs::remove_file(&home.paths[&Provider::Pi]).unwrap();
    assert_eq!(
        home.list()["servers"][0]["harnesses"][3]["status"],
        "missing"
    );
    home.call("remove", remove).unwrap();
}

#[test]
fn malformed_profiles_and_unsafe_paths_fail_closed() {
    let home = Fixture::new();
    let result = home.call("add", request()).unwrap();
    for bad in [
        "[",
        "not-json",
        r#"{"mcpServers":{},"mcpServers":{}}"#,
        r#"{"mcpServers":{"x":{"command":"a","command":"b"}}}"#,
    ] {
        home.write(Provider::Pi, bad);
        let listed = home.list();
        assert_eq!(listed["warnings"].as_array().unwrap().len(), 1);
        assert_eq!(listed["servers"][0]["harnesses"][3]["status"], "unknown");
        assert!(home.call("remove", removal(&result)).is_err());
        assert_eq!(home.read(Provider::Pi), bad);
    }
    home.write(Provider::Pi,r#"{"mcpServers":{"x":{"type":"sse","url":"https://example.org/sse"},"y":{"type":"stdio"},"z":{"other":1},"a":{"type":"streamable-http"},"bad/name":{"command":"/path/to/secret"}}}"#);
    let listed = home.list();
    assert!(listed.to_string().contains("sse"));
    assert!(listed.to_string().contains("unknown"));
    assert!(!listed.to_string().contains("secret"));
    home.write(Provider::Codex, "invalid = [");
    assert_eq!(home.list()["warnings"].as_array().unwrap().len(), 2);
    assert!(read(Path::new("relative")).is_err());
    let linked = home.receipt.with_file_name("link");
    symlink(&home.receipt, &linked).unwrap();
    assert!(read(&linked).is_err());
    assert!(read(&linked.join("file")).is_err());
    fs::write(&home.receipt, b"bad").unwrap();
    assert!(home.call("list", Value::Null).is_err());
    fs::write(
        &home.receipt,
        r#"{"x":{"revision":"bad","transport":"x","targets":{}}}"#,
    )
    .unwrap();
    assert!(home.call("list", Value::Null).is_err());
}

#[test]
fn rejects_ambiguous_input_and_untrusted_urls() {
    let home = Fixture::new();
    for url in [
        "https://example.org/mcp",
        "http://localhost:8080",
        "http://127.0.0.1:8000/mcp",
        "http://[::1]:8080/mcp",
        "https://[2001:db8::1]/tools",
    ] {
        assert!(endpoint(url), "{url}");
    }
    for url in [
        "javascript:foo",
        "http://external.net",
        "ftp://host",
        "https://invalid:abc",
        "https://host:65536",
        "https://bad hostname",
        "https://bad_host",
        "https://user:pass@example.org",
        "https://host?token",
        "https://host#secret",
        "/path",
        "https://example.org/${ENV}",
    ] {
        assert!(!endpoint(url), "{url}");
    }
    for (field, value) in [
        ("targets", json!([])),
        ("targets", json!(["pi", "pi"])),
        ("targets", json!(["unknown"])),
        ("name", json!("Multplx-Status")),
        ("name", json!("evil/name")),
        ("name", json!("ghp_sensitive")),
        ("name", json!("__proto__")),
        ("command", json!("../bin")),
        ("command", json!("echo x")),
        ("command", json!("x\ny")),
        ("args", json!(["${AUTH}"])),
        ("args", json!(["`echo cmd`"])),
        ("args", json!(["~/file"])),
        ("args", json!(vec!["arg"; 65])),
        ("env", json!({"API":"private"})),
        ("transport", json!("http")),
    ] {
        let mut body = request();
        body[field] = value;
        assert!(home.call("add", body).is_err(), "{field}");
    }
    assert!(manage(Action::Add, &[0u8; 65537][..], &home.receipt, &home.paths).is_err());
    assert!(home.call("remove", json!({})).is_err());
    assert!(home.call("other", json!({})).is_err());
}

#[test]
fn busy_registry_and_mid_commit_edit_leave_previous_values() {
    let home = Fixture::new();
    let _lock = storage::lock(&home.receipt).unwrap();
    assert!(home.call("add", request()).is_err());
    home.write(Provider::Claude, "original");
    home.write(Provider::Pi, "other");
    let change = |p, before: Option<&[u8]>| Change {
        path: home.paths[&p].clone(),
        before: before.map(|v| v.to_vec()),
        after: b"changed".to_vec(),
    };
    assert!(
        storage::commit(vec![
            change(Provider::Claude, Some(b"original")),
            change(Provider::Cursor, None),
            change(Provider::Pi, Some(b"original"))
        ])
        .is_err()
    );
    assert_eq!(home.read(Provider::Claude), "original");
    assert!(!home.paths[&Provider::Cursor].exists());
    assert_eq!(home.read(Provider::Pi), "other");
}

#[test]
fn transport_requires_the_provider_fields() {
    for item in [
        json!({"type":"stdio"}),
        json!({"type":"http"}),
        json!({"type":true}),
        json!({"command":"server","args":[42]}),
        json!({"command":"server","url":"https://example.org"}),
        json!({"url":"https://example.org"}),
        json!({"type":"sse","url":"  "}),
    ] {
        assert_eq!(transport(Provider::Claude, &item), "unknown");
    }
    assert_eq!(
        transport(
            Provider::Pi,
            &json!({"type":"streamable-http","url":"https://example.org"})
        ),
        "http"
    );
}

#[test]
fn cursor_desktop_isolation_preserves_ownership_and_recovers_after_rename() {
    for interrupted in [false, true] {
        let mut f = Fixture::new();
        let removal = removal(&f.call("add", request()).unwrap());
        let old = f.paths[&Provider::Cursor].clone();
        let new = f.receipt.with_file_name("cursor-mcp.json");
        let retained = fs::read(&old).unwrap();
        if interrupted {
            fs::rename(&old, &new).unwrap();
        }
        cursor::isolate_profile(&f.receipt, &old, &new).unwrap();
        cursor::isolate_profile(&f.receipt, &old, &new).unwrap();
        assert!(!old.exists());
        assert_eq!(fs::read(&new).unwrap(), retained);
        f.paths.insert(Provider::Cursor, new);
        f.call("remove", removal).unwrap();
        assert_eq!(f.list()["servers"], json!([]));
    }
}

#[test]
fn cursor_desktop_isolation_only_moves_proven_legacy_files() {
    let f = Fixture::new();
    let old = &f.paths[&Provider::Cursor];
    let new = f.receipt.with_file_name("cursor-mcp.json");
    let isolate = || cursor::isolate_profile(&f.receipt, old, &new);
    isolate().unwrap();
    assert!(!f.receipt.exists());
    let removal = removal(&f.call("add", request()).unwrap());
    let retained = f.read(Provider::Cursor);
    fs::write(&new, "do not replace").unwrap();
    assert!(isolate().is_err());
    assert_eq!(fs::read_to_string(&new).unwrap(), "do not replace");
    fs::remove_file(&new).unwrap();
    for text in [
        retained.replace("literal", "changed"),
        retained.replacen('{', "{\"other\":true,", 1),
        "{\"mcpServers\":{}}".into(),
        "broken".into(),
    ] {
        f.write(Provider::Cursor, &text);
        assert!(isolate().is_err());
        assert_eq!(f.read(Provider::Cursor), text);
        assert!(!new.exists());
    }
    f.write(Provider::Cursor, &retained);
    f.call("remove", removal).unwrap();
    isolate().unwrap();
    assert!(!old.exists());
    assert!(new.exists());
}

#[test]
fn edit_owned_replaces_only_receipted_targets_and_rotates_approval() {
    let home = Fixture::new();
    home.write(Provider::Codex, "# preserve this\nmodel='a'\n");
    home.write(
        Provider::Claude,
        r#"{"unrelated":123456789012345678901234567890}"#,
    );
    home.write(
        Provider::Cursor,
        r#"{"mcpServers":{"other":{"headers":{"Authorization":"never disclose"}}}}"#,
    );
    let original = json!({"name":"docs","targets":["codex","claude"],"transport":"http","url":"https://example.invalid/old"});
    let snapshot = codex::add_enabled(&original, &home.receipt, &home.paths).unwrap();
    let id = snapshot["servers"][0]["revision"].as_str().unwrap();
    let read = |revision: &str| read_owned(&home.receipt, &home.paths, "docs", revision);
    let edit = |body: &Value| edit_owned(&home.receipt, &home.paths, "docs", id, body);
    let mut expected = original.clone();
    expected["revision"] = json!(id);
    assert_eq!(read(id).unwrap(), expected);
    let replacement = json!({"name":"docs","targets":["codex","cursor"],"transport":"http","url":"https://example.invalid/new"});
    let mut invalid = replacement.clone();
    invalid["enable_codex"] = true.into();
    assert!(edit(&invalid).is_err());
    invalid = replacement.clone();
    invalid["name"] = "renamed".into();
    assert!(edit(&invalid).is_err());
    assert_eq!(home.list(), snapshot);
    edit(&replacement).unwrap();
    let second = home.list();
    let row = &second["servers"][0];
    let next = row["revision"].as_str().unwrap();
    assert_ne!(id, next);
    assert_eq!(row["codexEnabled"], false);
    assert!(
        codex::enabled(&home.receipt, &home.paths[&Provider::Codex])
            .unwrap()
            .is_empty()
    );
    assert!(read(id).is_err());
    assert!(edit(&original).is_err());
    assert!(home.call("remove", removal(&snapshot)).is_err());
    assert!(home.read(Provider::Codex).starts_with("# preserve this"));
    assert!(
        home.read(Provider::Claude)
            .contains("123456789012345678901234567890")
    );
    assert!(!home.read(Provider::Claude).contains("docs"));
    assert!(home.read(Provider::Cursor).contains("never disclose"));
    expected = replacement;
    expected["revision"] = json!(next);
    assert_eq!(read(next).unwrap(), expected);
    assert!(!second.to_string().contains("/new"));
    assert!(!second.to_string().contains("never disclose"));
}

#[test]
fn edit_owned_detects_lost_ownership_and_conflicting_new_destinations_before_any_write() {
    let home = Fixture::new();
    let mut add = request();
    add["targets"] = json!(["claude", "cursor"]);
    let snapshot = home.call("add", add).unwrap();
    let id = snapshot["servers"][0]["revision"].as_str().unwrap();
    let original = home.read(Provider::Claude);
    let receipt = fs::read(&home.receipt).unwrap();
    let edit = || edit_owned(&home.receipt, &home.paths, "my-server", id, &request());
    home.write(
        Provider::Pi,
        r#"{"mcpServers":{"MY_SERVER":{"command":"keep"}}}"#,
    );
    assert!(edit().is_err());
    assert!(!home.paths[&Provider::Codex].exists());
    assert!(home.read(Provider::Pi).contains("keep"));
    home.write(Provider::Pi, "{}");
    for changed in [
        r#"{"mcpServers":{"my-server":{"command":"external"}}}"#,
        "{}",
    ] {
        home.write(Provider::Cursor, changed);
        assert!(read_owned(&home.receipt, &home.paths, "my-server", id).is_err());
        assert!(edit().is_err());
        assert_eq!(home.read(Provider::Claude), original);
        assert_eq!(home.read(Provider::Cursor), changed);
        assert_eq!(fs::read(&home.receipt).unwrap(), receipt);
        assert!(!home.paths[&Provider::Codex].exists());
    }
}
