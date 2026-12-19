//! One ACP stdio MCP server per guarded Cursor execution.
//! https://agentclientprotocol.com/protocol/v1/session-setup
//! https://agentclientprotocol.com/protocol/v1/tool-calls
//!
//! A request on the private transport is insufficient to run an action.
//! Match it to the active ACP tool observation (including arguments) and use
//! that durable provider ID. The MCP request number only routes the reply.
//! No role, home, parent, session or turn is selected by the MCP peer.
mod calls;
mod transport;
pub use transport::stdio_main;

use super::common::{Config, Error, Event};
use crate::{
    owner::ProcessProof,
    tools::{Mcp, McpEvent, mcp_result, schemas},
};
use calls::Calls;
use serde_json::Value;
use std::path::Path;
use transport::Channel;

pub(super) fn mcp_servers(config: &Config) -> Result<Vec<Value>, Error> {
    match (&config.cursor_mcp, config.tools.is_empty()) {
        (None, true) => Ok(vec![]),
        (Some(server), false) if config.provider == "cursor" && !config.probe => {
            Ok(vec![server.clone()])
        }
        _ => Err(Error::Policy),
    }
}

pub(super) struct Bridge {
    channel: Channel,
    tools: Vec<Value>,
    mcp: Mcp,
    discovered: bool,
    calls: Calls,
}

impl Bridge {
    pub(super) fn bind(helper: &Path, config: &mut Config) -> Result<Option<Self>, Error> {
        if config.cursor_mcp.is_some() {
            return Err(Error::Policy);
        }
        if config.provider != "cursor" || config.tools.is_empty() {
            return Ok(None);
        }
        if config.probe
            || config.bridge.is_some()
            || !config.mcp_servers.is_empty()
            || !helper.is_absolute()
            || helper.to_str().is_none()
            || config.tools != schemas(&config.role)
        {
            return Err(Error::Policy);
        }
        let (channel, server) = Channel::bind(helper).map_err(|_| Error::Transport)?;
        config.cursor_mcp = Some(server);
        Ok(Some(Self {
            channel,
            tools: config.tools.clone(),
            mcp: Mcp::New,
            discovered: false,
            calls: Calls::default(),
        }))
    }

    // Cursor Agent awaits MCP connect when opening the ACP session. It can
    // defer tools/list until the first prompt. An initialization response
    // must have reached the private channel before Ready, and discovery
    // must finish before any invocation can leave that channel.
    pub(super) fn ready(&self) -> bool {
        self.mcp != Mcp::New
    }

    pub(super) fn observe(&mut self, frame: &Value) -> Result<(), Error> {
        self.calls.observe(frame)
    }

    pub(super) fn decide(&mut self, id: &str, allow: bool) -> Result<(), Error> {
        self.calls.decide(id, allow)
    }

    pub(super) fn poll(
        &mut self,
        active: bool,
        proof: &ProcessProof,
        submitted: bool,
    ) -> Result<Option<Event>, Error> {
        if let Some(event) = self.calls.next(active)? {
            return Ok(Some(event));
        }
        let Some(line) = self.channel.receive(proof).map_err(|_| Error::Transport)? else {
            return Ok(None);
        };
        let request: Value = serde_json::from_slice(&line).map_err(|_| Error::Protocol)?;
        let listing = request["method"] == "tools/list" && self.mcp == Mcp::Ready;
        match self
            .mcp
            .receive(request, &self.tools)
            .map_err(|_| Error::Protocol)?
        {
            McpEvent::Notification => (),
            McpEvent::Reply(response) => {
                self.channel
                    .respond(response)
                    .map_err(|_| Error::Transport)?;
                self.discovered |= listing;
            }
            McpEvent::Call { id, name, args } => {
                if !self.discovered || !(active || submitted) {
                    return Err(Error::Stale);
                }
                self.calls.receive(id, name, args, line.len())?;
            }
        }
        self.calls.next(active)
    }

    pub(super) fn result(&mut self, id: &str, result: Value, error: bool) -> Result<(), Error> {
        let rpc = self.calls.reply(id)?;
        self.channel
            .respond(mcp_result(rpc, result, error))
            .map_err(|_| Error::Uncertain)
    }
}

#[cfg(test)]
mod tests;
