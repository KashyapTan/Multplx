use multplx_host::queue::{
    Message, Mode, Outcome, QueueCommand as Command, QueueEffect as Effect, QueueState,
    TurnEvent as Event,
};

fn send(id: &str, mode: Mode, provider: Option<&str>) -> Command {
    Command::Send {
        message: Message {
            id: id.to_owned(),
            text: "Stop what you're doing".into(),
            attachments: vec![format!("attachment-{id}")],
        },
        mode,
        expected_turn: provider.map(str::to_owned),
    }
}

fn start(q: &mut QueueState, expected: &str) -> String {
    let Some(Effect::Start { turn_id, message }) = q.release().unwrap() else {
        panic!("expected Start for {expected}");
    };
    assert_eq!(message.id, expected);
    assert_eq!(&q.active().unwrap().message, &message);
    assert_eq!(q.state(), "starting");
    assert_eq!(q.release(), Ok(None));
    turn_id
}

fn started(id: &str) -> Event {
    Event::Started {
        provider_turn_id: id.into(),
    }
}

fn verified(id: &str, outcome: Outcome) -> Event {
    Event::Verified {
        provider_turn_id: id.into(),
        outcome,
    }
}

fn busy(name: &str) -> (QueueState, String) {
    let mut q = QueueState::new(name);
    assert_eq!(q.state(), "idle");
    assert_eq!(q.apply("first", send("a", Mode::Queue, None)), Ok(None));
    let ticket = start(&mut q, "a");
    assert_eq!(q.observe(&ticket, started("p")), Ok(None));
    assert_eq!(q.state(), "busy");
    (q, ticket)
}

fn saved(q: &QueueState) -> QueueState {
    let bytes = serde_json::to_vec(q).unwrap();
    let copy = serde_json::from_slice(&bytes).unwrap();
    assert_eq!(&copy, q);
    copy
}

fn hold(q: &mut QueueState, n: usize) -> String {
    let old = q.items()[n].id.clone();
    q.apply(
        &format!("hold-{old}"),
        Command::Hold {
            item_id: old.clone(),
        },
    )
    .unwrap();
    let new = &q.items()[n];
    assert_ne!(old, new.id);
    assert!(new.held);
    new.id.clone()
}

#[test]
fn held_position_survives_completion_and_stale_edits_cannot_win() {
    let (mut q, t) = busy("main");
    q.apply("b", send("b", Mode::Queue, Some("p"))).unwrap();
    q.apply("c", send("c", Mode::Queue, Some("p"))).unwrap();
    let before = q.items()[0].id.clone();
    let item_id = hold(&mut q, 0);
    assert!(
        q.apply("delete", Command::Delete { item_id: before })
            .is_err()
    );
    assert!(
        q.apply(
            "hold-c",
            Command::Hold {
                item_id: q.items()[1].id.clone()
            }
        )
        .is_err()
    );
    q.observe(&t, verified("p", Outcome::Completed)).unwrap();
    let mut q = saved(&q);
    assert_eq!(q.release(), Ok(None));
    let edit = Command::Edit {
        item_id: item_id.clone(),
        text: "Edited".into(),
        attachments: vec!["ref".into()],
    };
    q.apply("edit", edit.clone()).unwrap();
    assert_eq!(q.apply("edit", edit), Ok(None));
    assert!(
        q.apply("too late", Command::CancelEdit { item_id })
            .is_err()
    );
    let dispatching = q.items()[0].id.clone();
    let next = start(&mut q, "b");
    let msg = &q.active().unwrap().message;
    assert_eq!(msg.text, "Edited");
    assert_eq!(msg.attachments, ["ref"]);
    assert!(
        q.apply(
            "late hold",
            Command::Hold {
                item_id: dispatching
            }
        )
        .is_err()
    );
    q.observe(&next, verified("p2", Outcome::Completed))
        .unwrap();
    start(&mut q, "c");
}

