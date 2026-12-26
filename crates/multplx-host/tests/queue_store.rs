//! Real private filesystem publication with the production queue as domain.
//! Simulate losing both the app reply and an external guidance receipt.

use multplx_host::queue::{
    Message, Mode, Outcome, QueueCommand, QueueEffect, QueueState, TurnEvent,
};
use multplx_host::store::{Domain, Home, Store, StoreError};
use serde::{Deserialize, Serialize};

#[derive(Clone, Serialize, Deserialize)]
struct Chat(QueueState);

impl Domain for Chat {
    fn homes(&self) -> Vec<Home> {
        vec![Home {
            id: self.0.conversation_id().into(),
            parent: None,
            generation: 1,
        }]
    }
}

fn send(id: &str, mode: Mode, turn: Option<&str>) -> QueueCommand {
    QueueCommand::Send {
        message: Message {
            id: id.into(),
            text: "Follow up".into(),
            attachments: vec![id.into()],
        },
        mode,
        expected_turn: turn.map(str::to_owned),
    }
}

#[test]
fn dropped_replies_are_resolved_by_receipt_and_verified_evidence_after_owner_change() {
    let dir = tempfile::tempdir().unwrap();
    let path = dir.path().join("private");
    let mut store = Store::open(&path, |lease| Chat(QueueState::new(&lease.root_id))).unwrap();
    let first = send("a", Mode::Queue, None);
    let mut next = store.state().clone();
    next.0.apply("a", first.clone()).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = next.0.release().unwrap() else {
        panic!()
    };
    store.accept("a", &first, next, "saved", "Saved").unwrap();
    let mut next = store.state().clone();
    next.0
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "p".into(),
            },
        )
        .unwrap();
    let later = send("b", Mode::Queue, Some("p"));
    next.0.apply("b", later.clone()).unwrap();
    store.accept("b", &later, next, "saved", "Saved").unwrap();
    let mut next = store.state().clone();
    let hold = QueueCommand::Hold {
        item_id: next.0.items()[0].id.clone(),
    };
    next.0.apply("hold", hold.clone()).unwrap();
    store.accept("hold", &hold, next, "saved", "Saved").unwrap();
    let steer = send("x", Mode::Steer, Some("p"));
    let mut next = store.state().clone();
    let guidance = next.0.apply("x", steer.clone()).unwrap();
    let receipt = store.accept("x", &steer, next, "saved", "Saved").unwrap();
    assert!(matches!(guidance, Some(QueueEffect::Steer { .. })));
    let owner = store.lease().owner_id.clone();
    drop(store);

    let mut store = Store::<Chat>::open(&path, |_| panic!("lost saved domain")).unwrap();
    assert_ne!(store.lease().owner_id, owner);
    let mut next = store.state().clone();
    next.0.recover();
    store.commit(next).unwrap();
    assert_eq!(store.lookup("x", &steer).unwrap(), Some(receipt));
    assert!(matches!(
        store.lookup("x", &first),
        Err(StoreError::Conflict)
    ));
    let mut next = store.state().clone();
    let q = &mut next.0;
    assert_eq!(q.apply("x", steer), Ok(None));
    assert_eq!(q.state(), "uncertain");
    assert_eq!(q.release(), Ok(None));
    assert_eq!(q.items().len(), 1);
    assert!(q.items()[0].held);
    assert_eq!(q.items()[0].attachments, ["b"]);
    q.observe(
        &turn_id,
        TurnEvent::Verified {
            provider_turn_id: "p".into(),
            outcome: Outcome::Interrupted,
        },
    )
    .unwrap();
    assert_eq!(q.release(), Ok(None));
    q.apply("resume", QueueCommand::Resume).unwrap();
    assert_eq!(q.release(), Ok(None));
    let item_id = q.items()[0].id.clone();
    q.apply("cancel", QueueCommand::CancelEdit { item_id })
        .unwrap();
    let Some(QueueEffect::Start {
        turn_id: fresh,
        message,
    }) = q.release().unwrap()
    else {
        panic!()
    };
    assert_ne!(fresh, turn_id);
    assert_eq!(message.id, "b");
    assert_eq!(message.attachments, ["b"]);
    assert!(q.items().is_empty());
    store
        .accept("resume", &QueueCommand::Resume, next, "saved", "Saved")
        .unwrap();
    drop(store);

    let store = Store::<Chat>::open(&path, |_| panic!("lost replacement")).unwrap();
    let mut q = store.state().0.clone();
    q.recover();
    assert_eq!(q.active().unwrap().turn_id, fresh);
    assert_eq!(q.release(), Ok(None));
}
