//! Thin CLI for the canonical filesystem project owner.

use std::ffi::OsString;
use std::io::IsTerminal;
use std::path::{Path, PathBuf};
use std::process::Command;

use multplx_domain::{
    project_discovery,
    project_registry::{self, CheckoutOwnership},
};

const HELP: &str = "Usage: mx project <register|consent|list|group|resolve|repair|forget|roots|configure|discover>\n\n  register PATH [--alias NAME] [--managed]\n      Remember an existing Git checkout; default ownership is user-owned.\n      Registration never changes checkout files, branches, index or remotes.\n  consent SELECTOR --harness codex\n      Open native Codex folder review for one registered checkout in your terminal.\n      Only if native review is outstanding in the workers' CODEX_HOME, ask the user\n      to run this in their foreground terminal, then exit the empty Codex prompt.\n      Do not repeat known approval or launch this command from an agent.\n      Registration and process exit do not establish approval.\n      Linked worktrees reuse repository consent unless an exact worktree decision takes precedence.\n      Cancellation grants nothing.\n      No model prompt, permission override, or provider trust write is supplied.\n  list\n      Print all remembered projects and group memberships, including unavailable locations, as JSON.\n  group list\n  group create NAME\n  group rename NAME NEW_NAME\n  group delete NAME\n  group add NAME SELECTOR\n  group remove NAME SELECTOR\n  group resolve NAME\n      Groups use a separate case-insensitive namespace. Add one exact checkout per project.\n      Resolve validates every member and returns its current binding and starting commit.\n      Pass each selected checkout ID separately to --project for a scoped coordinator.\n      Membership is metadata only. Forgetting a checkout removes its memberships.\n  resolve SELECTOR\n      Resolve an exact ID, alias, name or canonical path to a task-ready binding.\n      Matching groups are reported on stderr without changing the binding JSON.\n      Ambiguity lists candidate paths and missing/replaced paths fail for repair.\n  repair CHECKOUT_ID PATH\n      Update a moved checkout only when its filesystem and Git identities match.\n  forget CHECKOUT_ID\n      Remove its registry location only; never delete checkout files.\n  roots list\n  roots add PATH [--depth N]\n  roots remove PATH\n      Configure optional scan roots independently of the launch directory.\n  configure [--follow-symlinks|--no-follow-symlinks] [--exclude NAME]...\n      Set symlink traversal and, when supplied, replace excluded directory names.\n  discover [--refresh]\n      Read the persistent discovery cache, or refresh it with bounded traversal.\n      Refresh publishes bounded progress during and after every root. Candidates stay\n      unregistered until explicitly selected. Unversioned candidates are listed\n      honestly and cannot produce task/worktree bindings.\n\nRegistration, repair and resolution preserve stable per-task project/checkout/base\nidentity. Remote-free Git repositories remain task-ready. Linked worktrees keep\ndistinct checkout IDs. Discovery never executes project content or loads instructions.\n";

pub fn run(args: &[OsString]) -> i32 {
    if args.is_empty() || args.iter().any(|a| a == "--help" || a == "-h") {
        print!("{HELP}");
        return 0;
    }
    let (root, home, data) = crate::active_paths();
    if args.first().is_some_and(|arg| arg == "consent") {
        return match consent(&root, &home, args) {
            Ok(code) => code,
            Err(error) => {
                eprintln!("mx project: {error}");
                1
            }
        };
    }
    let config = std::env::var_os("MX_CONFIG_OVERRIDE")
        .map(PathBuf::from)
        .unwrap_or_else(|| home.join("config"));
    match execute(&home, &data, &config, args) {
        Ok(value) => {
            println!("{value}");
            0
        }
        Err(error) => {
            eprintln!("mx project: {error}");
            1
        }
    }
}

pub(crate) fn consent_guidance(checkout_id: &str) -> String {
    format!(
        "Codex folder consent is separate from registration and hook review. Only if native review has not already been completed for this repository with the workers' CODEX_HOME, ask the user to run in their foreground terminal: multplx projects consent {checkout_id} --harness codex. Do not repeat known approval or launch this command from an agent. Registration and process exit do not establish approval."
    )
}