#[test]
fn cancel_restores_original_delete_releases_only_unsent_slot() {
    let mut q = QueueState::new("main");
    for id in ["a", "b", "c"] {
        q.apply(id, send(id, Mode::Queue, None)).unwrap();
    }
    let original = q.items()[1].clone();
    let item_id = hold(&mut q, 1);
    let mut q = saved(&q);
    let t = start(&mut q, "a");
    q.observe(&t, verified("p", Outcome::Completed)).unwrap();
    assert!(!q.ready());
    q.apply("cancel", Command::CancelEdit { item_id }).unwrap();
    assert!(q.ready());
    assert_eq!(q.items()[0].text, original.text);
    assert_eq!(q.items()[0].attachments, original.attachments);
    let item_id = hold(&mut q, 0);
    q.apply("delete", Command::Delete { item_id }).unwrap();
    start(&mut q, "c");
    assert!(q.apply("reuse", send("b", Mode::Queue, None)).is_err());
}

#[test]
fn steer_binds_exact_turn_once_without_replacing_or_reordering_fifo() {
    let (mut q, t) = busy("writer");
    let (other, other_t) = busy("writer-child");
    assert_ne!(t, other_t);
    assert_eq!(q.conversation_id(), "writer");
    assert!(
        q.observe(&other_t, verified("p", Outcome::Completed))
            .is_err()
    );
    assert!(
        q.apply("wrong", send("x", Mode::Steer, Some("wrong")))
            .is_err()
    );
    assert!(q.apply("wrong", Command::Stop { turn_id: None }).is_err());
    assert_eq!(q.apply("b", send("b", Mode::Queue, Some("p"))), Ok(None));
    let steer = send("priority", Mode::Steer, Some("p"));
    assert_eq!(
        q.apply("steer", steer.clone()),
        Ok(Some(Effect::Steer {
            turn_id: t.clone(),
            provider_turn_id: "p".into(),
            message: Message {
                id: "priority".into(),
                text: "Stop what you're doing".into(),
                attachments: vec!["attachment-priority".into()]
            }
        }))
    );
    assert_eq!(q.state(), "busy");
    assert_eq!(q.active().unwrap().message.id, "a");
    q.apply("c", send("c", Mode::Queue, Some("p"))).unwrap();
    assert!(
        matches!(q.apply("second", send("x", Mode::Steer, Some("p"))),
        Ok(Some(Effect::Steer {turn_id, ..})) if turn_id == t)
    );
    assert_eq!(q.items().len(), 2);
    assert_eq!(q.items()[0].attachments, ["attachment-b"]);
    q.observe(
        &t,
        Event::Uncertain {
            reason: "reply lost".into(),
        },
    )
    .unwrap();
    let mut q = saved(&q);
    assert_eq!(q.reason(), Some("reply lost"));
    assert_eq!(q.state(), "uncertain");
    assert_eq!(q.apply("steer", steer.clone()), Ok(None));
    assert!(
        q.apply("late", send("late", Mode::Steer, Some("p")))
            .is_err()
    );
    assert_eq!(q.observe(&t, started("p")), Ok(None));
    assert!(
        q.observe(&t, verified("other", Outcome::Interrupted))
            .is_err()
    );
    assert_eq!(q.release(), Ok(None));
    q.observe(
        &t,
        Event::Terminal {
            outcome: Outcome::Completed,
        },
    )
    .unwrap();
    assert_eq!(q.release(), Ok(None));
    q.observe(&t, verified("p", Outcome::Completed)).unwrap();
    let b = start(&mut q, "b");
    assert_ne!(t, b);
    let before = q.clone();
    assert!(q.observe(&t, verified("p", Outcome::Completed)).is_err());
    assert_eq!(q.apply("steer", steer), Ok(None));
    assert!(
        q.apply("steer", send("priority", Mode::Queue, Some("p")))
            .is_err()
    );
    assert_eq!(q, before);
    q.observe(&b, verified("p3", Outcome::Completed)).unwrap();
    start(&mut q, "c");
    assert_eq!(other.state(), "busy");
}

