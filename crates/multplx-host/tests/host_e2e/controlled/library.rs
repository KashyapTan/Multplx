//! Host RPC -> adopted provider -> Multplx tools -> real local stdio MCP.
//! Only the provider is simulated. Each lab has its own profiles, account,
//! server log, bundled references and answer values.
use super::*;
use extensions::read;
use std::os::unix::fs::OpenOptionsExt;
use std::path::Path;

#[path = "library/assignment.rs"]
mod assignment;

#[path = "library/compatibility.rs"]
mod compatibility;

#[path = "library/conversation.rs"]
mod conversation;

#[path = "library/startup.rs"]
mod startup;

#[path = "../../fixtures/png.rs"]
mod fixture;

#[path = "../../fixtures/reviewed_paths.rs"]
mod reviewed_paths;

// Both paths and the directory name used as a lookup key reach credential
// checks. Keep the lab unique without introducing random credential markers.
fn library_lab() -> Lab {
    Lab::with_temp(reviewed_paths::tempdir())
}

const PROVIDERS: [&str; 3] = ["codex", "claude", "cursor"];
const VISIBLE: &str =
    "Inventory [guide-claude,guide-codex,guide-cursor] [lookup-claude,lookup-codex,lookup-cursor]";

fn write(path: &Path, data: &str) {
    fs::DirBuilder::new()
        .recursive(true)
        .mode(0o700)
        .create(path.parent().unwrap())
        .unwrap();
    fs::OpenOptions::new()
        .create(true)
        .truncate(true)
        .write(true)
        .mode(0o600)
        .open(path)
        .unwrap()
        .write_all(data.as_bytes())
        .unwrap();
}

fn skill(root: &Path, name: &str, token: &str) {
    let dir = root.join("skills").join(name);
    write(
        &dir.join("SKILL.md"),
        &format!(
            "---\nname: {name}\ndescription: Look up a {name} entry\n---\nRead references/guide.md for the key.\n"
        ),
    );
    write(&dir.join("references/guide.md"), token);
}

fn nonce(lab: &Lab) -> &str {
    lab.path.file_name().unwrap().to_str().unwrap()
}

fn server(lab: &Lab, name: &str) -> PathBuf {
    let path = lab.controls.join(format!("{name}.py"));
    write(&path, include_str!("../../fixtures/library_server.py"));
    write(
        &path.with_extension("value"),
        &format!("{}-{name}", nonce(lab)),
    );
    path
}

fn seed(lab: &Lab) {
    let home = lab.path.join("home");
    for source in PROVIDERS {
        skill(
            &home.join(format!(".{source}")),
            &format!("guide-{source}"),
            &format!("{source}-{}", nonce(lab)),
        );
        let name = format!("lookup-{source}");
        let path = server(lab, &name);
        if source == "codex" {
            let entry = |name: &str, path: &Path| {
                format!(
                    "[mcp_servers.{name}]\ncommand = \"/usr/bin/python3\"\nargs = [{}]\n",
                    json!(path)
                )
            };
            let mut config = entry(&name, &path);
            config += &entry("unselected", &server(lab, "unselected"));
            config += &entry("disabled", &server(lab, "disabled"));
            config += "enabled = false\n";
            write(&home.join(".codex/config.toml"), &config);
        } else {
            let file = if source == "claude" {
                ".claude.json"
            } else {
                ".cursor/mcp.json"
            };
            write(
                &home.join(file),
                &json!({"mcpServers":{(name):{
                    "command":"/usr/bin/python3","args":[path]
                }}})
                .to_string(),
            );
        }
    }
    skill(&home.join(".agents"), "unselected-guide", "not selected");
}

fn events(lab: &Lab) -> Vec<String> {
    let path = lab.controls.join("server-events");
    if !path.exists() {
        return vec![];
    }
    fs::read_to_string(path)
        .unwrap()
        .lines()
        .map(str::to_owned)
        .collect()
}

fn item<'a>(view: &'a Value, name: &str) -> &'a Value {
    view["items"]
        .as_array()
        .unwrap()
        .iter()
        .find(|i| i["name"] == name)
        .unwrap_or_else(|| panic!("missing {name}: {view}"))
}

