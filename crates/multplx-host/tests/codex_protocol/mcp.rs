use super::*;
#[path = "mcp/managed.rs"]
mod managed;
use sha2::{Digest, Sha256};

fn approved() -> Config {
    let mut p = Peer::new(config());
    p.until("thread/start");
    let Event::Account(account) = &p.events[0] else {
        panic!()
    };
    Config {
        account: Some(account.clone()),
        mcp_servers: vec![ApprovedServer {
            name: "example".into(),
            revision: "f".repeat(32),
            entry: json!({"url":"https://example.invalid/mcp"}),
            executable_sha256: None,
        }],
        ..config()
    }
}

fn effective(c: &Config) -> Value {
    let mut response = defaults("config/read", false);
    let v = &mut response["config"];
    v["mcp_oauth_credentials_store"] = json!("file");
    v["features"]["mcp_connection_sharing"] = json!(false);
    v["features"]["mcp_lazy_stdio_startup"] = json!(false);
    for s in &c.mcp_servers {
        let mut entry = s.entry.clone();
        entry["enabled"] = json!(true);
        entry["environment_id"] = json!("local");
        entry["tool_timeout_sec"] = Value::Null;
        v["mcp_servers"][&s.name] = entry;
    }
    response
}

fn status() -> Value {
    json!({"data":[{
        "name":"example","runtimeStatus":"connected","pluginId":null,"environmentId":null,
        "httpOrigin":"https://example.invalid","authStatus":"unsupported","toolsError":null,
        "tools":{"sample":{"name":"sample","description":"this value is never published"}}
    }],"nextCursor":null})
}

fn checked(c: Config) -> Peer {
    let v = effective(&c);
    let mut p = Peer::new(c);
    p.until("config/read");
    p.result(v).unwrap();
    p
}

fn blocked(p: &Peer, status: &str) {
    let [.., Event::McpStatus(rows), Event::Blocked(Error::Policy)] = p.events.as_slice() else {
        panic!()
    };
    assert_eq!(rows[0].status, status);
    assert!(rows[0].tools.is_empty());
    assert!(p.sent.iter().all(|v| v["method"] != "turn/start"));
    assert!(p.events.iter().all(|e| !matches!(e, Event::Ready { .. })));
}

#[test]
fn probes_and_account_management_have_no_mcp_authority() {
    for (logout, usage_only) in [(false, false), (true, false), (false, true)] {
        let mut c = Config {
            probe: true,
            logout,
            usage_only,
            ..approved()
        };
        assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
        c.mcp_servers.clear();
        let mut p = Peer::new(c);
        assert!(!p.adapter.args().iter().any(|a| a.contains("mcp_servers")));
        p.until("config/read");
        assert_eq!(p.result(effective(&approved())), Err(Error::Policy));
        assert!(
            p.sent
                .iter()
                .all(|v| !v["method"].as_str().unwrap().contains("mcpServer"))
        );
    }
    let mut c = approved();
    c.account = None;
    assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
}

#[test]
fn rejects_missing_approval_details_and_extra_authority() {
    for entry in [
        json!({"url":"https://user:password@example.invalid/"}),
        json!({"url":"https://example.invalid","env":{}}),
        json!({"command":"/bin/echo","args":[]}),
        json!({"command":"relative","args":[]}),
    ] {
        let mut c = approved();
        c.mcp_servers[0].entry = entry;
        assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
    }
    let mut c = approved();
    c.mcp_servers.push(c.mcp_servers[0].clone());
    assert!(matches!(codex::new(&c), Err(Error::InvalidConfig)));
}

#[test]
fn effective_config_cannot_add_or_modify_registrations() {
    for (field, value) in [
        ("env", json!({"NEW":"injected"})),
        ("url", json!("https://other.invalid")),
        ("environment_id", json!("remote")),
        ("enabled", json!(false)),
    ] {
        let c = approved();
        let mut v = effective(&c);
        v["config"]["mcp_servers"]["example"][field] = value;
        let mut p = Peer::new(c);
        p.until("config/read");
        p.result(v).unwrap();
        blocked(&p, "changed");
        assert_eq!(p.method(), "config/read");
    }
    let mut p = Peer::new(approved());
    let mut v = effective(&approved());
    v["config"]["mcp_servers"]["other"] = json!({"command":"external"});
    p.until("config/read");
    p.result(v).unwrap();
    blocked(&p, "changed");
}

#[test]
fn binary_drift_stops_both_new_and_existing_threads_before_startup() {
    let dir = tempfile::tempdir().unwrap();
    let bin = dir.path().canonicalize().unwrap().join("fake");
    for resume in [None, Some("thread".into())] {
        let mut c = Config {
            resume,
            ..approved()
        };
        let s = &mut c.mcp_servers[0];
        use std::os::unix::fs::PermissionsExt;
        std::fs::write(&bin, b"first").unwrap();
        std::fs::set_permissions(&bin, std::fs::Permissions::from_mode(0o700)).unwrap();
        s.entry = json!({"command":bin,"args":["a\"b","c\\d"]});
        s.executable_sha256 = Some(format!("{:x}", Sha256::digest(b"first")));
        let mut p = checked(c);
        assert!(
            p.adapter
                .args()
                .iter()
                .any(|a| a.starts_with("mcp_servers="))
        );
        let before = "account/rateLimits/read";
        p.until(before);
        std::fs::write(&bin, b"second").unwrap();
        p.result(defaults(before, false)).unwrap();
        if p.method() == "thread/loaded/list" {
            p.until("thread/queue/list");
            p.result(empty()).unwrap();
        }
        assert_eq!(p.method(), "skills/list");
        p.result(defaults("skills/list", false)).unwrap();
        blocked(&p, "changed");
        assert!(
            p.sent
                .iter()
                .all(|v| v["method"] != "thread/start" && v["method"] != "thread/resume")
        );
    }
}

