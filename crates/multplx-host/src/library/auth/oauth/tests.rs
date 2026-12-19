use super::*;

const ORIGIN: &str = "https://files.example";
const RESOURCE: &str = "https://files.example/mcp";

struct Mock {
    issuer: Value,
    token: Value,
}
impl Default for Mock {
    fn default() -> Self {
        Self {
            issuer: json!({"issuer":ORIGIN,"authorization_endpoint":"https://files.example/login","token_endpoint":"https://files.example/token",
            "response_types_supported":["code"],"code_challenge_methods_supported":["S256"]}),
            token: json!({"token_type":"Bearer","access_token":"synthetic-grant","scope":"read"}),
        }
    }
}
impl Http for Mock {
    fn get(&self, url: &str) -> Outcome<Option<Vec<u8>>> {
        let reply = match url {
            "https://files.example/.well-known/oauth-protected-resource/mcp" => {
                json!({"resource":RESOURCE,"authorization_servers":[ORIGIN],"scopes_supported":["read"]})
            }
            "https://files.example/.well-known/oauth-authorization-server" => self.issuer.clone(),
            _ => panic!("unexpected request"),
        };
        Ok(Some(reply.to_string().into_bytes()))
    }
    fn post(&self, url: &str, _: &str, _: &str) -> Outcome<Vec<u8>> {
        assert_eq!(url, "https://files.example/token");
        Ok(self.token.to_string().into_bytes())
    }
}

#[test]
fn metadata_rejects_off_origin_or_unsafe_profiles() {
    for (key, value) in [
        ("issuer", json!("https://files.example/")),
        (
            "registration_endpoint",
            json!("https://untrusted.example/register"),
        ),
        (
            "authorization_endpoint",
            json!("https://files.example@untrusted.example/"),
        ),
        ("revocation_endpoint", json!("http://files.example/logout")),
        (
            "token_endpoint",
            json!("https://files.example/oauth?redirect=yes"),
        ),
        ("response_types_supported", json!(["token"])),
        ("code_challenge_methods_supported", json!(["plain"])),
        (
            "token_endpoint_auth_methods_supported",
            json!(["client_secret_basic"]),
        ),
    ] {
        let mut service = Mock::default();
        service.issuer[key] = value;
        assert!(discover(&service, RESOURCE, &Challenge::default(), || true).is_err());
    }
    for header in [
        "Basic",
        "Bearer scope=\"offline_access\"",
        "Bearer scope=\"read\", scope=\"write\"",
        "Bearer resource_metadata=\"https://untrusted.example/\"",
    ] {
        assert!(
            discover(
                &Mock::default(),
                RESOURCE,
                &Challenge::parse(Some(header)),
                || true
            )
            .is_err()
        );
    }
}

#[test]
fn public_client_expiry_and_grant_binding() {
    // RFC 7636 appendix B.
    assert_eq!(
        challenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
        "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM"
    );
    let service = Mock::default();
    let config = discover(&service, RESOURCE, &Challenge::default(), || true).unwrap();
    let redirect = "http://127.0.0.1:8000/callback";
    assert_eq!(
        client_id(&service, &config, None, redirect).unwrap_err(),
        CLIENT
    );
    assert!(client_id(&service, &config, Some("sk-invalid".into()), redirect).is_err());
    let client = client_id(&service, &config, Some("native".into()), redirect).unwrap();
    let call = Exchange {
        client: &client,
        redirect,
        resource: RESOURCE,
        verifier: "v",
    };
    for (key, value) in [
        ("token_type", json!("other")),
        ("access_token", json!("bad\rheader")),
        ("resource", json!("https://files.example/other")),
        ("expires_in", json!(0)),
        ("scope", json!("read write")),
    ] {
        let mut mock = Mock::default();
        mock.token[key] = value;
        assert!(call.exchange(&mock, &config, "fake").is_err());
    }
    let mut grant = call.exchange(&service, &config, "fake").unwrap();
    assert!(!revoke(&service, &grant));
    grant.expires = Instant::now();
    let mut state = Session {
        attempt: "x".into(),
        deadline: grant.expires,
        phase: Phase::Connected(grant),
        required: true,
        challenge: Challenge::default(),
    };
    assert_eq!(state.status(), "required");
    assert!(matches!(state.phase, Phase::Required));
}

#[test]
fn cancelled_discovery_stops_before_fallback() {
    use std::sync::mpsc::{Receiver, Sender, channel};
    struct Blocked(Sender<()>, Receiver<()>);
    impl Http for Blocked {
        fn get(&self, url: &str) -> Outcome<Option<Vec<u8>>> {
            assert_eq!(
                url,
                "https://files.example/.well-known/oauth-protected-resource/mcp"
            );
            self.0.send(()).unwrap();
            self.1.recv_timeout(Duration::from_secs(5)).unwrap();
            Ok(None)
        }
        fn post(&self, _: &str, _: &str, _: &str) -> Outcome<Vec<u8>> {
            panic!("no OAuth post expected")
        }
    }
    let dir = tempfile::tempdir().unwrap();
    let key = Binding::new(dir.path(), "blocked", "revision", RESOURCE);
    let attempt = "fixture".to_owned();
    sessions().insert(
        key.clone(),
        Session {
            attempt: attempt.clone(),
            phase: Phase::Busy,
            required: false,
            challenge: Challenge::default(),
            deadline: Instant::now() + Duration::from_secs(10),
        },
    );
    let job = Job { key, attempt };
    let (started, waiting) = channel();
    let (send, release) = channel();
    let worker = std::thread::spawn(move || {
        discover(
            &Blocked(started, release),
            RESOURCE,
            &Challenge::default(),
            || job.pending(&mut sessions()).is_ok(),
        )
        .err()
    });
    waiting.recv_timeout(Duration::from_secs(5)).unwrap();
    cancel(dir.path(), "blocked", "revision", "fixture").unwrap();
    send.send(()).unwrap();
    assert_eq!(worker.join().unwrap(), Some(CHANGED));
    forget(dir.path(), "blocked");
}

#[test]
fn skip_during_ready_reply_discards_unconfirmed_grant() {
    let service = Mock::default();
    let config = discover(&service, RESOURCE, &Challenge::default(), || true).unwrap();
    let request = Exchange {
        client: "native",
        redirect: "http://127.0.0.1:4000/callback",
        resource: RESOURCE,
        verifier: "v",
    };
    let grant = request.exchange(&service, &config, "fake").unwrap();
    let dir = tempfile::tempdir().unwrap();
    let key = Binding::new(dir.path(), "skip", "revision", RESOURCE);
    let attempt = "fixture".to_owned();
    sessions().insert(
        key.clone(),
        Session {
            attempt: attempt.clone(),
            phase: Phase::Issued(grant),
            required: true,
            challenge: Challenge::default(),
            deadline: Instant::now() + Duration::from_secs(10),
        },
    );
    let job = Job { key, attempt };
    assert_eq!(job.poll().unwrap()["status"], "ready");
    assert!(bearer(dir.path(), "skip", "revision", RESOURCE).is_err());
    cancel(dir.path(), "skip", "revision", "fixture").unwrap();
    assert!(job.poll().is_err());
    assert!(bearer(dir.path(), "skip", "revision", RESOURCE).is_err());
    forget(dir.path(), "skip");
}