#[test]
fn interrupt_and_follow_up_waits_for_exact_cancel_and_preserves_fifo_and_attachments() {
    let (mut q, t) = busy("chat");
    q.apply("earlier", send("b", Mode::Queue, Some("p")))
        .unwrap();
    let held = hold(&mut q, 0);
    assert!(
        q.apply(
            "wrong",
            send("x", Mode::InterruptAndFollowUp, Some("stale"))
        )
        .is_err()
    );
    let action = send("x", Mode::InterruptAndFollowUp, Some("p"));
    assert_eq!(
        q.apply("follow-up", action.clone()),
        Ok(Some(Effect::Interrupt {
            turn_id: t.clone(),
            provider_turn_id: "p".into()
        }))
    );
    assert_eq!(q.state(), "stopping");
    assert_eq!(q.items()[0].attachments, ["attachment-x"]);
    assert_eq!(q.items()[1].id, held);
    assert!(
        q.apply("second", send("y", Mode::InterruptAndFollowUp, Some("p")))
            .is_err()
    );
    assert_eq!(q.apply("follow-up", action.clone()), Ok(None));
    assert_eq!(q.release(), Ok(None));
    q.observe(
        &t,
        Event::Terminal {
            outcome: Outcome::Interrupted,
        },
    )
    .unwrap();
    assert_eq!(q.release(), Ok(None));
    assert!(
        q.observe(&t, verified("another", Outcome::Interrupted))
            .is_err()
    );
    q.observe(&t, verified("p", Outcome::Interrupted)).unwrap();
    let next = start(&mut q, "x");
    assert_eq!(q.active().unwrap().message.attachments, ["attachment-x"]);
    assert_eq!(q.apply("follow-up", action), Ok(None));
    q.observe(&next, verified("next", Outcome::Completed))
        .unwrap();
    assert_eq!(q.release(), Ok(None));
    q.apply("release", Command::CancelEdit { item_id: held })
        .unwrap();
    start(&mut q, "b");
}

#[test]
fn failed_late_or_uncertain_cancellation_keeps_the_follow_up_paused() {
    for mode in [
        "complete",
        "failed",
        "missing",
        "uncertain",
        "restarted",
        "stop",
        "deleted",
    ] {
        let (mut q, t) = busy("chat");
        let action = send("x", Mode::InterruptAndFollowUp, Some("p"));
        q.apply("fallback", action.clone()).unwrap();
        q.apply("later", send("later", Mode::Queue, Some("p")))
            .unwrap();
        let outcome = match mode {
            "complete" => Outcome::Completed,
            "failed" => Outcome::Failed,
            _ => Outcome::Interrupted,
        };
        match mode {
            "missing" => {}
            "uncertain" => {
                q.observe(
                    &t,
                    Event::Uncertain {
                        reason: "cancel lost".into(),
                    },
                )
                .unwrap();
                assert!(q.paused());
                assert!(q.apply("resume", Command::Resume).is_err());
            }
            "restarted" => {
                q = saved(&q);
                q.recover();
            }
            "stop" => {
                assert_eq!(
                    q.apply(
                        "stop",
                        Command::Stop {
                            turn_id: Some("p".into())
                        }
                    ),
                    Ok(None)
                );
            }
            "deleted" => {
                q.apply(
                    "delete",
                    Command::Delete {
                        item_id: q.items()[0].id.clone(),
                    },
                )
                .unwrap();
            }
            _ => {}
        }
        if mode != "missing" {
            q.observe(&t, Event::Terminal { outcome }).unwrap();
        }
        q.observe(&t, verified("p", outcome)).unwrap();
        assert!(q.paused(), "{mode}");
        assert_eq!(q.release(), Ok(None));
        assert_eq!(q.apply("fallback", action), Ok(None));
        assert_eq!(q.items().len(), if mode == "deleted" { 1 } else { 2 });
        assert_eq!(q.items().last().unwrap().attachments, ["attachment-later"]);
    }
}

