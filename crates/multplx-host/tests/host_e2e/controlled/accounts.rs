//! Real host and scoped provider processes, with only synthetic provider I/O.
use super::*;

fn provider<'a>(snapshot: &'a Value, name: &str) -> &'a Value {
    snapshot["providers"]
        .as_array()
        .unwrap()
        .iter()
        .find(|p| p["id"] == name)
        .unwrap()
}

fn adopt(lab: &Lab, name: &str) -> Host {
    let var = match name {
        "claude" => "MULTPLX_TEST_CLAUDE_PEER",
        "cursor" => "MULTPLX_TEST_CURSOR_PEER",
        _ => unreachable!(),
    };
    let path = std::env::var(var).expect("run host_e2e.sh");
    let mut h = lab.launch();
    h.read("hello");
    h.main(json!({"op":"adopt_provider","provider":name,"path":path}));
    let s = h.read("snapshot");
    let installed = provider(&s, name);
    assert_eq!(installed["state"], "installed", "{installed}");
    assert_eq!(installed["supports_private_login"], true);
    assert!(installed["account"].is_null());
    assert!(lab.events().is_empty());
    h
}

fn connect(h: &mut Host, lab: &Lab, name: &str, source: &str) -> Value {
    h.main(json!({"op":"connect","provider":name,"auth_source":source}));
    let s = h.until(|s| {
        let info = provider(s, name);
        assert_ne!(info["state"], "failed", "{info} {:?}", lab.events());
        info["state"] == "connected"
    });
    let info = provider(&s, name);
    assert_eq!(info["auth_source"], source);
    assert!(info["account"].is_string());
    assert_eq!(info["models"].as_array().unwrap().len(), 1);
    s
}

fn login(name: &str) {
    let lab = Lab::new();
    lab.mark("signed-out");
    let mut host = adopt(&lab, name);
    let s = connect(&mut host, &lab, name, "private");
    let trace = lab.events();
    let statuses: Vec<_> = trace
        .iter()
        .filter_map(|e| e["event"].as_str())
        .filter(|event| matches!(*event, "status" | "login"))
        .collect();
    assert_eq!(statuses, ["status", "login", "status"]);
    assert!(lab.inputs().is_empty());
    host.quit();
    lab.no_children();
    let mut host = lab.launch();
    let latest = host.read("hello");
    assert_eq!(
        provider(&latest, name)["account"],
        provider(&s, name)["account"]
    );
    assert!(lab.inputs().is_empty());
    host.quit();
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn claude_private_login() {
    login("claude");
}

#[test]
#[ignore = "run host_e2e.sh to pin the synthetic account peers"]
fn cursor_private_login() {
    login("cursor");
}