fn choice(row: &Value) -> Value {
    assert!(row["blocked"].is_null(), "{row}");
    json!({"id":row["id"],"revision":row["revision"],"providers":PROVIDERS,
        "roles":["orchestrator","researcher"],"enabled":true})
}

fn apply(h: &mut Host, choices: &[Value]) {
    h.main(json!({"op":"settings","action":{"kind":"library_apply","choices":choices}}));
}

fn scan(h: &mut Host) -> Value {
    read(h, json!({"kind":"library_scan"}))
}

fn saved(h: &mut Host) -> Value {
    read(h, json!({"kind":"library_list"}))
}

fn import(h: &mut Host) {
    let view = scan(h);
    let mut choices = vec![];
    for source in PROVIDERS {
        for (kind, prefix) in [("skill", "guide"), ("mcp", "lookup")] {
            let row = item(&view, &format!("{prefix}-{source}"));
            assert_eq!(row["source"], source);
            assert_eq!(row["kind"], kind);
            assert_eq!(row["imported"], false);
            let mut selected = choice(row);
            if row["source_values"] == true {
                selected["approve_environment"] = json!(true);
            }
            choices.push(selected);
        }
    }
    apply(h, &choices);
    let saved = saved(h);
    let rows = saved["items"].as_array().unwrap();
    assert_eq!(rows.len(), 6);
    assert!(
        rows.iter()
            .all(|r| r["enabled"] == true && r["imported"] == true),
        "{saved}"
    );
}

fn session(lab: &Lab, destination: &str, configured: bool) -> Host {
    let mut h = if destination == "codex" {
        lab.adopt()
    } else {
        accounts::adopt(lab, destination)
    };
    import(&mut h);
    assert!(lab.events().is_empty() && events(lab).is_empty());
    let profile = lab.path.join(format!(
        "Workspace/artifacts/providers/{destination}/cli-profile"
    ));
    let (source, target) = match destination {
        "claude" => (".claude.json", ".claude.json"),
        "cursor" => (".cursor/mcp.json", ".cursor/mcp.json"),
        "codex" => (".codex/config.toml", "config.toml"),
        _ => unreachable!(),
    };
    if configured {
        let source = fs::read_to_string(lab.path.join("home").join(source)).unwrap();
        write(&profile.join(target), &source);
    }
    let state = accounts::verified(&mut h, lab, destination);
    let mut select = accounts::select(&state, destination);
    select["permission"] = json!("full_access");
    h.accept(select);
    assert!(lab.inputs().is_empty() && events(lab).is_empty());
    h
}

fn pending(h: &mut Host, task: &str, name: &str) -> Value {
    let waiting = h.until(|s| {
        if let Some(row) = find(s, task) {
            assert!(row["paused"] != true && row["state"] != "failed", "{row}");
        }
        s["questions"]
            .as_array()
            .unwrap()
            .iter()
            .any(|q| q["status"] == "pending")
    });
    let question = waiting["questions"]
        .as_array()
        .unwrap()
        .iter()
        .find(|q| q["status"] == "pending")
        .unwrap();
    assert_eq!(question["target"], agent(&waiting, task)["target"]);
    assert_eq!(question["kind"], "permission");
    let prompt = question["text"].as_str().unwrap();
    assert!(
        prompt.contains(name)
            && prompt.contains("Run ")
            && prompt.contains("\"lookup\"")
            && prompt.contains("\"key\""),
        "{question}"
    );
    if task != "main" {
        h.reject(json!({"op":"decide","target":main_target(&waiting),
            "question_id":question["id"],"allow":true}));
    }
    assert!(question["id"].as_str().unwrap().starts_with("mx-library-"));
    question.clone()
}

fn decide(h: &mut Host, question: &Value, allow: bool) {
    let mut decision = json!({"op":"decide","question_id":question["id"],"target":question["target"],"allow":allow});
    decision["target"]["turn_id"] = json!("wrong");
    h.reject(decision.clone());
    decision["target"] = question["target"].clone();
    h.accept(decision.clone());
    h.reject(decision);
}