#[test]
fn stopped_before_submission_requires_a_clean_stop_and_restores_the_same_input() {
    let mut q = QueueState::new("chat");
    q.apply("a", send("a", Mode::Queue, None)).unwrap();
    let ticket = start(&mut q, "a");
    q.apply("b", send("b", Mode::Queue, None)).unwrap();
    let held = hold(&mut q, 0);
    assert!(q.observe(&ticket, Event::StoppedBeforeSubmission).is_err());
    q.apply("stop", Command::Stop { turn_id: None }).unwrap();
    for event in [
        started("live"),
        Event::Uncertain {
            reason: "lost".into(),
        },
    ] {
        let mut changed = q.clone();
        changed.observe(&ticket, event).unwrap();
        assert!(
            changed
                .observe(&ticket, Event::StoppedBeforeSubmission)
                .is_err()
        );
        assert!(changed.active().is_some());
    }
    let mut rejected = q.clone();
    rejected
        .observe(
            &ticket,
            Event::NotSubmitted {
                reason: "Rejected".into(),
            },
        )
        .unwrap();
    assert_eq!(rejected.state(), "failed");
    assert_eq!(rejected.reason(), Some("Rejected"));

    q.observe(&ticket, Event::StoppedBeforeSubmission).unwrap();
    let mut q = saved(&q);
    assert_eq!(q.state(), "interrupted");
    assert_eq!(q.release(), Ok(None));
    assert_eq!(q.items()[0].attachments, ["attachment-a"]);
    assert_eq!(q.items()[1].id, held);
    assert!(q.items()[1].held);
    q.apply("resume", Command::Resume).unwrap();
    let next = start(&mut q, "a");
    assert_ne!(ticket, next);
    q.observe(&next, verified("live", Outcome::Completed))
        .unwrap();
    assert_eq!(q.release(), Ok(None));
}

#[test]
fn stop_waits_for_late_start_but_steer_never_retargets_it() {
    let mut q = QueueState::new("chat");
    q.apply("a", send("a", Mode::Queue, None)).unwrap();
    let t = start(&mut q, "a");
    let steer = send("b", Mode::Steer, None);
    assert!(q.apply("b", steer.clone()).is_err());
    q.apply("queued", send("b", Mode::Queue, None)).unwrap();
    let stop = Command::Stop { turn_id: None };
    assert_eq!(q.apply("stop", stop.clone()), Ok(None));
    assert!(q.paused());
    assert_eq!(
        q.observe(&t, started("live")),
        Ok(Some(Effect::Interrupt {
            turn_id: t.clone(),
            provider_turn_id: "live".into()
        }))
    );
    assert_eq!(q.observe(&t, started("live")), Ok(None));
    assert_eq!(q.apply("stop", stop), Ok(None));
    assert!(q.apply("b", steer).is_err());
    assert!(q.apply("resume", Command::Resume).is_err());
    q.observe(&t, verified("live", Outcome::Completed)).unwrap();
    assert_eq!(q.state(), "interrupted");
    assert_eq!(q.release(), Ok(None));
    let mut q = saved(&q);
    q.recover();
    assert_eq!(q.reason(), Some("Queue paused by Stop"));
    q.apply("resume", Command::Resume).unwrap();
    start(&mut q, "b");
}

#[test]
fn deleting_a_replacement_never_implicitly_resumes_the_queue() {
    let (mut q, t) = busy("chat");
    q.apply("b", send("b", Mode::Queue, Some("p"))).unwrap();
    // A pre-upgrade replacement remains a real saved draft and keeps
    // its historic deletion semantics, unlike live guidance.
    let mut saved = serde_json::to_value(&q).unwrap();
    let mut legacy = saved["pending"][0].clone();
    legacy["mode"] = serde_json::json!("steer");
    legacy["replaces"] = serde_json::json!(t);
    legacy["message"]["id"] = serde_json::json!("x");
    saved["pending"].as_array_mut().unwrap().insert(0, legacy);
    q = serde_json::from_value(saved).unwrap();
    q.apply(
        "delete",
        Command::Delete {
            item_id: q.items()[0].id.clone(),
        },
    )
    .unwrap();
    q.observe(&t, verified("p", Outcome::Interrupted)).unwrap();
    assert_eq!(q.release(), Ok(None));
    q.apply("resume", Command::Resume).unwrap();
    start(&mut q, "b");
}

