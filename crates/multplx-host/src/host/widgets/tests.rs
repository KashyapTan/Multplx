use super::*;

mod private_reads;

struct Lab {
    host: Host,
    viewer: Option<String>,
    _dir: tempfile::TempDir,
}

impl Lab {
    fn new() -> Self {
        Self::open(tempfile::tempdir().unwrap())
    }

    fn open(dir: tempfile::TempDir) -> Self {
        let host = Host::open(&dir.path().join("workspace")).unwrap();
        let mut lab = Self {
            host,
            viewer: None,
            _dir: dir,
        };
        let hello = Request::decode(
            &serde_json::to_vec(&json!({"v":VERSION,"op":"hello","id":"hello"})).unwrap(),
        )
        .unwrap();
        assert!(matches!(
            lab.host.handle(&hello),
            Ok(Reply::Snapshot { .. })
        ));
        lab
    }

    fn broker(&mut self) -> &mut Broker {
        self.host.widgets.broker.as_mut().unwrap()
    }

    fn target(&self) -> &Target {
        let state = self.host.store.state();
        &state.chats[state.selected_session()].agent.target
    }

    fn wire(&self, request: Value) -> Vec<u8> {
        serde_json::to_vec(&json!({
            "v":VERSION, "op":"settings", "id":"native-widget", "target":self.target(),
            "action":{"kind":"widgets","request":request,"viewer":self.viewer}
        }))
        .unwrap()
    }

    // All native paths enter through actual protocol decoding and host routing.
    fn send(&mut self, request: Value) -> ResultValue {
        let req = Request::decode(&self.wire(request))?;
        let reply = self.host.handle(&req).map_err(|e| e.1)?;
        let Reply::Settings { value, .. } = reply else {
            panic!("wrong reply type")
        };
        if value["ok"] == true {
            Ok(value["value"].clone())
        } else {
            Err(value["error"].as_str().unwrap().into())
        }
    }

    fn stage(&mut self, expected: u64, permissions: Value) -> Value {
        let mut args = json!({
            "request_id":format!("stage-{expected}"), "expected_revision":expected,
            "manifest":{"id":"clock","name":"Clock","sdkVersion":1,
                "surfaces":["widget","expanded","window","sidebar"],"permissions":permissions},
            "html":format!("<p>Test code {expected}</p>"), "source":"private source"
        });
        if contains(&permissions, "public.weather") {
            args["manifest"]["sources"] = json!([{"name":"public.weather",
                "url":"https://api.example.org/weather?city=denver"}]);
        }
        let item = self
            .host
            .widgets
            .store(&self.host.home)
            .unwrap()
            .stage("owner", args)
            .unwrap();
        self.host.widgets.changed();
        item
    }

    fn manage(&mut self, item: &Value, mut op: Value) -> ResultValue {
        op["id"] = item["id"].clone();
        op["expected_revision"] = item["revision"].clone();
        self.send(json!({"action":"manage","request":op}))
    }

    fn mount(&mut self, item: &Value, surface: &str, preview: bool) -> Result<String, String> {
        let token = self.start(item, surface, preview)?;
        if !preview {
            self.send(json!({"action":"live_ready","token":token}))?;
        }
        Ok(token)
    }

    fn start(&mut self, item: &Value, surface: &str, preview: bool) -> Result<String, String> {
        let mounted = self.send(json!({"action":"mount","id":item["id"],
            "revision":item["revision"],"surface":surface,"preview":preview}))?;
        assert!(mounted.get("source").is_none());
        assert!(mounted["html"].as_str().unwrap().contains("Test code"));
        assert_eq!(mounted["preview"], preview);
        if preview {
            assert_eq!(mounted["grants"], json!(["storage"]));
        }
        assert_eq!(mounted["generation"], item["generation"]);
        assert_eq!(mounted["revision"], item["revision"]);
        Ok(mounted["token"].as_str().unwrap().into())
    }

    fn commit(&mut self, token: &str, ok: bool) -> ResultValue {
        self.send(json!({"action":"preview_result","token":token,"ok":ok}))
    }

    fn call(&mut self, token: &str, method: &str, args: Value) -> ResultValue {
        let value = self.send(json!({"action":"call","token":token,"method":method,
            "args_json":args.to_string()}))?;
        Ok(serde_json::from_str(value["result_json"].as_str().unwrap()).unwrap())
    }

    fn install(&mut self) -> (Value, String) {
        let staged = self.stage(0, json!(["storage"]));
        let preview = self.mount(&staged, "widget", true).unwrap();
        let active = self.commit(&preview, true).unwrap();
        let token = self.mount(&active, "widget", false).unwrap();
        (active, token)
    }
}