#[test]
fn per_thread_per_server_inventory_precedes_ready() {
    let mut c = approved();
    let mut second = c.mcp_servers[0].clone();
    second.name = "second".into();
    second.revision = "e".repeat(32);
    c.mcp_servers.push(second);
    let mut p = checked(c);
    p.until("mcpServerStatus/list");
    let parallel = p.sent[p.sent.len() - 2..].to_vec();
    for (name, request) in ["example", "second"].into_iter().zip(parallel) {
        assert_eq!(request["method"], "mcpServerStatus/list");
        assert_eq!(
            request["params"],
            json!({"threadId":"thread","serverName":name,"detail":"toolsAndAuthOnly"})
        );
        assert!(p.events.iter().all(|e| !matches!(e, Event::Ready { .. })));
        let mut result = status();
        result["data"][0]["name"] = json!(name);
        p.apply(Input::Frame(json!({"id":request["id"],"result":result})))
            .unwrap();
    }
    let [.., Event::McpStatus(rows), Event::Ready { .. }] = p.events.as_slice() else {
        panic!()
    };
    assert_eq!(rows.len(), 2);
    assert_eq!(rows[0].tools, ["sample"]);
    assert_eq!(rows[1].revision, "e".repeat(32));
    assert!(rows.iter().all(|r| r.status == "active"));
}

#[test]
fn changed_transport_blocks_submission_and_unavailable_inventory_never_authorizes_tools() {
    for (field, value, reason) in [
        ("runtimeStatus", json!("failed"), "unavailable"),
        ("toolsError", json!("private error"), "unavailable"),
        ("authStatus", json!("notLoggedIn"), "auth_required"),
        (
            "tools",
            json!({"sk-secret":{"name":"sk-secret"}}),
            "incomplete",
        ),
        ("name", json!("different"), "changed"),
        ("pluginId", json!("other"), "changed"),
        ("environmentId", json!("remote"), "changed"),
        ("httpOrigin", json!("https://other.invalid"), "changed"),
        ("httpUrl", json!("https://example.invalid/other"), "changed"),
    ] {
        let mut p = checked(approved());
        p.until("mcpServerStatus/list");
        let mut v = status();
        v["data"][0][field] = value;
        p.result(v).unwrap();
        if reason == "changed" {
            blocked(&p, reason);
            assert_eq!(p.apply(start()), Err(Error::Busy));
        } else {
            managed::assert_isolated(p, reason);
        }
    }
    let mut p = checked(approved());
    p.until("mcpServerStatus/list");
    p.apply(Input::Frame(
        json!({"id":p.current()["id"],"error":{"code":-32000,"message":"failure"}}),
    ))
    .unwrap();
    managed::assert_isolated(p, "unavailable");
}

#[test]
fn mcp_activity_is_bound_to_the_observed_server_and_catalog() {
    let mut p = checked(approved());
    p.until("mcpServerStatus/list");
    p.result(status()).unwrap();
    p.apply(start()).unwrap();
    let turn = json!({"id":"t","status":"inProgress"});
    p.result(json!({"turn":turn})).unwrap();
    p.notify("turn/started", json!({"threadId":"thread","turn":turn}))
        .unwrap();
    let mut item = json!({"threadId":"thread","turnId":"t","item":{"type":"mcpToolCall","id":"tool1","server":"example","tool":"sample"}});
    p.notify("item/started", item.clone()).unwrap();
    assert!(matches!(p.events.last(),Some(Event::Tool{name,..}) if name=="example/sample"));
    item["item"]["server"] = json!("other");
    assert_eq!(p.notify("item/completed", item), Err(Error::Policy));
}

#[test]
fn full_access_with_mcp_still_requires_user_owned_approvals() {
    let mut c = approved();
    c.full_access = true;
    c.codex_hooks_approved = true;
    let mut v = effective(&c);
    for key in [
        "default_permissions",
        "permissions",
        "approval_policy",
        "approvals_reviewer",
    ] {
        v["config"][key] = Value::Null;
    }
    v["config"]["features"]["hooks"] = json!(true);
    let mut p = Peer::new(c);
    p.until("config/read");
    p.result(v).unwrap();
    p.result(json!({"requirements":null})).unwrap();
    assert_eq!(
        p.result(json!({"data":[{"cwd":"/checkout","errors":[],"hooks":[{
            "source":"mdm","eventName":"permissionRequest","enabled":true,
            "isManaged":true,"trustStatus":"managed","handlerType":"command"
        }]}]})),
        Err(Error::CodexPermissionHook)
    );
    assert_eq!(p.method(), "hooks/list");
    assert!(p.events.is_empty());
}
