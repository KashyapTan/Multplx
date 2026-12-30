use super::*;

#[test]
fn only_actual_success_can_attest_to_a_live_claim() {
    for (expected, name) in [
        (Status::Succeeded, "succeeded"),
        (Status::Failed, "failed"),
        (Status::Unavailable, "unavailable"),
    ] {
        let live = AtomicBool::new(true);
        let succeeded = AtomicBool::new(false);
        let result = perform(&live, &succeeded, Instant::now(), |cancelled| {
            assert!(!cancelled());
            expected
        });
        assert!(result == expected);
        assert_eq!(
            succeeded.load(Ordering::Acquire),
            expected == Status::Succeeded
        );
        let Reply::Settings { id, value } = reply("frame".into(), result) else {
            panic!("unexpected private response");
        };
        assert!(id == "frame" && value == serde_json::json!({"status":name}));
    }
}

#[test]
fn cancelled_or_expired_actions_cannot_dispatch_or_attest_to_success() {
    let live = AtomicBool::new(false);
    let succeeded = AtomicBool::new(false);
    let never = |_: &dyn Fn() -> bool| -> Status { panic!("unexpected dispatch") };
    assert!(perform(&live, &succeeded, Instant::now(), never) == Status::Unavailable);
    live.store(true, Ordering::Release);
    assert!(perform(&live, &succeeded, Instant::now() - DEADLINE, never) == Status::Unavailable);
    let result = perform(&live, &succeeded, Instant::now(), |cancelled| {
        live.store(false, Ordering::Release);
        assert!(cancelled());
        Status::Succeeded
    });
    assert!(result == Status::Unavailable);
    assert!(!succeeded.load(Ordering::Acquire));
}
