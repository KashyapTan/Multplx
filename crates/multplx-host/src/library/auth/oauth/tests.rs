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

// Stop at the ureq middleware boundary, before DNS, sockets or TLS. This still
// exercises the actual adapter's request construction and bounded body reads.
fn offline(reply: impl Fn(&str, &str) -> (u16, String) + Send + Sync + 'static) -> ureq::Agent {
    use std::io::Read;
    use ureq::{Body, SendBody, middleware::MiddlewareNext};

    ureq::Agent::config_builder()
        .https_only(true)
        .proxy(None)
        .max_redirects(0)
        .http_status_as_error(false)
        .middleware(move |request: http::Request<SendBody>, _: MiddlewareNext| {
            let (parts, body) = request.into_parts();
            assert_eq!(parts.uri.authority().unwrap(), "files.example");
            assert!(parts.uri.query().is_none());
            assert!(!parts.headers.contains_key("authorization"));
            assert_eq!(parts.headers["accept"], "application/json");
            let mut text = String::new();
            body.into_reader().read_to_string(&mut text).unwrap();
            if text.is_empty() {
                assert_eq!(parts.method, http::Method::GET);
            } else {
                assert_eq!(parts.method, http::Method::POST);
                let mime = if parts.uri.path() == "/register" {
                    "application/json"
                } else {
                    "application/x-www-form-urlencoded"
                };
                assert_eq!(parts.headers["content-type"], mime);
            }
            let (status, data) = reply(parts.uri.path(), &text);
            Ok(http::Response::builder()
                .status(status)
                .body(Body::builder().data(data))
                .unwrap())
        })
        .build()
        .into()
}

#[test]
fn ambiguous_challenges_fail_before_contacting_the_service() {
    let agent = offline(|_, _| panic!("invalid challenge reached discovery"));
    for header in [
        r#"Bearer scope="sample/credential""#,
        r#"Bearer scope="sample\/credential""#,
    ] {
        let challenge = Challenge::for_rejection(Some(header), "sample/credential");
        assert!(challenge.scopes.is_none() && challenge.metadata.is_none());
        assert_eq!(
            discover(&agent, RESOURCE, &challenge, || true).err(),
            Some(CHALLENGE)
        );
    }
    for header in [
        "",
        "Bearer scope",
        r#"Bearer realm="files", Bearer scope="read""#,
        r#"Bearer scope="read", Basic realm="other""#,
        r#"Bearer scope="read" error="missing-comma""#,
        r#"Bearer realm="unfinished"#,
        r#"Bearer error=invalid_token, error=invalid_request"#,
        "Bearer",
        "Bearer scope=read write",
        r#"Bearer scope="read\""#,
        "Bearer scope=\"réad\"",
        "Bearer scope=\"read\", SCOPE=\"write\"",
        "Bearer resource_metadata=\"https://files.example/a\", resource_metadata=\"https://files.example/b\"",
        &format!("Bearer scope=\"{}\"", "x".repeat(4096)),
    ] {
        let challenge = Challenge::parse(Some(header));
        assert_eq!(
            discover(&agent, RESOURCE, &challenge, || true).err(),
            Some(CHALLENGE)
        );
    }
}