fn consent(root: &Path, home: &Path, args: &[OsString]) -> Result<i32, String> {
    if args.len() != 4 || args[2] != "--harness" || args[3] != "codex" {
        return Err("usage: multplx projects consent SELECTOR --harness codex".into());
    }
    let selector = args[1].to_str().ok_or("selector must be UTF-8")?;
    let binding = project_registry::resolve_checkout(home, selector)?;
    if !std::io::stdin().is_terminal() || !std::io::stdout().is_terminal() {
        return Err("folder consent requires your foreground terminal; agents must not launch a nested consent session. Do not repeat native review already completed for this repository with the workers' CODEX_HOME; registration and process exit do not establish approval".into());
    }
    let executable = crate::harness_executable("codex")
        .ok_or("Codex is not installed; install it before reviewing folder consent")?;
    if !executable.is_absolute() {
        return Err("Codex consent requires an absolute executable path".into());
    }
    let executable = executable
        .canonicalize()
        .map_err(|error| format!("cannot resolve Codex executable: {error}"))?;
    if root
        .join("share/shell/shims/codex")
        .canonicalize()
        .ok()
        .as_ref()
        == Some(&executable)
        || std::env::current_exe().ok().as_ref() == Some(&executable)
    {
        return Err(
            "Codex consent refuses a Multplx shim; use the captured native executable".into(),
        );
    }
    // Revalidate immediately before launch; a registry selector is never provider consent.
    project_registry::validate_binding(home, &binding)?;
    eprintln!(
        "Review Codex folder access for registered checkout {} at {}.\nComplete the native review, then exit Codex (Ctrl-C at the empty prompt) to return. No model request is supplied.\nCodex reuses repository consent for valid linked worktrees unless an exact worktree decision takes precedence. Other repositories require their own review. Canceling grants no consent.",
        binding.checkout_id,
        binding.canonical_path.display()
    );
    let status = Command::new(executable)
        .arg("--cd")
        .arg(&binding.canonical_path)
        .current_dir(&binding.canonical_path)
        .env_remove("CODEX_THREAD_ID")
        .env_remove("CODEX_PARENT_THREAD_ID")
        .env_remove("MX_CODEX_IDLE_CLI")
        .status()
        .map_err(|error| format!("could not open native Codex folder review: {error}"))?;
    eprintln!("Native folder review closed; exit status does not confirm a saved trust decision.");
    Ok(status.code().unwrap_or(1))
}

