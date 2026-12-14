//! The same home-scoped choices serve Settings, the launcher and dispatch.
use multplx_backend::harness::HarnessConfig;
use multplx_backend::headroom::{HeadroomPaths, QueueRecord};
use multplx_core::model_selection::defaults::{Defaults, Selection};
use multplx_domain::lifecycle::{spawn::Request, subagent_model};
use std::{ffi::OsString, path::Path};

const HELP: &str = r#"Usage: mx models get
       mx models set JSON [--expected JSON]
Read or replace this home's config/models.json. Use --expected to reject stale edits.
Example: mx models set '{"primary":{"harness":"codex","model":"default","effort":"high"},"worker":{"harness":"claude","model":"sonnet","effort":"default"},"researcher":null}'
A missing/null primary uses the remembered provider. A missing/null worker keeps legacy harness settings. A missing/null researcher uses worker. For one assignment, pass mx spawn --harness H --model M --effort E. Changes apply to new launches only."#;

pub(crate) fn run(args: &[OsString]) -> i32 {
    if args.iter().any(|arg| arg == "--help" || arg == "-h") {
        println!("{HELP}");
        return 0;
    }
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(std::path::PathBuf::from)
        .unwrap_or_else(|| super::active_paths().1.join("config"));
    match command(&config, args) {
        Ok(value) => {
            println!("{}", serde_json::to_string(&value).expect("model defaults"));
            0
        }
        Err(error) => {
            eprintln!("mx models: {error}");
            2
        }
    }
}

fn command(config: &Path, args: &[OsString]) -> Result<Defaults, String> {
    let parse = |value: &OsString| Defaults::parse(value.as_encoded_bytes());
    let (desired, expected) = match args {
        [get] if get == "get" => return active_defaults(config, None),
        [set, json] if set == "set" => (parse(json)?, None),
        [set, json, flag, previous] if set == "set" && flag == "--expected" => {
            (parse(json)?, Some(parse(previous)?))
        }
        _ => return Err(HELP.into()),
    };
    desired.save(config, expected.as_ref())?;
    Ok(desired)
}

/// Standing homes keep a launch-time snapshot. Read a fresh inherited choice
/// only via the same validated task ancestry used for shared admission.
/// Never use an ambient MX_ROOT_HOME, or redirect a local settings write.
pub(crate) fn active_defaults(
    config: &Path,
    verified: Option<&HeadroomPaths>,
) -> Result<Defaults, String> {
    if std::env::var_os("MX_TASK_ID").is_some_and(|task| !task.is_empty())
        && multplx_domain::inheritance::inherits("models.json")
            .map_err(|error| error.to_string())?
    {
        let resolved;
        let paths = match verified {
            Some(paths) => paths,
            None => {
                resolved = super::shared_headroom_paths()?;
                &resolved
            }
        };
        let home = super::active_paths().1;
        if std::fs::canonicalize(&home).unwrap_or(home) != paths.root_home {
            return Defaults::load(&paths.config);
        }
    }
    Defaults::load(config)
}

pub(crate) fn worker_defaults(
    config: &Path,
    verified: Option<&HeadroomPaths>,
    settings: &HarnessConfig,
    role: &str,
    private: bool,
    fallback: &str,
) -> Result<Selection, String> {
    if let Some(selected) = active_defaults(config, verified)?.assignment(role) {
        return Ok(selected.clone());
    }
    Ok(Selection {
        harness: fallback.to_owned(),
        model: private
            .then(|| settings.daemon_model())
            .flatten()
            .unwrap_or_else(|| "default".into()),
        effort: private
            .then(|| settings.daemon_effort())
            .flatten()
            .unwrap_or_else(|| "default".into()),
    })
}

/// Replacement defaults follow the previous process, even if Settings changed
/// during execution. A pending replacement may itself have selected a new model.
fn recorded(state: &Path, id: &str) -> Result<Option<Selection>, String> {
    let operation = state.join(format!(".spawn-{id}.operation"));
    if operation.exists() {
        let raw = multplx_core::filesystem::read_bounded_regular(operation, 1024 * 1024)
            .map_err(|error| error.to_string())?;
        let fields: serde_json::Value =
            serde_json::from_slice(&raw).map_err(|error| error.to_string())?;
        let field = |name: &str| {
            fields[name]
                .as_str()
                .map(str::to_owned)
                .ok_or("missing replacement provider identity")
        };
        return Ok(Some(Selection {
            harness: field("harness")?,
            model: field("model")?,
            effort: field("effort")?,
        }));
    }
    let meta = state.join(format!("{id}.meta"));
    if !meta.exists() {
        return Ok(None);
    }
    let raw = multplx_core::filesystem::read_bounded_regular(
        meta,
        subagent_model::MAX_TASK_METADATA_BYTES,
    )
    .map_err(|error| error.to_string())?;
    let text = std::str::from_utf8(&raw).map_err(|error| error.to_string())?;
    subagent_model::read_meta(id, text)?;
    let field = |key: &str| {
        text.lines()
            .find_map(|line| line.strip_prefix(key))
            .map(str::to_owned)
    };
    Ok(field("harness=").map(|harness| Selection {
        harness,
        model: field("model=").unwrap_or_else(|| "default".into()),
        effort: field("effort=").unwrap_or_else(|| "default".into()),
    }))
}

/// Resolve after the parser establishes the accepted role, before calculating
/// harness-specific resources, CODEX_HOME or durable admission identity.
pub(crate) fn apply_worker(
    request: &mut Request,
    config: &Path,
    settings: &HarnessConfig,
    state: &Path,
    queued: Option<&QueueRecord>,
    paths: &multplx_backend::headroom::HeadroomPaths,
    request_id: &str,
) -> Result<bool, String> {
    let explicit = request.overrides.harness;
    if !explicit {
        let frozen = if let Some(q) =
            queued.filter(|q| q.task_id == request.id && q.canonical_model.is_some())
        {
            Some(Selection {
                harness: q.harness.clone(),
                model: q.model.clone(),
                effort: q.effort.clone(),
            })
        } else if let Some(selection) = recorded(state, &request.id)? {
            Some(selection)
        } else {
            multplx_backend::headroom::admitted_selection(paths, request_id, &request.id, state)
                .map_err(|error| error.to_string())?
        };
        let selection = match frozen {
            Some(value) => value,
            None => worker_defaults(
                config,
                Some(paths),
                settings,
                &request.role,
                request.private_home,
                &request.harness,
            )?,
        };
        request.harness = selection.harness;
        if !request.overrides.model {
            request.model = selection.model;
        }
        if !request.overrides.effort {
            request.effort = selection.effort;
        }
    }
    if request.harness == "codex" && request.effort == "max" {
        eprintln!("warning: Codex does not support max effort. Its native default will be used.");
    }
    if request.harness == "cursor"
        && request.effort != "default"
        && (request.model == "default" || request.model.contains('['))
    {
        return Err("Cursor effort requires an explicit model without bracket options".into());
    }
    Ok(explicit)
}