#[test]
fn bearer_challenge_pins_metadata_and_limits_browser_consent() {
    for header in ["Bearer scope=Read", r#"Bearer scope="R\ead""#] {
        let challenge = Challenge::parse(Some(header));
        let config = discover(&Mock::default(), RESOURCE, &challenge, || true).unwrap();
        assert_eq!(config.scopes, ["Read"]);
    }
    let agent = offline(|path, _| match path {
        "/resource" => (
            200,
            json!({"resource":RESOURCE,"authorization_servers":["https://files.example/team"],
            "scopes_supported":["read","write"]})
            .to_string(),
        ),
        "/.well-known/oauth-authorization-server/team" => (404, String::new()),
        "/.well-known/openid-configuration/team" => (410, String::new()),
        "/team/.well-known/openid-configuration" => {
            let mut meta = Mock::default().issuer;
            meta["issuer"] = json!("https://files.example/team");
            (200, meta.to_string())
        }
        _ => panic!("unexpected discovery URL"),
    });
    let challenge = Challenge::parse(Some(
        r#"bEaReR realm="files, tasks", error=invalid_token, error_description="\"retry\", now\, please", RESOURCE_METADATA="https://files.example/resource", scope="read read""#,
    ));
    let config = discover(&agent, RESOURCE, &challenge, || true).unwrap();
    assert_eq!(config.scopes, ["read"]);
    let request = Exchange {
        resource: RESOURCE,
        redirect: "http://127.0.0.1:4000/callback",
        client: "desktop",
        verifier: "fixture",
    };
    let browser = request.url(&config, "state");
    assert_eq!(
        browser
            .query_pairs()
            .filter(|(key, _)| key == "scope")
            .map(|(_, value)| value)
            .collect::<Vec<_>>(),
        ["read"]
    );
}

#[test]
fn discovery_refuses_missing_mismatched_and_oversize_documents() {
    for (status, body, reason) in [
        (404, String::new(), UNSUPPORTED),
        (302, "private redirect".into(), REFUSED),
        (403, "private error".into(), REFUSED),
        (200, "x".repeat(65537), FAILED),
        (
            200,
            json!({"resource":RESOURCE,"authorization_servers":[ORIGIN,ORIGIN]}).to_string(),
            UNSUPPORTED,
        ),
        (
            200,
            json!({"resource":ORIGIN,"authorization_servers":[ORIGIN]}).to_string(),
            UNSUPPORTED,
        ),
    ] {
        let agent = offline(move |_, _| (status, body.clone()));
        assert_eq!(
            discover(&agent, RESOURCE, &Challenge::parse(None), || true).err(),
            Some(reason)
        );
    }
}

#[test]
fn registration_and_token_refusals_never_expose_response_details() {
    let mut config = discover(&Mock::default(), RESOURCE, &Challenge::default(), || true).unwrap();
    config.registration = Some(format!("{ORIGIN}/register"));
    const REDIRECT: &str = "http://127.0.0.1:4000/callback";
    for change in [
        json!({"client_secret":"private"}),
        json!({"redirect_uris":["http://127.0.0.1:4000/other"]}),
        json!({"token_endpoint_auth_method":"client_secret_post"}),
        json!({"client_id":"sk-private"}),
    ] {
        let agent = offline(move |path, body| {
            assert_eq!(path, "/register");
            let mut request: Value = serde_json::from_str(body).unwrap();
            assert_eq!(request["redirect_uris"], json!([REDIRECT]));
            assert_eq!(request["token_endpoint_auth_method"], "none");
            request["client_id"] = json!("desktop");
            request
                .as_object_mut()
                .unwrap()
                .extend(change.as_object().unwrap().clone());
            (201, request.to_string())
        });
        assert_eq!(
            client_id(&agent, &config, None, REDIRECT).unwrap_err(),
            CLIENT
        );
    }
    let request = Exchange {
        resource: RESOURCE,
        redirect: REDIRECT,
        client: "desktop",
        verifier: "fixture",
    };
    for status in [200, 400] {
        let agent = offline(move |path, body| {
            assert_eq!(path, "/token");
            let form = form_urlencoded::parse(body.as_bytes()).collect::<BTreeMap<_, _>>();
            assert_eq!(form["code"], "code+&=");
            assert_eq!(form["resource"], RESOURCE);
            assert_eq!(form["redirect_uri"], REDIRECT);
            (
                status,
                json!({"error":"access_denied","error_description":"private details"}).to_string(),
            )
        });
        assert_eq!(
            request.exchange(&agent, &config, "code+&=").err(),
            Some(REFUSED)
        );
    }
}
