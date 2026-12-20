//! Exercise the host's startup owner over its real pipe. A disposable Python
//! server holds a shared file lock until it exits, even if it loses a reply.
use super::*;

const NAME: &str = "lookup-codex";
const START: &str = "lookup-codex start";

fn fixture(lab: &Lab) -> PathBuf {
    let path = server(lab, NAME);
    write(&path.with_extension("lock"), "");
    path
}

fn live(lab: &Lab) -> bool {
    let file = File::open(lab.controls.join(format!("{NAME}.lock"))).unwrap();
    match file.try_lock() {
        Ok(()) => false,
        Err(fs::TryLockError::WouldBlock) => true,
        Err(error) => panic!("checking MCP process lock: {error}"),
    }
}

fn stopped(lab: &Lab) {
    let deadline = Instant::now() + LIMIT;
    while live(lab) {
        assert!(Instant::now() < deadline, "MCP child still owns its lock");
        thread::sleep(STEP);
    }
}

fn status(h: &mut Host, expected: &str) -> Value {
    let deadline = Instant::now() + LIMIT;
    loop {
        let view = saved(h);
        let row = item(&view, NAME);
        if row["startup_status"]
            .as_str()
            .is_some_and(|s| s.contains(expected))
        {
            return row.clone();
        }
        assert!(Instant::now() < deadline, "expected {expected}: {row}");
        thread::sleep(STEP);
    }
}

fn running(h: &mut Host, lab: &Lab) -> Value {
    let row = status(h, "Running");
    assert_eq!(row["autostart"], true);
    assert_eq!(row["enabled"], true);
    assert!(live(lab));
    row
}

fn opt_in(row: &Value) -> Value {
    let mut selection = choice(row);
    selection["autostart"] = json!(true);
    selection
}

#[test]
#[ignore = "run host_e2e.sh with the controlled library home"]
fn imported_startup_requires_consent_and_rechecks_the_entry_script() {
    let lab = Lab::new();
    let script = fixture(&lab);
    let config = lab.path.join("home/.codex/config.toml");
    let source = format!(
        "[mcp_servers.{NAME}]\ncommand = \"/usr/bin/python3\"\nargs = [{}]\n",
        json!(script)
    );
    write(&config, &source);
    let mut h = lab.launch();
    h.read("hello");
    let view = scan(&mut h);
    assert!(events(&lab).is_empty());
    apply(&mut h, &[choice(item(&view, NAME))]);
    h.quit();

    let mut h = lab.launch();
    h.read("hello");
    let view = saved(&mut h);
    let row = item(&view, NAME);
    assert_eq!(row["autostart"], false);
    assert!(events(&lab).is_empty());
    apply(&mut h, &[opt_in(row)]);
    running(&mut h, &lab);
    h.read("hello");
    running(&mut h, &lab);
    h.quit();
    stopped(&lab);
    assert_eq!(events(&lab), [START]);

    let mut h = lab.launch();
    h.read("hello");
    let row = running(&mut h, &lab);
    assert_eq!(events(&lab), [START; 2]);
    // Keep the import enabled, withdrawing only permission to start at launch.
    apply(&mut h, &[choice(&row)]);
    stopped(&lab);
    let view = saved(&mut h);
    let row = item(&view, NAME);
    assert_eq!(row["enabled"], true);
    assert_eq!(row["autostart"], false);
    apply(&mut h, &[opt_in(row)]);
    let current = running(&mut h, &lab);
    // No edit to the profile. An entry script replaced at the same path
    // must invalidate both a live process and the next owner's startup.
    fs::OpenOptions::new()
        .append(true)
        .open(script)
        .unwrap()
        .write_all(b"\n# updated\n")
        .unwrap();
    stopped(&lab);
    h.quit();
    let mut h = lab.launch();
    h.read("hello");
    let view = scan(&mut h);
    let changed = item(&view, NAME);
    assert_eq!(changed["changed"], true);
    assert_eq!(changed["enabled"], false);
    reject_apply(&mut h, &[opt_in(&current)]);
    apply(&mut h, &[opt_in(changed)]);
    let mut disable = choice(&running(&mut h, &lab));
    disable["enabled"] = json!(false);
    apply(&mut h, &[disable]);
    stopped(&lab);
    h.quit();
    let mut h = lab.launch();
    h.read("hello");
    let view = saved(&mut h);
    assert_eq!(item(&view, NAME)["enabled"], false);
    h.quit();
    assert_eq!(events(&lab), [START; 4]);
    assert_eq!(fs::read_to_string(config).unwrap(), source);
}