#[test]
fn only_the_current_native_target_can_request_widget_authority() {
    let mut lab = Lab::new();
    assert_eq!(lab.host.snapshot().widget_revision, Some(0));
    assert_eq!(lab.host.snapshot().widget_error, None);
    assert_eq!(lab.host.snapshot_for(MAIN).widget_revision, None);
    assert_eq!(
        lab.send(json!({"action":"catalog"})).unwrap(),
        json!({"revision":0,"items":[]})
    );
    assert!(lab.host.widgets.store.is_none());
    for request in [
        json!({"action":"grant","id":"clock"}),
        json!({"action":"catalog","grants":["storage"]}),
        json!({"action":"connect_source","id":"clock","version":1,"generation":1}),
        json!({"action":"call","token":"t","method":"agent.draft","args_json":"{}","id":"clock"}),
        json!({"action":"call","token":"t","method":"agent.draft","args_json":"a".repeat(128*1024+1)}),
        json!({"action":"manage","request":{"data":"x".repeat(4097)}}),
        json!({"action":"mount","id":"clock","revision":0,"surface":"widget","preview":false,"version":1}),
        json!({"action":"runtime_error","token":"t","error":"user data"}),
    ] {
        assert!(Request::decode(&lab.wire(request)).is_err());
    }
    let wire = lab.wire(
        json!({"action":"call","token":"private","method":"storage.write","args_json":"secret"}),
    );
    let mut request = Request::decode(&wire).unwrap();
    let original = Request {
        v: VERSION,
        id: request.id.clone(),
        command: Command::Settings {
            target: lab.target().clone(),
            action: SettingsAction::Application {
                request: Box::new(crate::application::Request::Decide {
                    id: "review".into(),
                    allow: true,
                }),
            },
        },
    };
    let config = lab.host.store.state().application.clone();
    assert!(matches!(
        lab.host.handle_approved(&request, &original, Some(config)),
        Err(Fault("invalid_request", _))
    ));
    let debug = format!("{request:?}");
    assert!(!debug.contains("private") && !debug.contains("secret"));
    let Command::Settings { target, .. } = &mut request.command else {
        unreachable!()
    };
    target.epoch += 1;
    assert!(matches!(
        lab.host.handle(&request),
        Err(Fault("stale_target", _))
    ));
    for op in [
        "activate",
        "fail",
        "live_ready",
        "runtime_error",
        "stage",
        "grant",
        "approve",
        "reject",
        "share",
    ] {
        assert_eq!(
            lab.send(json!({"action":"manage","request":{"op":op,"id":"clock"}}))
                .unwrap_err(),
            DENIED
        );
    }
    assert!(
        lab.send(
            json!({"action":"manage","request":{"op":"select_project","project_id":"unknown"}})
        )
        .is_err()
    );
}

#[test]
fn staging_preserves_live_access_until_exact_preview_activation() {
    let mut lab = Lab::new();
    let cursor = lab.host.store.cursor();
    // A widget with no optional capabilities still has private persistence.
    let first = lab.stage(0, json!([]));
    assert_eq!(first["state"], "staging");
    assert!(lab.mount(&first, "widget", false).is_err());
    assert!(lab.mount(&first, "composer", true).is_err());
    let preview = lab.mount(&first, "widget", true).unwrap();
    let competing = lab.mount(&first, "expanded", true).unwrap();
    assert!(
        lab.call(
            &preview,
            "storage.write",
            json!({"expected_revision":0,"value":1})
        )
        .is_err()
    );
    assert!(
        lab.call(&preview, "data.read", json!({"name":"workspace.summary"}))
            .is_err()
    );
    assert!(
        lab.send(json!({"action":"runtime_error","token":preview}))
            .is_err()
    );
    let active = lab.commit(&preview, true).unwrap();
    assert_eq!(active["grants"], json!(["storage"]));
    assert!(lab.commit(&competing, true).is_err());
    assert!(lab.commit(&preview, true).is_err());
    assert!(lab.mount(&first, "widget", false).is_err());
    let token = lab.mount(&active, "widget", false).unwrap();
    assert!(lab.commit(&token, true).is_err());
    let other = lab.mount(&active, "window", false).unwrap();
    assert_ne!(token, other);
    let revision = lab.host.widgets.revision;
    let write =
        json!({"expected_revision":0,"value":{"first_item":1,"firstItem":2,"userID":"abc"}});
    let saved = lab.call(&token, "storage.write", write.clone()).unwrap();
    assert_eq!(saved["value"], write["value"]);
    assert!(lab.call(&token, "storage.write", write).is_err());
    assert_eq!(lab.call(&other, "storage.read", json!({})).unwrap(), saved);
    assert_eq!(lab.host.widgets.revision, revision);
    let staged = lab.stage(active["revision"].as_u64().unwrap(), json!(["storage"]));
    let next = lab.mount(&staged, "widget", true).unwrap();
    assert_eq!(lab.call(&next, "storage.read", json!({})).unwrap(), saved);
    let failed = lab.commit(&next, false).unwrap();
    assert_eq!(failed["active"], active["active"]);
    assert_eq!(lab.call(&token, "storage.read", json!({})).unwrap(), saved);
    let improved = lab.stage(failed["revision"].as_u64().unwrap(), json!(["storage"]));
    let ready = lab.mount(&improved, "widget", true).unwrap();
    let activated = lab.commit(&ready, true).unwrap();
    assert!(lab.call(&token, "storage.read", json!({})).is_err());
    assert!(lab.call(&other, "storage.read", json!({})).is_err());
    let fresh = lab.mount(&activated, "expanded", false).unwrap();
    assert_eq!(lab.call(&fresh, "storage.read", json!({})).unwrap(), saved);
    assert_eq!(lab.host.store.cursor(), cursor);
    let snapshot = serde_json::to_string(&lab.host.snapshot()).unwrap();
    assert!(!snapshot.contains("Test code") && !snapshot.contains("private source"));
    assert!(!snapshot.contains(&fresh) && !snapshot.contains("first_item"));
    let catalog = lab.send(json!({"action":"catalog"})).unwrap();
    assert_eq!(catalog["revision"], lab.host.widgets.revision);
    assert!(!catalog.to_string().contains("Test code"));
}