#[test]
fn permission_and_contradictory_signals_need_explicit_resolution() {
    let (mut q, t) = busy("chat");
    q.observe(
        &t,
        Event::Blocked {
            reason: "approval".into(),
        },
    )
    .unwrap();
    assert_eq!(q.state(), "blocked");
    q.apply("b", send("b", Mode::Queue, Some("p"))).unwrap();
    assert_eq!(q.reason(), Some("approval"));
    q.observe(&t, verified("p", Outcome::Completed)).unwrap();
    assert_eq!(q.release(), Ok(None));
    assert!(q.reason().unwrap().contains("idle"));
    q.observe(&t, Event::Unblocked).unwrap();
    q.observe(
        &t,
        Event::Terminal {
            outcome: Outcome::Failed,
        },
    )
    .unwrap();
    q.observe(&t, verified("p", Outcome::Completed)).unwrap();
    assert_eq!(q.state(), "uncertain");
    assert_eq!(q.release(), Ok(None));
    assert!(
        q.observe(
            &t,
            Event::NotSubmitted {
                reason: "denied".into()
            }
        )
        .is_err()
    );
    q.observe(
        &t,
        Event::Reconciled {
            provider_turn_id: "p".into(),
            outcome: Outcome::Failed,
        },
    )
    .unwrap();
    assert_eq!(q.state(), "failed");
    assert_eq!(q.release(), Ok(None));
    q.apply("resume", Command::Resume).unwrap();
    let b = start(&mut q, "b");
    q.observe(&b, verified("p2", Outcome::Interrupted)).unwrap();
    assert!(q.paused());
}

#[test]
fn restart_fences_uncertain_start_and_stop_until_verified_then_explicitly_resumed() {
    for starting in [true, false] {
        let mut q = QueueState::new("chat");
        q.apply("a", send("a", Mode::Queue, None)).unwrap();
        let t = start(&mut q, "a");
        if !starting {
            q.observe(&t, started("p")).unwrap();
        }
        let turn = (!starting).then_some("p");
        q.apply("b", send("b", Mode::Queue, turn)).unwrap();
        let stop = Command::Stop {
            turn_id: turn.map(str::to_owned),
        };
        assert_eq!(q.apply("stop", stop.clone()).unwrap().is_some(), !starting);
        let mut q = saved(&q);
        q.recover();
        let recovered = q.clone();
        q.recover();
        assert_eq!(q, recovered);
        assert_eq!(q.state(), "uncertain");
        assert_eq!(q.apply("stop", stop), Ok(None));
        assert_eq!(q.observe(&t, started("p")), Ok(None));
        assert!(q.apply("resume", Command::Resume).is_err());
        assert_eq!(q.release(), Ok(None));
        q.observe(&t, verified("p", Outcome::Interrupted)).unwrap();
        assert_eq!(q.release(), Ok(None));
        q.apply("resume", Command::Resume).unwrap();
        start(&mut q, "b");
    }
}

#[test]
fn authoritative_non_submission_returns_message_without_reusing_ticket_or_version() {
    let mut q = QueueState::new("chat");
    q.apply("a", send("a", Mode::Queue, None)).unwrap();
    let original = q.items()[0].id.clone();
    let t = start(&mut q, "a");
    q.apply("b", send("b", Mode::Queue, None)).unwrap();
    q.observe(
        &t,
        Event::Uncertain {
            reason: "lost stream".into(),
        },
    )
    .unwrap();
    assert_eq!(q.release(), Ok(None));
    q.observe(
        &t,
        Event::NotSubmitted {
            reason: "not sent".into(),
        },
    )
    .unwrap();
    assert_eq!(q.reason(), Some("not sent"));
    assert_eq!(q.release(), Ok(None));
    assert!(
        q.apply("stale", Command::Delete { item_id: original })
            .is_err()
    );
    q.apply("resume", Command::Resume).unwrap();
    assert_ne!(t, start(&mut q, "a"));
    assert!(q.observe(&t, started("p")).is_err());
}

