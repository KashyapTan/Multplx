//! Real inbound decoding, native dispatch, registry and asynchronous delivery.
//! Only the read function is substituted. No test uses a service or a vault.
use super::*;

const NAME: &str = "private.stats";
const ENDPOINT: &str = "https://api.example.org/v1/metrics";
const REVISION: &str = "1e77bc0d-cfcc-47b3-9053-35efc1d21d65";
const ROTATED: &str = "65a122f6-42f7-4d57-bfba-8b60ad8e905f";

fn sample() -> String {
    "z".repeat(35)
}

fn fixture(
    url: &str,
    fields: &[String],
    bearer: &str,
    cancelled: &dyn Fn() -> bool,
) -> Result<Value, ()> {
    if url == ENDPOINT && fields == ["open", "count"] && bearer == sample() && !cancelled() {
        Ok(json!({"open":true,"count":548194752164093_u64}))
    } else {
        Err(())
    }
}

fn proposal(expected: u64) -> Value {
    json!({
        "request_id":format!("private-{expected}"),
        "expected_revision":expected,
        "manifest":{"id":"clock","name":"Clock","sdkVersion":1,
            "surfaces":["widget","expanded"],"permissions":[NAME],
            "privateSources":[{"name":NAME,"fields":["open","count"]}]},
        "html":format!("<p>Test code {expected}</p>")
    })
}

fn stage(lab: &mut Lab, revision: u64) -> Value {
    let proposal = lab
        .host
        .widgets
        .store(&lab.host.home)
        .unwrap()
        .stage("owner", proposal(revision))
        .unwrap();
    assert!(proposal["candidate"].get("release_digest").is_none());
    assert_eq!(proposal["state"], "staging");
    proposal
}

