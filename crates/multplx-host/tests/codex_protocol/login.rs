//! Native CLI browser sign-in. Only a verified account can finish a probe.
use super::*;

fn pending(version: &str) -> Peer {
    let mut c = existing();
    c.native_home = Some("/synthetic".into());
    c.native_login = true;
    c.version = version.into();
    let mut p = open(c);
    p.result(json!({"account":null,"requiresOpenaiAuth":true}))
        .unwrap();
    p.apply(Input::Login).unwrap();
    p.result(
        json!({"type":"chatgpt","loginId":"pending","authUrl":"https://auth.openai.com/login"}),
    )
    .unwrap();
    assert!(matches!(
        p.events.as_slice(),
        [Event::SignedOut, Event::LoginUrl(_)]
    ));
    p
}

fn complete(p: &mut Peer) {
    p.notify(
        "account/login/completed",
        json!({"loginId":"pending","success":true}),
    )
    .unwrap();
    assert_eq!(p.method(), "account/read");
}

fn update(p: &mut Peer) {
    p.notify(
        "account/updated",
        json!({"authMode":"chatgpt","planType":"plus"}),
    )
    .unwrap();
}

fn finish(p: &mut Peer) {
    assert_eq!(p.method(), "account/read");
    assert_eq!(p.current()["params"], json!({"refreshToken":false}));
    p.result(auth()).unwrap();
    assert_eq!(p.method(), "accountSession/list");
    assert_eq!(
        p.current()["params"],
        json!({"refreshWorkspaceMetadata":true})
    );
    p.result(session()).unwrap();
    p.until("account/rateLimits/read");
    p.result(defaults("account/rateLimits/read", false))
        .unwrap();
    assert_eq!(
        p.events
            .iter()
            .filter(|e| matches!(e, Event::Account(_)))
            .count(),
        1
    );
    assert!(
        p.events
            .iter()
            .any(|e| matches!(e,Event::AccountDisplay(label) if label.ends_with(" · plus")))
    );
    assert!(matches!(p.events.last(), Some(Event::Probed)));
    assert_eq!(
        p.sent
            .iter()
            .filter(|v| v["method"] == "account/login/start")
            .count(),
        1
    );
    assert!(p.sent.iter().all(|v| !matches!(
        v["method"].as_str(),
        Some(
            "thread/start"
                | "thread/resume"
                | "turn/start"
                | "account/logout"
                | "accountSession/switch"
        )
    )));
}

#[test]
fn update_before_completion_verifies_once() {
    for version in ["0.174.0", "0.177.4"] {
        let mut p = pending(version);
        update(&mut p);
        complete(&mut p);
        finish(&mut p);
    }
}

#[test]
fn update_after_completion_rechecks_without_repeating_login() {
    for version in ["0.174.0", "0.177.4"] {
        for during_session in [false, true] {
            let mut p = pending(version);
            complete(&mut p);
            if during_session {
                p.result(auth()).unwrap();
            }
            update(&mut p);
            if !during_session {
                p.result(auth()).unwrap();
            }
            p.result(session()).unwrap();
            assert!(matches!(
                p.events.as_slice(),
                [Event::SignedOut, Event::LoginUrl(_)]
            ));
            finish(&mut p);
        }
    }
}

#[test]
fn stale_signed_out_read_followed_by_verified_login() {
    let mut p = pending("0.174.0");
    complete(&mut p);
    update(&mut p);
    p.result(json!({"account":null,"requiresOpenaiAuth":true}))
        .unwrap();
    finish(&mut p);
}

fn no_account(p: &Peer) {
    assert!(matches!(
        p.events.as_slice(),
        [Event::SignedOut, Event::LoginUrl(_)]
    ));
    assert!(p.sent.iter().all(|frame| !matches!(
        frame["method"].as_str(),
        Some("model/list" | "account/rateLimits/read" | "thread/start" | "turn/start")
    )));
}

#[test]
fn failed_expired_stale_or_cancelled_login_cannot_recover() {
    for (login, success, cancel, error) in [
        ("pending", false, false, Error::Auth),
        ("expired", true, false, Error::Stale),
        ("pending", true, true, Error::Auth),
    ] {
        let mut p = pending("0.174.0");
        update(&mut p);
        if cancel {
            p.apply(Input::CancelLogin).unwrap();
        }
        let before = p.sent.len();
        assert_eq!(
            p.notify(
                "account/login/completed",
                json!({"loginId":login,"success":success,"error":"expired"})
            ),
            Err(error)
        );
        assert_eq!(
            p.notify("account/updated", json!({"authMode":"chatgpt"})),
            Err(Error::Stale)
        );
        assert_eq!(p.sent.len(), before);
        no_account(&p);
    }
}

#[test]
fn unrelated_updates_and_repeated_changes_are_fatal() {
    for changed in [
        json!({"authMode":null,"planType":null}),
        json!({"authMode":"apikey"}),
        json!({"authMode":"chatgpt","userId":"other"}),
        json!({"authMode":"chatgpt","reason":"switch"}),
    ] {
        let mut p = pending("0.174.0");
        complete(&mut p);
        assert_eq!(p.notify("account/updated", changed), Err(Error::Auth));
        no_account(&p);
    }
    let mut p = pending("0.174.0");
    complete(&mut p);
    update(&mut p);
    p.result(json!({"account":null})).unwrap();
    assert_eq!(
        p.notify("account/updated", json!({"authMode":"chatgpt"})),
        Err(Error::Auth)
    );
    no_account(&p);

    let mut p = pending("0.174.0");
    complete(&mut p);
    p.result(auth()).unwrap();
    p.result(session()).unwrap();
    assert_eq!(p.method(), "model/list");
    assert_eq!(
        p.notify("account/updated", json!({"authMode":"chatgpt"})),
        Err(Error::Auth)
    );
    assert!(!p.events.contains(&Event::Probed));
}

#[test]
fn recheck_enforces_identity_sign_out_and_workspace_policy() {
    for case in ["user", "signed_out", "organization", "blocked", "method"] {
        let mut p = pending("0.174.0");
        complete(&mut p);
        p.notify(
            "account/updated",
            json!({"authMode":"chatgpt","reason":"login"}),
        )
        .unwrap();
        p.result(auth()).unwrap();
        p.result(session()).unwrap();
        assert_eq!(p.method(), "account/read");
        let mut fresh = auth();
        let mut active = session();
        let error = match case {
            "user" => {
                fresh["userId"] = json!("other");
                active["sessions"][0]["userId"] = json!("other");
                Error::AccountChanged
            }
            "signed_out" => {
                fresh = json!({"account":null});
                Error::Auth
            }
            "organization" => {
                active["sessions"][0]["workspaces"][0]["kind"] = json!("workspace");
                Error::CodexWorkspace
            }
            "blocked" => {
                active["sessions"][0]["workspaces"][0]["canAccessWithSession"] = json!(false);
                Error::OrganizationPolicy
            }
            _ => {
                fresh["account"]["type"] = json!("apiKey");
                Error::Auth
            }
        };
        assert_eq!(p.result(fresh).and_then(|_| p.result(active)), Err(error));
        no_account(&p);
    }
}
