//! Typed, private app settings. Only the host calls this module after checking
//! the current main target and owner. Writes must have a durable intent first.
//! Never resolve an ambient provider directory or return a filesystem error.
mod history;
mod servers;
mod skills;
use servers::inventory;
pub use servers::{apply_mcp_status, codex_servers, prepare_codex_profile};
pub(crate) use servers::{
    conflicts_native_codex, prepare_cursor_profile, same_server, same_server_name,
};
pub(crate) use servers::{validate_mcp_add, validate_mcp_edit};
pub(crate) use skills::{checkout_guidance, resolve_in_checkout};
pub use skills::{file_refs, resolve_skills, skill_guidance};

use crate::protocol::{MAX_FRAME_BYTES, SettingsAction};
use crate::store::{StoreError, private_directory_handle};
use multplx_core::mcp;
use multplx_core::model_selection::defaults::{ModelDefaults, ModelSelection};
use multplx_core::usage;
use serde_json::{Value, json};

use std::path::{Path, PathBuf};
use time::OffsetDateTime;

const UNSAFE: &str = "The private settings directory is unavailable or unsafe.";
const INVALID: &str = "Check the provider, model and effort for each role.";
const ENCODE: &str = "The settings response could not be prepared.";
const PROVIDERS: [&str; 3] = ["codex", "claude", "cursor"];

/// Read-only calls must not create the directory or change permissions.
fn directory(path: &Path, create: bool) -> Result<(), String> {
    match private_directory_handle(path, create) {
        Ok(_) => Ok(()),
        Err(StoreError::Io(e)) if !create && e.kind() == std::io::ErrorKind::NotFound => Ok(()),
        Err(_) => Err(UNSAFE.into()),
    }
}

fn workspace(root: &Path, write: bool) -> Result<PathBuf, String> {
    private_directory_handle(root, false).map_err(|_| UNSAFE)?;
    let home = root.join("artifacts/settings");
    directory(&home, write)?;
    directory(&home.join("config"), write)?;
    Ok(home)
}

