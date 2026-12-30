use super::*;

#[test]
fn stop_overtakes_pending_guidance_and_only_exact_live_turn_has_a_steering_route() {
    let target: Target = serde_json::from_value(serde_json::json!({
        "home_id":"home", "owner_id":"owner", "epoch":1, "conversation_id":"chat",
        "task_id":"task", "attempt_id":"attempt", "generation":1, "revision":1,
        "execution_id":"execution", "session_id":"session", "turn_id":"turn"
    }))
    .unwrap();
    let (sender, receiver) = mpsc::sync_channel(1);
    let (observed, events) = mpsc::channel();
    let route = Arc::new(Mutex::new(Route {
        interrupt: None,
        steers: None,
        can_interrupt_and_follow_up: false,
        follow_up_images: false,
        suggestion_cancelled: false,
        awaiting_suggestion: false,
        permits: HashSet::from([Permit::Interrupt, Permit::Shutdown]),
        target: target.clone(),
        bytes: 0,
    }));
    let worker = Worker {
        route: route.clone(),
        receiver,
        callback: Box::new(move |event| observed.send(event).is_ok()),
    };
    let execution = Execution { route, sender };
    let guidance = |id: &str| Control::Steer {
        id: id.into(),
        text: "more".into(),
        attachments: vec![],
    };
    assert!(!execution.can_steer(&target));
    assert_eq!(execution.send(&target, guidance("one")), Err(Error::Stale));
    execution.route.lock().unwrap().steers = Some(HashSet::new());
    let mut stale = target.clone();
    stale.turn_id = Some("stale".into());
    assert!(!execution.can_steer(&stale));
    assert_eq!(execution.send(&stale, guidance("one")), Err(Error::Stale));
    assert!(execution.can_steer(&target));
    execution.send(&target, guidance("one")).unwrap();
    assert_eq!(execution.send(&target, guidance("one")), Err(Error::Stale));
    assert_eq!(execution.send(&target, guidance("two")), Err(Error::Busy));
    let sample = || driver::SamplePermit(execution.route.clone());
    assert!(sample().authorize("turn"));
    assert!(!sample().authorize("wrong"));
    let in_flight = sample();
    execution.cancel_prompt_suggestion();
    assert!(!in_flight.authorize("turn"));
    assert!(execution.can_steer(&target));
    execution.send(&target, Control::Interrupt).unwrap();
    assert!(!execution.can_steer(&target));
    assert!(matches!(
        worker.receive(&target),
        Ok(Some(Control::Interrupt))
    ));
    assert!(matches!(worker.receive(&target), Ok(None)));
    assert!(
        matches!(events.try_recv(), Ok(Observation::Event(Event::Steer { id, turn, status: SteerStatus::Rejected })) if id == "one" && turn == "turn")
    );
    assert_eq!(execution.send(&target, guidance("two")), Err(Error::Stale));
    assert_eq!(
        execution.send(&target, Control::Interrupt),
        Err(Error::Stale)
    );
    assert!(events.try_recv().is_err());

    // A trailer can race the cancellation. Drop its draft at publication,
    // while still retaining a provider-reported usage receipt.
    execution.cancel_prompt_suggestion();
    worker
        .publish(Observation::Event(Event::PromptSuggestion {
            turn: "turn".into(),
            text: "Draft".into(),
        }))
        .unwrap();
    worker
        .publish(Observation::Event(Event::SampleUsage {
            turn: "turn".into(),
            response: "result".into(),
            model: None,
            input: 7,
            output: 1,
            cached_input: None,
        }))
        .unwrap();
    assert!(matches!(
        events.try_recv(),
        Ok(Observation::Event(Event::SampleUsage { .. }))
    ));
    assert!(events.try_recv().is_err());
}

// Exercise the real one-use reply permits without starting a provider process.
impl Execution {
    pub(crate) fn pending_tool_fixture(
        target: &Target,
        calls: &[&str],
    ) -> (Self, impl Fn() -> Option<Control> + use<>) {
        let (sender, replies) = mpsc::sync_channel(8);
        let mut permits = HashSet::from([Permit::Interrupt, Permit::Shutdown]);
        permits.extend(calls.iter().map(|call| Permit::Tool((*call).into())));
        let route = Arc::new(Mutex::new(Route {
            interrupt: None,
            steers: None,
            can_interrupt_and_follow_up: false,
            follow_up_images: false,
            suggestion_cancelled: false,
            awaiting_suggestion: false,
            permits,
            target: target.clone(),
            bytes: 0,
        }));
        (Self { route, sender }, move || {
            replies.try_recv().ok().map(|reply| reply.command)
        })
    }
}
