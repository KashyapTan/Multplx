//! Only consider a provider Auto-mode offer for the exact active tool.
//! Forwarded server forms can also carry metadata, so an approval kind, an
//! empty schema, a message or a tool annotation alone grants nothing.
//! Never respond with a persistent policy amendment or cache a user decision.
use super::registrations::{APPS_TRANSPORT, Lookup};
use super::*;

pub(in crate::providers::codex) struct ActiveMcp {
    pub(in crate::providers::codex) identity: (String, Value),
    arguments: Option<[u8; 32]>,
    plugin: Option<String>,
    connector: Option<String>,
    // Legacy activity can supply a different top-level ID. It can revoke
    // consent but must never attest a connector or authorize a lookup.
    legacy_connector: Option<String>,
    link: Option<String>,
    scoped: bool,
    requirement: Option<ReviewReason>,
    pub(super) lookup: Option<Lookup>,
    pub(super) requests: usize,
    pub(super) allows_prompt: bool,
    // Keep refusals bound to the active item even after its form is gone.
    pub(in crate::providers::codex) declined: bool,
}

fn digest(value: &Value) -> Option<[u8; 32]> {
    value.as_object()?;
    let mut hash = Sha256::new();
    serde_json::to_writer(&mut hash, value).ok()?;
    Some(hash.finalize().into())
}

impl ActiveMcp {
    // Codex's Auto router skips a read-only tool or one marked both
    // non-destructive and closed-world. A subsequent form is independent
    // input from the server. Destructive tools retain manual review too.
    pub(super) fn auto_possible(hints: &Value) -> bool {
        (hints.is_null() || hints.is_object())
            && ["readOnlyHint", "destructiveHint", "openWorldHint"]
                .iter()
                .all(|key| hints[key].is_null() || hints[key].is_boolean())
            && hints["readOnlyHint"] != true
            && hints["destructiveHint"] != true
            && !(hints["destructiveHint"] == false && hints["openWorldHint"] == false)
    }

    pub(in crate::providers::codex) fn progress(&mut self) {
        // The initial approval precedes execution. Revoke a pending proof
        // if progress crosses its reply, but still allow genuine user input.
        self.scoped = false;
        self.lookup = None;
    }

    fn invalidate(&mut self) {
        self.lookup = None;
        self.allows_prompt = false;
        self.declined = true;
    }

    fn observe_status(&mut self, update: &Value) {
        // An old connected result can cross a restart or failure. A ready
        // notification never restores the authority of an earlier call.
        if update["name"] == self.identity.0
            && update["environmentId"] == self.identity.1
            && update["status"] != "ready"
        {
            self.invalidate();
        }
    }

    pub(in crate::providers::codex) fn new(item: &Value, adapter: &Adapter) -> Result<Self> {
        let app = &item["appContext"];
        let connector = key(&app["connectorId"]).ok();
        let legacy_connector = key(&item["connectorId"])
            .ok()
            .filter(|id| Some(id) != connector.as_ref());
        let link = key(&app["linkId"]).ok();
        let scoped = (app.is_null() || connector.is_some())
            && Self::auto_possible(item)
            && (app["linkId"].is_null() || link.is_some())
            && (item["environmentId"].is_null() || key(&item["environmentId"]).is_ok())
            && (item["pluginId"].is_null() || key(&item["pluginId"]).is_ok());
        let requirement = adapter.registrations.check(item, adapter)?;
        let lookup = if requirement == Some(ReviewReason::Multplx)
            && adapter.config.existing_codex.is_some()
            && item["status"] == "inProgress"
        {
            adapter.registrations.lookup(item)
        } else {
            None
        };
        Ok(Self {
            identity: (key(&item["server"])?, item["environmentId"].clone()),
            arguments: digest(&item["arguments"]),
            plugin: key(&item["pluginId"]).ok(),
            connector,
            legacy_connector,
            link,
            scoped,
            lookup,
            requests: 0,
            declined: false,
            allows_prompt: adapter.registrations.allows_prompt(item),
            requirement: if item["status"] == "inProgress" {
                requirement
            } else {
                Some(ReviewReason::Provider)
            },
        })
    }

