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
        assert_eq!(
            s.installation_hold(id),
            Some(("installation_changed", Some(version.clone())))
        );
        let later = UpdateAction::Defer {
            component: id.into(),
            expected: version.clone(),
        };
        s.apply(&later, &work).unwrap();
        s = restart(&s);
        assert!(!observe(&mut s, id, Some(replacement.clone()), &work));
        assert_eq!(s.components[id].phase, Phase::Deferred);
        let recover = UpdateAction::Recover {
            approve_codex_hooks: false,
            component: id.into(),
            expected: s.expected(id),
        };
        work[0].target.revision += 1;
        assert!(s.apply(&recover, &work).is_err());
        work = original.clone();
        assert!(
            s.apply(
                &UpdateAction::Recover {
                    approve_codex_hooks: false,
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
        assert_eq!(s.installation_hold(id), None);
        assert!(restart(&s).apply(&recover, &work).is_err());
        assert!(s.status().to_string().find("/private/").is_none());
    }
}

#[test]
fn workspace_review_takes_precedence_and_needs_both_components() {
    let mut state = Upgrades::default();
    observe(&mut state, "codex", Some(identity("codex")), &[]);
    state.components.get_mut("app").unwrap().phase = Phase::Changed;
    assert_eq!(
        state.installation_hold("codex"),
        Some(("workspace_unverified", None))
    );
    state.components.get_mut("runtime").unwrap().phase = Phase::Changed;
    assert_eq!(
        state.installation_hold("codex"),
        Some(("workspace_changed", Some(state.expected("app"))))
    );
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
            assert_eq!(
                state.installation_hold(id),
                Some(("installation_unverified", None))
            );
            let update = UpdateAction::Recover {
                approve_codex_hooks: false,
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
                        approve_codex_hooks: false,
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
    // Rebuilding the host concurrently must not replace the app image
    // midway through this provider-only rollback test.
    let verify = |state: &mut Upgrades| {
        state.inspect(
            Some((None, identity("host"))),
            |id| registry.installation(id),
            &[],
        )
    };
    registry.adopt("codex", &source).unwrap();
    verify(&mut state);
    let first = registry.installation("codex").unwrap();
    registry.adopt("codex", &source).unwrap();
    assert!(verify(&mut state));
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
    verify(&mut crash);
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
                    approve_codex_hooks: false,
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
                        approve_codex_hooks: false,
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

fn native(id: &str) -> Installation {
    let mut old = identity("native");
    let (version, origin, protocol) = match id {
        "claude" => ("2.1.332", "anthropic-native", "stream-json"),
        "cursor" => ("2026.10.01-e373342", "cursor-agent", "acp-v1"),
        _ => unreachable!(),
    };
    old.version = version.into();
    old.origin = origin.into();
    old.protocol = protocol.into();
    old
}

#[test]
fn current_native_reimport_is_idempotent_but_does_not_authorize_replacement() {
    for (id, version) in [
        ("claude", "2.1.332"),
        ("claude", "2.1.352"),
        ("cursor", "2026.10.01-e373342"),
        ("cursor", "2026.12.15-99da7c2"),
    ] {
        let mut old = native(id);
        old.version = version.into();
        let mut state = Upgrades::default();
        observe(&mut state, id, Some(old.clone()), &[]);
        let mut work = [agent(id)];
        work[0].target.session_id = Some("saved".into());
        let before = work.clone();
        assert!(state.can_adopt(id, &work).is_ok());
        assert!(!observe(&mut state, id, Some(old.clone()), &work));
        assert!(state.blocked(id).is_none());
        let mut moved = old.clone();
        moved.resolved = "/private/new".into();
        moved.path = moved.resolved.clone();
        let mut next = moved.clone();
        next.version.push_str("-next");
        let mut foreign = moved.clone();
        foreign.origin = "other".into();
        let mut incompatible = moved.clone();
        incompatible.protocol = "other".into();
        let mut changed = moved.clone();
        changed.sha256 = digest("new");
        for candidate in [moved, next, foreign, incompatible, changed] {
            // No previously verified profile (including old workspaces)
            // means no auto-trust, even for the exact same release.
            let mut pending = restart(&state);
            observe(&mut pending, id, Some(candidate), &work);
            assert_eq!(
                pending.blocked(id).as_deref(),
                Some(continuity::unsupported(id))
            );
            assert!(pending.components[id].can_rollback(id));
            assert!(pending.session_unavailable(id, &work[0].target));
            assert!(!state.session_unavailable(id, &work[0].target));
            assert!(
                pending
                    .reserve(id, &pending.expected(id), &work, "check")
                    .is_err()
            );
        }
        assert_eq!(work, before);
    }
}

#[test]
fn cursor_private_checkpoint_binds_the_original_scope_and_effective_settings() {
    use crate::providers::Config;
    let root = tempfile::tempdir().unwrap();
    let home = root.path().canonicalize().unwrap();
    let cwd = home.join("work");
    std::fs::create_dir(&cwd).unwrap();
    let mut old = native("cursor");
    old.version = "2026.12.15-99da7c2".into();
    let mut state = Upgrades::default();
    observe(&mut state, "cursor", Some(old.clone()), &[]);
    let mut work = [agent("cursor")];
    let mut config = Config {
        provider: "cursor".into(),
        version: old.version.clone(),
        sha256: old.sha256.clone(),
        role: work[0].role.clone(),
        account: Some(digest("private account")),
        model: Some("observed".into()),
        home: home.clone(),
        cwd: cwd.clone(),
        effort: Some("high".into()),
        ..Config::default()
    };
    let profile = CursorProfile::capture(&config, None).unwrap();
    assert!(!profile.accepts(&["low".into()]));
    state.cursor_ready(
        Some(profile),
        &work[0].target,
        "checkpoint",
        "observed",
        &["high".into()],
    );
    work[0].target.execution_id = "ended:x".into();
    work[0].target.session_id = Some("checkpoint".into());
    work[0].actual_model = Some("observed".into());
    work[0].requested_model = Some("next".into());
    let mut state = restart(&state);
    let mut moved = old;
    moved.resolved = "/private/moved/node".into();
    moved.path = moved.resolved.clone();
    let mut newer = moved.clone();
    newer.version.push_str("-new");
    let mut other_digest = moved.clone();
    other_digest.sha256 = digest("different");
    for other in [newer, other_digest] {
        let mut unqualified = restart(&state);
        observe(&mut unqualified, "cursor", Some(other), &work);
        assert!(!unqualified.requires_resume("cursor"));
        assert_eq!(unqualified.components["cursor"].phase, Phase::Blocked);
    }
    observe(&mut state, "cursor", Some(moved), &work);
    assert!(state.requires_resume("cursor"));
    let expected = state.expected("cursor");
    assert!(
        state
            .apply(
                &UpdateAction::Recover {
                    approve_codex_hooks: false,
                    component: "cursor".into(),
                    expected: expected.clone()
                },
                &work
            )
            .is_err()
    );
    config.resume = work[0].target.session_id.clone();
    config.effort = None;
    let mut probe = config.clone();
    state.verify_cursor(&work[0], &mut probe, None).unwrap();
    assert_eq!(probe.effort.as_deref(), Some("high"));
    assert!(!probe.apply_preferences && probe.tools.is_empty());
    let missing = CursorProfile::capture(&config, None).unwrap();
    assert!(!missing.accepts_launch("observed", &["high".into()]));
    assert!(missing.accepts_launch("other", &["high".into()]));
    assert!(missing.accepts(&[]));
    for mut changed in [
        Config {
            version: "2026.12.16-0000".into(),
            ..config.clone()
        },
        Config {
            version: "2.0.0".into(),
            ..config.clone()
        },
        Config {
            full_access: !config.full_access,
            ..config.clone()
        },
        Config {
            writable: true,
            ..config.clone()
        },
        Config {
            apply_preferences: true,
            ..config.clone()
        },
        Config {
            account: Some("different".into()),
            ..config.clone()
        },
        Config {
            account: Some("cli:foreign".into()),
            ..config.clone()
        },
        Config {
            resume: Some("different".into()),
            ..config.clone()
        },
        Config {
            model: Some("next".into()),
            ..config.clone()
        },
        Config {
            tools: vec![json!({})],
            ..config.clone()
        },
    ] {
        assert!(state.verify_cursor(&work[0], &mut changed, None).is_err());
    }
    let mut stale = work.clone();
    stale[0].target.revision += 1;
    assert!(!state.cursor_proven(&stale));
    state
        .reserve("cursor", &expected, &work, "request")
        .unwrap();
    let mut interrupted = restart(&state);
    interrupted.fail_recovery("Missing Ready".into());
    assert!(interrupted.hold_required("cursor"));
    assert!(
        interrupted
            .reserve("cursor", &expected, &work, "retry")
            .is_err()
    );
    std::fs::rename(&cwd, home.join("prior")).unwrap();
    std::fs::create_dir(&cwd).unwrap();
    assert!(state.verify_cursor(&work[0], &mut config, None).is_err());
}

#[test]
fn codex_recovery_accepts_verified_forward_versions_only_with_matching_identity() {
    let mut old = identity("prior");
    old.origin = "openai-github".into();
    old.protocol = "app-server-v2".into();
    old.version = "0.177.4".into();
    let mut candidate = old.clone();
    candidate.path = "/private/next".into();
    candidate.resolved = candidate.path.clone();
    let eligible = |new: &Installation| continuity::supported("codex", Some(&old), Some(new));
    assert!(eligible(&candidate));
    candidate.sha256 = digest("next");
    assert!(!eligible(&candidate));
    for v in ["0.177.4+other", "0.177.4-rc.1", "0.99.0", "invalid", ""] {
        candidate.version = v.into();
        assert!(!eligible(&candidate), "{v}");
    }
    for v in ["0.180.1", "1.0.0", "21.4.1"] {
        candidate.version = v.into();
        assert!(eligible(&candidate), "{v}");
    }
    for mut bad in [old.clone(), candidate.clone()] {
        bad.sha256 = "invalid".into();
        assert!(!continuity::can_reimport("codex", &bad));
    }
    candidate.origin = "controlled-peer".into();
    assert!(!eligible(&candidate));
    candidate.origin = old.origin.clone();
    candidate.protocol = "acp-v1".into();
    assert!(!eligible(&candidate));
}

fn probe_exit(new: &Installation, i: usize) -> crate::owner::ExitProof {
    crate::owner::ExitProof {
        process: crate::owner::ProcessProof {
            executable: new.resolved.clone(),
            launch_id: format!("launch-{i}"),
            guard_pid: 10,
            child_pid: 11,
            group: 11,
            session: 10,
            guard_lifetime: "guard".into(),
            child_lifetime: "child".into(),
        },
        output_closed: true,
        code: Some(0),
        signal: None,
        escalated: false,
    }
}

#[test]
fn a_second_upgrade_requires_the_completed_check_for_the_same_idle_thread() {
    let mut old = identity("old");
    old.version = "0.180.1".into();
    old.protocol = "app-server-v2".into();
    let mut new = identity("new");
    new.version = "0.181.0".into();
    new.protocol = old.protocol.clone();
    let mut state = Upgrades::default();
    observe(&mut state, "codex", Some(old), &[]);
    let mut work = [agent("codex"), agent("codex")];
    for (i, a) in work.iter_mut().enumerate() {
        a.target.conversation_id = format!("chat-{i}");
        a.target.session_id = Some(format!("session-{i}"));
    }
    observe(&mut state, "codex", Some(new.clone()), &work);
    state
        .reserve("codex", &state.expected("codex"), &work, "check")
        .unwrap();
    for i in 0..2 {
        assert!(!state.inspected_on_current("codex", &work[0].target));
        let exit = probe_exit(&new, i);
        let r = state.recovery.as_mut().unwrap();
        r.proof = Some(exit.process.clone());
        r.ready = true;
        assert_eq!(state.verified_exit(exit).unwrap(), i == 1);
    }
    let state = restart(&state);
    for a in work {
        let mut t = a.target;
        assert!(state.inspected_on_current("codex", &t));
        t.owner_id = "next-owner".into();
        assert!(!state.inspected_on_current("codex", &t));
        t.epoch += 1;
        assert!(state.inspected_on_current("codex", &t));
        assert!(!state.inspected_on_current("cursor", &t));
        let mut changed = t.clone();
        changed.execution_id = "other".into();
        assert!(!state.inspected_on_current("codex", &changed));
        t.session_id = Some("other".into());
        assert!(!state.inspected_on_current("codex", &t));
    }
    let mut damaged = restart(&state);
    let r = damaged.last_recovery.as_mut().unwrap();
    let target = r.targets[0].clone();
    r.verified[0].output_closed = false;
    assert!(!damaged.inspected_on_current("codex", &target));
}

#[test]
fn a_policy_retry_requires_a_clean_exact_first_exit_and_unchanged_work() {
    let mut old = identity("old");
    old.version = "0.177.4".into();
    old.protocol = "app-server-v2".into();
    let mut new = identity("new");
    new.version = "0.180.1".into();
    new.protocol = old.protocol.clone();
    let mut state = Upgrades::default();
    observe(&mut state, "codex", Some(old), &[]);
    let mut work = [agent("codex")];
    work[0].target.session_id = Some("thread".into());
    observe(&mut state, "codex", Some(new.clone()), &work);
    state
        .reserve("codex", &state.expected("codex"), &work, "check")
        .unwrap();
    let exit = probe_exit(&new, 0);
    let r = state.recovery.as_mut().unwrap();
    r.proof = Some(exit.process.clone());
    r.preflight = Some("Policy refused.".into());
    for fault in 0..8 {
        let mut invalid = restart(&state);
        let r = invalid.recovery.as_mut().unwrap();
        let mut other = exit.clone();
        match fault {
            0 => other.code = Some(1),
            1 => other.signal = Some(9),
            2 => other.escalated = true,
            3 => other.output_closed = false,
            4 => other.process.launch_id = "other".into(),
            5 => r.ready = true,
            6 => r.preflight = None,
            _ => r.verified.push(exit.clone()),
        }
        assert!(invalid.preflight_exit(other, &work).is_none());
        assert!(!invalid.retry_pending());
        assert!(invalid.hold_required("codex"));
    }
    state.preflight_exit(exit, &work).unwrap();
    let mut after = restart(&state);
    work[0].target.session_id = Some("other-thread".into());
    observe(&mut after, "codex", Some(new), &work);
    assert_eq!(after.components["codex"].phase, Phase::Blocked);
    assert!(!after.components["codex"].can_rollback("codex"));
    assert!(
        after
            .reserve("codex", &after.expected("codex"), &work, "retry")
            .is_err()
    );
}

#[test]
fn native_session_revalidation_requires_an_eligible_release_and_fresh_pins() {
    for (id, version) in [("claude", "2.1.333"), ("cursor", "2026.10.02-next")] {
        let old = native(id);
        let mut new = old.clone();
        new.version = version.into();
        new.sha256 = digest("updated CLI");
        new.resolved = "/verified/new".into();
        let supported = |a: &Installation, b: &Installation, native| {
            continuity::supported_profile(id, Some(a), Some(b), native)
        };
        assert!(supported(&old, &new, true));
        assert!(!supported(&old, &new, false));
        assert!(!supported(&new, &old, true));
        let mut other = old.clone();
        other.sha256 = new.sha256.clone();
        assert!(!supported(&old, &other, true));
        other = new.clone();
        other.protocol = "wrong".into();
        assert!(!supported(&old, &other, true));

        let mut state = Upgrades::default();
        let mut work = [agent(id)];
        observe(&mut state, id, Some(old.clone()), &[]);
        work[0].target.session_id = Some("saved".into());
        observe(&mut state, id, None, &work);
        assert!(state.can_adopt(id, &work).is_ok());
        assert!(!state.provider_change(id));
        observe(&mut state, id, Some(new.clone()), &work);
        assert!(state.provider_change(id));
        assert!(!state.accepts_digest(id, &new.sha256));
        state.pin_migration(id).unwrap();
        assert!(state.accepts_digest(id, &new.sha256));
        assert!(!state.components[id].can_rollback(id));
        let mut state = restart(&state);
        state.inspect_profiles(
            Some((None, identity("host"))),
            |key| (key == id).then(|| new.clone()),
            &work,
            |key| key == id,
        );
        // Cursor also needs its exact saved workspace and settings.
        assert_eq!(state.requires_resume(id), id == "claude");
        observe(&mut state, id, Some(old), &work);
        assert!(!state.accepts_digest(id, &new.sha256));
        assert_eq!(state.components[id].phase, Phase::Blocked);
    }
}

#[test]
fn native_cursor_checks_options_and_profile_even_after_failed_starts() {
    use crate::providers::Config;
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().canonicalize().unwrap();
    let old = native("cursor");
    let mut new = old.clone();
    new.version = "2026.11.01-new".into();
    new.sha256 = digest("next");
    let mut config = Config {
        provider: "cursor".into(),
        version: old.version.clone(),
        sha256: old.sha256.clone(),
        home: path.clone(),
        cwd: path,
        role: "worker".into(),
        account: Some(format!("cli:cursor-{}", digest("account"))),
        existing_native: Some(digest("profile")),
        cursor_home: Some(dir.path().canonicalize().unwrap()),
        model: Some("chosen".into()),
        options: BTreeMap::from([("reasoning".into(), "high".into())]),
        ..Config::default()
    };
    let mut state = Upgrades::default();
    observe(&mut state, "cursor", Some(old), &[]);
    let mut agent = agent("cursor");
    state.cursor_ready(
        CursorProfile::capture(&config, None),
        &agent.target,
        "saved",
        "chosen",
        &[],
    );
    agent.target.session_id = Some("saved".into());
    agent.actual_model = config.model.clone();
    for attempt in ["first-failure", "second-failure"] {
        state.preserve_session(&agent.target, attempt);
        agent.target.execution_id = attempt.into();
        assert_eq!(state.session_execution(&agent.target), "x");
    }
    let mut state = restart(&state);
    let work = std::slice::from_ref(&agent);
    state.inspect_profiles(
        Some((None, identity("host"))),
        |id| (id == "cursor").then(|| new.clone()),
        work,
        |id| id == "cursor",
    );
    assert!(state.requires_resume("cursor"));
    config.options.clear();
    config.home = config.home.join("new-process");
    config.resume.clone_from(&agent.target.session_id);
    config.version = new.version;
    config.sha256 = new.sha256;
    state.verify_cursor(&agent, &mut config, None).unwrap();
    assert_eq!(config.options["reasoning"], "high");
    config.existing_native = Some(digest("another profile"));
    assert!(state.verify_cursor(&agent, &mut config, None).is_err());
    state.submitted(&agent.target.conversation_id);
    assert_eq!(state.session_execution(&agent.target), "second-failure");
    assert!(!state.cursor_proven(work));
}

#[test]
fn recoverable_probe_blocker_needs_exact_exit_and_explicit_recovery() {
    let old = native("claude");
    let mut new = old.clone();
    new.version = "2.1.333".into();
    new.sha256 = digest("new");
    let mut state = Upgrades::default();
    observe(&mut state, "claude", Some(old), &[]);
    let mut work = [agent("claude")];
    work[0].target.session_id = Some("thread".into());
    state.inspect_profiles(
        Some((None, identity("host"))),
        |id| (id == "claude").then(|| new.clone()),
        &work,
        |id| id == "claude",
    );
    state
        .reserve("claude", &state.expected("claude"), &work, "probe")
        .unwrap();
    let exit = probe_exit(&new, 0);
    let r = state.recovery.as_mut().unwrap();
    r.proof = Some(exit.process.clone());
    r.retryable = Some("Certificate unavailable".into());
    for i in 0..5 {
        let mut invalid = restart(&state);
        let mut other = exit.clone();
        match i {
            0 => other.code = Some(1),
            1 => other.output_closed = false,
            2 => other.escalated = true,
            3 => other.process.launch_id = "other".into(),
            _ => invalid.recovery.as_mut().unwrap().ready = true,
        }
        assert!(!invalid.defer_check(Some(&other), "Certificate unavailable"));
        assert!(invalid.recovery.is_some());
    }
    assert!(!state.defer_check(None, "Certificate unavailable"));
    assert!(state.defer_check(Some(&exit), "Certificate unavailable"));
    let mut next = restart(&state);
    assert!(next.hold_required("claude"));
    assert!(!next.components["claude"].can_rollback("claude"));
    assert!(next.recovery.is_none());
    next.reserve("claude", &next.expected("claude"), &work, "fresh")
        .unwrap();
    assert_eq!(next.recovery.unwrap().target(), &work[0].target);
}

#[test]
fn replacing_after_failed_check_needs_the_same_session_and_absent_process() {
    use std::{os::unix::process::CommandExt, process::Command};
    let old = native("claude");
    let mut next = old.clone();
    next.version = "2.1.400".into();
    next.sha256 = digest("forward");
    let mut state = Upgrades::default();
    observe(&mut state, "claude", Some(old), &[]);
    let mut work = [agent("claude")];
    work[0].target.session_id = Some("thread".into());
    state.inspect_profiles(
        Some((None, identity("host"))),
        |id| (id == "claude").then(|| next.clone()),
        &work,
        |id| id == "claude",
    );
    state
        .reserve("claude", &state.expected("claude"), &work, "request")
        .unwrap();
    let target = work[0].target.clone();
    state.fail_recovery("Cannot open saved thread".into());
    assert!(!state.session_unavailable("claude", &target));
    assert!(state.isolate_check("claude", &target).is_err());
    let mut proof = probe_exit(&next, 0).process;
    let mut guard = Command::new("/usr/bin/true")
        .process_group(0)
        .spawn()
        .unwrap();
    let mut child = Command::new("/usr/bin/true")
        .process_group(0)
        .spawn()
        .unwrap();
    guard.wait().unwrap();
    child.wait().unwrap();
    proof.guard_pid = guard.id();
    proof.session = guard.id();
    proof.child_pid = child.id();
    proof.group = child.id();
    state.recovery.as_mut().unwrap().proof = Some(proof);
    let mut changed = target.clone();
    changed.session_id = Some("other".into());
    assert!(state.session_unavailable("claude", &target));
    assert!(!state.session_unavailable("claude", &changed));
    assert!(state.isolate_check("claude", &changed).is_err());
    let mut live = restart(&state);
    let proof = live.recovery.as_mut().unwrap().proof.as_mut().unwrap();
    proof.guard_pid = std::process::id();
    proof.session = proof.guard_pid;
    assert!(live.isolate_check("claude", &target).is_err());
    assert!(live.recovery.is_some());
    state.isolate_check("claude", &target).unwrap();
    assert!(state.recovery.is_none());
    observe(&mut state, "claude", Some(next), &[]);
    assert!(!state.components["claude"].can_rollback("claude"));
    assert!(state.hold_required("claude"));
}

#[test]
fn automatic_stages_are_recoverable_without_replaying_or_overriding_defer() {
    let id = "codex";
    let mut state = Upgrades::default();
    let mut old = identity(id);
    old.version = "0.174.0".into();
    let mut next = old.clone();
    next.version = "0.180.0".into();
    next.sha256 = digest("next");
    let work = [agent(id)];
    let unchanged = work.clone();
    let step = |s: &Upgrades, installed| s.automatic_step(id, &old.sha256, false, installed);
    observe(&mut state, id, Some(old.clone()), &work);
    assert_eq!(step(&state, true), None);
    assert_eq!(step(&state, false), Some("adopt"));
    observe(&mut state, id, None, &work);
    assert_eq!(step(&restart(&state), false), Some("adopt"));
    observe(&mut state, id, Some(next.clone()), &work);
    assert_eq!(step(&restart(&state), true), Some("recover"));
    assert_eq!(state.automatic_step(id, "unrelated", false, true), None);
    let mut held = restart(&state);
    let expected = held.expected(id);
    held.apply(
        &UpdateAction::Defer {
            component: id.into(),
            expected,
        },
        &work,
    )
    .unwrap();
    assert_eq!(step(&restart(&held), true), None);
    observe(&mut held, id, None, &work);
    assert_eq!(step(&restart(&held), false), None);
    observe(&mut held, id, Some(next.clone()), &work);
    assert_eq!(step(&restart(&held), true), None);
    let expected = state.expected(id);
    state
        .apply(
            &UpdateAction::Recover {
                component: id.into(),
                expected,
                approve_codex_hooks: false,
            },
            &work,
        )
        .unwrap();
    assert_eq!(step(&restart(&state), true), Some("verify"));
    assert_eq!(
        state.automatic_step(id, &next.sha256, true, true),
        Some("verify")
    );
    assert_eq!(state.automatic_step(id, &next.sha256, false, true), None);
    assert_eq!(work, unchanged);
}

impl Upgrades {
    // Hold provider installations constant while the paired app and host change.
    pub(crate) fn inspect_test_bundle(
        &mut self,
        runtime: &Runtime,
        work: &[Agent],
    ) -> UpdateAction {
        self.inspect(runtime.observe(), |id| Some(identity(id)), work);
        UpdateAction::Recover {
            approve_codex_hooks: false,
            component: "app".into(),
            expected: self.expected("app"),
        }
    }

    // A previously checkpointed executable disappeared before catalog sync.
    pub(crate) fn missing_after_checkpoint(agent: &Agent) -> (Self, crate::owner::ExitProof) {
        let mut old = identity("old");
        old.version = "0.180.1".into();
        old.protocol = "app-server-v2".into();
        let mut new = identity("new");
        new.version = "0.181.0".into();
        new.protocol = old.protocol.clone();
        let mut state = Self::default();
        observe(&mut state, "codex", Some(old.clone()), &[]);
        let work = std::slice::from_ref(agent);
        observe(&mut state, "codex", Some(new.clone()), work);
        state
            .reserve("codex", &state.expected("codex"), work, "first")
            .unwrap();
        let exit = probe_exit(&new, 1);
        let r = state.recovery.as_mut().unwrap();
        r.proof = Some(exit.process.clone());
        r.ready = true;
        assert!(state.verified_exit(exit).unwrap());
        state = restart(&state);
        observe(&mut state, "codex", None, work);
        (state, probe_exit(&old, 0))
    }
}