#[test]
fn automatic_updates_wait_for_preview_and_live_readiness_and_respect_revocation() {
    let mut lab = Lab::new();
    let (active, token) = lab.install();
    let rights = json!([
        "storage",
        "agent.draft",
        "notifications.propose",
        "window.open",
        "workspace.summary",
        "public.weather"
    ]);
    let candidate = lab.stage(active["revision"].as_u64().unwrap(), rights);
    assert_eq!(candidate["state"], "staging");
    assert!(
        lab.call(&token, "agent.draft", json!({"text":"try"}))
            .is_err()
    );
    let preview = lab.mount(&candidate, "widget", true).unwrap();
    assert!(
        lab.call(&preview, "agent.draft", json!({"text":"try"}))
            .is_err()
    );
    assert!(lab.call(&token, "storage.read", json!({})).is_ok());
    let active = lab.commit(&preview, true).unwrap();
    let visible = lab.start(&active, "widget", false).unwrap();
    assert!(
        lab.call(&visible, "agent.draft", json!({"text":"too soon"}))
            .is_err()
    );
    lab.send(json!({"action":"live_ready","token":visible}))
        .unwrap();
    let flag = lab.host.widgets.mounts[&visible].live.clone();
    assert_eq!(
        lab.host.widgets.mounts[&visible].sources["public.weather"],
        "https://api.example.org/weather?city=denver"
    );
    for (method, args) in [
        ("window.open", json!({})),
        ("agent.draft", json!({"text":"Draft\nfor review"})),
        ("notifications.propose", json!({"text":"Notice"})),
    ] {
        assert_eq!(lab.call(&visible, method, args.clone()).unwrap(), args);
    }
    for (method, args) in [
        ("window.open", json!({"url":"file:///"})),
        ("agent.draft", json!({"text":"draft","send":true})),
        ("notifications.propose", json!({"text":"x".repeat(1025)})),
        ("notifications.propose", json!({"text":"\u{0}"})),
        (
            "data.read",
            json!({"name":"public.weather","url":"file:///"}),
        ),
        ("data.read", json!({"name":"public.unknown"})),
        ("data.read", json!({"name":"git.changes"})),
        ("data.read", json!({"name":"unknown.source"})),
        ("data.read", json!({"name":"storage"})),
        ("data.read", json!(null)),
        ("active", json!({})),
    ] {
        assert!(lab.call(&visible, method, args).is_err());
    }
    assert!(lab.host.widgets.broker.is_none());
    let summary = lab
        .call(&visible, "data.read", json!({"name":"workspace.summary"}))
        .unwrap();
    assert_eq!(
        summary["data"],
        json!({"agents":1,"active":0,"projects":0,"pending":0})
    );
    let revoked = lab.manage(&active, json!({"op":"revoke"})).unwrap();
    assert!(!flag.load(Ordering::Acquire));
    assert!(
        lab.call(&visible, "agent.draft", json!({"text":"old"}))
            .is_err()
    );
    let fresh = lab.mount(&revoked, "widget", false).unwrap();
    assert!(
        lab.call(&fresh, "agent.draft", json!({"text":"new"}))
            .is_err()
    );
    assert!(lab.host.widgets.mounts[&fresh].sources.is_empty());
}

#[test]
fn unmount_runtime_errors_disabling_and_placement_are_independent() {
    let mut lab = Lab::new();
    let (active, token) = lab.install();
    let second = lab.mount(&active, "widget", false).unwrap();
    assert!(
        lab.send(json!({"action":"unmount","token":token}))
            .unwrap()
            .is_null()
    );
    assert!(lab.call(&token, "storage.read", json!({})).is_err());
    let op = json!({"action":"runtime_error","token":second});
    assert_eq!(lab.send(op.clone()).unwrap(), Value::Null);
    assert!(lab.send(op).is_err());
    let item = lab.send(json!({"action":"catalog"})).unwrap()["items"][0].clone();
    assert!(item["error"].is_string());
    assert_eq!(item["generation"], active["generation"]);
    let current = lab.mount(&item, "widget", false).unwrap();
    let placed = lab
        .manage(&item, json!({"op":"place","placements":["sidebar"]}))
        .unwrap();
    assert!(lab.call(&current, "storage.read", json!({})).is_err());
    assert!(lab.mount(&placed, "widget", false).is_err());
    let side = lab.mount(&placed, "sidebar", false).unwrap();
    let disabled = lab.manage(&placed, json!({"op":"disable"})).unwrap();
    assert!(lab.call(&side, "storage.read", json!({})).is_err());
    assert!(lab.mount(&disabled, "sidebar", false).is_err());
    let enabled = lab.manage(&disabled, json!({"op":"enable"})).unwrap();
    let token = lab.mount(&enabled, "sidebar", false).unwrap();
    assert_eq!(
        lab.manage(&enabled, json!({"op":"remove"})).unwrap(),
        Value::Null
    );
    assert!(lab.call(&token, "storage.read", json!({})).is_err());
}

