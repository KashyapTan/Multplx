//! Successful MCP use is presentation evidence, never an access grant.
//! Keep the last success per scoped tool and bound the cost of durable snapshots.
use super::*;
use crate::{providers::common::Integration, tools::digest};

#[cfg(test)]
mod tests;

const MAX_USES: usize = 256;

#[derive(Clone, Serialize, Deserialize)]
pub(super) struct IntegrationUse {
    pub(super) id: String,
    pub(super) provider: String,
    pub(super) server: String,
    pub(super) tools: Vec<String>,
    pub(super) last_used_ms: u64,
    #[serde(skip)]
    pub(super) live: bool,
    pub(super) library: Option<(String, String)>,
    pub(super) approved_revision: Option<String>,
    pub(super) native_id: Option<String>,
    pub(super) native_tool_id: Option<String>,
    pub(super) organization: bool,
    pub(super) connector: Option<String>,
    pub(super) conversation_id: String,
    pub(super) project: Option<String>,
}

#[derive(Clone, Serialize, Deserialize)]
struct Record {
    view: IntegrationUse,
    // These private pins and execution identifiers never enter the read model.
    scope: String,
    #[serde(skip)]
    execution: Option<String>,
    #[serde(skip)]
    connection: Option<String>,
    #[serde(skip)]
    credentials: Option<(u64, u64)>,
    requires_session: bool,
}

#[derive(Clone, Default)]
pub(super) struct History(Arc<BTreeMap<String, Record>>);

// Copy on change. Streaming chat updates clone the enclosing state.
impl Serialize for History {
    fn serialize<S: serde::Serializer>(&self, s: S) -> Result<S::Ok, S::Error> {
        self.0.as_ref().serialize(s)
    }
}

impl<'de> Deserialize<'de> for History {
    fn deserialize<D: serde::Deserializer<'de>>(d: D) -> Result<Self, D::Error> {
        BTreeMap::deserialize(d).map(|rows| Self(Arc::new(rows)))
    }
}

fn execution(target: &Target) -> Option<String> {
    Some(digest(&(
        &target.owner_id,
        &target.execution_id,
        target.session_id.as_ref()?,
        target.turn_id.as_ref()?,
    )))
}

fn scope(chat: &Chat, owner: &str) -> String {
    digest(&(
        &chat.agent.target.home_id,
        &chat.agent.target.conversation_id,
        &chat.agent.project_id,
        &chat.agent.provider,
        owner,
    ))
}

fn active(chat: &Chat) -> bool {
    chat.execution.as_ref().is_some_and(|dispatch| {
        dispatch.submitted && dispatch.terminal.is_none() && dispatch.failure.is_none()
    })
}

pub(super) struct LibraryUse {
    pub(super) id: String,
    pub(super) revision: String,
    pub(super) credentials: (u64, u64),
}

impl State {
    pub(super) fn observe_integration(
        &mut self,
        target: &Target,
        account_id: Option<&str>,
        source: &Integration,
        library: Option<LibraryUse>,
    ) {
        // A side turn must not change Settings or evict workspace history.
        if target.is_side_chat() {
            return;
        }
        let Some(chat) = self.chats.get(&target.conversation_id) else {
            return;
        };
        let provider = &chat.agent.provider;
        let Some(account) = self.verified_account(provider) else {
            return;
        };
        let Some(execution) = execution(target) else {
            return;
        };
        if &chat.agent.target != target
            || !active(chat)
            || account_id != Some(account.identity.as_str())
            || chat.account.as_ref() != Some(&account.identity)
        {
            return;
        }
        let owner = native::owner(provider, account);
        let scope = scope(chat, &owner);
        let connection = native::binding(account);
        let approved_revision = if library.is_none() && provider == "codex" {
            chat.execution
                .as_ref()
                .and_then(|dispatch| dispatch.servers.revision(&source.server))
        } else {
            None
        };
        let native_key = |raw: &String| {
            let (kind, _) = raw.split_once(':')?;
            Some(digest(&(&owner, kind, raw)))
        };
        let credentials = library.as_ref().map(|entry| entry.credentials);
        let library = library.map(|entry| (entry.id, entry.revision));
        let id = digest(&(
            "mcp-use/v1",
            &scope,
            &library,
            &approved_revision,
            &source.source,
            // A provider without stable inventory identifiers can only attest
            // to this session's registration.
            (library.is_none() && source.native.is_none()).then_some(&target.session_id),
        ));
        let key = digest(&(&id, &source.tool));
        let mut view = IntegrationUse {
            id,
            provider: provider.clone(),
            server: source.server.clone(),
            tools: vec![source.tool.clone()],
            last_used_ms: now(),
            live: false,
            library,
            approved_revision,
            native_id: None,
            native_tool_id: None,
            organization: source.organization,
            connector: source.connector.clone(),
            conversation_id: target.conversation_id.clone(),
            project: chat.agent.project_id.clone(),
        };
        if view.approved_revision.is_none() && view.library.is_none() {
            view.native_id = source.native.as_ref().and_then(native_key);
            view.native_tool_id = source.native_tool.as_ref().and_then(native_key);
        }
        let rows = Arc::make_mut(&mut self.observations.0);
        if rows.len() >= MAX_USES
            && !rows.contains_key(&key)
            && let Some(oldest) = rows
                .iter()
                .min_by_key(|(_, record)| record.view.last_used_ms)
                .map(|(k, _)| k.clone())
        {
            rows.remove(&oldest);
        }
        rows.insert(
            key,
            Record {
                view,
                scope,
                execution: Some(execution),
                connection: Some(connection),
                credentials,
                requires_session: credentials.is_some_and(|pair| pair != (0, 0)),
            },
        );
        self.native.changed();
    }

    pub(super) fn expire_integration_uses(&mut self, target: &Target) {
        let Some(pin) = execution(target) else { return };
        if self
            .observations
            .0
            .values()
            .any(|r| r.execution.as_ref() == Some(&pin))
        {
            for row in Arc::make_mut(&mut self.observations.0).values_mut() {
                if row.execution.as_ref() == Some(&pin) {
                    row.execution = None;
                }
            }
            self.native.changed();
        }
    }
}

impl Host {
    pub(super) fn integration_uses(&self) -> Vec<IntegrationUse> {
        let state = self.store.state();
        state
            .observations
            .0
            .values()
            .filter_map(|row| {
                let view = &row.view;
                let account = state.verified_account(&view.provider)?;
                let chat = state.chats.get(&view.conversation_id)?;
                if chat.account.as_ref() != Some(&account.identity)
                    || scope(chat, &native::owner(&view.provider, account)) != row.scope
                {
                    return None;
                }
                if let Some((id, revision)) = &view.library {
                    let generations = (
                        crate::library::auth::generation(&self.home, id, revision),
                        crate::library::secrets::generation(&self.home, id, revision),
                    );
                    if row.credentials.unwrap_or_default() != generations
                        || row.requires_session && row.credentials.is_none()
                    {
                        return None;
                    }
                }
                let mut view = view.clone();
                let target = &chat.agent.target;
                view.live = active(chat)
                    && row.execution.is_some()
                    && row.execution == execution(target)
                    && row.connection == Some(native::binding(account))
                    && self.runs.get(&target.execution_id).is_some_and(|run| {
                        run.probe.is_none()
                            && run.provider == view.provider
                            && &run.target == target
                            && run.seen_account.as_ref() == Some(&account.identity)
                    });
                Some(view)
            })
            .collect()
    }
}