fn add_local(h: &mut Host, lab: &Lab, variables: &[&str]) {
    let definition = json!({"name":NAME,"command":"/usr/bin/python3",
        "args":[fixture(lab)],"env_vars":variables});
    let view = read(
        h,
        json!({"kind":"library_preview_local","server":definition}),
    );
    let row = item(&view, NAME);
    assert_eq!(row["source"], "multplx");
    assert_eq!(row["local_stdio"], true);
    assert_eq!(row["environment"], json!(variables));
    assert!(events(lab).is_empty());
    let mut selection = opt_in(row);
    selection["approve_environment"] = json!(!variables.is_empty());
    h.main(json!({"op":"settings","action":{"kind":"library_add_local",
        "server":definition,"choice":selection}}));
}

#[test]
#[ignore = "run host_e2e.sh with pinned peers"]
fn manual_server_reuses_warm_session_and_never_replays_a_lost_call() {
    let lab = Lab::new();
    let token = format!("codex-{}", nonce(&lab));
    skill(&lab.path.join("home/.codex"), "guide-codex", &token);
    let mut h = lab.adopt();
    let view = scan(&mut h);
    apply(&mut h, &[choice(item(&view, "guide-codex"))]);
    add_local(&mut h, &lab, &[]);
    running(&mut h, &lab);
    let state = accounts::verified(&mut h, &lab, "codex");
    let mut select = accounts::select(&state, "codex");
    select["permission"] = json!("full_access");
    h.accept(select);
    assert_eq!(events(&lab), [START]);
    lab.mark(&format!("{NAME}.crash"));
    h.queue("library changed");
    let question = pending(&mut h, "main", NAME);
    let list = "lookup-codex list";
    assert_eq!(events(&lab), [START, list]);
    decide(&mut h, &question, true);
    answer(&mut h, "main", "Lookup unavailable");
    stopped(&lab);
    let lost = format!("{NAME} call changed-{token}");
    assert_eq!(events(&lab), [START, list, list, &lost]);
    // Recovery is a new request with a distinct key and a new decision.
    h.queue("library recover");
    let question = pending(&mut h, "main", NAME);
    assert_eq!(events(&lab), [START, list, list, &lost, START, list]);
    decide(&mut h, &question, true);
    answer(
        &mut h,
        "main",
        &format!("{token}={}-{NAME}/recover-{token}", nonce(&lab)),
    );
    let row = running(&mut h, &lab);
    h.main(json!({"op":"settings","action":{"kind":"library_remove",
        "id":row["id"],"revision":row["revision"]}}));
    stopped(&lab);
    h.quit();
    lab.no_children();
    let recovered = format!("{NAME} call recover-{token}");
    assert_eq!(
        events(&lab),
        [START, list, list, &lost, START, list, list, &recovered]
    );
}

#[test]
#[ignore = "run host_e2e.sh with the controlled library home"]
fn session_input_is_required_on_each_launch_and_forget_stops_the_child() {
    let lab = Lab::new();
    lab.mark(&format!("{NAME}.requires"));
    let mut h = lab.launch();
    h.read("hello");
    add_local(&mut h, &lab, &["LAB_SERVICE_TOKEN"]);
    let secret = format!("fixture-{}-{NAME}", nonce(&lab));
    for starts in 0..2 {
        let row = status(&mut h, "LAB_SERVICE_TOKEN");
        assert!(row["authentication"].is_string());
        assert_eq!(events(&lab), vec![START; starts]);
        let supplied = read(
            &mut h,
            json!({"kind":"library_environment","id":row["id"],
            "revision":row["revision"],"values":{"LAB_SERVICE_TOKEN":secret}}),
        );
        assert_eq!(supplied, json!({"supplied":true}));
        let active = running(&mut h, &lab);
        assert!(active["authentication"].is_null());
        assert!(!active.to_string().contains(&secret));
        assert!(!h.read("snapshot").to_string().contains(&secret));
        if starts == 0 {
            h.quit();
            stopped(&lab);
            h = lab.launch();
            h.read("hello");
        }
    }
    let row = running(&mut h, &lab);
    let forgotten = read(
        &mut h,
        json!({"kind":"library_forget_environment",
        "id":row["id"],"revision":row["revision"]}),
    );
    assert_eq!(forgotten, json!({"supplied":false}));
    stopped(&lab);
    status(&mut h, "LAB_SERVICE_TOKEN");
    h.quit();
    assert_eq!(events(&lab), [START; 2]);
    let catalog = lab.path.join("Workspace/artifacts/settings/tools-v1.json");
    assert!(!fs::read_to_string(catalog).unwrap().contains(&secret));
}