#[test]
fn leases_are_bounded_and_cannot_survive_session_navigation_or_shutdown() {
    let mut lab = Lab::new();
    let staged = lab.stage(0, json!(["storage"]));
    let expired = lab.mount(&staged, "widget", true).unwrap();
    lab.host.widgets.mounts.get_mut(&expired).unwrap().created -= PENDING_LIFETIME;
    assert_eq!(lab.commit(&expired, true).unwrap_err(), EXPIRED);
    let token = lab.mount(&staged, "widget", true).unwrap();
    let active = lab.commit(&token, true).unwrap();
    let token = lab.mount(&active, "widget", false).unwrap();
    let mount = lab.host.widgets.mounts.get_mut(&token).unwrap();
    let mut turned = mount.target.clone();
    turned.execution_id = "new".into();
    turned.turn_id = Some("turn".into());
    turned.session_id = Some("provider".into());
    assert!(mount.current(&turned, Instant::now()));
    turned.revision += 1;
    assert!(!mount.current(&turned, Instant::now()));
    assert!(!mount.current(&mount.target, mount.last_used + IDLE_LIFETIME));
    mount.calls = 64;
    assert!(mount.admit().is_err());
    mount.interval -= Duration::from_secs(1);
    mount.admit().unwrap();
    for _ in 1..LIMIT {
        lab.mount(&active, "widget", false).unwrap();
    }
    assert!(lab.mount(&active, "widget", false).is_err());
    let nav = Request {
        v: VERSION,
        id: "session".into(),
        command: Command::CreateWorkspaceSession {
            target: lab.target().clone(),
            expected_workspace_session_id: MAIN.into(),
        },
    };
    lab.host.handle(&nav).unwrap_or_else(|e| panic!("{}", e.1));
    assert!(lab.host.widgets.mounts.is_empty());
    assert!(lab.call(&token, "storage.read", json!({})).is_err());
    let another = lab.mount(&active, "widget", false).unwrap();
    let live = lab.host.widgets.mounts[&another].live.clone();
    lab.host.widgets.shutdown();
    assert!(!live.load(Ordering::Acquire));
}

#[test]
fn reopening_recovers_the_registry_but_never_render_authority() {
    let mut lab = Lab::new();
    let (_, token) = lab.install();
    let saved = lab
        .call(
            &token,
            "storage.write",
            json!({"expected_revision":0,"value":7}),
        )
        .unwrap();
    let catalog = lab.send(json!({"action":"catalog"})).unwrap();
    let Lab {
        host, _dir: dir, ..
    } = lab;
    drop(host);
    let mut recovered = Lab::open(dir);
    assert_eq!(
        recovered.host.snapshot().widget_revision,
        catalog["revision"].as_u64()
    );
    assert!(recovered.call(&token, "storage.read", json!({})).is_err());
    assert_eq!(
        recovered.send(json!({"action":"catalog"})).unwrap(),
        catalog
    );
    let fresh = recovered
        .mount(&catalog["items"][0], "widget", false)
        .unwrap();
    assert_eq!(
        recovered.call(&fresh, "storage.read", json!({})).unwrap(),
        saved
    );

    // Simulate a damaged auxiliary store in a disposable home. Chat and the
    // original bytes must remain available for recovery.
    let Lab {
        host, _dir: dir, ..
    } = recovered;
    let path = host.home.join("artifacts/widgets/catalog.sqlite3");
    drop(host);
    assert!(path.is_file());
    let damaged = b"incompatible widget database";
    std::fs::write(&path, damaged).unwrap();
    let mut isolated = Lab::open(dir);
    assert!(isolated.host.snapshot().widget_error.is_some());
    assert_eq!(isolated.host.snapshot_for(MAIN).widget_error, None);
    assert!(isolated.send(json!({"action":"catalog"})).is_err());
    assert_eq!(std::fs::read(path).unwrap().as_slice(), damaged);
    assert_eq!(
        isolated.host.snapshot().agents[0].target.conversation_id,
        MAIN
    );
}

