//! A stopped writer and a lost interrupt reply must survive the same restart.
//! Exercise the production store and queue with no provider or account.
use multplx_host::{
    protocol::{Agent, UpdateAction},
    providers::Registry,
    queue::{Message, Mode, QueueCommand, QueueEffect, QueueState, TurnEvent},
    store::{Domain, Home, Store, StoreError},
    upgrade::{Runtime, Upgrades},
};
use serde::{Deserialize, Serialize};
use serde_json::json;

#[derive(Clone, Serialize, Deserialize)]
struct State {
    agent: Agent,
    queue: QueueState,
    upgrades: Upgrades,
    draft: String,
}
impl Domain for State {
    fn homes(&self) -> Vec<Home> {
        vec![Home {
            id: self.agent.target.home_id.clone(),
            parent: None,
            generation: 1,
        }]
    }
}
fn send(id: &str, mode: Mode, busy: bool) -> QueueCommand {
    QueueCommand::Send {
        message: Message {
            id: id.into(),
            text: id.into(),
            attachments: vec![format!("{id}-file")],
        },
        mode,
        expected_turn: busy.then(|| "exact-turn".into()),
    }
}

#[test]
fn recheck_cannot_duplicate_an_interrupt_or_consume_a_held_item_after_restart() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path().join("root");
    let runtime = Runtime::current();
    let mut first=Store::open(&home,|lease| State{
        agent:serde_json::from_value(json!({
            "target":{"home_id":lease.root_id,"owner_id":lease.owner_id,"epoch":lease.epoch,"conversation_id":"main","task_id":"main",
                "attempt_id":"a","generation":1,"revision":2,"execution_id":"x","session_id":null,"turn_id":null},
            "name":"main","role":"orchestrator","provider":"codex","state":"idle"
        })).unwrap(),
        queue:QueueState::new("main"),upgrades:Upgrades::default(),draft:"unfinished edit".into()
    }).unwrap();
    let registry = Registry::load(&home);
    let mut state = first.state().clone();
    state
        .upgrades
        .verify(&runtime, &registry, &[state.agent.clone()]);
    let queue = &mut state.queue;
    queue.apply("a", send("a", Mode::Queue, false)).unwrap();
    let Some(QueueEffect::Start { turn_id, .. }) = queue.release().unwrap() else {
        panic!()
    };
    queue
        .observe(
            &turn_id,
            TurnEvent::Started {
                provider_turn_id: "exact-turn".into(),
            },
        )
        .unwrap();
    queue.apply("b", send("b", Mode::Queue, true)).unwrap();
    queue
        .apply(
            "hold",
            QueueCommand::Hold {
                item_id: queue.items()[0].id.clone(),
            },
        )
        .unwrap();
    let steer = send("c", Mode::Steer, true);
    assert!(matches!(
        queue.apply("c", steer.clone()).unwrap(),
        Some(QueueEffect::Steer { .. })
    ));
    assert!(matches!(
        queue
            .apply(
                "stop",
                QueueCommand::Stop {
                    turn_id: Some("exact-turn".into())
                }
            )
            .unwrap(),
        Some(QueueEffect::Interrupt { .. })
    ));
    let items = queue.items();
    assert_eq!(items.len(), 1);
    assert!(items[0].held);
    state.agent.target.session_id = Some("exact-session".into());
    state.agent.target.turn_id = Some("exact-turn".into());
    state.agent.state = queue.state().into();
    state.agent.queue = items.clone();
    let receipt = first
        .accept("c", &steer, state, "saved", "pending stop")
        .unwrap();
    assert!(matches!(
        Store::<State>::open(&home, |_| panic!()),
        Err(StoreError::Busy)
    ));
    drop(first);
    let mut second = Store::<State>::open(&home, |_| panic!()).unwrap();
    let mut next = second.state().clone();
    assert_eq!(second.lookup("c", &steer).unwrap().unwrap(), receipt);
    next.queue.recover();
    next.agent.state = next.queue.state().into();
    next.agent.target.owner_id = second.lease().owner_id.clone();
    next.agent.target.epoch = second.lease().epoch;
    let agents = [next.agent.clone()];
    next.upgrades
        .verify(&runtime, &Registry::load(&home), &agents);
    assert!(next.upgrades.blocked("codex").is_some());
    assert!(next.upgrades.can_adopt("codex", &agents).is_err());
    next.upgrades
        .apply(&UpdateAction::Recheck, &agents)
        .unwrap();
    assert_eq!(next.queue.state(), "uncertain");
    assert_eq!(next.queue.release().unwrap(), None);
    second.commit(next).unwrap();
    drop(second);
    let third = Store::<State>::open(&home, |_| panic!()).unwrap();
    assert_eq!(third.state().draft, "unfinished edit");
    assert_eq!(third.state().queue.items(), items);
    assert_eq!(third.state().queue.active().unwrap().turn_id, turn_id);
    assert_eq!(third.lookup("c", &steer).unwrap().unwrap(), receipt);
}
