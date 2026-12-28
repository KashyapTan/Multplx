//! In-turn questions are ephemeral. Only the displayed prompt and its
//! resolution cross the normal permission history boundary. Never turn a
//! queued chat reply or a generic Allow into form data.
use super::*;
use std::collections::VecDeque;

mod verification;
pub(super) use verification::Verification;

pub(super) struct Prompt {
    pub(super) rpc: Value,
    source: Option<Source>,
    fields: VecDeque<Field>,
    message: String,
    review: Option<ReviewReason>,
    answers: Value,
    attempt: usize,
}

struct Source {
    identity: (String, Value),
    item: String,
    session_offer: bool,
    verify: bool,
}

struct Field {
    name: String,
    label: String,
    kind: Kind,
    bounds: Bounds,
}

#[derive(Default)]
struct Bounds {
    min: Option<f64>,
    max: Option<f64>,
}

impl Bounds {
    fn load(schema: &Value, label: &mut String) -> Option<Self> {
        let (min, max, units) = match schema["type"].as_str()? {
            "string" => ("minLength", "maxLength", " characters"),
            "array" => ("minItems", "maxItems", " selections"),
            "integer" | "number" => ("minimum", "maximum", ""),
            _ => return Some(Self::default()),
        };
        let number = |name: &str| match &schema[name] {
            Value::Null => Some(None),
            value if units.is_empty() || value.is_u64() => Some(Some(value.as_f64()?)),
            _ => None,
        };
        let min = number(min)?;
        let max = number(max)?;
        if min.zip(max).is_some_and(|(min, max)| min > max) {
            return None;
        }
        if let Some(min) = min {
            label.push_str(&format!(" Minimum {min}{units}."));
        }
        if let Some(max) = max {
            label.push_str(&format!(" Maximum {max}{units}."));
        }
        Some(Self { min, max })
    }

    fn allows(&self, value: &Value) -> bool {
        let amount = match value {
            Value::String(s) => s.chars().count() as f64,
            Value::Array(values) => values.len() as f64,
            Value::Number(n) => n.as_f64().unwrap_or(f64::NAN),
            _ => return true,
        };
        self.min.is_none_or(|min| amount >= min) && self.max.is_none_or(|max| amount <= max)
    }
}

enum Kind {
    Text { choices: Vec<String>, other: bool },
    Multiple(Vec<String>),
    Boolean,
    Integer,
    Number,
}

pub(super) fn safe_command(s: &str) -> bool {
    !crate::settings::sensitive(s)
        && !crate::library::skills::sensitive(s)
        && !s.split_ascii_whitespace().any(|word| {
            matches!(
                word.to_ascii_lowercase().as_str(),
                "--password" | "--token" | "--secret" | "--auth" | "--api-key"
            )
        })
        && !s.chars().any(|ch| {
            (ch.is_control() && !matches!(ch, '\n' | '\t'))
                || matches!(ch, '\u{202a}'..='\u{202e}' | '\u{2066}'..='\u{2069}')
        })
}

// Schema defaults, raw URLs, challenges and provider metadata must never
// appear in a prompt, debug output, persisted history or an automatic reply.
fn visible(s: &str) -> bool {
    if s.trim().is_empty() || s.len() > 2048 || !safe_command(s) || s.contains("://") {
        return false;
    }
    let lower = s.to_ascii_lowercase();
    if lower
        .split(|c: char| !c.is_ascii_alphanumeric())
        .any(|word| {
            matches!(
                word,
                "otp" | "token" | "cookie" | "passphrase" | "passwd" | "totp"
            )
        })
    {
        return false;
    }
    let lower = lower.replace([' ', '_', '-'], "");
    ![
        "password",
        "passcode",
        "passphrase",
        "apikey",
        "accesstoken",
        "refreshtoken",
        "secret",
        "privatekey",
        "credential",
        "authorizationcode",
        "verificationcode",
        "onetimecode",
        "sessioncookie",
        "authtoken",
    ]
    .iter()
    .any(|name| lower.contains(name))
        && !matches!(lower.as_str(), "pin" | "authorization")
}