fn execute(home: &Path, data: &Path, config: &Path, args: &[OsString]) -> Result<String, String> {
    let action = args[0].to_str().ok_or("command must be UTF-8")?;
    match action {
        "list" if args.len() == 1 => {
            serde_json::to_string_pretty(&project_registry::read_catalog(home)?)
                .map_err(|e| e.to_string())
        }
        "group" => group(home, &args[1..]),
        "resolve" if args.len() == 2 => {
            let selector = args[1].to_str().ok_or("selector must be UTF-8")?;
            let catalog = project_registry::read_catalog(home)?;
            let binding =
                project_registry::resolve_checkout(home, selector).map_err(|mut error| {
                    if catalog
                        .groups
                        .iter()
                        .any(|group| group.name.to_lowercase() == selector.to_lowercase())
                    {
                        error
                            .push_str("; use mx project group resolve NAME to inspect the service");
                    }
                    error
                })?;
            for group in &catalog.groups {
                if group.checkout_ids.contains(&binding.checkout_id) {
                    eprintln!(
                        "Project group {:?} ({} members). Inspect with mx project group resolve {:?}.",
                        group.name,
                        group.checkout_ids.len(),
                        group.name
                    );
                }
            }
            serde_json::to_string_pretty(&binding).map_err(|e| e.to_string())
        }
        "forget" if args.len() == 2 => {
            project_registry::unregister_checkout(
                home,
                args[1].to_str().ok_or("checkout ID must be UTF-8")?,
            )?;
            Ok("{\"unregistered\":true}".to_owned())
        }
        "repair" if args.len() == 3 => {
            serde_json::to_string_pretty(&project_registry::repair_checkout(
                home,
                args[1].to_str().ok_or("checkout ID must be UTF-8")?,
                Path::new(&args[2]),
            )?)
            .map_err(|e| e.to_string())
        }
        "roots" if args.len() == 2 && args[1] == "list" => {
            serde_json::to_string_pretty(&project_discovery::read_config(config)?)
                .map_err(|e| e.to_string())
        }
        "roots" if args.len() >= 3 && args[1] == "add" => {
            let mut depth = 4_u16;
            let mut index = 3;
            while index < args.len() {
                if args[index] != "--depth" || index + 1 >= args.len() {
                    return Err(format!("unexpected roots add argument {:?}", args[index]));
                }
                depth = args[index + 1]
                    .to_str()
                    .ok_or("--depth must be UTF-8")?
                    .parse()
                    .map_err(|_| "--depth must be an integer from 0 to 32")?;
                index += 2;
            }
            serde_json::to_string_pretty(&project_discovery::add_root(
                config,
                Path::new(&args[2]),
                depth,
            )?)
            .map_err(|e| e.to_string())
        }
        "roots" if args.len() == 3 && args[1] == "remove" => serde_json::to_string_pretty(
            &project_discovery::remove_root(config, Path::new(&args[2]))?,
        )
        .map_err(|e| e.to_string()),
        "configure" => {
            let mut follow = None;
            let mut exclusions = Vec::new();
            let mut saw_exclusions = false;
            let mut index = 1;
            while index < args.len() {
                match args[index].to_str() {
                    Some("--follow-symlinks") if follow.is_none() => follow = Some(true),
                    Some("--no-follow-symlinks") if follow.is_none() => follow = Some(false),
                    Some("--exclude") => {
                        index += 1;
                        exclusions.push(
                            args.get(index)
                                .and_then(|value| value.to_str())
                                .ok_or("--exclude requires a UTF-8 directory name")?
                                .to_owned(),
                        );
                        saw_exclusions = true;
                    }
                    _ => return Err(format!("unexpected configure argument {:?}", args[index])),
                }
                index += 1;
            }
            if follow.is_none() && !saw_exclusions {
                return Err("configure requires a symlink or exclusion option".into());
            }
            serde_json::to_string_pretty(&project_discovery::set_options(
                config,
                saw_exclusions.then_some(exclusions),
                follow,
            )?)
            .map_err(|e| e.to_string())
        }
        "discover" if args.len() == 1 => {
            serde_json::to_string_pretty(&project_discovery::read_cache(data)?.unwrap_or_else(
                || project_discovery::DiscoveryCache {
                    schema_version: project_discovery::DISCOVERY_SCHEMA_VERSION,
                    status: project_discovery::ScanStatus::Complete,
                    scanned_directories: 0,
                    completed_roots: 0,
                    total_roots: 0,
                    updated_at: 0,
                    candidates: Vec::new(),
                    errors: Vec::new(),
                },
            ))
            .map_err(|e| e.to_string())
        }
        "discover" if args.len() == 2 && args[1] == "--refresh" => {
            serde_json::to_string_pretty(&project_discovery::refresh(home, config, data)?)
                .map_err(|e| e.to_string())
        }
        "register" if args.len() >= 2 => {
            let mut alias = None;
            let mut ownership = CheckoutOwnership::UserOwned;
            let mut i = 2;
            while i < args.len() {
                match args[i].to_str() {
                    Some("--managed") if ownership == CheckoutOwnership::UserOwned => {
                        ownership = CheckoutOwnership::Managed
                    }
                    Some("--alias") if alias.is_none() => {
                        i += 1;
                        alias = Some(
                            args.get(i)
                                .and_then(|v| v.to_str())
                                .ok_or("--alias requires a UTF-8 name")?,
                        );
                    }
                    _ => return Err(format!("unexpected register argument {:?}", args[i])),
                }
                i += 1;
            }
            let binding =
                project_registry::register_project(home, Path::new(&args[1]), alias, ownership)?;
            eprintln!("{}", consent_guidance(&binding.checkout_id));
            serde_json::to_string_pretty(&binding).map_err(|e| e.to_string())
        }
        _ => Err(HELP.to_owned()),
    }
}

fn group(home: &Path, args: &[OsString]) -> Result<String, String> {
    use project_registry::GroupChange;
    let args = args
        .iter()
        .map(|arg| arg.to_str().ok_or("group arguments must be UTF-8"))
        .collect::<Result<Vec<_>, _>>()?;
    let (name, change) = match args.as_slice() {
        ["list"] => {
            return serde_json::to_string_pretty(&project_registry::read_catalog(home)?.groups)
                .map_err(|e| e.to_string());
        }
        ["resolve", name] => {
            return serde_json::to_string_pretty(&project_registry::resolve_group(home, name)?)
                .map_err(|e| e.to_string());
        }
        ["create", name] => (name, GroupChange::Create),
        ["rename", name, new] => (name, GroupChange::Rename(new)),
        ["delete", name] => (name, GroupChange::Delete),
        ["add", name, selector] => (name, GroupChange::Add(selector)),
        ["remove", name, selector] => (name, GroupChange::Remove(selector)),
        _ => return Err(HELP.into()),
    };
    serde_json::to_string_pretty(&project_registry::change_group(home, name, change)?)
        .map_err(|e| e.to_string())
}