fn install() -> (Lab, Value, Value) {
    let mut lab = Lab::new();
    lab.host.widgets.private.fixture(fixture);
    let staged = stage(&mut lab, 0);
    let preview = lab.mount(&staged, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    assert_eq!(active["grants"], json!(["storage"]));
    let mounted = lab
        .send(json!({"action":"mount","id":"clock",
        "revision":active["revision"],"surface":"widget","preview":false}))
        .unwrap();
    assert_eq!(
        mounted["release_digest"],
        active["active"]["release_digest"]
    );
    assert!(
        mounted["release_digest"]
            .as_str()
            .is_some_and(|s| s.len() == 64)
    );
    let read = json!({
        "action":"private_read","token":mounted["token"],"id":"clock",
        "version":mounted["version"],"generation":mounted["generation"],
        "release_digest":mounted["release_digest"],"name":NAME,
        "fields":["open","count"],"url":ENDPOINT,
        "credential_revision":REVISION,"bearer":sample()
    });
    (lab, active, read)
}

fn ready(lab: &mut Lab, read: &Value) {
    lab.send(json!({"action":"live_ready","token":read["token"]}))
        .unwrap();
}

fn start(lab: &mut Lab, read: &Value) -> Value {
    let pending = lab.send(read.clone()).unwrap();
    assert!(pending["receipt"].as_str().is_some_and(|s| s.len() == 32));
    assert_eq!(pending["retry_after_ms"], 500);
    assert!(pending.as_object().unwrap().len() == 2);
    json!({"action":"private_poll","token":read["token"], "receipt":pending["receipt"],
        "credential_revision":read["credential_revision"]})
}

fn result(lab: &mut Lab, poll: &Value) -> Value {
    lab.host.widgets.private.settle();
    let wire = lab.send(poll.clone()).unwrap();
    for secret in [
        sample().as_str(),
        ENDPOINT,
        REVISION,
        ROTATED,
        poll["receipt"].as_str().unwrap_or(""),
    ] {
        if !secret.is_empty() {
            assert!(!wire.to_string().contains(secret));
        }
    }
    serde_json::from_str(wire["result_json"].as_str().unwrap()).unwrap()
}

fn no_data(value: &Value) {
    assert!(
        value
            == &json!({"data":null,"version":0,"stale":true,"asOf":null,
        "error":"Private data unavailable.","reason":"unavailable","retry_after_ms":60000})
    );
}

fn assert_absent(path: &Path, terms: &[&str]) {
    for item in std::fs::read_dir(path).unwrap() {
        let item = item.unwrap();
        let kind = item.file_type().unwrap();
        if kind.is_dir() {
            assert_absent(&item.path(), terms);
        } else if kind.is_file() {
            let bytes = std::fs::read(item.path()).unwrap();
            for term in terms {
                assert!(memchr::memmem::find(&bytes, term.as_bytes()).is_none());
            }
        }
    }
}

#[test]
fn private_input_cannot_be_serialized_logged_or_replayed_as_a_receipt() {
    let (mut lab, _, read) = install();
    let request = Request::decode(&lab.wire(read.clone())).unwrap();
    assert!(serde_json::to_vec(&request).is_err());
    let Command::Settings {
        action: SettingsAction::Widgets {
            request: widget, ..
        },
        ..
    } = &request.command
    else {
        unreachable!()
    };
    let WidgetRequest::PrivateRead(grant) = widget.as_ref() else {
        unreachable!()
    };
    for diagnostic in [
        format!("{request:?}"),
        format!("{grant:?}"),
        format!("{:?}", grant.bearer),
    ] {
        for term in [sample().as_str(), ENDPOINT, REVISION] {
            assert!(!diagnostic.contains(term));
        }
    }
    assert!(log::STATIC_MAX_LEVEL <= log::LevelFilter::Info);
    let cursor = lab.host.store.cursor();
    ready(&mut lab, &read);
    let poll = start(&mut lab, &read);
    let req = Request::decode(&lab.wire(poll.clone())).unwrap();
    assert!(serde_json::to_vec(&req).is_err());
    let projected = result(&mut lab, &poll);
    assert!(projected["data"] == json!({"open":true,"count":548194752164093_u64}));
    assert!(
        projected["version"]
            .as_u64()
            .is_some_and(|n| (1..1 << 53).contains(&n))
    );
    assert!(projected["asOf"].is_u64());
    assert_eq!(projected["stale"], false);
    assert_eq!(projected["retry_after_ms"], 60000);
    assert!(lab.send(poll.clone()).is_err());
    assert_eq!(lab.host.store.cursor(), cursor);
    assert!(lab.host.widgets.broker.is_none());
    let terms = [
        sample(),
        ENDPOINT.into(),
        REVISION.into(),
        poll["receipt"].as_str().unwrap().into(),
        "548194752164093".into(),
    ];
    let terms = terms.iter().map(String::as_str).collect::<Vec<_>>();
    let catalog = lab.send(json!({"action":"catalog"})).unwrap();
    let snapshot = serde_json::to_string(&lab.host.snapshot()).unwrap();
    for term in &terms {
        assert!(!catalog.to_string().contains(term));
        assert!(!snapshot.contains(term));
    }
    assert_absent(&lab.host.home, &terms);
}

#[test]
fn malformed_or_frame_supplied_parameters_never_enter_the_private_path() {
    let (mut lab, _, read) = install();
    for (key, value) in [
        ("bearer", json!("bad")),
        ("bearer", json!(format!("{}\n", sample()))),
        ("credential_revision", json!("alias")),
        ("extra", json!(true)),
        ("token", json!("fake")),
        ("name", json!("public.stats")),
        ("release_digest", json!("A".repeat(64))),
        ("url", json!("http://example.org/")),
        ("url", json!("https://127.0.0.1/")),
        ("url", json!(format!("{ENDPOINT}?key=1"))),
        ("fields", json!(["a.b"])),
        ("fields", json!(["count", "count"])),
        ("fields", json!(["count", sample()])),
        ("headers", json!({"x":"y"})),
        ("method", json!("POST")),
    ] {
        let mut invalid = read.clone();
        invalid[key] = value;
        let message = Request::decode(&lab.wire(invalid)).unwrap_err();
        assert!(!message.contains(&sample()) && !message.contains(ENDPOINT));
    }
    ready(&mut lab, &read);
    let token = read["token"].as_str().unwrap();
    for (method, args) in [
        ("data.read", json!({"name":NAME})),
        ("data.read", json!({"name":NAME,"url":ENDPOINT})),
        ("private_read", read.clone()),
        ("private_poll", json!({"receipt":"a".repeat(32)})),
    ] {
        assert!(lab.call(token, method, args).is_err());
    }
    assert!(
        lab.host
            .widgets
            .store
            .as_mut()
            .unwrap()
            .authorize("clock", 1, 1, NAME)
            .is_err()
    );
}

#[test]
fn exact_release_projection_target_viewer_and_mount_are_mandatory() {
    let (mut lab, active, read) = install();
    assert!(lab.send(read.clone()).is_err());
    ready(&mut lab, &read);
    for (key, value) in [
        ("id", json!("other")),
        ("name", json!("private.other")),
        ("version", json!(2)),
        ("generation", json!(2)),
        ("release_digest", json!("a".repeat(64))),
        ("fields", json!(["count", "open"])),
        ("fields", json!(["open"])),
    ] {
        let mut different = read.clone();
        different[key] = value;
        assert!(lab.send(different).is_err());
    }
    let mut stale = Request::decode(&lab.wire(read.clone())).unwrap();
    let Command::Settings { target, .. } = &mut stale.command else {
        unreachable!()
    };
    target.epoch += 1;
    assert!(matches!(
        lab.host.handle(&stale),
        Err(Fault("stale_target", _))
    ));
    lab.viewer = Some(ROTATED.into());
    assert!(lab.send(read.clone()).is_err());
    lab.viewer = None;
    let poll = start(&mut lab, &read);
    let second = lab.mount(&active, "expanded", false).unwrap();
    let mut forged = poll.clone();
    forged["token"] = second.into();
    assert!(lab.send(forged).is_err());
    let mut forged = poll.clone();
    forged["credential_revision"] = ROTATED.into();
    assert!(lab.send(forged).is_err());
    let mut forged = poll.clone();
    forged["receipt"] = "f".repeat(32).into();
    assert!(lab.send(forged).is_err());
    lab.viewer = Some(ROTATED.into());
    assert!(lab.send(poll.clone()).is_err());
    lab.viewer = None;
    assert!(result(&mut lab, &poll)["data"].is_object());
}

#[test]
fn expired_rotated_and_revoked_results_are_discarded() {
    let (mut lab, active, mut read) = install();
    ready(&mut lab, &read);
    let first = start(&mut lab, &read);
    let second_try = lab.send(read.clone()).unwrap();
    no_data(&serde_json::from_str(second_try["result_json"].as_str().unwrap()).unwrap());
    read["credential_revision"] = ROTATED.into();
    let rotated = start(&mut lab, &read);
    lab.host.widgets.private.settle();
    assert!(lab.send(first).is_err());
    lab.host.widgets.private.expire();
    assert!(lab.send(rotated).is_err());
    read["credential_revision"] = "139a14af-0d09-4f28-ab0a-a17bca6c4900".into();
    let last = start(&mut lab, &read);
    let disabled = lab.manage(&active, json!({"op":"revoke"})).unwrap();
    assert!(disabled["generation"] != active["generation"]);
    assert!(lab.send(last).is_err());
    assert!(lab.send(read).is_err());
}

#[test]
fn host_rechecks_registry_after_background_work_and_cancels_on_release() {
    let (mut lab, active, read) = install();
    ready(&mut lab, &read);
    let poll = start(&mut lab, &read);
    lab.host.widgets.private.settle();
    // Simulate the registry changing independently of the local mount table.
    lab.host
        .widgets
        .store
        .as_mut()
        .unwrap()
        .manage(json!({"op":"disable",
        "id":"clock","expected_revision":active["revision"]}))
        .unwrap();
    assert!(lab.send(poll.clone()).is_err());
    assert!(lab.send(poll).is_err());

    let (mut lab, _, read) = install();
    ready(&mut lab, &read);
    let poll = start(&mut lab, &read);
    lab.send(json!({"action":"unmount","token":read["token"]}))
        .unwrap();
    assert!(lab.send(poll).is_err());
}

#[test]
fn active_release_survives_candidate_staging_but_never_forwards_its_grant() {
    let (mut lab, active, read) = install();
    ready(&mut lab, &read);
    let staged = stage(&mut lab, active["revision"].as_u64().unwrap());
    let preview = lab.mount(&staged, "widget", true).unwrap();
    let mut candidate = read.clone();
    candidate["token"] = preview.clone().into();
    assert!(lab.send(candidate).is_err());
    let poll = start(&mut lab, &read);
    let next = lab.commit(&preview, true).unwrap();
    assert_ne!(
        next["active"]["release_digest"],
        active["active"]["release_digest"]
    );
    assert!(lab.send(poll).is_err());
    let mut stale = read.clone();
    stale["token"] = lab.mount(&next, "widget", false).unwrap().into();
    assert!(lab.send(stale).is_err());
}

#[test]
fn failure_and_unexpected_output_are_data_free_and_leave_the_widget_enabled() {
    let (mut lab, _, mut read) = install();
    ready(&mut lab, &read);
    lab.host.widgets.private.fixture(|_, _, _, _| Err(()));
    let poll = start(&mut lab, &read);
    no_data(&result(&mut lab, &poll));
    read["credential_revision"] = ROTATED.into();
    lab.host
        .widgets
        .private
        .fixture(|_, _, bearer, _| Ok(json!({"open":true,"count":bearer})));
    let poll = start(&mut lab, &read);
    no_data(&result(&mut lab, &poll));
    let catalog = lab.send(json!({"action":"catalog"})).unwrap();
    assert_eq!(catalog["items"][0]["enabled"], true);
    assert!(catalog["items"][0]["error"].is_null());
}

#[test]
fn simultaneous_live_mounts_use_independent_reads_with_a_bounded_remount_budget() {
    let (mut lab, active, mut read) = install();
    ready(&mut lab, &read);
    let mut polls = vec![start(&mut lab, &read)];
    for _ in 1..4 {
        read["token"] = lab.mount(&active, "expanded", false).unwrap().into();
        polls.push(start(&mut lab, &read));
    }
    read["token"] = lab.mount(&active, "expanded", false).unwrap().into();
    let fifth = lab.send(read.clone()).unwrap();
    no_data(&serde_json::from_str(fifth["result_json"].as_str().unwrap()).unwrap());
    read["credential_revision"] = ROTATED.into();
    let busy = lab.send(read).unwrap();
    no_data(&serde_json::from_str(busy["result_json"].as_str().unwrap()).unwrap());
    for poll in polls {
        assert!(result(&mut lab, &poll)["data"].is_object());
    }
}

#[test]
fn pending_poll_has_no_data_and_mount_cleanup_cancels_the_in_flight_worker() {
    use std::sync::{Barrier, LazyLock};
    static GATE: LazyLock<Barrier> = LazyLock::new(|| Barrier::new(2));
    static CANCELLED: AtomicBool = AtomicBool::new(false);

    let (mut lab, _, read) = install();
    ready(&mut lab, &read);
    lab.host.widgets.private.fixture(|_, _, _, cancelled| {
        GATE.wait();
        GATE.wait();
        CANCELLED.store(cancelled(), Ordering::Release);
        Err(())
    });
    let poll = start(&mut lab, &read);
    GATE.wait();
    let pending = lab.send(poll.clone()).unwrap();
    assert!(pending == json!({"receipt":poll["receipt"],"retry_after_ms":500}));
    lab.host.widgets.shutdown();
    GATE.wait();
    lab.host.widgets.private.settle();
    assert!(CANCELLED.load(Ordering::Acquire));
    assert!(lab.send(poll).is_err());
}

#[test]
fn an_old_private_name_is_offline_until_replaced_by_a_declared_release_and_native_grant() {
    let mut lab = Lab::new();
    let staged = lab.stage(0, json!(["workspace.summary"]));
    let preview = lab.mount(&staged, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    let token = lab.mount(&active, "widget", false).unwrap();
    let saved = lab
        .call(
            &token,
            "storage.write",
            json!({"expected_revision":0,"value":42}),
        )
        .unwrap();
    lab.host
        .widgets
        .store(&lab.host.home)
        .unwrap()
        .retire_source_fixture("clock", NAME);
    let Lab { host, _dir, .. } = lab;
    drop(host);
    let mut lab = Lab::open(_dir);
    lab.host.widgets.private.fixture(fixture);
    let old = lab.send(json!({"action":"catalog"})).unwrap()["items"][0].clone();
    assert_eq!(old["grants"], json!(["storage"]));
    assert!(old["active"].get("release_digest").is_none());
    let token = lab.mount(&old, "widget", false).unwrap();
    let unavailable = lab.call(&token, "data.read", json!({"name":NAME})).unwrap();
    assert_eq!(unavailable["reason"], "unavailable");
    assert!(unavailable["data"].is_null());
    let mut read = json!({"action":"private_read","token":token,"id":"clock",
        "version":old["active"]["version"],"generation":old["generation"],
        "release_digest":"0".repeat(64),"name":NAME,"fields":["open","count"],
        "url":ENDPOINT,"credential_revision":REVISION,"bearer":sample()});
    assert!(lab.send(read.clone()).is_err());
    assert!(lab.host.widgets.broker.is_none());
    let proposal = stage(&mut lab, old["revision"].as_u64().unwrap());
    let preview = lab.mount(&proposal, "widget", true).unwrap();
    let current = lab.commit(&preview, true).unwrap();
    let token = lab.mount(&current, "widget", false).unwrap();
    assert_eq!(current["grants"], json!(["storage"]));
    assert_eq!(lab.call(&token, "storage.read", json!({})).unwrap(), saved);
    read["token"] = token.into();
    assert!(lab.send(read.clone()).is_err());
    read["version"] = current["active"]["version"].clone();
    read["generation"] = current["generation"].clone();
    read["release_digest"] = current["active"]["release_digest"].clone();
    let poll = start(&mut lab, &read);
    assert!(result(&mut lab, &poll)["data"].is_object());
    lab.manage(&current, json!({"op":"remove"})).unwrap();
    assert!(lab.send(read).is_err());
}