fn display(v: &Value) -> Option<&str> {
    v.as_str().filter(|s| visible(s))
}

impl Field {
    fn question(q: &Value) -> Option<Self> {
        if q.get("isSecret").is_some_and(|secret| secret != false) {
            return None;
        }
        let name = key(&q["id"]).ok()?;
        if !visible(&name) {
            return None;
        }
        let mut label = display(&q["question"])?.to_owned();
        if !q["header"].is_null() && q["header"] != "" {
            label = format!("{}\n{label}", display(&q["header"])?);
        }
        let mut choices = vec![];
        if !q["options"].is_null() {
            let options = q["options"].as_array()?;
            if options.len() > 16 {
                return None;
            }
            for option in options {
                let value = display(&option["label"])?;
                if choices.iter().any(|s| s == value) || value.contains(['\t', '\n']) {
                    return None;
                }
                label.push_str(&format!("\n- {value}"));
                if !option["description"].is_null() && option["description"] != "" {
                    label.push_str(&format!(" — {}", display(&option["description"])?));
                }
                choices.push(value.to_owned());
            }
        }
        let other = choices.is_empty() || q["isOther"] == true;
        if !choices.is_empty() {
            label.push_str(if other {
                "\nEnter a label or your own answer."
            } else {
                "\nEnter one of the labels."
            });
        }
        Some(Self {
            name,
            label,
            kind: Kind::Text { choices, other },
            bounds: Bounds::default(),
        })
    }

    fn property(name: &str, schema: &Value) -> Option<Self> {
        if !visible(name)
            || name.contains(['\n', '\t'])
            || schema.get("isSecret").is_some_and(|v| v != false)
        {
            return None;
        }
        let mut label = name.to_owned();
        for key in ["title", "description"] {
            if !schema[key].is_null() && schema[key] != "" {
                label.push_str(&format!(" — {}", display(&schema[key])?));
            }
        }
        let kind = match schema["type"].as_str()? {
            "boolean" => {
                label.push_str("\nEnter true or false.");
                Kind::Boolean
            }
            "number" => {
                label.push_str("\nEnter a number.");
                Kind::Number
            }
            "integer" => {
                label.push_str("\nEnter a whole number.");
                Kind::Integer
            }
            "string" | "array" => {
                let multi = schema["type"] == "array";
                let schema = if multi { &schema["items"] } else { schema };
                if !schema["format"].is_null()
                    || !schema["pattern"].is_null()
                    || schema["writeOnly"] == true
                {
                    return None;
                }
                let mut choices = vec![];
                let title_key = if multi { "anyOf" } else { "oneOf" };
                let titled = !schema[title_key].is_null();
                let values = &schema[if titled { title_key } else { "enum" }];
                if !values.is_null() {
                    let values = values.as_array()?;
                    if !(1..=16).contains(&values.len()) {
                        return None;
                    }
                    label.push_str(if multi {
                        "\nEnter one or more of these values, one per line."
                    } else {
                        "\nEnter one of these values."
                    });
                    for (i, option) in values.iter().enumerate() {
                        let (value, title) = if titled {
                            (display(&option["const"])?, display(&option["title"])?)
                        } else {
                            (
                                display(option)?,
                                match schema["enumNames"].get(i) {
                                    Some(title) => display(title)?,
                                    None => "",
                                },
                            )
                        };
                        if value.contains(['\n', '\t']) || choices.iter().any(|s| s == value) {
                            return None;
                        }
                        label.push_str(&format!("\n- {value}"));
                        if !title.is_empty() {
                            label.push_str(&format!(" — {title}"));
                        }
                        choices.push(value.to_owned());
                    }
                }
                if multi {
                    if choices.is_empty() {
                        return None;
                    }
                    Kind::Multiple(choices)
                } else {
                    Kind::Text {
                        other: choices.is_empty(),
                        choices,
                    }
                }
            }
            _ => return None,
        };
        Some(Self {
            name: name.to_owned(),
            bounds: Bounds::load(schema, &mut label)?,
            label,
            kind,
        })
    }

