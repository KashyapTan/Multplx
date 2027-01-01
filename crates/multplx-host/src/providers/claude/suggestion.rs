//! Claude's print-mode suggestion contains a session and a message UUID,
//! but no turn ID. Only a single confirmed human command can own the hint.
use super::*;

fn enabled(value: &str) -> bool {
    matches!(
        value.trim().to_ascii_lowercase().as_str(),
        "1" | "true" | "on" | "yes"
    )
}

#[derive(Default)]
pub(super) struct State {
    pub(super) enabled: bool,
    pub(super) disabled_by_user: bool,
    candidate: Option<Output>,
    pub(super) waiting: bool,
}

impl State {
    pub(super) fn new(config: &Config) -> Self {
        // The guarded CLI does not inherit arbitrary environment variables.
        // Respect an explicit opt-out without forwarding an enabling override.
        let disabled_by_user = std::env::var_os("CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION")
            .is_some_and(|s| !s.to_str().is_some_and(enabled));
        let enabled = config.prompt_suggestions
            && !config.probe
            && !config.verify_checkpoint
            // Side chats never receive slash-command authority. Their
            // direct send is already checked by the host before dispatch.
            && (config.role == "side_chat" || config
                .native_command_message
                .as_ref()
                .is_some_and(|id| !id.is_empty()))
            && !disabled_by_user;
        Self {
            enabled,
            disabled_by_user,
            ..Self::default()
        }
    }

    pub(super) fn settings(&mut self, response: &Value) {
        // The CLI itself enforces settings before doing any background work.
        // Never wait for or surface a draft if an opt-out was reported.
        for settings in std::iter::once(&response["effective"]).chain(
            response["sources"]
                .as_array()
                .into_iter()
                .flatten()
                .map(|s| &s["settings"]),
        ) {
            if settings["promptSuggestionEnabled"] == false
                || settings["env"]["CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION"]
                    .as_str()
                    .is_some_and(|s| !enabled(s))
            {
                self.disabled_by_user = true;
                self.enabled = false;
            }
        }
    }
}

impl Adapter {
    fn suggestion_eligible(&self) -> bool {
        self.suggestion.enabled
            && self.initialized
            && self.interrupt.is_none()
            && !self.commands.has_steers()
            && !self.compact.active()
    }

    fn suggestion_from(&self, frame: &Value) -> Option<Output> {
        if !self.suggestion_eligible()
            || frame["session_id"] != self.session
            || !frame["parent_tool_use_id"].is_null()
            || !frame["agent_id"].is_null()
            || ["isReplay", "isSynthetic", "is_replay"]
                .iter()
                .any(|k| frame.get(k).is_some_and(|v| v != false))
            || frame.get("turn_id").is_some_and(|id| id != &self.turn)
            || self.commands.correlate(frame).is_err()
        {
            return None;
        }
        let id = token(&frame["uuid"]).ok()?;
        if id == self.turn || self.seen.contains(&format!("frame:{id}")) {
            return None;
        }
        prompt_suggestion(&self.turn, frame["suggestion"].as_str()?)
    }

    pub(super) fn hold_suggestion(&mut self, frame: &Value) {
        if self.phase == Phase::Running && self.suggestion.candidate.is_none() {
            self.suggestion.candidate = self.suggestion_from(frame);
        }
    }

    pub(super) fn complete_suggestion(&mut self, status: End) -> Option<Output> {
        if status != End::Completed || !self.suggestion_eligible() {
            return None;
        }
        let candidate = self.suggestion.candidate.take();
        self.suggestion.waiting = candidate.is_none();
        candidate
    }

    pub(super) fn suggestion_trailer(&mut self, frame: &Value) -> Vec<Event> {
        if !self.suggestion.waiting || self.phase != Phase::Finished {
            return Vec::new();
        }
        match frame["type"].as_str() {
            Some("keep_alive" | "rate_limit_event") => return Vec::new(),
            Some("prompt_suggestion") => {
                self.suggestion.waiting = false;
                if let Some(Output::Event(event)) = self.suggestion_from(frame) {
                    return vec![event];
                }
            }
            _ => self.suggestion.waiting = false,
        }
        Vec::new()
    }
}
