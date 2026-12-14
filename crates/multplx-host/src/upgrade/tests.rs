use super::*;

fn identity(name: &str) -> Installation {
    Installation {
        path: format!("/private/{name}").into(),
        resolved: format!("/private/{name}").into(),
        version: "1".into(),
        origin: "controlled-peer".into(),
        sha256: digest(name),
        protocol: "1".into(),
    }
}

fn agent(name: &str) -> Agent {
    serde_json::from_value(json!({
        "target":{"home_id":"h","owner_id":"owner","epoch":3,"conversation_id":"child","task_id":"7",
            "attempt_id":"a","generation":4,"revision":2,"execution_id":"x","session_id":null,"turn_id":null},
        "name":"child","role":"worker","provider":name,"state":"idle","paused":true,
        "queue":[{"id":"s@1","text":"steer","held":false},{"id":"q@2","text":"draft","held":true,"attachments":["host-key"]}],
        "messages":[{"id":"a","role":"assistant","text":"history","status":"completed"}]
    })).unwrap()
}

fn observe(
    state: &mut Upgrades,
    id: &str,
    replacement: Option<Installation>,
    agents: &[Agent],
) -> bool {
    state.inspect(
        Some((None, identity("host"))),
        |p| {
            if p == id {
                replacement.clone()
            } else {
                Some(identity(p))
            }
        },
        agents,
    )
}

fn restart(state: &Upgrades) -> Upgrades {
    serde_json::from_slice(&serde_json::to_vec(state).unwrap()).unwrap()
}

#[test]
fn provider_updates_preserve_pending_work_and_exclude_only_the_changed_provider() {
    for id in PROVIDERS {
        let mut s = Upgrades::default();
        let mut work = [agent(id)];
        assert!(observe(&mut s, id, Some(identity(id)), &work));
        assert!(s.can_adopt(id, &work).is_ok());
        let original = work.clone();
        let replacement = identity("new");
        assert!(observe(&mut s, id, Some(replacement.clone()), &work));
        assert!(s.blocked(id).is_some());
        for peer in PROVIDERS.into_iter().filter(|p| *p != id) {
            assert!(s.blocked(peer).is_none());
        }
        let version = s.expected(id);
        let later = UpdateAction::Defer {
            component: id.into(),
            expected: version.clone(),
        };
        s.apply(&later, &work).unwrap();
        s = restart(&s);
        assert!(!observe(&mut s, id, Some(replacement.clone()), &work));
        assert_eq!(s.components[id].phase, Phase::Deferred);
        let recover = UpdateAction::Recover {
            component: id.into(),
            expected: s.expected(id),
        };
        work[0].target.revision += 1;
        assert!(s.apply(&recover, &work).is_err());
        work = original.clone();
        assert!(
            s.apply(
                &UpdateAction::Recover {
                    component: id.into(),
                    expected: version
                },
                &work
            )
            .is_err()
        );
        s.apply(&recover, &work).unwrap();
        assert!(!observe(&mut s, id, Some(replacement), &work));
        assert!(s.blocked(id).is_none());
        assert_eq!(work, original);
        assert!(restart(&s).apply(&recover, &work).is_err());
        assert!(s.status().to_string().find("/private/").is_none());
    }
}

#[test]
fn any_unverified_effect_or_session_prevents_takeover() {
    for id in PROVIDERS {
        let mut initial = Upgrades::default();
        observe(&mut initial, id, Some(identity(id)), &[]);
        for phase in [
            "busy",
            "starting",
            "stopping",
            "blocked",
            "uncertain",
            "unknown",
            "idle",
        ] {
            let mut state = initial.clone();
            let mut chat = agent(id);
            chat.target.session_id = Some("exact".into());
            chat.state = phase.into();
            let work = [chat];
            if phase != "idle" {
                assert!(state.can_adopt(id, &work).is_err());
            }
            observe(&mut state, id, Some(identity("new")), &work);
            assert_eq!(
                state.blocked(id).unwrap(),
                if phase == "idle" {
                    continuity::unsupported(id)
                } else {
                    BUSY
                }
            );
            let update = UpdateAction::Recover {
                component: id.into(),
                expected: state.expected(id),
            };
            assert!(restart(&state).apply(&update, &work).is_err());
            assert_eq!(state.components[id].active.as_ref().unwrap(), &identity(id));
        }
        let mut work = [agent(id)];
        work[0].messages[0].status = "uncertain".into();
        observe(&mut initial, id, None, &work);
        assert_eq!(initial.blocked(id).unwrap(), UNVERIFIED);
        observe(&mut initial, id, Some(identity(id)), &work);
        assert_eq!(initial.blocked(id).unwrap(), BUSY);
        work[0].messages[0].status = "completed".into();
        observe(&mut initial, id, Some(identity(id)), &work);
        assert_eq!(initial.components[id].phase, Phase::Changed);
    }
}