    fn parse(&self, text: &str) -> Option<Value> {
        if !visible(text) {
            return None;
        }
        match &self.kind {
            Kind::Multiple(choices) => {
                let values: Vec<_> = text.lines().collect();
                let mut seen = BTreeSet::new();
                values
                    .iter()
                    .all(|value| seen.insert(*value) && choices.iter().any(|c| c == value))
                    .then(|| json!(values))
            }
            Kind::Boolean => text.trim().parse::<bool>().ok().map(Value::Bool),
            Kind::Integer => text.trim().parse::<i64>().ok().map(Value::from),
            Kind::Number => serde_json::from_str::<Value>(text)
                .ok()
                .filter(Value::is_number),
            Kind::Text { choices, other } => {
                (*other || choices.iter().any(|s| s == text)).then(|| json!(text))
            }
        }
        .filter(|value| self.bounds.allows(value))
    }
}

fn decline(mcp: bool) -> Value {
    if mcp {
        json!({"action":"decline"})
    } else {
        json!({"answers":{}})
    }
}

impl Prompt {
    fn new(adapter: &Adapter, id: &Value, p: &Value, mcp: bool) -> Option<Self> {
        let policy = McpPolicy::for_config(&adapter.config);
        let (source, message, fields, review) = if mcp {
            let server = display(&p["serverName"])?;
            if !matches!(
                p["mode"].as_str(),
                Some("form" | "openai/form" | "openaiForm")
            ) || key(&p["serverName"]).is_err()
                || p["requestedSchema"]["type"] != "object"
                || !p["challenge"].is_null()
                || !p["url"].is_null()
            {
                return None;
            }
            let schema = &p["requestedSchema"];
            let properties = schema["properties"].as_object()?;
            if properties.len() > 12
                || (!schema["required"].is_null()
                    && !schema["required"].as_array()?.iter().all(|name| {
                        name.as_str()
                            .is_some_and(|key| properties.contains_key(key))
                    }))
            {
                return None;
            }
            let fields = properties
                .iter()
                .map(|(name, property)| Field::property(name, property))
                .collect::<Option<VecDeque<_>>>()?;
            let identity = (server.to_owned(), p["environmentId"].clone());
            let mut matching = adapter
                .mcp_sources
                .iter()
                .filter(|(_, value)| value.identity == identity);
            let (item, call) = matching.next()?;
            // App-server provides no itemId here. Never guess which of two
            // concurrent calls to the same registration is requesting consent.
            if matching.next().is_some() || !call.allows_prompt {
                return None;
            }
            let tool = adapter.tools.get(item)?;
            if !visible(tool) {
                return None;
            }
            let (review, session_offer) = if fields.is_empty() {
                call.review(policy, p, tool)
            } else {
                (Some(ReviewReason::Input), false)
            };
            let verify = session_offer && call.lookup.is_some();
            (
                Some(Source {
                    // A failed dynamic lookup must never be an opportunity
                    // to extend approval to the rest of the session.
                    session_offer: session_offer && !verify,
                    verify,
                    identity,
                    item: item.clone(),
                }),
                format!("MCP request from {tool}\n{}", display(&p["message"])?),
                fields,
                review,
            )
        } else {
            key(&p["itemId"]).ok()?;
            let questions = p["questions"].as_array()?;
            if !(1..=12).contains(&questions.len()) {
                return None;
            }
            let mut names = BTreeSet::new();
            let fields = questions
                .iter()
                .map(Field::question)
                .collect::<Option<VecDeque<_>>>()?;
            if fields.iter().any(|f| !names.insert(&f.name)) {
                return None;
            }
            (None, String::new(), fields, Some(ReviewReason::Input))
        };
        let message = if source.as_ref().is_some_and(|s| s.verify) {
            // Wait for the provider's independent restrictions before
            // choosing the reason to show for a one-time review.
            message
        } else if source.as_ref().is_some_and(|s| s.session_offer) {
            format!(
                "{} · Multplx couldn’t verify the registration for automatic approval. Codex offers a choice of scope.\n{message}",
                policy.label()
            )
        } else if let Some(reason) = review {
            format!(
                "{} · {}\n{message}",
                policy.label(),
                reason.summary("Codex")
            )
        } else {
            message
        };
        if fields.iter().any(|f| message.len() + f.label.len() > 3900) {
            return None;
        }
        Some(Self {
            rpc: id.clone(),
            source,
            fields,
            message,
            review,
            answers: json!({}),
            attempt: 0,
        })
    }

