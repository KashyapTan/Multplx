//! Single CLI owner for Settings, scripts and current session lookups.
use clap::{Parser, Subcommand};
use multplx_core::locks::DirectoryLock;
use multplx_core::process::SystemProcessProbe;
use multplx_core::skills::Catalog;
use std::ffi::OsString;
use std::path::{Path, PathBuf};
use std::time::Duration;

#[derive(Parser)]
#[command(
    name = "mx skills",
    about = "Inspect and change skills for this Multplx home and its managed agents. Changes apply on next launch."
)]
struct Options {
    #[command(subcommand)]
    command: Option<Action>,
    /// Use an existing operational home.
    #[arg(long, global = true)]
    home: Option<PathBuf>,
    /// Restrict project discovery to this checkout (default all registered checkouts).
    #[arg(long, global = true)]
    project: Option<PathBuf>,
    /// Print the complete machine-readable catalog.
    #[arg(long, global = true)]
    json: bool,
}

#[derive(Subcommand)]
enum Action {
    /// Discover local, provider and project skills without running them.
    List,
    /// Import a trusted SKILL.md file alone or a skill directory with resources.
    Add { path: PathBuf },
    /// Enable a skill using its id from list.
    Enable { id: String },
    /// Disable a skill without changing the original file.
    Disable { id: String },
}

pub(super) fn registered(home: &Path, domain: Option<&[String]>) -> Result<Vec<PathBuf>, String> {
    Ok(multplx_domain::project_registry::read_catalog(home)?
        .projects
        .into_iter()
        .filter(|p| domain.is_none_or(|ids| ids.contains(&p.project_id)))
        .flat_map(|p| p.checkouts.into_iter().map(|c| c.canonical_path))
        .collect())
}

fn execute(options: &Options, runtime: &Path, default_home: &Path) -> Result<Catalog, String> {
    let home = options.home.as_deref().unwrap_or(default_home);
    let home = multplx_core::paths::ExistingRoot::open(home).map_err(|e| e.to_string())?;
    let home = home.as_path();
    let action = options.command.as_ref().unwrap_or(&Action::List);
    let _lock = if matches!(action, Action::List) {
        None
    } else {
        let config = multplx_core::paths::ExistingRoot::open(home.join("config"))
            .map_err(|e| e.to_string())?;
        Some(
            DirectoryLock::acquire_wait(
                config.as_path().join(".skills.lock"),
                &SystemProcessProbe::default(),
                Duration::from_secs(3),
            )
            .map_err(|e| e.to_string())?,
        )
    };
    if options.home.is_none() && options.project.is_none() && matches!(action, Action::List) {
        if let Some(catalog) = Catalog::worker(runtime, home)? {
            return Ok(catalog);
        }
        if std::env::var_os("MX_WORKSPACE_PROJECT_PATH").is_some() {
            return Catalog::primary(runtime, home);
        }
    }
    let mut warnings = Vec::new();
    let projects = if let Some(path) = &options.project {
        if !path.is_dir() {
            return Err("Expected a project directory".into());
        }
        vec![path.canonicalize().map_err(|e| e.to_string())?]
    } else {
        registered(home, None).unwrap_or_else(|_| {
            warnings.push("Project registry unavailable. Showing home and global skills.".into());
            vec![]
        })
    };
    let load = || {
        if options.project.is_some() {
            Catalog::scoped(runtime, home, &projects, None)
        } else {
            Catalog::discover(runtime, home, &projects)
        }
    };
    let mut catalog = load()?;
    match action {
        Action::List => {}
        Action::Add { path } => {
            multplx_core::skills::import(home, path)?;
            catalog = load()?;
        }
        Action::Enable { id } | Action::Disable { id } => {
            catalog.set_enabled(home, id, matches!(action, Action::Enable { .. }))?;
        }
    }
    catalog.warnings.extend(warnings);
    Ok(catalog)
}

pub(crate) fn run(args: &[OsString]) -> i32 {
    let options = match Options::try_parse_from(
        std::iter::once(OsString::from("mx skills")).chain(args.iter().cloned()),
    ) {
        Ok(parsed) => parsed,
        Err(error) => {
            let _ = error.print();
            return error.exit_code();
        }
    };
    let (root, home, _) = crate::active_paths();
    let owner = std::env::var_os("MX_ROOT_HOME")
        .map(PathBuf::from)
        .filter(|path| path.is_absolute())
        .unwrap_or(home);
    let catalog = match execute(&options, &crate::runtime_root(&root), &owner) {
        Ok(catalog) => catalog,
        Err(error) => {
            eprintln!("mx skills: {error}");
            return 2;
        }
    };
    if options.json {
        println!("{}", serde_json::json!(catalog));
    } else {
        for row in catalog.skills {
            let state = if !row.available {
                "invalid"
            } else if row.enabled {
                "enabled"
            } else {
                "disabled"
            };
            println!(
                "{}  {state}  {}  {}  {}  {}",
                row.id,
                row.source,
                row.name,
                row.path.display(),
                row.reason
            );
        }
        for warning in catalog.warnings {
            eprintln!("{warning}");
        }
        println!("{}", catalog.notice);
    }
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn coordinator_uses_only_current_domain_references_in_its_private_catalog() {
        let root = tempfile::tempdir().unwrap();
        let home = root.path();
        std::fs::create_dir(home.join("data")).unwrap();
        let projects = ["stale", "current"].map(|id| {
            serde_json::json!({
                "project_id": id, "display_name": id, "aliases": [],
                "common_git_identity": id, "remote": null, "publication": "local",
                "checkouts": [{
                    "checkout_id": id, "canonical_path": home.join(id), "checkout_identity": id,
                    "common_git_dir": home.join(id).join(".git"), "ownership": "user-owned"
                }]
            })
        });
        let catalog = serde_json::json!({
            "schema_version": multplx_domain::project_registry::PROJECT_SCHEMA_VERSION,
            "projects": projects
        });
        std::fs::write(home.join("data/projects.json"), catalog.to_string()).unwrap();
        assert_eq!(registered(home, None).unwrap().len(), 2);
        assert_eq!(
            registered(home, Some(&["current".into()])).unwrap(),
            [home.join("current")]
        );
        assert!(registered(home, Some(&[])).unwrap().is_empty());
    }
}
