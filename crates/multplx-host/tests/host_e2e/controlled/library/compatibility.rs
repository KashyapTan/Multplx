//! Real file and process boundaries for the source × destination matrix.
//! Neither the CLI profiles nor the provider peers supply the answers.
use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};

const PROFILES: [&str; 3] = [".codex/config.toml", ".claude.json", ".cursor/mcp.json"];

fn executable(path: &Path, script: &str) {
    write(path, script);
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

fn bundle(lab: &Lab) {
    let dir = lab.path.join("home/.codex/skills/guide-codex");
    let binding = lab.controls.join("private-input");
    write(&binding, &format!("file-only-{}", nonce(lab)));
    write(
        &dir.join("SKILL.md"),
        "---\nname: guide-codex\ndescription: Read a local report\nenvironments: [local, offline]\n---\nAPI_TOKEN=<your-token>\nRead references/sample.sql then use scripts/run.sh.\n",
    );
    write(&dir.join(".env.example"), "API_TOKEN=\n");
    write(
        &dir.join("references/sample.sql"),
        &format!("SELECT 'codex-{}';\n", nonce(lab)),
    );
    executable(
        &dir.join("scripts/run.sh"),
        "#!/bin/sh\nexec /usr/bin/python3 -B scripts/read.py \"$@\"\n",
    );
    write(
        &dir.join("scripts/report.py"),
        "def report(sql):\n    return sql.split(\"'\")[1]\n",
    );
    // Only the helper knows the private path. Never use a real credential or
    // execute the SQL. Verify sibling imports, metadata and file permissions.
    write(
        &dir.join("scripts/read.py"),
        &format!(
            r#"from pathlib import Path
from report import report
import sys
binding = Path({})
assert binding.stat().st_mode & 0o777 == 0o600
assert "environments: [local, offline]" in Path("SKILL.md").read_text()
assert Path(".env.example").read_text() == "API_TOKEN=\n"
key = report(Path("references/sample.sql").read_text())
assert binding.read_text() == "file-only-" + key[6:]
if sys.argv[1] == "delegated":
    import fcntl, signal
    with binding.with_name("delegated-gate").open() as gate:
        signal.alarm(12)
        fcntl.flock(gate, fcntl.LOCK_SH)
        signal.alarm(0)
with binding.with_name("helper-events").open("a") as log:
    print(sys.argv[1], file=log)
print(key)
"#,
            json!(binding)
        ),
    );
}

pub(super) fn seed(lab: &Lab) -> [String; 3] {
    let home = lab.path.join("home");
    bundle(lab);
    for source in ["claude", "cursor"] {
        let name = format!("guide-{source}");
        let collection = home.join("local collection");
        skill(&collection, &name, &format!("{source}-{}", nonce(lab)));
        let root = home.join(format!(".{source}/skills"));
        fs::DirBuilder::new()
            .recursive(true)
            .mode(0o700)
            .create(&root)
            .unwrap();
        symlink(collection.join("skills").join(&name), root.join(&name)).unwrap();
    }

    let cwd = lab.controls.join("working folder");
    fs::DirBuilder::new().mode(0o700).create(&cwd).unwrap();
    skill(&home.join(".agents"), "unselected-guide", "not selected");
    let [codex, claude, cursor] = PROVIDERS.map(|source| {
        let script = server(lab, &format!("lookup-{source}"));
        let launcher = lab.controls.join(format!("run-{source}"));
        let wrapper = format!(
            r#"#!/bin/sh
exec /usr/bin/python3 "${{0%/*}}/lookup-{source}.py" via-{source} "$@"
"#
        );
        executable(&launcher, &wrapper);
        write(&script.with_extension("matrix"), "");
        launcher
    });
    let profiles = [
        format!(
            r#"[mcp_servers.lookup-codex]
command = {}
args = ["--mode=readonly", "@maps/codex"]
enabled_tools = ["lookup"]
env_vars = ["LAB_KEY"]
env = {{LAB_COLOR = "teal"}}
[mcp_servers.unselected]
command = "/usr/bin/python3"
args = [{}]
[mcp_servers.disabled]
command = "/usr/bin/python3"
args = [{}]
enabled = false
"#,
            json!(codex),
            json!(server(lab, "unselected")),
            json!(server(lab, "disabled"))
        ),
        json!({"mcpServers":{"lookup-claude":{
            "command":claude,"args":["--mode=readonly","@maps/claude"],
            "env":{"LAB_COLOR":"bronze"},"disabledTools":["erase"],
            "_audit":{"originalCommand":"/bin/false"}
        }}})
        .to_string(),
        json!({"mcpServers":{"lookup-cursor":{
            "command":cursor,"args":["--mode=readonly","@maps/cursor"],
            "env":{"LAB_COLOR":"ochre"},"enabledTools":["lookup"],"cwd":cwd,
            "x-review":{"history":[{"command":"/bin/false"}]}
        }}})
        .to_string(),
    ];
    for (path, data) in PROFILES.into_iter().zip(&profiles) {
        write(&home.join(path), data);
    }
    profiles
}

fn session_value(lab: &Lab) -> String {
    format!("entry-{}-lookup-codex", nonce(lab))
}

pub(super) fn supply(h: &mut Host, lab: &Lab) {
    let list = saved(h);
    let rows = list["items"].as_array().unwrap();
    assert_eq!(rows.len(), 6);
    for row in rows {
        assert_eq!(row["providers"], json!(PROVIDERS));
        assert_eq!(row["roles"], json!(["orchestrator", "researcher"]));
        assert_eq!(row["enabled"], true, "{row}");
    }
    let codex = item(&list, "lookup-codex");
    assert_eq!(codex["environment"], json!(["LAB_KEY"]));
    assert!(codex["authentication"].is_string(), "{codex}");
    let result = read(
        h,
        json!({"kind":"library_environment","id":codex["id"],
        "revision":codex["revision"],"values":{"LAB_KEY":session_value(lab)}}),
    );
    assert_eq!(result, json!({"supplied":true}));
    assert!(item(&saved(h), "lookup-codex")["authentication"].is_null());
}

pub(super) fn verify(h: &mut Host, lab: &Lab, profiles: [String; 3]) {
    for (path, data) in PROFILES.into_iter().zip(profiles) {
        assert_eq!(
            fs::read_to_string(lab.path.join("home").join(path)).unwrap(),
            data
        );
    }
    let catalog =
        fs::read_to_string(lab.path.join("Workspace/artifacts/settings/tools-v1.json")).unwrap();
    for text in [
        scan(h).to_string(),
        h.read("snapshot").to_string(),
        json!(lab.events()).to_string(),
        catalog,
    ] {
        assert!(!text.contains(&session_value(lab)));
        assert!(!text.contains(&format!("file-only-{}", nonce(lab))));
        assert!(!text.contains("private-input"));
        assert!(!text.contains("/bin/false"));
    }
}

#[test]
#[ignore = "run host_e2e.sh with a disposable library home"]
fn review_separates_service_contexts_and_rejects_unapproved_changes() {
    let lab = library_lab();
    let home = lab.path.join("home");
    let script = server(&lab, "router");
    let url = format!(
        "http://127.0.0.1:8467/route/{}/catalog",
        nonce(&lab).trim_start_matches('.')
    );
    let mut config = format!("[mcp_servers.endpoint]\nurl = {url:?}\n");
    for (name, extra) in [
        ("south", "env = { AREA = 'south' }"),
        ("north", "env = { AREA = 'north' }"),
        ("east", "env_vars = ['REGION']"),
        ("other-dir", &format!("cwd = {}", json!(lab.controls))),
        ("plain", ""),
        ("copy", "_audit = { origin = 'inspected' }"),
        ("coastal", "env = { AREA = 'coast' }"),
        (
            "rechecked",
            "env = { AREA = 'coast' }\nx-review = { history = ['scan'] }",
        ),
        ("other_dir", "env = { AREA = 'west' }"),
    ] {
        config.push_str(&format!(
            "[mcp_servers.{name}]\ncommand = '/usr/bin/python3'\nargs = [{}]\n{extra}\n",
            json!(script)
        ));
    }
    write(&home.join(".codex/config.toml"), &config);
    bundle(&lab);
    let mut h = lab.launch();
    h.read("hello");
    let view = scan(&mut h);
    let rows = view["items"].as_array().unwrap();
    for (first, second) in [("plain", "copy"), ("coastal", "rechecked")] {
        assert_eq!(
            rows.iter()
                .filter(|r| r["name"] == first || r["name"] == second)
                .count(),
            1,
            "{view}"
        );
    }
    let endpoint = item(&view, "endpoint");
    assert!(endpoint["detail"].as_str().unwrap().contains(&url[7..]));
    let guide = item(&view, "guide-codex");
    assert!(
        guide["detail"]
            .as_str()
            .unwrap()
            .contains("scripts/run.sh (executable)")
    );
    assert!(
        guide["detail"]
            .as_str()
            .unwrap()
            .contains("references/sample.sql")
    );
    assert_eq!(saved(&mut h)["items"], json!([]));
    let names = [
        "south",
        "north",
        "east",
        "other-dir",
        "endpoint",
        "guide-codex",
    ];
    let mut selections = names.map(|name| choice(item(&view, name)));
    reject_apply(&mut h, &selections);
    for selection in &mut selections[..3] {
        selection["approve_environment"] = json!(true);
    }
    // Normalized names still collide even when their settings differ.
    let mut collision = choice(item(&view, "other_dir"));
    collision["approve_environment"] = json!(true);
    reject_apply(&mut h, &[selections[3].clone(), collision]);
    assert_eq!(saved(&mut h)["items"], json!([]));
    apply(&mut h, &selections);
    h.quit();

    let mut h = lab.launch();
    h.read("hello");
    let view = saved(&mut h);
    assert_eq!(view["items"].as_array().unwrap().len(), names.len());
    for name in names {
        assert_eq!(item(&view, name)["enabled"], true);
    }
    assert_eq!(item(&view, "east")["environment"], json!(["REGION"]));
    assert!(item(&view, "east")["authentication"].is_string());
    assert!(events(&lab).is_empty() && !lab.controls.join("helper-events").exists());
    assert_eq!(
        fs::read_to_string(home.join(".codex/config.toml")).unwrap(),
        config
    );
    h.quit();
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn explicit_skill_delivers_files_without_eagerly_running_or_inlining_helpers() {
    let lab = library_lab();
    bundle(&lab);
    let home = lab.path.join("home");
    let invalid = home.join(".codex/skills/private-guide/SKILL.md");
    let sensitive = format!("not-a-placeholder-{}", nonce(&lab));
    write(
        &invalid,
        &format!("---\nname: private-guide\ndescription: Restricted\n---\nAPI_TOKEN={sensitive}\n"),
    );
    let mut h = lab.connected();
    let review = scan(&mut h);
    assert!(item(&review, "private-guide")["blocked"].is_string());
    assert!(!review.to_string().contains(&sensitive));
    apply(&mut h, &[choice(item(&review, "guide-codex"))]);
    let catalog = read(&mut h, json!({"kind":"skills"}));
    let token = &catalog["skills"]
        .as_array()
        .unwrap()
        .iter()
        .find(|r| r["source"] == "library" && r["name"] == "guide-codex")
        .unwrap()["invocation"];
    assert!(token.is_string());
    h.main(json!({"op":"send","text":"wait","mode":"queue","attachments":[token]}));
    h.until(|_| lab.events().iter().any(|e| e["event"] == "attachment"));
    let events = lab.events();
    let attachment = events.iter().find(|e| e["event"] == "attachment").unwrap()["data"]
        .as_str()
        .unwrap();
    assert!(attachment.contains("scripts/read.py"));
    assert!(!attachment.contains("from pathlib") && !attachment.contains("private-input"));
    assert!(!attachment.contains("SELECT ") && !attachment.contains(&sensitive));
    let (_, paths) = attachment.split_once("Skill directory (JSON)\n").unwrap();
    let dir: PathBuf = serde_json::from_str(paths.lines().next().unwrap()).unwrap();
    assert_ne!(dir, home.join(".codex/skills/guide-codex"));
    assert!(dir.join("scripts/run.sh").is_file());
    assert_eq!(
        fs::read_to_string(dir.join("references/sample.sql")).unwrap(),
        format!("SELECT 'codex-{}';\n", nonce(&lab))
    );
    lab.mark("finish-wait");
    h.idle();
    assert!(!lab.controls.join("helper-events").exists());
    h.quit();
    lab.no_children();
    assert!(!dir.exists());
}

#[test]
#[ignore = "run host_e2e.sh with a disposable library home"]
fn plugin_discovery_rechecks_manifest_and_removal_keeps_provider_sources() {
    let lab = library_lab();
    let dir = lab
        .path
        .join("home/.claude/plugins/cache/company/maps/1.2.0");
    let manifest = dir.join(".claude-plugin/plugin.json");
    let config = dir.join(".mcp.json");
    let env_file = lab.controls.join("maps.env");
    let credential = format!("synthetic-{}", nonce(&lab));
    write(&env_file, &format!("SERVICE_TOKEN={credential}\n"));
    let metadata = json!({"name":"maps","version":"1.2.0","marketplace":"company"});
    let tools = json!({"mcpServers":{"office-maps":{
        "envFile":env_file,"command":"/usr/bin/python3","args":["${CLAUDE_PLUGIN_ROOT}/lookup.py"],
        "cwd":"${CLAUDE_PLUGIN_ROOT}"
    }}});
    write(&manifest, &metadata.to_string());
    write(&config, &tools.to_string());
    write(
        &dir.join("lookup.py"),
        include_str!("../../../fixtures/library_server.py"),
    );
    skill(&dir, "office-guide", "from maps plugin");
    let mut h = lab.launch();
    h.read("hello");
    let review = scan(&mut h);
    let selection = |view: &Value| {
        let mut result = ["office-maps", "office-guide"].map(|name| {
            let row = item(view, name);
            assert_eq!(row["plugin"], "maps", "{row}");
            assert_eq!(row["source"], "claude");
            choice(row)
        });
        let server = item(view, "office-maps");
        assert_eq!(server["env_file"], json!(env_file));
        assert_eq!(server["env_file_external"], true);
        result[0]["approve_environment"] = json!(true);
        result
    };
    let mut selections = selection(&review);
    reject_apply(&mut h, &selections);
    selections[0]["approve_env_file"] = json!(env_file);
    let mut restricted = metadata.clone();
    restricted["permissions"] = json!(["network"]);
    write(&manifest, &restricted.to_string());
    reject_apply(&mut h, &selections);
    assert_eq!(saved(&mut h)["items"], json!([]));
    let held = scan(&mut h);
    for name in ["office-maps", "office-guide"] {
        assert!(item(&held, name)["blocked"].is_string());
    }
    write(&manifest, &metadata.to_string());
    let review = scan(&mut h);
    let mut selections = selection(&review);
    selections[0]["approve_env_file"] = json!(env_file);
    apply(&mut h, &selections);
    assert!(!saved(&mut h).to_string().contains(&credential));
    let catalog = lab.path.join("Workspace/artifacts/settings/tools-v1.json");
    assert!(!fs::read_to_string(catalog).unwrap().contains(&credential));
    for name in ["office-maps", "office-guide"] {
        let list = saved(&mut h);
        let row = item(&list, name);
        assert_eq!(row["enabled"], true);
        h.main(json!({"op":"settings","action":{"kind":"library_remove",
            "id":row["id"],"revision":row["revision"]}}));
    }
    assert_eq!(saved(&mut h)["items"], json!([]));
    assert_eq!(fs::read_to_string(&manifest).unwrap(), metadata.to_string());
    assert_eq!(fs::read_to_string(&config).unwrap(), tools.to_string());
    assert_eq!(
        fs::read_to_string(dir.join("skills/office-guide/references/guide.md")).unwrap(),
        "from maps plugin"
    );
    assert!(lab.events().is_empty() && events(&lab).is_empty());
    h.quit();
    lab.no_children();
}