    fn result(&self) -> Value {
        if self.source.is_some() {
            json!({"action":"accept","content":self.answers})
        } else {
            json!({"answers":self.answers})
        }
    }
}

impl Adapter {
    // Retire all prompts with the completed call. A later call may reuse
    // its item ID and server, but must acquire fresh consent.
    pub(in crate::providers::codex) fn finish_mcp_prompts(&mut self, item: &str) -> Vec<Output> {
        let mut out = self.finish_verification(item);
        self.requests.prompts.retain(|id, prompt| {
            if prompt
                .source
                .as_ref()
                .is_some_and(|source| source.item == item)
            {
                out.push(reply(&prompt.rpc, decline(true)));
                out.push(event(Event::Resolved(id.clone())));
                return false;
            }
            true
        });
        out
    }

    fn live_source(&self, prompt: &Prompt) -> bool {
        prompt.source.as_ref().is_none_or(|source| {
            McpPolicy::for_config(&self.config).external_decision()
                && !self
                    .config
                    .codex_inactive_servers
                    .contains(&source.identity.0)
                && self
                    .mcp_sources
                    .get(&source.item)
                    .is_some_and(|call| call.allows_prompt && call.identity == source.identity)
        })
    }

    pub(super) fn declined_prompt(&mut self, prompt: &Prompt) {
        if let Some(source) = &prompt.source
            && let Some(call) = self.mcp_sources.get_mut(&source.item)
        {
            call.declined = true;
        }
    }

    pub(super) fn interactive(&mut self, rpc: &Value, p: &Value, mcp: bool) -> Outputs {
        let Some(prompt) = Prompt::new(self, rpc, p, mcp).filter(|p| self.live_source(p)) else {
            if mcp {
                for call in self.mcp_sources.values_mut() {
                    if p["serverName"] == call.identity.0 && p["environmentId"] == call.identity.1 {
                        call.declined = true;
                    }
                }
            }
            return Ok(vec![
                reply(rpc, decline(mcp)),
                event(Event::Progress(INTERACTIVE_REFUSAL.into())),
            ]);
        };
        if let Some(source) = &prompt.source {
            let call = self.mcp_sources.get_mut(&source.item).ok_or(Error::Stale)?;
            call.requests += 1;
            if prompt.review.is_none() {
                return Ok(vec![reply(rpc, prompt.result())]);
            }
            // Completion needs a Tool event plus two outputs per pending
            // form. A revocation can retire several calls in a single batch.
            const MAX_BATCH: usize = crate::providers::driver::MAX_BATCH;
            let mut total = 0;
            let mut this_call = 0;
            for pending in self
                .requests
                .prompts
                .values()
                .chain(self.requests.verifying.values().map(|v| &v.prompt))
                .filter_map(|p| p.source.as_ref())
            {
                total += 1;
                this_call += usize::from(pending.item == source.item);
            }
            if this_call >= (MAX_BATCH - 1) / 2 || total >= MAX_BATCH / 2 {
                call.declined = true;
                return Ok(vec![
                    reply(rpc, decline(true)),
                    event(Event::Progress(
                        "Declined an extra form because there are too many unanswered requests."
                            .into(),
                    )),
                ]);
            }
            if source.verify
                && call.requests == 1
                && !call.declined
                && let Some(lookup) = &call.lookup
                && self.requests.verifying.len() < verification::MAX_PENDING
            {
                let (rpc, params) = lookup.query(&self.session, &source.identity);
                let request = self.request(rpc, params);
                self.requests
                    .verifying
                    .insert(self.next, Verification::new(prompt));
                return Ok(vec![request]);
            }
        }
        Ok(vec![self.prompt(prompt, false)])
    }