#[test]
fn changed_binary_digest_origin_path_and_protocol_invalidate_confirmations() {
    let id = "codex";
    let mut state = Upgrades::default();
    observe(&mut state, id, Some(identity(id)), &[]);
    let mut replacement = identity(id);
    for field in 0..6 {
        let prior = state.expected(id);
        match field {
            0 => replacement.sha256 = digest("different"),
            1 => replacement.version = "2".into(),
            2 => replacement.origin = "changed".into(),
            3 => replacement.protocol = "3".into(),
            4 => replacement.path = "/moving".into(),
            _ => replacement.resolved = "/moved".into(),
        }
        observe(&mut state, id, Some(replacement.clone()), &[]);
        assert!(state.blocked(id).is_some());
        assert!(
            state
                .apply(
                    &UpdateAction::Recover {
                        component: id.into(),
                        expected: prior
                    },
                    &[]
                )
                .is_err()
        );
    }
}

#[test]
fn compare_and_switch_only_an_unused_generation_with_a_retained_release() {
    let dir = tempfile::tempdir().unwrap();
    let root = dir.path().join("private");
    crate::store::private_directory(&root).unwrap();
    let registry = Registry::load(&root);
    let source = dir.path().join("peer");
    // Registry's unit-test pin is inert and cannot launch.
    std::fs::write(&source, b"inert test data").unwrap();
    let mut state = Upgrades::default();
    let runtime = Runtime::current();
    registry.adopt("codex", &source).unwrap();
    state.verify(&runtime, &registry, &[]);
    let first = registry.installation("codex").unwrap();
    registry.adopt("codex", &source).unwrap();
    assert!(state.verify(&runtime, &registry, &[]));
    let expected = state.expected("codex");
    let mut busy = agent("codex");
    busy.state = "busy".into();
    assert!(
        state
            .rollback(&registry, "codex", &expected, &[busy])
            .is_err()
    );
    assert!(state.rollback(&registry, "codex", "wrong", &[]).is_err());
    assert_ne!(registry.installation("codex").unwrap(), first);
    let mut crash = restart(&state);
    state.rollback(&registry, "codex", &expected, &[]).unwrap();
    assert_eq!(registry.installation("codex").unwrap(), first);
    // Lost reply after the pointer switch doesn't authorize a second switch.
    assert!(crash.rollback(&registry, "codex", &expected, &[]).is_err());
    crash.verify(&runtime, &registry, &[]);
    assert!(crash.blocked("codex").is_some());
    assert!(state.rollback(&registry, "codex", &expected, &[]).is_err());
    assert!(state.blocked("codex").is_none());
}

#[test]
fn settled_turn_does_not_release_queued_work_during_recovery() {
    let mut state = Upgrades::default();
    let mut chat = agent("codex");
    chat.paused = false;
    let mut agents = [chat];
    observe(&mut state, "codex", Some(identity("old")), &agents);
    assert!(!state.hold_required("codex"));
    agents[0].state = "stopping".into();
    observe(&mut state, "codex", Some(identity("next")), &agents);
    assert!(state.hold_required("codex"));
    agents[0].state = "idle".into();
    observe(&mut state, "codex", Some(identity("next")), &agents);
    let old = state.expected("codex");
    assert!(
        state
            .apply(
                &UpdateAction::Recover {
                    component: "codex".into(),
                    expected: old
                },
                &agents
            )
            .is_err()
    );
    agents[0].paused = true;
    observe(&mut state, "codex", Some(identity("next")), &agents);
    assert_eq!(state.components["codex"].phase, Phase::Changed);
}

#[test]
fn saved_sessions_require_qualified_pairs_and_a_dedicated_no_turn_probe() {
    for provider in PROVIDERS {
        let mut old = identity("prior");
        old.version = "0.174.0".into();
        old.protocol = "app-server-v2".into();
        let mut candidate = identity("candidate");
        candidate.version = "0.177.4".into();
        candidate.protocol = old.protocol.clone();
        let mut state = Upgrades::default();
        observe(&mut state, provider, Some(old.clone()), &[]);
        let mut work = [agent(provider)];
        work[0].target.session_id = Some("thread-1".into());
        assert_eq!(
            state.can_adopt(provider, &work).is_ok(),
            provider == "codex"
        );
        observe(&mut state, provider, Some(candidate.clone()), &work);
        let status = state.status();
        let entry = status["components"]
            .as_array()
            .unwrap()
            .iter()
            .find(|c| c["component"] == provider)
            .unwrap();
        assert_eq!(entry["can_rollback"], true);
        assert_eq!(entry["can_recover"], provider == "codex");
        let expected = state.expected(provider);
        assert!(
            state
                .apply(
                    &UpdateAction::Recover {
                        component: provider.into(),
                        expected: expected.clone()
                    },
                    &work
                )
                .is_err()
        );
        if provider != "codex" {
            assert!(
                entry["reason"]
                    .as_str()
                    .unwrap()
                    .to_lowercase()
                    .contains(provider)
            );
            assert!(state.reserve(provider, &expected, &work, "first").is_err());
            continue;
        }
        assert!(state.reserve(provider, "stale", &work, "first").is_err());
        state.reserve(provider, &expected, &work, "first").unwrap();
        assert!(state.reserve(provider, &expected, &work, "second").is_err());
        for mut changed in [old, identity("other")] {
            changed.sha256 = digest("changed");
            let mut after = restart(&state);
            observe(&mut after, provider, Some(changed), &work);
            assert!(after.recovery.as_ref().unwrap().failure.is_some());
            assert!(after.hold_required(provider));
            assert!(!after.components[provider].can_rollback(provider));
        }
    }
}
