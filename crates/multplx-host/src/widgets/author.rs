//! The only agent route into the widget registry. The authenticated caller
//! supplies scope and retry identity separately from the closed wire schema.
mod uploads;
pub(crate) use uploads::Uploads;

use super::store::WidgetStore;
use crate::{application::Values, tools};
use serde::{Deserialize, de::DeserializeOwned};
use serde_json::{Value, json};
use uploads::Text;

const GUIDE: &str =
    include_str!("../../../../macos/Runtime/.agents/skills/multplx-extension/SKILL.md");
const FIELD_BYTES: usize = 192 * 1024;
const LIMIT: &str = "Keep HTML and source within 192 KiB each.";
const INVALID: &str = "Invalid widget request. Inspect widget_guide for the supported operations.";
const PAGE: usize = 16;

pub(crate) struct Author<'a> {
    pub registry: &'a mut WidgetStore,
    pub uploads: &'a mut Uploads,
    pub scope: String,
    pub project_id: Option<&'a str>,
    pub agent: String,
    pub turn: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct List {
    #[serde(default)]
    offset: usize,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Status {
    id: String,
}

#[derive(Deserialize, Default, Clone, Copy)]
#[serde(rename_all = "lowercase")]
enum Field {
    #[default]
    Html,
    Source,
}

impl Field {
    fn key(self) -> &'static str {
        match self {
            Self::Html => "html",
            Self::Source => "source",
        }
    }
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Read {
    id: String,
    version: u64,
    #[serde(default)]
    offset: usize,
    #[serde(default)]
    field: Field,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Chunk {
    text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Stage {
    #[serde(rename = "request_id")]
    _request_id: String,
    expected_revision: u64,
    manifest: Value,
    html: Text,
    source: Option<Text>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Edit {
    #[serde(rename = "request_id")]
    _request_id: String,
    expected_revision: u64,
    id: String,
    version: u64,
    edits: Vec<Replacement>,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Replacement {
    field: Field,
    old: String,
    new: String,
}

fn parse<T: DeserializeOwned>(arguments: &Values) -> Result<T, String> {
    serde_json::from_value(json!(arguments)).map_err(|_| INVALID.into())
}

fn bounded(value: Value) -> Result<Value, String> {
    if value.to_string().len() > tools::MAX_INSPECT_BYTES {
        return Err("Widget result too large.".into());
    }
    Ok(value)
}

// Expose the authoring fields only. The native settings response can
// also contain project bindings and other private metadata.
fn item(mut record: Value) -> Value {
    if let Some(map) = record.as_object_mut() {
        map.retain(|key, _| {
            matches!(
                key.as_str(),
                "id" | "revision"
                    | "generation"
                    | "enabled"
                    | "state"
                    | "active"
                    | "candidate"
                    | "previous"
                    | "error"
                    | "grants"
                    | "placements"
                    | "provisional"
            )
        });
    }
    record
}

fn diagnose(mut record: Value) -> Value {
    let guidance = match record["state"].as_str() {
        Some("staging") => {
            "The candidate is awaiting a restricted preview. Check active.version and provisional after preview."
        }
        Some("failed") => {
            "Read the failed version and check initialization, exceptions and calls that require live access. Stage a corrected version with the current revision."
        }
        Some("rejected") => "The user declined this candidate. Respect that decision.",
        Some("disabled") => "The user disabled this widget. Only the user can enable it.",
        Some("active") if record["provisional"] == true => {
            "Preview passed. The first live start still needs confirmation. Open the widget and check status again."
        }
        _ if record["error"].is_string() => {
            "Read the active version and check runtime errors and lifecycle cleanup before staging a correction."
        }
        _ => return record,
    };
    record["diagnosis"] = json!(guidance);
    record
}

// The signed protocol guide remains available when the registry cannot
// open. Asking for instructions alone never creates a database.
pub(crate) fn guide(args: &Values) -> Result<Value, String> {
    if !args.is_empty() {
        return Err(INVALID.into());
    }
    Ok(json!({"guide":GUIDE}))
}

impl Author<'_> {
    pub(crate) fn inspect(&mut self, operation: &str, args: &Values) -> Result<Value, String> {
        bounded(match operation {
            "widget_list" => {
                let List { offset } = parse(args)?;
                let catalog = self.registry.catalog_for(&self.scope)?;
                let items = catalog["items"].as_array().ok_or(INVALID)?;
                if offset > items.len() {
                    return Err("Invalid widget list offset.".into());
                }
                let end = (offset + PAGE).min(items.len());
                let page: Vec<_> = items[offset..end].iter().cloned().map(item).collect();
                let mut value = json!({"items":page});
                if end < items.len() {
                    value["next_offset"] = json!(end);
                }
                value
            }
            "widget_status" => {
                let Status { id } = parse(args)?;
                diagnose(item(self.registry.status_for(&id, &self.scope)?))
            }
            "widget_read" => {
                let query: Read = parse(args)?;
                let bundle = self
                    .registry
                    .read_for(&query.id, query.version, &self.scope)?;
                page(&bundle, query)?
            }
            _ => return Err(INVALID.into()),
        })
    }

    pub(crate) fn invoke(&mut self, operation: &str, args: &Values) -> Result<Value, String> {
        if operation == "widget_chunk" {
            let Chunk { text } = parse(args)?;
            return self.uploads.add(&self.turn, text);
        }
        let id = args
            .get("request_id")
            .and_then(Value::as_str)
            .ok_or(INVALID)?;
        if !(1..=64).contains(&id.len())
            || !id
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_".contains(&b))
        {
            return Err(
                "Choose a request_id with 1–64 ASCII letters, digits, hyphens or underscores."
                    .into(),
            );
        }
        let request_id = tools::digest(&("widget-request/v1", &self.agent, id));
        // Bind the caller's original arguments. A retry must still resolve
        // after an edit changes the base or ephemeral chunks are evicted.
        let digest = tools::digest(&(operation, args));
        if let Some(receipt) = self.registry.replay(&self.scope, &request_id, &digest)? {
            return bounded(item(receipt));
        }
        let mut bundle = match operation {
            "widget_stage" => {
                let stage: Stage = parse(args)?;
                let mut bundle = json!({
                    "expected_revision":stage.expected_revision,
                    "manifest":stage.manifest,
                    "html":self.uploads.join(&self.turn,stage.html)?,
                });
                if let Some(source) = stage.source {
                    bundle["source"] = json!(self.uploads.join(&self.turn, source)?);
                }
                bundle
            }
            "widget_edit" => self.edit(parse(args)?)?,
            _ => return Err(INVALID.into()),
        };
        bundle["request_id"] = json!(request_id);
        bundle["request_digest"] = json!(digest);
        bounded(item(self.registry.stage_from(
            &self.scope,
            self.project_id,
            bundle,
        )?))
    }

    fn edit(&mut self, edit: Edit) -> Result<Value, String> {
        if !(1..=32).contains(&edit.edits.len()) {
            return Err("Supply 1–32 exact changes.".into());
        }
        let item = self.registry.status_for(&edit.id, &self.scope)?;
        if item["revision"] != edit.expected_revision
            || !["active", "candidate"]
                .iter()
                .any(|key| item[*key]["version"] == edit.version)
        {
            return Err(
                "The widget changed. Inspect widget_status and read the current version.".into(),
            );
        }
        let mut bundle = self
            .registry
            .read_for(&edit.id, edit.version, &self.scope)?;
        replace(&mut bundle, edit.edits)?;
        let mut result = json!({
            "manifest":bundle["manifest"],
            "expected_revision":edit.expected_revision,
            "html":bundle["html"]
        });
        if let Some(source) = bundle.get("source") {
            result["source"] = source.clone();
        }
        Ok(result)
    }
}

// Work on the private copy in order. No partial changes reach the store.
// Comparing both ends also catches overlapping matches such as aa in aaa.
fn replace(bundle: &mut Value, edits: Vec<Replacement>) -> Result<(), String> {
    for (index, change) in edits.into_iter().enumerate() {
        let field = &mut bundle[change.field.key()];
        let text = field
            .as_str()
            .ok_or("Missing source. Edit the HTML document instead.")?;
        let old = change.old.as_str();
        if old.is_empty()
            || text
                .find(old)
                .is_none_or(|first| text.rfind(old) != Some(first))
        {
            return Err(format!(
                "Change {} needs one unique, nonempty exact match.",
                index + 1
            ));
        }
        let updated = text.replacen(old, &change.new, 1);
        if updated.len() > FIELD_BYTES {
            return Err(LIMIT.into());
        }
        *field = json!(updated);
    }
    Ok(())
}

fn page(bundle: &Value, query: Read) -> Result<Value, String> {
    let field = query.field.key();
    let text = bundle[field]
        .as_str()
        .ok_or("Missing source. Read the HTML document instead.")?;
    if !text.is_char_boundary(query.offset) {
        return Err("Use a returned UTF-8 byte offset.".into());
    }
    // At most six JSON bytes per input byte, including control escapes.
    let end = text.floor_char_boundary((query.offset + 16 * 1024).min(text.len()));
    let mut value = json!({
        "manifest":bundle["manifest"],"version":query.version,
        "has_source":bundle["source"].is_string(),
        "field":field,"offset":query.offset,"bytes":text.len(),
        "text":&text[query.offset..end]
    });
    if end < text.len() {
        value["next_offset"] = json!(end);
    }
    Ok(value)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn diagnostics_expose_recovery_without_native_bindings() {
        for (state, hint) in [
            ("staging", "preview"),
            ("failed", "initialization"),
            ("disabled", "enable"),
            ("rejected", "declined"),
            ("active", "lifecycle"),
        ] {
            let response = diagnose(item(
                json!({"state":state,"error":"Failed.","project_id":"private","token":"private","document":"private","shared":true}),
            ));
            assert!(response["diagnosis"].as_str().unwrap().contains(hint));
            assert!(!response.to_string().contains("private"));
            assert!(response.get("shared").is_none());
        }
        let startup = diagnose(item(json!({"state":"active","provisional":true})));
        assert_eq!(startup["provisional"], true);
        assert!(
            startup["diagnosis"]
                .as_str()
                .unwrap()
                .contains("live start")
        );
        let active = json!({"state":"active","revision":4,"provisional":false});
        assert_eq!(diagnose(item(active.clone())), active);
    }

    #[test]
    fn replacement_rejects_ambiguous_and_absent_inputs() {
        for (field, old) in [
            (Field::Html, "aa"),
            (Field::Html, ""),
            (Field::Html, "missing"),
            (Field::Source, "aaa"),
        ] {
            let mut bundle = json!({"html":"aaa"});
            let edit = Replacement {
                field,
                old: old.into(),
                new: "b".into(),
            };
            assert!(replace(&mut bundle, vec![edit]).is_err());
            assert_eq!(bundle["html"], "aaa");
        }
    }

    #[test]
    fn chunk_limits_are_checked_before_assembly() {
        let mut uploads = Uploads::default();
        assert!(uploads.add("a", String::new()).is_err());
        assert!(uploads.add("a", "\0".into()).is_err());
        let part = uploads.add("a", "x".repeat(FIELD_BYTES / 8)).unwrap();
        let make = |count| Text::Parts {
            chunks: vec![part["chunk"].as_str().unwrap().to_owned(); count],
        };
        assert!(uploads.join("b", make(1)).is_err());
        for count in [0, 9, 129] {
            assert!(uploads.join("a", make(count)).is_err());
        }
        assert_eq!(uploads.join("a", make(8)).unwrap().len(), FIELD_BYTES);
        assert!(serde_json::from_value::<Text>(json!({"chunks":[],"extra":true})).is_err());
    }
}
