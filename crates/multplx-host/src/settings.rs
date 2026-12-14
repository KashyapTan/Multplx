//! Typed, private app settings. Only the host calls this module after checking
//! the current main target and owner. Writes must have a durable intent first.
//! Never resolve an ambient provider directory or return a filesystem error.
mod skills;
pub use skills::{file_refs, resolve_skills, skill_guidance};

use crate::protocol::{MAX_FRAME_BYTES, SettingsAction};
use crate::store::{StoreError, private_directory_handle};
use multplx_core::mcp::{self, Provider};
use multplx_core::model_selection::defaults::Defaults;
use multplx_core::usage;
use serde_json::{Value, json};
use std::collections::BTreeMap;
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

fn sensitive(text: &str) -> bool {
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

fn check_defaults(value: Defaults) -> Result<Defaults, String> {
    for choice in [&value.primary, &value.worker, &value.researcher]
        .into_iter()
        .flatten()
    {
        if !PROVIDERS.contains(&choice.harness.as_str())
            || sensitive(&choice.model)
            || !choice
                .model
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._:-+".contains(&b))
        {
            return Err(INVALID.into());
        }
    }
    Ok(value)
}

pub fn defaults(root: &Path) -> Result<Defaults, String> {
    let config = workspace(root, false)?.join("config");
    check_defaults(
        Defaults::load(&config)
            .map_err(|_| "Model preferences are unreadable. The original file was retained.")?,
    )
}

fn save(home: &Path, desired: &Value, expected: &Value) -> Result<Value, String> {
    let parse = |value: &Value| {
        check_defaults(
            Defaults::parse(&serde_json::to_vec(value).map_err(|_| INVALID)?)
                .map_err(|_| INVALID)?,
        )
    };
    let next = parse(desired)?;
    let previous = parse(expected)?;
    next.save(&home.join("config"), Some(&previous))
        .map_err(|_| "The model settings changed or could not be saved. Refresh before editing.")?;
    Ok(Value::Null)
}

#[derive(Debug, Default, PartialEq, Eq)]
pub struct Selection {
    pub provider: String,
    pub model: Option<String>,
    pub effort: Option<String>,
}

fn primary(role: &str) -> bool {
    matches!(role, "main" | "primary" | "orchestrator")
}

/// Defaults describe a new launch. Never retarget an explicit provider or
/// claim that a saved preference has been observed from a running session.
pub fn selection(root: &Path, role: &str, provider: &str) -> Result<Selection, String> {
    Ok(selected(&defaults(root)?, role, provider))
}

fn selected(choices: &Defaults, role: &str, provider: &str) -> Selection {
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
        choice.model = Some(model.to_owned());
    }
    choice
}

fn inventory(root: &Path, home: &Path, action: mcp::Action, body: &Value) -> Result<Value, String> {
    let [(_, codex), (_, claude), (_, cursor)] = profiles(root)?;
    let paths = BTreeMap::from([
        (Provider::Codex, codex.join("config.toml")),
        (Provider::Claude, claude.join(".claude.json")),
        (Provider::Cursor, cursor.join("mcp.json")),
    ]);
    if action == mcp::Action::Add {
        if body["command"]
            .as_str()
            .is_some_and(|s| !Path::new(s).is_absolute())
        {
            return Err("Choose a local executable by its absolute path.".into());
        }
        if sensitive(&body.to_string()) {
            return Err(
                "Remove credentials and use the provider’s authentication controls.".into(),
            );
        }
    }
    let input = serde_json::to_vec(body).map_err(|_| ENCODE)?;
    let mut value = mcp::manage(
        action,
        input.as_slice(),
        &home.join("config/mcp.json"),
        &paths,
    )?;
    if action != mcp::Action::List {
        return Ok(Value::Null);
    }
    // The shared reader exposes only names and ownership metadata. Keep its
    // native user-profile language out of the app's private profile context.
    if let Some(servers) = value["servers"].as_array_mut() {
        for server in servers {
            if server["managed"] == false {
                server["source"] = json!("Private profile");
            }
            if let Some(rows) = server["harnesses"].as_array_mut() {
                for row in rows {
                    if row["status"] == "configured" {
                        row["detail"] = json!(
                            "Saved in this app’s private profile. A new provider session may require approval."
                        );
                    }
                }
            }
        }
    }
    Ok(value)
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
        let paths = profiles(root)?;
        usage::report_for(days, now, |id, _, _| {
            paths
                .iter()
                .find(|(provider, _)| *provider == id)
                .map(|(_, path)| path.clone())
        })
    };
    serde_json::to_value(result).map_err(|_| ENCODE.into())
}

/// The profiles argument is a consistency check, never a redirect. Callers
/// derive projects exclusively from currently authorized checkout bindings.
pub fn execute(
    root: &Path,
    providers: &Path,
    projects: &[PathBuf],
    action: &SettingsAction,
) -> Result<Value, String> {
    use SettingsAction::*;
    if providers != root.join("artifacts/providers") {
        return Err(UNSAFE.into());
    }
    let home = workspace(root, !action.is_read())?;
    let value = match action {
        Models => serde_json::to_value(defaults(root)?).map_err(|_| ENCODE)?,
        SaveModels { defaults, expected } => save(&home, defaults, expected)?,
        Skills => skills::list(root, &home, projects)?,
        ImportSkill { path } => skills::import(root, &home, Path::new(path))?,
        SetSkill { skill_id, enabled } => {
            skills::toggle(root, &home, projects, skill_id, *enabled)?
        }
        Mcp => inventory(root, &home, mcp::Action::List, &Value::Null)?,
        AddMcp { server } => inventory(root, &home, mcp::Action::Add, server)?,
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
