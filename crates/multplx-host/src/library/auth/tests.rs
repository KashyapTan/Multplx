use super::super::{execute, user_home};
use super::*;
use crate::protocol::SettingsAction;
use std::io::{Read, Write};
use std::sync::Arc;
use url::Url;

const RESOURCE: &str = "https://files.example/mcp";
const ISSUER: &str = "https://files.example";
const BEARER: &str = "synthetic-session-credential";

#[derive(Clone, Default)]
struct Service {
    calls: Arc<Mutex<Vec<String>>>,
}
impl oauth::Http for Service {
    fn get(&self, url: &str) -> Result<Option<Vec<u8>>, &'static str> {
        self.calls.lock().unwrap().push(url.into());
        Ok(match url {
            "https://files.example/.well-known/oauth-protected-resource/mcp"=>Some(json!({
                "resource":RESOURCE,"authorization_servers":[ISSUER],"scopes_supported":["read","write"]
            })),
            "https://files.example/.well-known/oauth-authorization-server"=>None,
            "https://files.example/.well-known/openid-configuration"=>Some(json!({
                "issuer":ISSUER,"authorization_endpoint":"https://files.example/authorize","token_endpoint":"https://files.example/token",
                "registration_endpoint":"https://files.example/register","revocation_endpoint":"https://files.example/revoke",
                "code_challenge_methods_supported":["S256"],"response_types_supported":["code"],"authorization_response_iss_parameter_supported":true
            })),
            _=>panic!("unexpected fixture URL"),
        }.map(|v|v.to_string().into_bytes()))
    }
    fn post(&self, url: &str, _: &str, body: &str) -> Result<Vec<u8>, &'static str> {
        self.calls.lock().unwrap().push(url.into());
        let pairs = url::form_urlencoded::parse(body.as_bytes()).collect::<BTreeMap<_, _>>();
        Ok(match url {
            "https://files.example/register"=>{
                let req:Value=serde_json::from_str(body).unwrap();
                assert_eq!(req["token_endpoint_auth_method"],"none");
                json!({"client_id":"desktop","token_endpoint_auth_method":"none","redirect_uris":req["redirect_uris"]})
            }
            "https://files.example/token"=>{
                assert_eq!(pairs["resource"],RESOURCE);
                assert_eq!(pairs["code"],"fixture-code");
                assert_eq!(pairs["client_id"],"desktop");
                assert!(pairs["code_verifier"].len()>=43);
                json!({"access_token":BEARER,"token_type":"Bearer","expires_in":1800,"scope":"read"})
            }
            "https://files.example/revoke"=>{
                assert_eq!(pairs["token"],BEARER);
                json!({})
            }
            _=>panic!("unexpected fixture post"),
        }.to_string().into_bytes())
    }
}

fn wait(poll: impl Fn() -> Value) -> Value {
    let start = Instant::now();
    loop {
        let reply = poll();
        if reply["status"] != "busy" {
            return reply;
        }
        assert!(start.elapsed() < Duration::from_secs(5));
        std::thread::sleep(Duration::from_millis(20));
    }
}

