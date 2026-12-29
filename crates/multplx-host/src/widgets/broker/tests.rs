use super::*;
use std::fs;
use std::sync::mpsc;

impl Broker {
    // Join the actual broker workers so native tests don't have to poll.
    pub(crate) fn complete_fixture_read(&mut self) {
        let [entry] = self.entries.as_mut_slice() else {
            panic!("expected one source");
        };
        entry.complete(Instant::now());
        // Advance only the local validation debounce, preserving the real
        // upstream cooldown and the single-use permit issued by the worker.
        entry.check_after = Instant::now();
    }
}

fn visible() -> Arc<AtomicBool> {
    Arc::new(AtomicBool::new(true))
}

const URL: &str = "https://api.example.org/weather?city=denver";

#[test]
fn counts_are_live_projected_and_rejected_if_unavailable_or_unmounted() {
    let mut broker = Broker::default();
    let live = visible();
    let counts = json!({"agents":1,"active":0,"projects":0,"pending":0,"private":"ignored"});
    let mut read = |value| broker.read("one", "workspace.summary", None, value, None, &live);
    let first = read(Some(counts.clone()));
    assert_eq!(
        first["data"],
        json!({"agents":1,"active":0,"projects":0,"pending":0})
    );
    assert!(first["asOf"].is_u64());
    assert_eq!(first["stale"], false);
    assert_eq!(read(Some(counts.clone()))["version"], first["version"]);
    let mut changed = counts.clone();
    changed["active"] = json!(1);
    assert_ne!(read(Some(changed))["version"], first["version"]);
    assert!(read(None)["data"].is_null());
    live.store(false, Ordering::Release);
    assert_eq!(read(Some(counts))["version"], 0);
    assert!(broker.entries.is_empty());
}

#[test]
fn frame_cannot_supply_an_endpoint_override_or_an_unknown_source() {
    let mut broker = Broker::default();
    let live = visible();
    for (name, url) in [
        ("git.changes", None),
        ("git.changes", Some(URL)),
        ("retired.items", Some(URL)),
        ("retired.items", None),
        ("workspace.summary", Some(URL)),
        ("public.weather", None),
        ("public.0", Some(URL)),
        ("public.weather", Some("https://127.0.0.1/")),
        ("workspace.read", None),
        ("mcp.call", None),
        ("git.status", None),
        ("https://example.org/", None),
    ] {
        let reply = broker.read("one", name, None, None, url, &live);
        assert!(reply["error"].is_string() && reply["data"].is_null());
        let reason = if name == "git.changes" && url.is_none() {
            "project"
        } else {
            "unavailable"
        };
        assert_eq!(reply["reason"], reason);
    }
    let retired = broker.read(
        "one",
        "retired.items",
        None,
        Some(json!({"count":12})),
        None,
        &live,
    );
    assert_eq!(retired, unknown_source());
    assert_eq!(retired["version"], 0);
    assert!(!retired.to_string().contains("retired.items"));
    assert!(broker.entries.is_empty());
}

#[test]
fn shared_public_flight_survives_one_unmount_and_delivers_only_to_live_readers() {
    let mut broker = Broker::default();
    let (first, second) = (visible(), visible());
    let mut entry = Entry::new(Source::Public(URL.into()), Instant::now());
    assert!(entry.viewers.admit(&first));
    let (tx, rx) = mpsc::channel();
    let worker = std::thread::spawn(move || {
        (
            rx.recv_timeout(Duration::from_secs(5)).unwrap(),
            Instant::now(),
            Dispatch::Checking,
        )
    });
    let id = worker.thread().id();
    entry.job = Some(worker);
    broker.entries.push(entry);
    let read = |broker: &mut Broker, name, viewer| {
        broker.read("other", name, None, None, Some(URL), viewer)
    };
    for _ in 0..2 {
        assert_eq!(
            read(&mut broker, "public.another", &second),
            json!({"retry_after_ms":500})
        );
        assert_eq!(broker.entries.len(), 1);
        assert_eq!(broker.entries[0].job.as_ref().unwrap().thread().id(), id);
    }
    first.store(false, Ordering::Release);
    broker.prune();
    assert!(broker.entries[0].viewers.any());
    tx.send(Ok(Some((json!({"forecast":"sun"}), 1)))).unwrap();
    broker.entries[0].complete(Instant::now());
    assert_eq!(read(&mut broker, "public.weather", &first)["version"], 0);
    let result = read(&mut broker, "public.another", &second);
    assert_eq!(result["data"], json!({"forecast":"sun"}));
    assert!(result["retry_after_ms"].as_u64().unwrap() > 290000);
    assert!(broker.entries[0].job.is_none());
}