fn profiles(root: &Path) -> Result<[(&'static str, PathBuf); 3], String> {
    let dirs = PROVIDERS.map(|id| {
        (
            id,
            root.join("artifacts/providers").join(id).join("profile"),
        )
    });
    for (_, dir) in &dirs {
        directory(dir, false)?;
    }
    let [codex, claude, (_, cursor)] = dirs;
    let cursor = cursor.join(".cursor");
    if cursor.is_symlink() {
        return Err(UNSAFE.into());
    }
    Ok([codex, claude, ("cursor", cursor)])
}

pub(crate) fn sensitive(text: &str) -> bool {
    let lower = text.to_ascii_lowercase();
    lower
        .split(|c: char| !c.is_ascii_alphanumeric() && c != '-')
        .any(|word| word.starts_with("sk-"))
        || [
            "ghp_",
            "github_pat_",
            "xoxb-",
            "xoxp-",
            "akia",
            "eyj",
            "bearer ",
            "api_key",
            "api-key",
            "password=",
            "token=",
            "authorization:",
        ]
        .iter()
        .any(|prefix| lower.contains(prefix))
}

pub type Defaults = ModelDefaults<ModelSetting>;

#[derive(Debug, serde::Deserialize, serde::Serialize, PartialEq, Eq)]
#[serde(deny_unknown_fields)]
pub struct ModelSetting {
    pub harness: String,
    pub model: String,
    pub effort: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub binding: Option<String>,
    #[serde(default, skip_serializing_if = "std::collections::BTreeMap::is_empty")]
    pub options: std::collections::BTreeMap<String, String>,
}

impl ModelSelection for ModelSetting {
    fn validate(&self) -> Result<(), String> {
        // The CLI validates launch flags. Native choices are checked against
        // the verified provider catalog at save and again at launch.
        let valid = |id: &str| {
            !id.is_empty()
                && id.len() <= 512
                && !sensitive(id)
                && !id.chars().any(|ch| ch.is_control() || ch.is_whitespace())
        };
        if !PROVIDERS.contains(&self.harness.as_str())
            || self
                .binding
                .as_ref()
                .is_some_and(|id| id.len() != 64 || !id.bytes().all(|b| b.is_ascii_hexdigit()))
            || !valid(&self.model)
            || self.model.starts_with('-')
            || !valid(&self.effort)
            || self.options.len() > 128
            || self.options.iter().any(|(k, v)| !valid(k) || !valid(v))
            || (self.model == "default" && !self.options.is_empty())
        {
            return Err(INVALID.into());
        }
        Ok(())
    }
}

pub fn defaults(root: &Path) -> Result<Defaults, String> {
    let config = workspace(root, false)?.join("config");
    Defaults::load(&config)
        .map_err(|_| "Model preferences are unreadable. The original file was retained.".into())
}

pub(crate) fn parse_defaults(value: &Value) -> Result<Defaults, String> {
    Defaults::parse(&serde_json::to_vec(value).map_err(|_| INVALID)?).map_err(|_| INVALID.into())
}

fn save(home: &Path, desired: &Value, expected: &Value) -> Result<Value, String> {
    let next = parse_defaults(desired)?;
    let previous = parse_defaults(expected)?;
    next.save(&home.join("config"), Some(&previous))
        .map_err(|_| "The model settings changed or could not be saved. Refresh before editing.")?;
    Ok(Value::Null)
}

#[derive(Debug, Clone, Default, PartialEq, Eq, serde::Serialize, serde::Deserialize)]
pub struct Selection {
    pub provider: String,
    pub model: Option<String>,
    pub effort: Option<String>,
    pub binding: Option<String>,
    pub options: std::collections::BTreeMap<String, String>,
}

fn primary(role: &str) -> bool {
    matches!(role, "main" | "primary" | "orchestrator")
}

/// Defaults describe a new launch. Never retarget an explicit provider or
/// claim that a saved preference has been observed from a running session.
pub fn selection(root: &Path, role: &str, provider: &str) -> Result<Selection, String> {
    Ok(selected(&defaults(root)?, role, provider))
}

pub(crate) fn selected(choices: &Defaults, role: &str, provider: &str) -> Selection {
    let selected = if primary(role) {
        choices.primary.as_ref()
    } else {
        choices.assignment(role)
    };
    let Some(choice) = selected.filter(|c| provider.is_empty() || provider == c.harness) else {
        return Selection {
            provider: provider.to_owned(),
            ..Selection::default()
        };
    };
    let explicit = |value: &String| (value != "default").then(|| value.clone());
    Selection {
        provider: choice.harness.clone(),
        model: explicit(&choice.model),
        effort: explicit(&choice.effort),
        binding: choice.binding.clone(),
        options: choice.options.clone(),
    }
}

/// Resolve one batch against one settings snapshot. The host supplies the
/// verified account model only if neither the caller nor the role chose one.
pub(crate) fn assignment(
    choices: &Defaults,
    role: &str,
    provider: &str,
    model: &str,
    parent_provider: &str,
) -> Selection {
    let mut choice = selected(choices, role, provider);
    if choice.provider.is_empty() {
        choice.provider = parent_provider.to_owned();
    }
    if !model.is_empty() {
        if choice.model.as_deref() != Some(model) {
            choice.options.clear();
        }
        choice.model = Some(model.to_owned());
    }
    choice
}

/// Saved routes describe intent only. Never include profile data or imply
/// that a model has been observed or is still available.
pub(crate) fn delegation_defaults(choices: &Defaults, parent_provider: &str) -> Value {
    let route = |role| {
        let choice = assignment(choices, role, "", "", parent_provider);
        let mut row =
            json!({"provider":choice.provider,"model":choice.model,"effort":choice.effort});
        if !choice.options.is_empty() {
            row["options"] = json!(choice.options);
        }
        row
    };
    json!({"workers":route("implementer"),"researchers":route("researcher")})
}

pub(crate) fn local_usage(root: &Path, days: u16) -> Result<usage::Report, String> {
    workspace(root, false)?;
    if !(1..=365).contains(&days) {
        return Err("Choose between 1 and 365 days.".into());
    }
    let paths = profiles(root)?;
    Ok(usage::report_for(
        days,
        OffsetDateTime::now_utc(),
        |id, _, _| {
            paths
                .iter()
                .find(|(provider, _)| *provider == id)
                .map(|(_, path)| path.clone())
        },
    ))
}

fn report(root: &Path, days: u16, csv: Option<&str>) -> Result<Value, String> {
    if !(1..=365).contains(&days) {
        return Err("Choose between 1 and 365 days.".into());
    }
    let now = OffsetDateTime::now_utc();
    let result = if let Some(file) = csv {
        usage::cursor_export(days, now, Path::new(file)).map_err(
            |_| "Choose a readable Cursor usage CSV with dated token rows, up to 16 MiB.",
        )?
    } else {
        local_usage(root, days)?
    };
    serde_json::to_value(result).map_err(|_| ENCODE.into())
}

/// The unified view handles pagination after adding provider and workspace rows.
pub(crate) fn mcp_inventory(root: &Path) -> Result<Value, String> {
    inventory(
        root,
        &workspace(root, false)?,
        mcp::Action::List,
        &Value::Null,
    )
}

/// The profiles argument is a consistency check, never a redirect. Callers
/// derive projects exclusively from currently authorized checkout bindings.
pub fn execute(
    root: &Path,
    providers: &Path,
    projects: &[PathBuf],
    action: &SettingsAction,
) -> Result<Value, String> {
    execute_for_session(root, providers, projects, action, "main")
}

pub(crate) fn execute_for_session(
    root: &Path,
    providers: &Path,
    projects: &[PathBuf],
    action: &SettingsAction,
    main: &str,
) -> Result<Value, String> {
    use SettingsAction::*;
    if providers != root.join("artifacts/providers") {
        return Err(UNSAFE.into());
    }
    let home = workspace(root, !action.is_read())?;
    let value = match action {
        Models => serde_json::to_value(defaults(root)?).map_err(|_| ENCODE)?,
        SaveModels { defaults, expected } => save(&home, defaults, expected)?,
        HistoryReview { .. }
        | HistoryImport { .. }
        | HistoryRead { .. }
        | HistoryRemove { .. }
        | HistoryList { .. } => history::execute(&home, action)?,
        Skills => skills::list(root, &home, projects, main)?,
        ViewSkill {
            skill_id,
            library: false,
            revision,
            project_id: None,
        } => skills::view(root, &home, projects, skill_id, revision.as_deref())?,
        ImportSkill { path } => skills::import(root, &home, Path::new(path))?,
        ReviewSkill { skill_id, revision }
        | EditSkill {
            skill_id, revision, ..
        }
        | RemoveSkill { skill_id, revision } => {
            skills::manage(root, &home, projects, skill_id, revision, action)?
        }
        SetSkill { skill_id, enabled } => {
            skills::toggle(root, &home, projects, skill_id, *enabled)?
        }
        Mcp => inventory(root, &home, mcp::Action::List, &Value::Null)?,
        AddMcp { server } => inventory(root, &home, mcp::Action::Add, server)?,
        ReadMcp { name, revision } => servers::definition(root, &home, name, revision)?,
        EditMcp {
            name,
            revision,
            server,
        } => servers::edit(root, &home, name, revision, server)?,
        ReviewMcp { name, revision } => servers::review(root, &home, name, revision)?,
        SetMcpEnabled {
            name,
            revision,
            enabled,
        } => servers::activate(root, &home, name, revision, *enabled)?,
        RemoveMcp { name, revision } => inventory(
            root,
            &home,
            mcp::Action::Remove,
            &json!({"name":name,"revision":revision}),
        )?,
        Usage { days, cursor_csv } => report(root, *days, cursor_csv.as_deref())?,
        #[allow(unreachable_patterns)]
        _ => return Err("This settings operation requires a separate host handler.".into()),
    };
    bounded(value)
}

pub(crate) fn bounded(value: Value) -> Result<Value, String> {
    if serde_json::to_vec(&value).map_err(|_| ENCODE)?.len() > MAX_FRAME_BYTES - 4096 {
        return Err("This inventory is too large to display safely.".into());
    }
    Ok(value)
}

#[cfg(test)]
#[test]
fn assignment_precedence_keeps_the_requested_provider_and_model() {
    let choices = Defaults::parse(
        br#"{
      "worker":{"harness":"codex","model":"default","effort":"medium"},
      "researcher":{"harness":"claude","model":"research","effort":"high"}
    }"#,
    )
    .unwrap();
    let inherited = assignment(&Defaults::default(), "coordinator", "", "", "codex");
    assert_eq!(inherited.provider, "codex");
    assert!(inherited.model.is_none());
    let worker = assignment(&choices, "coordinator", "", "", "claude");
    assert_eq!(worker.provider, "codex");
    assert!(worker.model.is_none());
    let researcher = assignment(&choices, "researcher", "", "", "codex");
    assert_eq!(researcher.provider, "claude");
    assert_eq!(researcher.model.as_deref(), Some("research"));
    let explicit = assignment(&choices, "researcher", "cursor", "requested", "codex");
    assert_eq!(explicit.provider, "cursor");
    assert_eq!(explicit.model.as_deref(), Some("requested"));
    assert!(explicit.effort.is_none());
    let partial = assignment(&choices, "researcher", "codex", "", "claude");
    assert_eq!(partial.provider, "codex");
    assert!(partial.model.is_none());
    assert_eq!(
        assignment(&choices, "researcher", "", "named", "codex")
            .model
            .as_deref(),
        Some("named")
    );
}