    /// The provider's router metadata and a verified live
    /// registration are both necessary. A scope offer is not a grant.
    /// Answer only this exact call, never request session persistence.
    pub(super) fn review(
        &self,
        policy: McpPolicy,
        request: &Value,
        tool: &str,
    ) -> (Option<ReviewReason>, bool) {
        let meta = &request["_meta"];
        let scoped = policy.full() && self.session_offer(request, tool);
        let requirement = match meta["codex_approval_kind"].as_str() {
            Some("browser_auth") => Some(ReviewReason::Authentication),
            _ if meta["codex_requires_user_input"] == true => Some(ReviewReason::Input),
            // Only Auto-mode calls can offer session scope. An unverified
            // registration must not conceal a one-shot provider challenge.
            Some("mcp_tool_call")
                if policy.full()
                    && self.requirement == Some(ReviewReason::Multplx)
                    && (!scoped
                        || self.lookup.is_some() && (self.requests > 0 || self.declined)) =>
            {
                Some(ReviewReason::Provider)
            }
            Some("mcp_tool_call") if self.requirement.is_some() => self.requirement,
            Some("mcp_tool_call") if scoped && self.requests == 0 && !self.declined => None,
            Some(_) => Some(ReviewReason::Provider),
            None => Some(ReviewReason::Source),
        };
        let review = policy.review(requirement);
        // Missing or colliding native bindings do not warrant a lasting
        // exception. An eligible live lookup can consume the offer once.
        let offer = scoped
            && review == Some(ReviewReason::Multplx)
            && (self.lookup.is_some()
                || self.plugin.is_none() && self.identity.0 != APPS_TRANSPORT);
        (review, offer)
    }

    fn session_offer(&self, request: &Value, tool: &str) -> bool {
        let meta = &request["_meta"];
        let Some(fields) = meta.as_object() else {
            return false;
        };
        let session =
            meta["persist"] == "session" || meta["persist"] == json!(["session", "always"]);
        let Some(name) = meta["tool_name"].as_str() else {
            return false;
        };
        if !self.scoped
            || !session
            || request.as_object().is_none_or(|fields| {
                fields.keys().any(|name| {
                    !matches!(
                        name.as_str(),
                        "threadId"
                            | "turnId"
                            | "serverName"
                            | "environmentId"
                            | "mode"
                            | "requestedSchema"
                            | "message"
                            | "_meta"
                    )
                })
            })
            || !Self::auto_possible(&meta["tool_annotations"])
            || request["mode"] != "form"
            || request["requestedSchema"] != json!({"type":"object","properties":{}})
            || meta["codex_approval_kind"] != "mcp_tool_call"
            || tool != format!("{}/{name}", self.identity.0)
            || self.arguments.is_none()
            || meta
                .get("tool_params")
                .is_none_or(|args| digest(args) != self.arguments)
            || fields.keys().any(|key| {
                !matches!(
                    key.as_str(),
                    "persist"
                        | "codex_approval_kind"
                        | "tool_name"
                        | "tool_params"
                        | "tool_params_display"
                        | "tool_annotations"
                        | "tool_title"
                        | "tool_description"
                        | "source"
                        | "connector_id"
                        | "connector_name"
                        | "connector_description"
                        | "link_id"
                        | "link_is_implicit"
                )
            })
        {
            return false;
        }
        match &self.connector {
            Some(connector) => {
                meta["source"] == "connector"
                    && meta["connector_id"] == *connector
                    && meta["link_id"] == json!(self.link)
            }
            None => {
                self.identity.0 != APPS_TRANSPORT
                    && fields.keys().all(|key| {
                        key != "source"
                            && !key.starts_with("connector_")
                            && !key.starts_with("link_")
                    })
            }
        }
    }
}

impl Adapter {
    pub(in crate::providers::codex) fn revoke_mcp(
        &mut self,
        method: &str,
        update: &Value,
    ) -> Outputs {
        let mut revoked = vec![];
        for (item, call) in &mut self.mcp_sources {
            if method == "mcpServer/startupStatus/updated" {
                call.observe_status(update);
            } else if self.registrations.disabled(
                call.plugin.as_deref(),
                call.connector.as_deref(),
                call.legacy_connector.as_deref(),
            ) || method == "thread/environment/disconnected"
                && update["environmentId"].is_string()
                && update["environmentId"] == call.identity.1
            {
                call.invalidate();
            }
            if !call.allows_prompt {
                revoked.push(item.clone());
            }
        }
        let mut out = vec![];
        for item in revoked {
            out.extend(self.finish_mcp_prompts(&item));
        }
        Ok(out)
    }
}
