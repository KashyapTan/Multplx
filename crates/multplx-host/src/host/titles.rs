//! A title belongs to the first direct message, never to the provider's
//! conversation name. The fallback is saved in the same transaction as Send.
use super::*;

#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(super) struct Title {
    source: String,
    label: String,
    text: String,
    // Only the accepting process can spend this opportunity. A restart,
    // replayed receipt or replacement execution never schedules another read.
    #[serde(skip)]
    pending: bool,
}

const MAX_INPUT: usize = 1024;
const MAX_TITLE: usize = 64;

pub(super) fn private_input(text: &str) -> bool {
    !events::search::public(text)
        || text.contains("Private secret references (")
        || text.contains("secret-")
}

fn safe(text: &str) -> bool {
    let text = text.trim();
    if text.is_empty()
        || text.starts_with(['/', '$', '!'])
        || text.contains(['@', '/', '\\', '=', '\u{2063}', '\u{feff}'])
        || private_input(text)
    {
        return false;
    }
    let lower = text.to_ascii_lowercase();
    ![
        "secret",
        "password",
        "credential",
        "private key",
        "api key",
        "access key",
        "token",
        "authorization",
        "bearer",
        "mx_",
        "thread-",
        "session-",
        "turn-",
        "execution-",
        "tool_call",
    ]
    .iter()
    .any(|marker| lower.contains(marker))
        && !text.split_whitespace().any(|s| {
            s.len() >= 18
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
                && s.bytes().any(|b| b.is_ascii_digit())
        })
}

fn filler(word: &str) -> bool {
    const FILLERS: &str = "please could can will would you i me my we our need want help \
        how do to the this that a an with for of in and";
    FILLERS.split_ascii_whitespace().any(|w| w == word)
}

fn valid_word(word: &str) -> bool {
    word.chars().count() <= 28
        && word.chars().any(char::is_alphabetic)
        && word
            .chars()
            .all(|c| c.is_alphanumeric() || matches!(c, '-' | '\'' | '’' | '+' | '#'))
}

fn words(text: &str) -> impl Iterator<Item = &str> {
    text.split_whitespace()
        .map(|w| w.trim_matches(|c: char| !c.is_alphanumeric() && c != '+' && c != '#'))
        .filter(|w| valid_word(w))
}

fn normalized(text: &str) -> String {
    words(text).collect::<Vec<_>>().join(" ").to_lowercase()
}

fn local_title(text: &str) -> String {
    let mut topics = Vec::new();
    let mut action = None;
    let mut length = 0;
    for word in words(text) {
        let lower = word.to_ascii_lowercase();
        if filler(&lower) {
            continue;
        }
        let suffix = match lower.as_str() {
            "fix" | "resolve" | "repair" => "fix",
            "debug" | "diagnose" => "diagnosis",
            "check" | "review" | "inspect" | "audit" => "review",
            "summarize" => "summary",
            "add" | "build" | "create" | "implement" => "implementation",
            "write" | "draft" => "draft",
            "plan" => "plan",
            "research" => "research",
            "compare" => "comparison",
            "explain" => "overview",
            "test" => "tests",
            _ => "",
        };
        if topics.is_empty() && action.is_none() && !suffix.is_empty() {
            action = Some(suffix);
            continue;
        }
        // Leave room for the longer action words and capitalization.
        length += word.chars().count() + 1;
        if topics.len() == 4 || length > MAX_TITLE - 16 {
            break;
        }
        topics.push(word);
    }
    if topics.is_empty() {
        let Some(action) = action else {
            return "New conversation".to_owned();
        };
        topics.extend([action, "request"]);
    } else if let Some(suffix) = action {
        topics.push(suffix);
    } else {
        if topics.len() > 1 && normalized(&topics.join(" ")) == normalized(text) {
            topics.pop();
        }
        if topics.len() == 1 {
            topics.push("discussion");
        }
    }
    let title = topics.join(" ");
    let mut chars = title.chars();
    let first = chars.next().expect("nonempty subject").to_uppercase();
    format!("{first}{}", chars.as_str())
}

fn generated_title<'a>(text: &'a str, source: &str) -> Option<&'a str> {
    let text = crate::providers::suggestion_text(text)?;
    if !safe(text) || text.chars().count() > MAX_TITLE {
        return None;
    }
    let parts: Vec<_> = text.split_whitespace().collect();
    if !(2..=6).contains(&parts.len()) || !parts.iter().all(|part| valid_word(part)) {
        return None;
    }
    // The source thread can contain private instructions and tool output.
    // Only reuse the user's own vocabulary and ordinary topic descriptors.
    const DESCRIPTORS: &str = "plan planning review fix summary analysis setup update issue \
        design draft workflow discussion diagnosis implementation overview comparison investigation \
        research guide tests testing support checklist strategy schedule timeline request changes";
    let prompt = normalized(source);
    if prompt.contains(' ') && format!(" {} ", normalized(text)).contains(&format!(" {prompt} ")) {
        return None;
    }
    let mut grounded = false;
    for word in parts {
        let word = word.to_lowercase();
        if prompt.split_whitespace().any(|p| p == word) {
            grounded |= !filler(&word);
        } else if !DESCRIPTORS.split_ascii_whitespace().any(|w| w == word) {
            return None;
        }
    }
    grounded.then_some(text)
}