#[test]
fn unmounted_flight_cannot_be_revived_by_a_new_subscriber() {
    let now = Instant::now();
    let mut entry = Entry::new(Source::Public(URL.into()), now);
    let viewer = visible();
    assert!(entry.viewers.admit(&viewer));
    let before = entry.viewers.clone();
    let (tx, rx) = mpsc::channel();
    entry.job = Some(std::thread::spawn(move || {
        (
            rx.recv_timeout(Duration::from_secs(5)).unwrap(),
            Instant::now(),
            Dispatch::Checking,
        )
    }));
    viewer.store(false, Ordering::Release);
    assert!(entry.keep(now));
    let after = visible();
    assert!(entry.viewers.admit(&after));
    assert!(!before.any());
    tx.send(Ok(Some((json!({"late":true}), 300)))).unwrap();
    entry.complete(now);
    assert!(entry.snapshot.is_none() && entry.job.is_none());
    assert!(entry.read(now, &after, false)["error"].is_string());
    assert!(!entry.keep(now + RETAIN));
}

#[test]
fn failures_apply_rate_limits_expire_stale_public_data_and_stop_on_denial() {
    let now = Instant::now();
    let viewer = visible();
    let mut entry = Entry::new(Source::Public(URL.into()), now);
    entry.finish(Ok((json!({"items":[]}), 1)), now);
    assert_eq!(entry.next, now + Duration::from_secs(300));
    entry.finish(Err(Failure::retry(FAILED)), now);
    let stale = entry.read(now, &viewer, false);
    assert_eq!(stale["data"], json!({"items":[]}));
    assert_eq!(stale["stale"], true);
    entry.finish(Err(Failure::retry(FAILED)), now);
    assert_eq!(entry.next, now + Duration::from_secs(600));
    entry.finish(
        Err(Failure {
            after: 7200,
            ..Failure::retry(FAILED)
        }),
        now,
    );
    assert_eq!(entry.next, now + Duration::from_secs(7200));
    assert!(entry.keep(now + RETAIN));
    assert!(entry.snapshot.is_none());
    entry.finish(Err(Failure::stop(FAILED)), now);
    assert_eq!(
        entry.read(now + Duration::from_secs(900), &viewer, true)["version"],
        0
    );
    assert!(entry.job.is_none());
    entry.finish(Ok((json!("large".repeat(MAX_JSON)), 1)), now);
    assert!(entry.snapshot.is_none() && entry.error.unwrap().stop);
}

#[test]
fn caps_concurrent_work_and_admission_without_an_unbounded_queue() {
    let mut broker = Broker::default();
    let live = visible();
    let now = Instant::now();
    let mut releases = vec![];
    for n in 0..MAX_ENTRIES {
        let mut entry = Entry::new(Source::Public(format!("{URL}{n}")), now);
        assert!(entry.viewers.admit(&live));
        if n < MAX_JOBS {
            let (tx, rx) = mpsc::channel();
            releases.push(tx);
            entry.job = Some(std::thread::spawn(move || {
                (
                    rx.recv_timeout(Duration::from_secs(5)).unwrap(),
                    Instant::now(),
                    Dispatch::Checking,
                )
            }));
        }
        broker.entries.push(entry);
    }
    assert_eq!(
        broker.read(
            "one",
            "public.a",
            None,
            None,
            Some(&format!("{URL}5")),
            &live
        )["error"],
        BUSY
    );
    assert_eq!(
        broker.read("one", "public.a", None, None, Some(URL), &live)["error"],
        BUSY
    );
    assert_eq!(broker.entries.len(), MAX_ENTRIES);
    for (index, release) in releases.into_iter().enumerate() {
        release.send(Err(Failure::retry(BUSY))).unwrap();
        broker.entries[index].complete(now);
    }
    let viewers = Viewers::default();
    let readers = (0..MAX_READERS).map(|_| visible()).collect::<Vec<_>>();
    assert!(readers.iter().all(|live| viewers.admit(live)));
    assert!(!viewers.admit(&visible()));
}

