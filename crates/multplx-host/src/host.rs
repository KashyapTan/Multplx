//! The private foreground controller. Only this serialized handler commits the
//! root state. Provider I/O and each direction of transport run independently.

use crate::{
    protocol::*,
    queue::{self, QueueCommand, QueueEffect, QueueState},
    store::{Domain, Home, Lease, Receipt, Store, StoreError},
};
use serde::{Deserialize, Serialize};
use std::{
    collections::BTreeMap,
    path::Path,
    time::{SystemTime, UNIX_EPOCH},
};

mod transport;
pub use transport::serve;

const MAIN: &str = "main";

fn now() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}

#[derive(Clone, Serialize, Deserialize)]
struct State {
    chats: BTreeMap<String, Chat>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Chat {
    agent: Agent,
    queue: QueueState,
}

impl Domain for State {
    fn homes(&self) -> Vec<Home> {
        self.chats
            .values()
            .map(|chat| Home {
                id: chat.agent.target.home_id.clone(),
                parent: chat
                    .agent
                    .parent_id
                    .as_ref()
                    .map(|id| self.chats[id].agent.target.home_id.clone()),
                generation: chat.agent.target.generation,
            })
            .collect()
    }
}

impl State {
    fn initial(lease: &Lease) -> Self {
        let target = Target {
            home_id: lease.root_id.clone(),
            owner_id: lease.owner_id.clone(),
            epoch: lease.epoch,
            conversation_id: MAIN.into(),
            task_id: MAIN.into(),
            attempt_id: "main-1".into(),
            generation: 1,
            revision: 1,
            execution_id: "initial".into(),
            session_id: None,
            turn_id: None,
        };
        let agent = Agent {
            target,
            name: "Orchestrator".into(),
            role: "orchestrator".into(),
            provider: "codex".into(),
            state: "idle".into(),
            queue: vec![],
            messages: vec![],
            reason: None,
            parent_id: None,
            project_id: None,
            requested_model: None,
            actual_model: None,
            usage: None,
            paused: false,
            archived: false,
            history_truncated: false,
        };
        Self {
            chats: BTreeMap::from([(
                MAIN.into(),
                Chat {
                    agent,
                    queue: QueueState::new(MAIN),
                },
            )]),
        }
    }