fn answered(s: &Value, task: &str, expected: &str) -> bool {
    let row = agent(s, task);
    assert!(row["paused"] != true && row["state"] != "failed", "{row}");
    row["state"] == "idle"
        && row["queue"] == json!([])
        && row["messages"]
            .as_array()
            .unwrap()
            .iter()
            .rfind(|m| m["role"] == "assistant")
            .is_some_and(|m| m["text"].as_str().is_some_and(|s| s.ends_with(expected)))
}

fn answer(h: &mut Host, task: &str, expected: &str) -> Value {
    let done = h.until(|s| answered(s, task, expected));
    agent(&done, task).clone()
}

fn send(h: &mut Host, task: &str, text: &str) {
    let s = h.read("snapshot");
    h.accept(json!({"op":"send","target":agent(&s,task)["target"],"mode":"queue","text":text}));
}

// A reply may be visible while the provider is still finishing an optional
// read. Quitting with a live turn would pause its queue on the next launch.
fn wait_for_restart(h: &mut Host, tasks: &[&str]) {
    h.until(|s| {
        tasks.iter().all(|task| {
            let row = agent(s, task);
            row["state"] == "idle"
                && row["queue"] == json!([])
                && row["target"]["turn_id"].is_null()
        })
    });
}

fn matrix(destination: &str, configured: bool) {
    let lab = library_lab();
    let profiles = compatibility::seed(&lab);
    let mut h = session(&lab, destination, configured);
    compatibility::supply(&mut h, &lab);
    assert!(!lab.controls.join("helper-events").exists());
    // The parent delegates before replying. Hold only the delegated helper
    // until we have observed the first exact log, regardless of launch speed.
    let gate = fs::File::create_new(lab.controls.join("delegated-gate")).unwrap();
    gate.lock().unwrap();
    let mut helpers = String::new();
    let mut log = vec![];
    let mut sessions = std::collections::BTreeMap::new();
    for (task, stage) in [
        ("main", "start"),
        ("reader", "delegated"),
        ("main", "resume"),
        ("reader", "follow"),
    ] {
        if stage == "resume" {
            wait_for_restart(&mut h, &["main", "reader"]);
            h.quit();
            lab.no_children();
            h = lab.launch();
            h.read("hello");
            compatibility::supply(&mut h, &lab);
            assert_eq!(events(&lab), log);
        }
        if stage != "delegated" {
            send(&mut h, task, &format!("library {stage}"));
        }
        let mut expected = VISIBLE.to_owned();
        for source in PROVIDERS {
            let name = format!("lookup-{source}");
            let token = format!("{source}-{}", nonce(&lab));
            let key = format!("{stage}-{token}");
            log.extend([format!("{name} start"), format!("{name} list")]);
            expected.push_str(&format!(" {token}={}-{name}/{key}", nonce(&lab)));
            log.extend([
                format!("{name} start"),
                format!("{name} list"),
                format!("{name} call {key}"),
            ]);
        }
        let row = answer(&mut h, task, &expected);
        helpers.push_str(&format!("{stage}\n"));
        assert_eq!(
            fs::read_to_string(lab.controls.join("helper-events")).unwrap(),
            helpers
        );
        if stage == "start" {
            gate.unlock().unwrap();
        }
        assert!(
            !h.read("snapshot")["questions"]
                .as_array()
                .unwrap()
                .iter()
                .any(|q| q["id"]
                    .as_str()
                    .is_some_and(|id| id.starts_with("mx-library-")))
        );
        assert_eq!(row["provider"], destination);
        assert_eq!(
            row["role"],
            if task == "main" {
                "orchestrator"
            } else {
                "researcher"
            }
        );
        let session = &row["target"]["session_id"];
        assert!(session.is_string());
        if let Some(prior) = sessions.insert(task, session.clone()) {
            assert_eq!(&prior, session);
        }
    }
    assert_ne!(sessions["main"], sessions["reader"]);
    let library = saved(&mut h);
    let inventory = read(&mut h, json!({"kind":"mcp"}));
    for source in PROVIDERS {
        let entry = item(&library, &format!("lookup-{source}"));
        let matches = inventory["servers"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|r| r["library_id"] == entry["id"] && r["revision"] == entry["revision"])
            .collect::<Vec<_>>();
        assert_eq!(matches.len(), 1, "{entry}");
        assert!(
            matches[0]["last_used_at"].as_u64().is_some_and(|t| t > 0),
            "{}",
            matches[0]
        );
        assert!(
            matches[0]["tools"]
                .as_array()
                .unwrap()
                .contains(&json!("lookup"))
        );
    }
    assert!(!inventory.to_string().contains(nonce(&lab)));
    compatibility::verify(&mut h, &lab, profiles);
    if configured {
        let file = match destination {
            "codex" => "config.toml",
            "claude" => ".claude.json",
            "cursor" => ".cursor/mcp.json",
            _ => unreachable!(),
        };
        let path = lab.path.join(format!(
            "Workspace/artifacts/providers/{destination}/cli-profile/{file}"
        ));
        let original = lab.path.join("home").join(if destination == "codex" {
            ".codex/config.toml"
        } else {
            file
        });
        assert_eq!(fs::read(path).unwrap(), fs::read(original).unwrap());
    }
    if destination == "codex" {
        let trace = lab.events();
        assert_eq!(
            trace.iter().any(|e| e["event"] == "cli-servers-native"),
            configured
        );
        assert!(!trace.iter().any(|e| e["event"] == "cli-servers-inactive"));
    }
    assert_eq!(events(&lab), log);
    assert_eq!(
        lab.inputs(),
        [
            "library start",
            "library delegated",
            "library resume",
            "library follow"
        ]
    );
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn codex_clean_cli() {
    matrix("codex", false);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn codex_cli() {
    matrix("codex", true);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn claude_clean_cli() {
    matrix("claude", false);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn claude_cli() {
    matrix("claude", true);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn cursor_clean_cli() {
    matrix("cursor", false);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn cursor_cli() {
    matrix("cursor", true);
}

fn reject_apply(h: &mut Host, choices: &[Value]) {
    let s = h.read("snapshot");
    h.reject(json!({"op":"settings","target":main_target(&s),
        "action":{"kind":"library_apply","choices":choices}}));
}

fn inventory(h: &mut Host, expected: &str) {
    h.queue("library inventory");
    answer(h, "main", expected);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn skip_duplicate_disabled_removal_and_destination_limits_survive_resume() {
    let lab = library_lab();
    seed(&lab);
    let mut h = lab.connected();
    let view = scan(&mut h);
    assert_eq!(saved(&mut h)["items"], json!([]));
    inventory(&mut h, "Inventory [] []");

    let disabled = item(&view, "disabled");
    assert_eq!(disabled["disabled"], true);
    let mut blocked = choice(item(&view, "lookup-codex"));
    blocked["id"] = disabled["id"].clone();
    blocked["revision"] = disabled["revision"].clone();
    reject_apply(&mut h, &[blocked]);
    let server = choice(item(&view, "lookup-codex"));
    reject_apply(&mut h, &[server.clone(), server.clone()]);
    assert_eq!(saved(&mut h)["items"], json!([]));

    let mut other = choice(item(&view, "lookup-claude"));
    other["providers"] = json!(["cursor"]);
    let mut scoped = choice(item(&view, "guide-claude"));
    scoped["roles"] = json!(["researcher"]);
    let skill = choice(item(&view, "guide-cursor"));
    apply(&mut h, &[server, other, scoped, skill]);
    inventory(&mut h, "Inventory [guide-cursor] [lookup-codex]");
    h.main(batch("library inventory"));
    answer(
        &mut h,
        "leaf",
        "Inventory [guide-claude,guide-cursor] [lookup-codex]",
    );

    // Limit one approved skill to a single conversation. Another worker
    // with the same provider and role must not inherit that permission.
    let leaf = agent(&h.read("snapshot"), "leaf")["target"]["conversation_id"].clone();
    let view = saved(&mut h);
    let mut first_only = choice(item(&view, "guide-claude"));
    first_only["roles"] = json!(["researcher"]);
    first_only["conversation_id"] = leaf.clone();
    apply(&mut h, &[first_only]);
    let mut sibling = batch("library inventory");
    sibling["items"][0]["id"] = json!("sibling");
    sibling["items"][0]["name"] = json!("Sibling");
    h.main(sibling);
    answer(&mut h, "sibling", "Inventory [guide-cursor] [lookup-codex]");

    let view = saved(&mut h);
    let mut server = choice(item(&view, "lookup-codex"));
    server["enabled"] = json!(false);
    apply(&mut h, &[server]);
    let row = item(&view, "guide-cursor");
    h.main(json!({"op":"settings","action":{"kind":"library_remove",
        "id":row["id"],"revision":row["revision"]}}));
    h.quit();
    lab.no_children();
    let mut h = lab.launch();
    h.read("hello");
    let view = saved(&mut h);
    assert_eq!(item(&view, "lookup-codex")["enabled"], false);
    assert_eq!(view["items"].as_array().unwrap().len(), 3);
    inventory(&mut h, "Inventory [] []");
    assert_eq!(item(&view, "guide-claude")["conversation_id"], leaf);
    send(&mut h, "leaf", "library inventory");
    answer(&mut h, "leaf", "Inventory [guide-claude] []");
    send(&mut h, "sibling", "library inventory");
    answer(&mut h, "sibling", "Inventory [] []");
    h.quit();
    lab.no_children();
    assert!(events(&lab).is_empty());
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn denied_and_changed_while_pending_never_execute() {
    let lab = library_lab();
    seed(&lab);
    // An explicit provider rule still requires one fresh decision per call.
    let profile = lab.path.join("home/.codex/config.toml");
    let config = fs::read_to_string(&profile).unwrap();
    write(
        &profile,
        &config.replacen(
            "[mcp_servers.lookup-codex]",
            "[mcp_servers.lookup-codex]\ntools.lookup.approval_mode = \"prompt\"",
            1,
        ),
    );
    let mut h = session(&lab, "codex", false);
    let original = saved(&mut h);
    let listed = ["lookup-codex start", "lookup-codex list"];
    h.main(batch("library deny"));
    let question = pending(&mut h, "leaf", "lookup-codex");
    let text = question["text"].as_str().unwrap();
    assert!(text.contains("Full Access") && text.contains("approval rule"));
    assert_eq!(events(&lab), listed);
    decide(&mut h, &question, false);
    answer(&mut h, "leaf", "Lookup declined");
    assert_eq!(events(&lab), listed);
    let after_denial = read(&mut h, json!({"kind":"mcp"}));
    assert!(
        after_denial["servers"]
            .as_array()
            .unwrap()
            .iter()
            .all(|s| s["last_used_at"].is_null())
    );

    h.queue("library changed");
    let question = pending(&mut h, "main", "lookup-codex");
    let path = lab.path.join("home/.codex/config.toml");
    let replacement = server(&lab, "replacement");
    let config = fs::read_to_string(&path).unwrap();
    write(
        &path,
        &config.replace(
            lab.controls.join("lookup-codex.py").to_str().unwrap(),
            replacement.to_str().unwrap(),
        ),
    );
    decide(&mut h, &question, true);
    answer(&mut h, "main", "Lookup unavailable");
    write(
        &lab.path
            .join("home/.cursor/skills/guide-cursor/references/guide.md"),
        "replaced",
    );
    let changed = scan(&mut h);
    let mut renewed = vec![];
    for name in ["guide-cursor", "lookup-codex"] {
        let row = item(&changed, name);
        assert_eq!(row["changed"], true);
        assert_eq!(row["enabled"], false);
        reject_apply(&mut h, &[choice(item(&original, name))]);
        renewed.push(choice(row));
    }
    inventory(
        &mut h,
        "Inventory [guide-claude,guide-codex] [lookup-claude,lookup-cursor]",
    );
    apply(&mut h, &renewed);
    inventory(&mut h, VISIBLE);
    h.quit();
    lab.no_children();
    assert_eq!(events(&lab), listed.repeat(2));
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn managed_image_result_is_referenced_then_shown_without_repeating_the_call() {
    use sha2::{Digest, Sha256};

    let lab = library_lab();
    seed(&lab);
    let image = fixture::png(1024, 640, [45, 75, 0]);
    assert!(image.len() > 1024 * 1024);
    fs::write(lab.controls.join("lookup-codex.image"), &image).unwrap();
    let mut host = lab.connected();
    let view = scan(&mut host);
    apply(&mut host, &[choice(item(&view, "lookup-codex"))]);
    host.queue("library image lookup lookup-codex");
    let main = answer(
        &mut host,
        "main",
        &format!("{}-lookup-codex/sample", nonce(&lab)),
    );
    assert!(!main.to_string().contains("iVBORw0KGgo"));
    let mut rows = main["messages"]
        .as_array()
        .unwrap()
        .iter()
        .filter(|row| row["images"].is_array());
    let tool = rows.next().unwrap();
    let shown = rows.next().unwrap();
    assert!(rows.next().is_none());
    assert_eq!(tool["role"], "system");
    assert_eq!(shown["role"], "assistant");
    assert_eq!(tool["images"], shown["images"]);
    assert_eq!(shown["images"].as_array().unwrap().len(), 1);
    assert_eq!(
        shown["images"][0]["sha256"],
        format!("{:x}", Sha256::digest(&image))
    );
    assert_eq!(shown["images"][0]["size"], image.len());
    host.queue("after managed result");
    answer(&mut host, "main", "after managed result");
    host.quit();
    lab.no_children();
    let calls = events(&lab)
        .into_iter()
        .filter(|e| e.contains(" call "))
        .collect::<Vec<_>>();
    assert_eq!(calls, ["lookup-codex call sample"]);
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn shared_catalog_call_reaches_a_late_page_through_the_provider_bridge() {
    let lab = library_lab();
    seed(&lab);
    lab.mark("lookup-codex.large");
    let mut h = lab.connected();
    let view = scan(&mut h);
    apply(&mut h, &[choice(item(&view, "lookup-codex"))]);
    h.queue("library large");
    answer(
        &mut h,
        "main",
        &format!("{}-lookup-codex/large", nonce(&lab)),
    );
    let events = events(&lab);
    assert_eq!(
        events.iter().filter(|e| e.ends_with(" list")).count(),
        5 * 11
    );
    assert_eq!(events.iter().filter(|e| e.contains(" call ")).count(), 1);
    h.quit();
    lab.no_children();
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn project_skills_are_local_to_the_assigned_project_and_read_only_excludes_stdio() {
    let lab = library_lab();
    seed(&lab);
    let root = project(&lab);
    skill(&root.join(".agents"), "project-guide", "local");
    let mut h = lab.connected();
    h.main(json!({"op":"add_project","path":root}));
    let project = h.read("snapshot")["projects"][0]["id"].clone();
    let view = read(&mut h, json!({"kind":"library_scan","project_id":project}));
    let row = item(&view, "project-guide");
    assert_eq!(row["project_id"], project);
    let local = choice(row);
    reject_apply(&mut h, std::slice::from_ref(&local));
    h.main(
        json!({"op":"settings","action":{"kind":"library_apply","project_id":project,
        "choices":[local,choice(item(&view,"lookup-codex"))]}}),
    );
    h.main(json!({"op":"settings","action":{"kind":"save_permissions","expected":"full_access","permission":"read_only"}}));
    let before = h.read("snapshot");
    sessions::create(&mut h, &before);
    inventory(&mut h, "Inventory [] []");
    h.main(batch("library inventory"));
    answer(&mut h, "leaf", "Inventory [] []");
    h.main(json!({"op":"batch","items":[{"id":"scoped","name":"Scoped",
        "role":"researcher","provider":"codex","model":"fixture","project_id":project,
        "text":"library inventory"}]}));
    answer(&mut h, "scoped", "Inventory [project-guide] []");
    h.quit();
    lab.no_children();
    assert!(events(&lab).is_empty());
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn checkout_denial_revokes_pending_call_and_personal_project_rules_survive_resume() {
    let lab = library_lab();
    seed(&lab);
    let original = project(&lab);
    // This untracked opt-out exists only at the registered root.
    write(
        &original.join(".claude/settings.local.json"),
        r#"{"skillOverrides":{"guide-cursor":"off"}}"#,
    );
    let mut h = session(&lab, "codex", false);
    h.main(json!({"op":"add_project","path":original}));
    let project = h.read("snapshot")["projects"][0]["id"].clone();
    let mut request = batch("library checkout");
    request["items"][0]["project_id"] = project;
    // Pause at the second listing, inside the authorized call. The host
    // must revalidate even without a human approval breaking up the work.
    lab.mark("lookup-claude.pause");
    h.main(request);
    // Prove the same worker can read the skill before revocation. Its
    // worktree and provider must be ready before testing the MCP handshake.
    let allowed = h.until(|s| {
        let worker = agent(s, "leaf");
        assert!(
            worker["paused"] != true && worker["state"] != "failed",
            "{worker}"
        );
        worker["messages"].as_array().unwrap().iter().any(|m| {
            m["role"] == "system"
                && m["status"] == "completed"
                && m["text"] == "Automatic skill read · guide-claude"
        })
    });
    let observed = lab
        .events()
        .into_iter()
        .find(|e| e["event"] == "checkout")
        .unwrap();
    assert_eq!(
        observed["session"],
        agent(&allowed, "leaf")["target"]["session_id"]
    );
    // The server owns this barrier. Let the host advance the listing and
    // call without continuously requesting unrelated workspace snapshots.
    let marker = lab.controls.join("lookup-claude.waiting");
    let start = Instant::now();
    while !marker.exists() {
        assert!(
            start.elapsed() < LIMIT,
            "second tools/list not held: {:?}",
            events(&lab)
        );
        thread::sleep(STEP);
    }
    let listings = ["lookup-claude start", "lookup-claude list"].repeat(2);
    assert_eq!(events(&lab), listings);
    let checkout = PathBuf::from(observed["data"].as_str().unwrap());
    assert!(checkout.starts_with(&lab.path) && checkout.join(".git").is_file());
    assert_ne!(checkout, original);

    // No change to the selected source or the registered project. Narrow
    // access only in the actual worker checkout after the tool listing.
    let local = checkout.join(".claude/settings.local.json");
    let deny =
        json!({"disabledMcpServers":["lookup-claude"],"skillOverrides":{"guide-claude":"off"}});
    write(&local, &deny.to_string());
    fs::remove_file(lab.controls.join("lookup-claude.pause")).unwrap();
    let first = answer(&mut h, "leaf", " revoked");
    let reply = first["messages"]
        .as_array()
        .unwrap()
        .iter()
        .rfind(|m| m["role"] == "assistant")
        .unwrap();
    let handle = reply["text"]
        .as_str()
        .unwrap()
        .split_whitespace()
        .rev()
        .nth(1)
        .unwrap();
    assert_eq!(handle.len(), 64);
    assert_eq!(events(&lab), listings);

    // On resume the same denial comes only from Claude's personal project map.
    let config = lab.path.join("home/.claude.json");
    let mut profile: Value = serde_json::from_slice(&fs::read(&config).unwrap()).unwrap();
    profile["projects"] = json!({(checkout.to_str().unwrap()):deny});
    write(&config, &profile.to_string());
    fs::remove_file(local).unwrap();
    send(&mut h, "leaf", &format!("library replay {handle}"));
    let expected = format!(
        "Inventory [guide-codex] [lookup-codex,lookup-cursor] codex-{}",
        nonce(&lab)
    );
    let resumed = answer(&mut h, "leaf", &expected);
    assert_eq!(
        first["target"]["session_id"],
        resumed["target"]["session_id"]
    );
    // The unbound main chat still has all six original grants.
    inventory(&mut h, VISIBLE);
    h.quit();
    lab.no_children();
    assert_eq!(events(&lab), listings);
}