#[test]
fn verified_git_rechecks_the_registered_checkout_off_thread_after_remount() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().canonicalize().unwrap();
    let checkout = root.join("checkout");
    fs::create_dir(&checkout).unwrap();
    let git = crate::projects::git().unwrap();
    let run = |args: &[&str]| git.run(&checkout, args).unwrap();
    run(&["init", "-q"]);
    fs::write(checkout.join("keep"), "original").unwrap();
    fs::write(checkout.join("delete"), "delete").unwrap();
    run(&["add", "."]);
    run(&[
        "-c",
        "user.name=Fixture",
        "-c",
        "user.email=fixture@example.org",
        "commit",
        "-qm",
        "base",
    ]);
    fs::write(checkout.join("keep"), "changed").unwrap();
    fs::write(checkout.join("new\nname"), "new").unwrap();
    fs::remove_file(checkout.join("delete")).unwrap();
    run(&["add", "-A"]);
    fs::write(checkout.join("untracked"), "ignored").unwrap();
    let before = fs::read(checkout.join(".git/index")).unwrap();
    let project =
        multplx_domain::project_registry::inspect_checkout_with_git(&checkout, &git).unwrap();
    let mut broker = Broker::default();
    let live = visible();
    let read =
        |broker: &mut Broker| broker.read("one", "git.changes", Some(&project), None, None, &live);
    assert_eq!(read(&mut broker), json!({"retry_after_ms":500}));
    broker.entries[0].complete(Instant::now());
    let expected = json!({"staged":3,"added":1,"deleted":1,"modified":1,"other":0});
    assert_eq!(read(&mut broker)["data"], expected);
    assert_eq!(fs::read(checkout.join(".git/index")).unwrap(), before);
    live.store(false, Ordering::Release);
    broker.prune();
    let reopened = visible();
    let read = |broker: &mut Broker| {
        broker.read("one", "git.changes", Some(&project), None, None, &reopened)
    };
    let next = broker.entries[0].next;
    broker.entries[0].check_after = Instant::now();
    assert_eq!(read(&mut broker), json!({"retry_after_ms":500}));
    broker.entries[0].complete(Instant::now());
    assert_eq!(read(&mut broker)["data"], expected);
    assert_eq!(broker.entries[0].next, next);
    run(&["config", "filter.untrusted.clean", "false"]);
    assert!(git::fetch(&project, &|| false).is_err());
    fs::rename(&checkout, root.join("moved")).unwrap();
    std::os::unix::fs::symlink(root.join("moved"), &checkout).unwrap();
    broker.entries[0].check_after = Instant::now();
    assert_eq!(read(&mut broker), json!({"retry_after_ms":500}));
    broker.entries[0].complete(Instant::now());
    assert!(read(&mut broker)["error"].is_string());
    assert!(broker.entries[0].snapshot.is_none());
}

#[test]
fn repeated_cancelled_checks_are_bounded_and_preserve_cached_deadlines() {
    let now = Instant::now();
    let mut entry = Entry::new(Source::Public(URL.into()), now);
    let live = visible();
    let deadline = entry.next;
    for delay in [500, 1000, 2000, 30_000, 30_000] {
        entry.cancel(now, Dispatch::Checking);
        assert_eq!(entry.next, deadline);
        assert_eq!(entry.check_after, now + Duration::from_millis(delay));
        let reply = entry.read(now, &live, true);
        assert_eq!(reply["retry_after_ms"], delay);
        assert!(reply["data"].is_null() && entry.job.is_none());
        assert_eq!(reply.get("error").is_some(), delay == 30000);
    }
    entry.finish(Ok((json!({"items":[]}), 300)), now);
    let next = entry.next;
    entry.cancel(now, Dispatch::Checking);
    assert_eq!(entry.next, next);
}

#[test]
fn interrupted_public_read_after_submission_charges_the_full_refresh_interval() {
    let mut broker = Broker::default();
    let first = visible();
    let reopened = visible();
    let now = Instant::now();
    let mut entry = Entry::new(Source::Public(URL.into()), now);
    assert!(entry.viewers.admit(&first));
    let (tx, rx) = mpsc::channel();
    entry.job = Some(std::thread::spawn(move || {
        rx.recv_timeout(Duration::from_secs(5)).unwrap();
        (
            Ok(Some((json!({"late":true}), 300))),
            Instant::now(),
            Dispatch::Submitted,
        )
    }));
    broker.entries.push(entry);
    let read =
        |broker: &mut Broker| broker.read("one", "public.data", None, None, Some(URL), &reopened);
    first.store(false, Ordering::Release);
    broker.prune();
    assert_eq!(read(&mut broker), json!({"retry_after_ms":500}));
    let submitted = Instant::now();
    tx.send(()).unwrap();
    broker.complete_fixture_read();
    let reply = read(&mut broker);
    assert!(reply["data"].is_null());
    assert_eq!(reply["reason"], "unavailable");
    assert!(broker.entries[0].next >= submitted + Duration::from_secs(300));
    assert!(broker.entries[0].job.is_none());
}

#[test]
fn public_cache_uses_the_exact_declared_endpoint_even_across_reused_names() {
    let mut broker = Broker::default();
    let live = visible();
    let now = Instant::now();
    for (url, id) in [(URL, 1), ("https://api.example.org/weather?city=paris", 2)] {
        let mut entry = Entry::new(Source::Public(url.into()), now);
        entry.finish(Ok((json!({"id":id}), 300)), now);
        broker.entries.push(entry);
        let result = broker.read("one", "public.data", None, None, Some(url), &live);
        assert_eq!(result["data"]["id"], id);
    }
    let retired = broker.read("one", "old.data", None, None, Some(URL), &live);
    assert_eq!(retired, unknown_source());
    assert_eq!(broker.entries.len(), 2);
    assert!(broker.entries.iter().all(|e| e.job.is_none()));
}
