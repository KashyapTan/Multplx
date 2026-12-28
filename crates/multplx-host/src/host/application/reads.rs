//! Application reads share the desktop inspection budgets. Keep the original
//! route and intent on the owner. Only the public projection crosses back.
use super::*;

// Wire identifiers forbid whitespace. A desktop correlation cannot address a
// provider read even if the caller knows the provider's entire receipt key.
pub(in crate::host) fn reader_id(key: &str) -> String {
    format!("agent {key}")
}

pub(in crate::host) struct PendingRead {
    caller: Caller,
    revision: u64,
    inventory: Option<String>,
    tool: Option<(String, Value)>,
}

impl PendingRead {
    pub(in crate::host) fn call(&self) -> Option<String> {
        self.tool.as_ref().map(|(id, _)| id.clone())
    }

    pub(in crate::host) fn validate(&self, host: &Host, target: &Target) -> Result<(), String> {
        let state = host.store.state();
        self.caller.authorize(state)?;
        if !target.is_main() && !state.application.worker_mcp() {
            return Err(FORBIDDEN.into());
        }
        if state.session_of(&target.conversation_id) != Some(self.caller.session(state)?)
            || self
                .caller
                .requester()
                .is_some_and(|id| id != target.conversation_id)
            || state.application.revision != self.revision
            || state.check(target).is_err()
            || self
                .inventory
                .as_ref()
                .is_some_and(|pin| *pin != inspection::Settings::capture(host).inventory_binding())
        {
            return Err(CHANGED.into());
        }
        Ok(())
    }

    pub(in crate::host) fn accept(
        self,
        host: &mut Host,
        target: &Target,
        result: Result<Reply, String>,
    ) -> Result<Value, Fault> {
        host.store.verify()?;
        self.validate(host, target)?;
        let Some((call, args)) = self.tool else {
            return Err(FORBIDDEN.to_owned().into());
        };
        let Reply::Settings { value, .. } = result? else {
            return Err(CHANGED.to_owned().into());
        };
        check_turn(host.store.state(), target)?;
        // Never publish a dispatch-time copy over intervening messages or edits.
        let mut state = host.store.state().clone();
        state.acknowledge_actor(target)?;
        state.check_space_for(&target.conversation_id)?;
        let key = format!(
            "tool:{}",
            state.chats[&target.conversation_id].tool_receipt(&call)
        );
        host.store.accept(
            &key,
            &("mx_application", args),
            state,
            "saved",
            &value.to_string(),
        )?;
        host.schedule = true;
        Ok(value)
    }
}

impl Host {
    pub(in crate::host) fn start_agent_read(
        &mut self,
        actor: &Target,
        key: &str,
        call: &str,
        args: &Value,
        request: &Action,
    ) -> Result<bool, Fault> {
        if !matches!(request, Action::Inspect { .. }) {
            return Ok(false);
        }
        Ok(self
            .start_application_read(
                &reader_id(key),
                actor,
                &Caller::agent(actor),
                request,
                Some((call, args)),
            )?
            .is_some())
    }

    pub(super) fn start_application_read(
        &mut self,
        id: &str,
        target: &Target,
        caller: &Caller,
        request: &Action,
        tool: Option<(&str, &Value)>,
    ) -> Result<Option<Reply>, Fault> {
        let Action::Inspect {
            operation,
            arguments,
        } = request
        else {
            return Ok(None);
        };
        let state = self.store.state();
        caller.authorize(state)?;
        if !target.is_main()
            && (operation != "library_preview_local" || !state.application.worker_mcp())
        {
            return Err(FORBIDDEN.to_owned().into());
        }
        if tool.is_some() {
            check_turn(state, target)?;
        }
        let Some(command) = operations::inspection_command(target, operation, arguments)? else {
            return Ok(None);
        };
        let class = self.admit_inspection(id, &command)?;
        let Command::Settings { action, .. } = command else {
            return Err(FORBIDDEN.to_owned().into());
        };
        let inventory = !matches!(
            action,
            SettingsAction::DetectProvider { .. } | SettingsAction::Models
        );
        let settings = if inventory {
            inspection::Settings::capture(self)
        } else {
            inspection::Settings::for_read(self, &action)
        };
        let pending = PendingRead {
            caller: caller.clone(),
            revision: state.application.revision,
            inventory: inventory.then(|| settings.inventory_binding()),
            tool: tool.map(|(id, args)| (id.to_owned(), args.clone())),
        };
        let (operation, arguments) = (operation.clone(), arguments.clone());
        let reply_id = id.to_owned();
        let session = caller.session(state)?;
        let conversations = state
            .chats
            .keys()
            .filter(|cid| operations::visible(state, caller, session, cid))
            .cloned()
            .collect::<std::collections::BTreeSet<_>>();
        let caller = caller.clone();
        let receipt = self.launch_inspection(id, target, class, false, move || {
            let mut value = operations::inspect_settings(settings, &action, &operation, arguments)?;
            if let Some(items) = value.get_mut("items").and_then(Value::as_array_mut) {
                items.retain(|row| {
                    review::visible_selection(row, |cid| conversations.contains(cid))
                });
            }
            caller.check_size(&value)?;
            Ok(Reply::Settings {
                id: reply_id,
                value,
            })
        })?;
        self.application_reads.insert(id.to_owned(), pending);
        Ok(Some(receipt))
    }

    pub(in crate::host) fn active_read_target(&self, target: &Target) -> bool {
        let state = self.store.state();
        !self.quitting
            && state.check(target).is_ok()
            && self
                .runs
                .get(&target.execution_id)
                .is_some_and(|run| run.target == *target)
            // Another simultaneous tool may be awaiting permission. Its
            // question must neither swallow this reply nor be resolved by it.
            && matches!(state.chats[&target.conversation_id].queue.state(), "busy" | "blocked")
            && state.chats[&target.conversation_id]
                .execution
                .as_ref()
                .is_some_and(|run| {
                    run.terminal.is_none() && run.failure.is_none()
                })
    }

    pub(in crate::host) fn submit_read(
        &mut self,
        target: &Target,
        id: String,
        response: Result<Value, Fault>,
    ) -> Result<(), Fault> {
        if !self.active_read_target(target) {
            return Ok(());
        }
        let (result, error) = match response {
            Ok(value) => (value, false),
            Err(Fault(code, message)) => (json!({"code":code,"message":message}), true),
        };
        self.submit(target, Control::ToolResult { id, result, error })
    }
}