#[test]
fn retired_sources_stay_offline_and_do_not_break_a_saved_widget() {
    let mut lab = Lab::new();
    let staged = lab.stage(0, json!(["workspace.summary"]));
    let preview = lab.mount(&staged, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    let token = lab.mount(&active, "widget", false).unwrap();
    let saved = lab
        .call(
            &token,
            "storage.write",
            json!({"expected_revision":0,"value":{"count":3}}),
        )
        .unwrap();
    lab.host
        .widgets
        .store(&lab.host.home)
        .unwrap()
        .retire_source_fixture("clock", "legacy.metrics");
    let Lab {
        host, _dir: dir, ..
    } = lab;
    drop(host);

    let mut lab = Lab::open(dir);
    let item = lab.send(json!({"action":"catalog"})).unwrap()["items"][0].clone();
    assert!(!contains(&item["grants"], "legacy.metrics"));
    let token = lab.start(&item, "widget", false).unwrap();
    let query = json!({"name":"legacy.metrics"});
    assert!(lab.call(&token, "data.read", query.clone()).is_err());
    lab.send(json!({"action":"live_ready","token":token}))
        .unwrap();
    let unavailable = lab.call(&token, "data.read", query).unwrap();
    assert_eq!(unavailable["reason"], "unavailable");
    assert_eq!(unavailable["version"], 0);
    assert!(unavailable["data"].is_null());
    assert!(unavailable["retry_after_ms"].is_u64());
    for args in [
        json!({"name":"legacy.undeclared"}),
        json!({"name":"legacy.metrics","url":"https://example.invalid"}),
        json!({"name":"workspace.summary"}),
    ] {
        assert!(lab.call(&token, "data.read", args).is_err());
    }
    assert!(lab.host.widgets.broker.is_none());
    assert_eq!(lab.call(&token, "storage.read", json!({})).unwrap(), saved);

    let repair = lab.stage(
        item["revision"].as_u64().unwrap(),
        json!(["workspace.summary"]),
    );
    let preview = lab.mount(&repair, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    let current = lab.mount(&active, "widget", false).unwrap();
    assert_eq!(
        lab.call(&current, "storage.read", json!({})).unwrap(),
        saved
    );
    assert!(
        lab.call(&current, "data.read", json!({"name":"legacy.metrics"}))
            .is_err()
    );
    assert_eq!(
        lab.call(&current, "data.read", json!({"name":"workspace.summary"}))
            .unwrap()["data"]["agents"],
        1
    );
    assert!(
        lab.manage(&active, json!({"op":"remove"}))
            .unwrap()
            .is_null()
    );
}

#[test]
fn git_grants_bind_the_reviewed_checkout_and_deny_a_missing_registration() {
    let mut lab = Lab::new();
    let source = lab._dir.path().canonicalize().unwrap().join("project");
    std::fs::create_dir(&source).unwrap();
    let git = crate::projects::git().unwrap();
    git.run(&source, &["init", "-b", "main"]).unwrap();
    git.run(
        &source,
        &[
            "-c",
            "user.name=Fixture",
            "-c",
            "user.email=test@example.invalid",
            "commit",
            "--allow-empty",
            "-m",
            "seed",
        ],
    )
    .unwrap();
    let mut state = lab.host.store.state().clone();
    let checkout = state.projects.add(&lab.host.home, &source).unwrap();
    lab.host.store.commit(state).unwrap();
    // Even with one registered checkout, an unbound author cannot pick it
    // implicitly. The widget and its storage remain usable without Git.
    let ready = lab.stage(0, json!(["git.changes"]));
    let preview = lab.mount(&ready, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    let unbound = lab.mount(&active, "widget", false).unwrap();
    assert!(lab.call(&unbound, "storage.read", json!({})).is_ok());
    let missing = lab
        .call(&unbound, "data.read", json!({"name":"git.changes"}))
        .unwrap();
    assert_eq!(missing["reason"], "project");
    assert_eq!(missing["version"], 0);
    assert!(missing["data"].is_null());
    assert!(lab.host.widgets.broker.is_none());
    let mut select = json!({"op":"select_project","version":active["active"]["version"],
        "project_id":"unknown"});
    assert!(lab.manage(&active, select.clone()).is_err());
    let revoked = lab.manage(&active, json!({"op":"revoke"})).unwrap();
    let blocked = lab.mount(&revoked, "widget", false).unwrap();
    assert!(lab.call(&unbound, "storage.read", json!({})).is_err());
    assert!(
        lab.call(&blocked, "data.read", json!({"name":"git.changes"}))
            .is_err()
    );
    select["project_id"] = json!(checkout.id);
    assert!(lab.manage(&active, select.clone()).is_err());
    let bound = lab.manage(&revoked, select).unwrap();
    assert!(lab.call(&blocked, "storage.read", json!({})).is_err());
    let token = lab.mount(&bound, "widget", false).unwrap();
    assert_eq!(
        lab.host.widgets.mounts[&token]
            .project
            .as_ref()
            .unwrap()
            .checkout_id,
        checkout.id
    );
    std::fs::write(source.join("private-name"), "private contents").unwrap();
    git.run(&source, &["add", "private-name"]).unwrap();
    std::fs::write(source.join("untracked"), "ignored").unwrap();
    let read = |lab: &mut Lab| lab.call(&token, "data.read", json!({"name":"git.changes"}));
    assert_eq!(read(&mut lab).unwrap(), json!({"retry_after_ms":500}));
    lab.broker().complete_fixture_read();
    let counts = read(&mut lab).unwrap();
    assert_eq!(counts["stale"], false);
    assert_eq!(
        counts["data"],
        json!({"staged":1,"added":1,"deleted":0,"modified":0,"other":0})
    );
    // Removal fences even a completed, unclaimed read from this same mount.
    assert_eq!(read(&mut lab).unwrap(), json!({"retry_after_ms":500}));
    lab.broker().complete_fixture_read();
    let mut state = lab.host.store.state().clone();
    state.projects = Projects::default();
    lab.host.store.commit(state).unwrap();
    assert_eq!(read(&mut lab).unwrap(), missing);
    let disconnected = lab.mount(&bound, "widget", false).unwrap();
    assert!(lab.call(&disconnected, "storage.read", json!({})).is_ok());
    assert_eq!(
        lab.call(&disconnected, "data.read", json!({"name":"git.changes"}))
            .unwrap(),
        missing
    );
}

#[test]
fn pre_ready_failure_after_restart_keeps_the_last_booted_code_and_document() {
    let mut lab = Lab::new();
    let (previous, token) = lab.install();
    // A legal document can more than double in size on the outer transport.
    let value = "\"".repeat(44 * 1024);
    let args = json!({"expected_revision":0,"value":value});
    let wire = lab.wire(json!({"action":"call","method":"storage.write","token":token,"args_json":args.to_string()}));
    assert!(wire.len() > 128 * 1024 && wire.len() < MAX_FRAME_BYTES);
    let saved = lab.call(&token, "storage.write", args).unwrap();
    assert_eq!(saved["value"], value);
    let staged = lab.stage(previous["revision"].as_u64().unwrap(), json!(["storage"]));
    let preview = lab.mount(&staged, "widget", true).unwrap();
    let probation = lab.commit(&preview, true).unwrap();
    let boot = lab.start(&probation, "window", false).unwrap();
    assert_eq!(lab.call(&boot, "storage.read", json!({})).unwrap(), saved);
    for (method, args) in [
        (
            "storage.write",
            json!({"expected_revision":saved["revision"],"value":0}),
        ),
        ("agent.draft", json!({"text":"hello"})),
        ("data.read", json!({"name":"workspace.summary"})),
    ] {
        assert!(lab.call(&boot, method, args).is_err());
    }
    let Lab {
        host, _dir: dir, ..
    } = lab;
    drop(host);
    let mut lab = Lab::open(dir);
    assert!(
        lab.send(json!({"action":"live_ready","token":boot}))
            .is_err()
    );
    let failed = lab.start(&probation, "widget", false).unwrap();
    let late = lab.start(&probation, "expanded", false).unwrap();
    lab.send(json!({"action":"runtime_error","token":failed}))
        .unwrap();
    assert!(
        lab.send(json!({"action":"live_ready","token":late}))
            .is_err()
    );
    let restored = lab.send(json!({"action":"catalog"})).unwrap()["items"][0].clone();
    assert_eq!(restored["active"], previous["active"]);
    let running = lab.mount(&restored, "widget", false).unwrap();
    assert_eq!(
        lab.call(&running, "storage.read", json!({})).unwrap(),
        saved
    );
    lab.send(json!({"action":"runtime_error","token":running}))
        .unwrap();
    let after = lab.send(json!({"action":"catalog"})).unwrap()["items"][0].clone();
    assert_eq!(after["active"], restored["active"]);
    assert_eq!(after["generation"], restored["generation"]);
}

#[test]
fn disabled_candidates_stay_dormant_and_old_callbacks_cannot_reenable() {
    let mut lab = Lab::new();
    let (active, _) = lab.install();
    let disabled = lab.manage(&active, json!({"op":"disable"})).unwrap();
    let staged = lab.stage(disabled["revision"].as_u64().unwrap(), json!(["storage"]));
    assert!(lab.mount(&staged, "widget", true).is_err());
    let enabled = lab.manage(&staged, json!({"op":"enable"})).unwrap();
    let preview = lab.mount(&enabled, "widget", true).unwrap();
    let next = lab.commit(&preview, true).unwrap();
    let boot = lab.start(&next, "widget", false).unwrap();
    let disabled = lab.manage(&next, json!({"op":"disable"})).unwrap();
    for action in ["live_ready", "runtime_error"] {
        assert!(lab.send(json!({"action":action,"token":boot})).is_err());
    }
    assert_eq!(
        lab.send(json!({"action":"catalog"})).unwrap()["items"][0],
        disabled
    );
}

#[test]
fn revoked_actions_stay_off_after_updates_until_an_exact_native_restore() {
    let mut lab = Lab::new();
    let grants = json!(["agent.draft"]);
    let stage = lab.stage(0, grants.clone());
    let preview = lab.mount(&stage, "widget", true).unwrap();
    let active = lab.commit(&preview, true).unwrap();
    let running = lab.mount(&active, "widget", false).unwrap();
    let starting = lab.start(&active, "window", false).unwrap();
    let revoked = lab.manage(&active, json!({"op":"revoke"})).unwrap();
    assert!(
        lab.send(json!({"action":"runtime_error","token":starting}))
            .is_err()
    );
    assert!(
        lab.call(&running, "agent.draft", json!({"text":"stale"}))
            .is_err()
    );
    let approve = json!({"op":"approve","version":active["active"]["version"],"grants":grants});
    assert!(lab.manage(&revoked, approve).is_err());
    let replacement = lab.stage(revoked["revision"].as_u64().unwrap(), grants);
    assert_eq!(replacement["state"], "staging");
    let preview = lab.mount(&replacement, "widget", true).unwrap();
    let next = lab.commit(&preview, true).unwrap();
    assert_eq!(next["revoked"], true);
    let updated = lab.mount(&next, "widget", false).unwrap();
    assert!(lab.call(&updated, "storage.read", json!({})).is_ok());
    assert!(
        lab.call(&updated, "agent.draft", json!({"text":"new"}))
            .is_err()
    );
    let stale = json!({"op":"restore","version":active["active"]["version"]});
    assert!(lab.manage(&next, stale).is_err());
    let restore = json!({"op":"restore","version":next["active"]["version"]});
    let restored = lab.manage(&next, restore.clone()).unwrap();
    assert!(lab.manage(&next, restore).is_err());
    assert!(
        lab.call(&updated, "agent.draft", json!({"text":"old"}))
            .is_err()
    );
    let fresh = lab.mount(&restored, "widget", false).unwrap();
    let draft = json!({"text":"Unsent draft"});
    assert_eq!(
        lab.call(&fresh, "agent.draft", draft.clone()).unwrap(),
        draft
    );
}

#[test]
fn releasing_one_viewer_cancels_pending_reads_without_touching_another() {
    let mut lab = Lab::new();
    let (active, foreground) = lab.install();
    fn release(host: &mut Host, viewer: &str) {
        let req = Request::decode(
            &serde_json::to_vec(&json!({"v":VERSION,"op":"release_widget_viewer",
            "id":"release","viewer":viewer}))
            .unwrap(),
        )
        .unwrap();
        assert!(matches!(
            host.handle(&req),
            Ok(Reply::Settings {
                value: Value::Null,
                ..
            })
        ));
    }
    let second = "33333333-3333-3333-3333-333333333333";
    lab.viewer = Some(second.into());
    let sibling = lab.mount(&active, "window", false).unwrap();
    for i in 0..=LIMIT {
        let id = format!("11111111-1111-1111-1111-{i:012x}");
        lab.viewer = Some(id.clone());
        let old = lab.mount(&active, "widget", false).unwrap();
        let pending = lab.host.widgets.mounts[&old].live.clone();
        assert!(lab.call(&sibling, "storage.read", json!({})).is_err());
        assert!(
            lab.send(json!({"action":"unmount","token":sibling}))
                .is_err()
        );
        release(&mut lab.host, &id);
        assert!(!pending.load(Ordering::Acquire));
        let fresh = lab.mount(&active, "widget", false).unwrap();
        assert!(
            lab.send(json!({"action":"runtime_error","token":old}))
                .is_err()
        );
        assert!(lab.call(&fresh, "storage.read", json!({})).is_ok());
        release(&mut lab.host, &id);
    }
    lab.viewer = Some(second.into());
    assert!(lab.call(&sibling, "storage.read", json!({})).is_ok());
    release(&mut lab.host, second);
    lab.viewer = None;
    assert!(lab.call(&foreground, "storage.read", json!({})).is_ok());
    assert_eq!(lab.host.widgets.mounts.len(), 1);
}

#[test]
fn hidden_surface_release_is_scoped_redacted_and_independent_of_chat_readiness() {
    let mut lab = Lab::new();
    let (active, foreground) = lab.install();
    let first = "11111111-1111-1111-1111-111111111111";
    let second = "22222222-2222-2222-2222-222222222222";
    lab.viewer = Some(first.into());
    let visible = lab.mount(&active, "widget", false).unwrap();
    let hidden = lab.mount(&active, "window", false).unwrap();
    let live = lab.host.widgets.mounts[&hidden].live.clone();
    let cursor = lab.host.store.cursor();
    let release = |viewer: &str, token: &str| {
        json!({
            "v":VERSION,"id":"hide","op":"release_widget_mount","viewer":viewer,"token":token
        })
    };
    let discard = |host: &mut Host, viewer: &str, token: &str| {
        let bytes = serde_json::to_vec(&release(viewer, token)).unwrap();
        let request = Request::decode(&bytes).unwrap();
        assert!(!format!("{request:?}").contains(token));
        assert!(matches!(
            host.handle(&request),
            Ok(Reply::Settings {
                value: Value::Null,
                ..
            })
        ));
    };
    for malformed in [
        json!({"v":VERSION,"id":"hide","op":"release_widget_mount"}),
        release(first, ""),
        release(first, "INVALID"),
        release(first, &"x".repeat(32)),
        release("viewer", &hidden),
        json!({"v":VERSION,"id":"hide","op":"release_widget_mount","token":hidden,"target":lab.target()}),
        json!({"v":VERSION,"id":"hide","op":"release_widget_mount","token":hidden,"action":"runtime_error"}),
    ] {
        assert!(Request::decode(&serde_json::to_vec(&malformed).unwrap()).is_err());
    }
    discard(&mut lab.host, second, &hidden);
    discard(&mut lab.host, first, &foreground);
    assert!(live.load(Ordering::Acquire));
    discard(&mut lab.host, first, &hidden);
    assert!(!live.load(Ordering::Acquire));
    let replacement = lab.mount(&active, "window", false).unwrap();
    discard(&mut lab.host, first, &hidden);
    assert!(lab.call(&replacement, "storage.read", json!({})).is_ok());
    assert!(lab.call(&visible, "storage.read", json!({})).is_ok());
    assert!(lab.call(&hidden, "storage.read", json!({})).is_err());
    assert!(lab.host.widgets.mounts.contains_key(&foreground));
    assert_eq!(lab.host.store.cursor(), cursor);
}

#[test]
fn a_turn_change_cannot_authorize_or_consume_a_failed_live_start_report() {
    let mut lab = Lab::new();
    let (active, _) = lab.install();
    let next = lab.stage(active["revision"].as_u64().unwrap(), json!(["storage"]));
    let preview = lab.mount(&next, "widget", true).unwrap();
    let pending = lab.commit(&preview, true).unwrap();
    let boot = lab.start(&pending, "expanded", false).unwrap();
    let failure = json!({"action":"runtime_error","token":boot});
    let mut stale = Request::decode(&lab.wire(failure.clone())).unwrap();
    let Command::Settings { target, .. } = &mut stale.command else {
        unreachable!()
    };
    target.execution_id = "earlier-turn".into();
    assert!(matches!(
        lab.host.handle(&stale),
        Err(Fault("stale_target", _))
    ));
    assert!(lab.host.widgets.mounts.contains_key(&boot));
    assert_eq!(
        lab.send(json!({"action":"catalog"})).unwrap()["items"][0],
        pending
    );
    lab.send(failure.clone()).unwrap();
    assert!(lab.send(failure).is_err());
    assert_eq!(
        lab.send(json!({"action":"catalog"})).unwrap()["items"][0]["active"],
        active["active"]
    );
}

#[test]
fn lost_mount_replies_expire_before_admission_without_evicting_ready_siblings() {
    let mut lab = Lab::new();
    let (active, visible) = lab.install();
    let pending = lab.start(&active, "window", false).unwrap();
    let live = lab.host.widgets.mounts[&pending].live.clone();
    // The document may be read during initialization. A late read must
    // never turn an abandoned frame into a full-lifetime lease.
    lab.call(&pending, "storage.read", json!({})).unwrap();
    let mount = &lab.host.widgets.mounts[&pending];
    let expiry = mount.created + PENDING_LIFETIME;
    assert!(mount.current(&mount.target, expiry - Duration::from_nanos(1)));
    assert!(!mount.current(&mount.target, expiry));
    for _ in 2..LIMIT {
        lab.start(&active, "widget", false).unwrap();
    }
    assert!(lab.start(&active, "widget", false).is_err());
    for m in lab.host.widgets.mounts.values_mut() {
        m.created -= PENDING_LIFETIME;
    }
    // The very next admission frees expired entries, without another timer.
    let replacement = lab.start(&active, "window", false).unwrap();
    assert_eq!(lab.host.widgets.mounts.len(), 2);
    assert!(!live.load(Ordering::Acquire));
    for action in ["live_ready", "runtime_error"] {
        assert_eq!(
            lab.send(json!({"action":action,"token":pending}))
                .unwrap_err(),
            EXPIRED
        );
    }
    for (method, args) in [
        ("storage.read", json!({})),
        ("storage.write", json!({"expected_revision":0,"value":42})),
        ("data.read", json!({"name":"workspace.summary"})),
    ] {
        assert_eq!(lab.call(&pending, method, args).unwrap_err(), EXPIRED);
    }
    assert!(lab.host.widgets.broker.is_none());
    assert_eq!(
        lab.call(&visible, "storage.read", json!({})).unwrap()["revision"],
        0
    );

    let mount = lab.host.widgets.mounts.get_mut(&replacement).unwrap();
    mount.created -= PENDING_LIFETIME / 2;
    mount.last_used = mount.created;
    let acknowledged = Instant::now();
    lab.send(json!({"action":"live_ready","token":replacement}))
        .unwrap();
    let mount = lab.host.widgets.mounts.get_mut(&replacement).unwrap();
    assert!(mount.last_used >= acknowledged);
    assert!(mount.current(&mount.target, mount.created + PENDING_LIFETIME));
    mount.last_used -= Duration::from_secs(1);
    let used = Instant::now();
    lab.call(
        &replacement,
        "storage.write",
        json!({"expected_revision":0,"value":1}),
    )
    .unwrap();
    let ready = &lab.host.widgets.mounts[&replacement];
    assert!(ready.last_used >= used);
    assert!(!ready.current(&ready.target, ready.last_used + IDLE_LIFETIME));
    assert_eq!(
        lab.call(&visible, "storage.read", json!({})).unwrap()["value"],
        1
    );
}