#[test]
fn explicit_approval_loopback_use_disconnect_and_cancellation() {
    let fixture = tempfile::tempdir().unwrap();
    let root = fixture.path().canonicalize().unwrap().join("host");
    crate::store::private_directory(&root).unwrap();
    let user = user_home(&root).unwrap();
    std::fs::create_dir_all(user.join(".cursor")).unwrap();
    std::fs::write(
        user.join(".cursor/mcp.json"),
        json!({"mcpServers":{"files":{"url":RESOURCE}}}).to_string(),
    )
    .unwrap();
    let catalog = |v: Value| execute(&root, None, &serde_json::from_value(v).unwrap()).unwrap();
    let found = catalog(json!({"kind":"library_scan"}))["items"][0].clone();
    assert!(found["service_auth"].is_null());
    let save = |row: &Value, enabled: bool| {
        catalog(json!({"kind":"library_apply","choices":[{
        "id":row["id"],"revision":row["revision"],"providers":["cursor"],"roles":["researcher"],"enabled":enabled}]}))
    };
    save(&found, true);
    let approved = catalog(json!({"kind":"library_list"}))["items"][0].clone();
    let id = approved["id"].as_str().unwrap();
    let revision = approved["revision"].as_str().unwrap();
    let fixture = Service::default();
    let step = |value: Value| {
        run(
            &root,
            id,
            revision,
            &serde_json::from_value(value).unwrap(),
            fixture.clone(),
        )
    };
    assert!(request(&root, id, "old", &ServiceSignIn::Review).is_err());
    assert_eq!(approved["service_auth"], "available");
    assert!(bearer(&root, id, revision, RESOURCE).unwrap().is_none());
    reject(&root, id, revision, RESOURCE, Some("Bearer scope=\"read\""));
    assert!(bearer(&root, id, revision, RESOURCE).is_err());
    assert!(fixture.calls.lock().unwrap().is_empty());
    let attempt = step(json!({"action":"review"})).unwrap()["attempt"].clone();
    let poll = || step(json!({"action":"poll","attempt":attempt})).unwrap();
    let reviewed = wait(poll);
    assert_eq!(reviewed["scopes"], json!(["read"]));
    assert!(
        fixture
            .calls
            .lock()
            .unwrap()
            .iter()
            .all(|url| url.contains("/.well-known/"))
    );
    assert!(step(json!({"action":"authorize","attempt":"unrelated"})).is_err());
    let authorize = || step(json!({"action":"authorize","attempt":attempt}));
    authorize().unwrap();
    assert!(authorize().is_err());
    let browser = wait(poll);
    assert_eq!(browser["status"], "browser");
    assert!(poll()["url"].is_null());
    let url = Url::parse(browser["url"].as_str().unwrap()).unwrap();
    let params = url.query_pairs().collect::<BTreeMap<_, _>>();
    assert_eq!(params["scope"], "read");
    assert_eq!(params["resource"], RESOURCE);
    assert_eq!(params["code_challenge_method"], "S256");
    assert!(!params.contains_key("code_verifier"));
    let redirect = Url::parse(&params["redirect_uri"]).unwrap();
    assert_eq!(redirect.host_str(), Some("127.0.0.1"));
    let mut socket = std::net::TcpStream::connect(("127.0.0.1", redirect.port().unwrap())).unwrap();
    socket
        .set_read_timeout(Some(Duration::from_secs(3)))
        .unwrap();
    write!(socket,"GET /callback?state={}&iss=https%3A%2F%2Ffiles.example&code=fixture-code HTTP/1.1\r\nHost: 127.0.0.1:{}\r\n\r\n",params["state"],redirect.port().unwrap()).unwrap();
    let mut reply = String::new();
    socket.read_to_string(&mut reply).unwrap();
    assert!(!reply.contains("fixture-code"));
    let deadline = Instant::now() + Duration::from_secs(5);
    let connected = loop {
        let response = poll();
        if response["status"] != "browser" {
            break response;
        }
        assert!(Instant::now() < deadline);
        std::thread::sleep(Duration::from_millis(10));
    };
    assert_eq!(connected, json!({"status":"ready"}));
    assert!(bearer(&root, id, revision, RESOURCE).is_err());
    assert_eq!(generation(&root, id, revision), 0);
    assert_eq!(
        step(json!({"action":"confirm","attempt":attempt})).unwrap(),
        json!({"status":"connected"})
    );
    assert!(step(json!({"action":"cancel","attempt":attempt})).is_err());
    assert_ne!(generation(&root, id, revision), 0);
    for _ in 0..2 {
        assert_eq!(
            bearer(&root, id, revision, RESOURCE).unwrap().as_deref(),
            Some(BEARER)
        );
    }
    for (home, id, version, url) in [
        (&root, id, "old", RESOURCE),
        (&root, "other", revision, RESOURCE),
        (&root, id, revision, ISSUER),
        (&user, id, revision, RESOURCE),
    ] {
        assert!(bearer(home, id, version, url).unwrap().is_none());
    }
    let view = catalog(json!({"kind":"library_list"}));
    assert_eq!(view["items"][0]["service_auth"], "connected");
    assert!(!view.to_string().contains(BEARER));
    assert!(
        !std::fs::read_to_string(root.join("artifacts/settings/tools-v1.json"))
            .unwrap()
            .contains(BEARER)
    );
    assert_eq!(
        step(json!({"action":"disconnect"})).unwrap()["revoked"],
        true
    );
    assert!(bearer(&root, id, revision, RESOURCE).unwrap().is_none());
    assert_eq!(generation(&root, id, revision), 0);
    let next = step(json!({"action":"review"})).unwrap()["attempt"].clone();
    step(json!({"action":"cancel","attempt":next})).unwrap();
    assert!(step(json!({"action":"authorize","attempt":next})).is_err());
    assert!(step(json!({"action":"poll","attempt":attempt})).is_err());
    save(&approved, false);
    assert!(step(json!({"action":"review"})).is_err());
    assert!(!sessions().keys().any(|k| k.home == root));
}

#[test]
fn callbacks_require_exact_issuer_host_and_state() {
    let parse = |query: &str, host: &str, required| {
        callback::parse(
            &format!("GET /callback?{query} HTTP/1.1\r\nHost: {host}\r\n\r\n"),
            "127.0.0.1:1",
            "ok",
            ISSUER,
            required,
        )
    };
    let host = "127.0.0.1:1";
    assert_eq!(
        parse("state=ok&code=fixture", host, false),
        Some(Some("fixture".into()))
    );
    assert_eq!(parse("state=ok&code=fixture", host, true), Some(None));
    assert_eq!(
        parse(
            "state=ok&iss=https://files.example/&code=fixture",
            host,
            false
        ),
        Some(None)
    );
    assert_eq!(
        parse("state=ok&error=denied&code=fixture", host, false),
        Some(None)
    );
    assert!(parse("state=ok&code=fixture", "foreign", false).is_none());
    assert!(parse("state=ok&state=ok&code=fixture", host, false).is_none());
    assert!(parse("state=wrong&code=fixture", host, false).is_none());
    let action: SettingsAction = serde_json::from_value(
        json!({"kind":"library_auth","id":"id","revision":"v","step":{"action":"review"}}),
    )
    .unwrap();
    assert!(action.is_read());
}