    fn prompt(&mut self, mut prompt: Prompt, invalid: bool) -> Output {
        let reason = prompt.review.expect("only interactive requests are queued");
        let mut summary = if prompt.source.as_ref().is_some_and(|s| s.verify) {
            let explanation = if reason == ReviewReason::Multplx {
                "Multplx couldn’t verify that this request is covered by the current grant.".into()
            } else {
                reason.summary("Codex")
            };
            let label = McpPolicy::for_config(&self.config).label();
            format!("{label} · {explanation}\n{}", prompt.message)
        } else {
            prompt.message.clone()
        };
        let prefix = if let Some(field) = prompt.fields.front() {
            let answered = prompt.answers.as_object().unwrap().len();
            summary.push_str(&format!(
                "\nQuestion {} of {}\n{}",
                answered + 1,
                answered + prompt.fields.len(),
                field.label
            ));
            if invalid {
                summary.push_str("\nCheck the requested format and omit sensitive data.");
            }
            summary.push_str("\nYour final answer submits all responses. Decline discards them.");
            "codex-input"
        } else if prompt
            .source
            .as_ref()
            .is_some_and(|source| source.session_offer)
        {
            summary.push_str("\nAllow once, or allow this tool with different arguments for the rest of this Codex session?");
            "codex-input.mcp-scope"
        } else {
            summary.push_str("\nAllow this request once?");
            "codex-confirm"
        };
        prompt.attempt += 1;
        let digest = Sha256::digest(prompt.rpc.to_string());
        let id = format!("{prefix}.{digest:x}.{}", prompt.attempt);
        self.requests.prompts.insert(id.clone(), prompt);
        event(Event::Permission {
            id,
            summary,
            reason,
        })
    }

    pub(in crate::providers::codex) fn answer_prompt(&mut self, id: &str, text: &str) -> Outputs {
        if !id.starts_with("codex-input.") {
            return Err(Error::Stale);
        }
        let mut prompt = self.requests.prompts.remove(id).ok_or(Error::Stale)?;
        let resolved = event(Event::Resolved(id.into()));
        if !self.live_source(&prompt) {
            self.declined_prompt(&prompt);
            return Ok(vec![reply(&prompt.rpc, decline(true)), resolved]);
        }
        if prompt
            .source
            .as_ref()
            .is_some_and(|source| source.session_offer)
        {
            let result = match text {
                "once" => prompt.result(),
                "session" => json!({"action":"accept","content":{},"_meta":{"persist":"session"}}),
                _ => return Ok(vec![resolved, self.prompt(prompt, true)]),
            };
            return Ok(vec![reply(&prompt.rpc, result), resolved]);
        }
        let field = prompt.fields.front().ok_or(Error::Stale)?;
        let Some(value) = field.parse(text) else {
            return Ok(vec![resolved, self.prompt(prompt, true)]);
        };
        prompt.answers[&field.name] = if prompt.source.is_some() {
            value
        } else {
            json!({"answers":[value]})
        };
        prompt.fields.pop_front();
        if !prompt.fields.is_empty() {
            return Ok(vec![resolved, self.prompt(prompt, false)]);
        }
        Ok(vec![reply(&prompt.rpc, prompt.result()), resolved])
    }

    pub(super) fn decide_prompt(&mut self, id: &str, allow: bool) -> Outputs {
        if allow && !id.starts_with("codex-confirm.") {
            return Err(Error::Stale);
        }
        let prompt = self.requests.prompts.remove(id).ok_or(Error::Stale)?;
        let result = if allow && self.live_source(&prompt) {
            prompt.result()
        } else {
            self.declined_prompt(&prompt);
            decline(prompt.source.is_some())
        };
        Ok(vec![
            reply(&prompt.rpc, result),
            event(Event::Resolved(id.into())),
        ])
    }
}