    fn check(&self, target: &Target) -> Result<(), Fault> {
        if self
            .chats
            .get(&target.conversation_id)
            .is_some_and(|c| c.agent.target == *target)
        {
            Ok(())
        } else {
            Err(Fault(
                "stale_target",
                "This conversation changed. Refresh before continuing.".into(),
            ))
        }
    }
}

struct Fault(&'static str, String);

impl From<StoreError> for Fault {
    fn from(err: StoreError) -> Self {
        if matches!(err, StoreError::Conflict) {
            Self(
                "conflict",
                "Request ID already used for another action.".into(),
            )
        } else {
            Self("storage", err.to_string())
        }
    }
}

impl From<String> for Fault {
    fn from(message: String) -> Self {
        Self("invalid_state", message)
    }
}

impl Chat {
    fn project(&self) -> Agent {
        let mut agent = self.agent.clone();
        agent.queue = self.queue.items();
        agent.paused = self.queue.paused();
        agent.state = self.queue.state().into();
        agent.reason = self.queue.reason().map(str::to_owned).or(agent.reason);
        if self.queue.ready() {
            agent.state = "blocked".into();
            agent.reason = Some("Connect a verified provider to start saved messages.".into());
        }
        agent
    }

    fn apply(&mut self, id: &str, command: &Command) -> Result<Option<QueueEffect>, Fault> {
        let operation = match command.clone() {
            Command::Send {
                target,
                text,
                mode,
                attachments,
            } => {
                if !attachments.is_empty() {
                    return Err(Fault(
                        "unsupported",
                        "Attachments require a verified host reference.".into(),
                    ));
                }
                QueueCommand::Send {
                    message: queue::Message {
                        id: id.into(),
                        text,
                        attachments,
                    },
                    mode,
                    expected_turn: target.turn_id,
                }
            }
            Command::Edit {
                item_id,
                text,
                attachments,
                ..
            } => {
                if !attachments.is_empty() {
                    return Err(Fault(
                        "unsupported",
                        "Attachments require a verified host reference.".into(),
                    ));
                }
                QueueCommand::Edit {
                    item_id,
                    text,
                    attachments,
                }
            }
            Command::Hold { item_id, .. } => QueueCommand::Hold { item_id },
            Command::CancelEdit { item_id, .. } => QueueCommand::CancelEdit { item_id },
            Command::Delete { item_id, .. } => QueueCommand::Delete { item_id },
            Command::Stop { target } => QueueCommand::Stop {
                turn_id: target.turn_id,
            },
            Command::Resume { .. } => QueueCommand::Resume,
            Command::Archive { .. } if self.agent.parent_id.is_some() => {
                self.agent.archived = true;
                return Ok(None);
            }
            Command::Open { .. } => {
                self.agent.archived = false;
                return Ok(None);
            }
            _ => {
                return Err(Fault(
                    "unsupported",
                    "This action is unavailable for this conversation.".into(),
                ));
            }
        };
        Ok(self.queue.apply(id, operation)?)
    }
}

struct Host {
    store: Store<State>,
    connected: bool,
    quitting: bool,
}

impl Host {
    fn open(home: &Path) -> Result<Self, String> {
        let mut store = Store::open(home, State::initial).map_err(|e| e.to_string())?;
        let lease = store.lease();
        let mut state = store.state().clone();
        if state.chats[MAIN].agent.target.owner_id != lease.owner_id {
            for chat in state.chats.values_mut() {
                chat.agent.target.owner_id.clone_from(&lease.owner_id);
                chat.agent.target.epoch = lease.epoch;
                chat.queue.recover();
            }
            store.commit(state).map_err(|e| e.to_string())?;
        }
        Ok(Self {
            store,
            connected: false,
            quitting: false,
        })
    }

    fn snapshot(&self) -> Snapshot {
        let lease = self.store.lease();
        Snapshot {
            owner_id: lease.owner_id.clone(),
            home_id: lease.root_id.clone(),
            cursor: self.store.cursor(),
            service: ServiceMode::Foreground,
            read_only: false,
            observed_at_ms: now(),
            agents: self
                .store
                .state()
                .chats
                .values()
                .map(Chat::project)
                .collect(),
            questions: vec![],
            evidence: vec![],
            providers: vec![],
            projects: vec![],
            groups: vec![],
        }
    }

    fn handle(&mut self, req: &Request) -> Result<Reply, Fault> {
        self.store.verify()?;
        let id = req.id.clone();
        if matches!(req.command, Command::Hello) {
            self.connected = true;
        }
        if !self.connected {
            return Err(Fault("hello_required", "Connect first.".into()));
        }
        let Some(target) = req.command.target() else {
            return Ok(Reply::Snapshot {
                id,
                snapshot: self.snapshot(),
            });
        };
        if let Some(prior) = self.store.lookup(&id, req)? {
            return Ok(receipt(id, prior));
        }
        self.store.state().check(target)?;
        let mut next = self.store.state().clone();
        let quitting =
            matches!(req.command, Command::Quit { .. }) && target.conversation_id == MAIN;
        if !quitting {
            next.chats
                .get_mut(&target.conversation_id)
                .unwrap()
                .apply(&id, &req.command)?;
        }
        let saved = self.store.accept(&id, req, next, "saved", "Saved")?;
        self.quitting = quitting;
        Ok(receipt(id, saved))
    }
}

fn receipt(id: String, receipt: Receipt) -> Reply {
    Reply::Receipt {
        id,
        attachment_id: None,
        cursor: receipt.cursor,
        status: receipt.status,
        message: receipt.message,
    }
}

#[cfg(test)]
mod tests;