impl Chat {
    fn default_label(&self) -> bool {
        let agent = &self.agent;
        (agent.target.is_main() && agent.name == "Orchestrator")
            || (agent.target.is_worker_thread()
                && agent
                    .name
                    .strip_prefix("Thread ")
                    .is_some_and(|n| n.parse::<usize>().is_ok()))
    }

    pub(super) fn can_name_new_chat(&self) -> bool {
        let agent = &self.agent;
        let target = &agent.target;
        self.title.is_none()
            && agent.parent_id.is_none()
            && agent.messages.is_empty()
            && target.session_id.is_none()
            && target.generation == 1
            && target.revision == 1
            && self.default_label()
            && self.queue == QueueState::new(&target.conversation_id)
    }

    pub(super) fn update_title_source(&mut self, id: &str, command: &Command, fresh: bool) {
        let matches = |item: &str| {
            item.rsplit_once('@').is_some_and(|(message, _)| {
                self.title
                    .as_ref()
                    .is_some_and(|title| title.source == message && title.label == self.agent.name)
            })
        };
        let (source, text, attachments, references, pending) = match command {
            Command::Send {
                text,
                attachments,
                chat_reference_ids,
                ..
            } if fresh => (id, text, attachments, chat_reference_ids, true),
            Command::Edit {
                item_id,
                text,
                attachments,
                chat_reference_ids,
                ..
            } if matches(item_id) => {
                let prior = self.title.as_ref().expect("matched title");
                (
                    prior.source.as_str(),
                    text,
                    attachments,
                    chat_reference_ids,
                    prior.pending,
                )
            }
            Command::Delete { item_id, .. } if matches(item_id) => {
                self.title = None;
                return;
            }
            _ => return,
        };
        let sample = &text[..text.floor_char_boundary(MAX_INPUT.min(text.len()))];
        let allowed = safe(sample) && (text.len() <= MAX_INPUT || !private_input(text));
        let display = if allowed {
            local_title(sample)
        } else if !attachments.is_empty() {
            "File discussion".into()
        } else if !references.is_empty() {
            "Shared conversation".into()
        } else {
            "New conversation".into()
        };
        self.title = Some(Title {
            source: source.to_owned(),
            label: self.agent.name.clone(),
            text: display,
            pending: pending
                && allowed
                && text.len() <= MAX_INPUT
                && attachments.is_empty()
                && references.is_empty()
                && self.agent.provider == "codex",
        });
    }

    pub(super) fn saved_title(&self) -> Option<&str> {
        if (self.agent.target.is_worker_thread() || self.agent.target.is_main())
            && !self.default_label()
        {
            return Some(&self.agent.name);
        }
        let title = self.title.as_ref()?;
        if self.agent.name != title.label {
            return Some(&self.agent.name);
        }
        let (id, _) = self.opening_message()?;
        (title.source == id).then_some(&title.text)
    }

    pub(super) fn reserve_title(&mut self) -> Option<Title> {
        let title = self.title.as_mut()?;
        if !std::mem::take(&mut title.pending) {
            return None;
        }
        let input = &self.queue.active()?.message;
        (title.source == input.id
            && title.label == self.agent.name
            && self.agent.provider == "codex"
            && self.agent.target.session_id.is_none()
            && self.agent.messages.is_empty()
            && self.queue.accepted_send(&input.id)
            && !self.routed.contains(&input.id)
            && !self.references.contains_key(&input.id)
            && input.attachments.is_empty()
            && input.text.len() <= MAX_INPUT
            && safe(&input.text))
        .then(|| title.clone())
    }

    fn accept_title(&mut self, turn: &str, text: &str) -> bool {
        let Some(active) = self.queue.active() else {
            return false;
        };
        let Some(dispatch) = self.execution.as_mut() else {
            return false;
        };
        let Some(expected) = dispatch.title.take() else {
            return false;
        };
        if !dispatch.submitted
            || !dispatch.new_session
            || dispatch.compact
            || dispatch.failure.is_some()
            || dispatch.lost.is_some()
            || self.agent.target.turn_id.as_deref() != Some(turn)
            || active.provider_turn_id.as_deref() != Some(turn)
            || active.message.id != expected.source
            || self.title.as_ref() != Some(&expected)
            || self.agent.name != expected.label
            || !(self.queue.state() == "busy" || active.completed_cleanly())
        {
            return false;
        }
        let Some(title) = generated_title(text, &active.message.text) else {
            return false;
        };
        self.title = Some(Title {
            text: title.to_owned(),
            ..expected
        });
        true
    }
}

impl Host {
    pub(super) fn apply_title(&mut self, id: &str, turn: &str, text: &str) {
        let Some(run) = self.runs.get(id) else { return };
        let state = self.store.state();
        let target = &run.target;
        let Some(chat) = state.chats.get(&target.conversation_id) else {
            return;
        };
        if !run.thread_title
            || run.provider != "codex"
            || run.probe.is_some()
            || run.suggestion_cancelled
            || self.quitting
            || !self.connected
            || target.execution_id != id
            || target.session_id.is_none()
            || chat.agent.target != *target
            || chat.agent.provider != run.provider
            || !state.sample_eligible(chat)
            || !chat
                .launch_account(state)
                .is_ok_and(|a| run.seen_account.as_ref() == Some(&a.identity))
        {
            return;
        }
        let mut next = state.clone();
        if next
            .chat(target)
            .is_ok_and(|chat| chat.accept_title(turn, text))
        {
            // The title is optional. A failed save cannot fail the user's turn.
            let _ = self.store.commit(next);
        }
    }
}

#[cfg(test)]
mod tests;