#[test]
fn all_control_orderings_preserve_identity_and_one_sender() {
    // Enumerate all 6! orderings racing the same initial request IDs and
    // version, including admission immediately after each operation.
    fn visit(order: &mut [u8], n: usize) {
        if n < order.len() {
            for i in n..order.len() {
                order.swap(n, i);
                visit(order, n + 1);
                order.swap(n, i);
            }
            return;
        }
        let (mut q, t) = busy("chat");
        q.apply("b", send("b", Mode::Queue, Some("p"))).unwrap();
        q.apply("c", send("c", Mode::Queue, Some("p"))).unwrap();
        let id = q.items()[0].id.clone();
        let mut interrupted = false;
        let mut verified_end = false;
        let mut held = false;
        let mut deleted = false;
        let mut steered = false;
        let mut paused = false;
        for &step in order.iter() {
            let before = q.clone();
            let result = match step {
                0 => q.apply(
                    "hold",
                    Command::Hold {
                        item_id: id.clone(),
                    },
                ),
                1 => q.apply(
                    "delete",
                    Command::Delete {
                        item_id: id.clone(),
                    },
                ),
                2 => q.apply("steer", send("x", Mode::Steer, Some("p"))),
                3 => q.apply(
                    "stop",
                    Command::Stop {
                        turn_id: Some("p".into()),
                    },
                ),
                4 => q.observe(
                    &t,
                    Event::Terminal {
                        outcome: Outcome::Completed,
                    },
                ),
                _ => q.observe(&t, verified("p", Outcome::Completed)),
            };
            if let Ok(effect) = result {
                match step {
                    0 => held = true,
                    1 => deleted = true,
                    2 => {
                        assert!(!steered && !interrupted && !verified_end && !paused);
                        assert!(
                            matches!(&effect, Some(Effect::Steer {turn_id, provider_turn_id, message})
                            if turn_id == &t && provider_turn_id == "p" && message.id == "x")
                        );
                        steered = true;
                    }
                    3 => paused = true,
                    5 => verified_end = true,
                    _ => (),
                }
                if let Some(effect) = effect
                    && step != 2
                {
                    assert_eq!(step, 3);
                    assert!(!interrupted && !verified_end);
                    assert_eq!(
                        effect,
                        Effect::Interrupt {
                            turn_id: t.clone(),
                            provider_turn_id: "p".into()
                        }
                    );
                    interrupted = true;
                }
            } else {
                assert_eq!(before, q);
            }
            if let Some(effect) = q.release().unwrap() {
                let Effect::Start { message, .. } = effect else {
                    panic!("admission emitted interrupt")
                };
                assert!(verified_end && !paused);
                assert_eq!(message.id, if deleted { "c" } else { "b" });
                assert!(!held);
            }
            assert_eq!(q.release(), Ok(None));
            assert_eq!(q.paused(), paused);
        }
        assert!(verified_end);
        assert_eq!(q.active().is_some(), !paused && !held);
        assert_eq!(
            q.items().len() + usize::from(q.active().is_some()),
            2 - usize::from(deleted)
        );
    }
    visit(&mut [0, 1, 2, 3, 4, 5], 0);
}

#[test]
fn exact_late_start_inherits_cancellation_after_missing_submission_reply() {
    let mut q = QueueState::new("chat");
    q.apply("a", send("a", Mode::Queue, None)).unwrap();
    let t = start(&mut q, "a");
    q.observe(
        &t,
        Event::Uncertain {
            reason: "missing start reply".into(),
        },
    )
    .unwrap();
    assert_eq!(q.apply("stop", Command::Stop { turn_id: None }), Ok(None));
    assert_eq!(
        q.observe(&t, started("p")),
        Ok(Some(Effect::Interrupt {
            turn_id: t.clone(),
            provider_turn_id: "p".into(),
        }))
    );
    assert_eq!(q.observe(&t, started("p")), Ok(None));
    assert!(q.observe(&t, started("different")).is_err());
    q.observe(&t, verified("p", Outcome::Interrupted)).unwrap();
    assert!(q.paused());
}
