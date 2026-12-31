//! Exercise actual CLI boundaries and argv through isolated fake providers.
use serde_json::Value;
use std::fs;
use std::os::unix::fs::{PermissionsExt, symlink};
use std::path::{Path, PathBuf};
use std::process::{Command, Output};

fn fixture() -> tempfile::TempDir {
    let root = tempfile::tempdir().unwrap();
    for path in [
        "runtime/bin",
        "user/.agents/skills",
        "home/config",
        "home/state",
        "home/data",
        "home/projects",
        "child/config",
        "project",
    ] {
        fs::create_dir_all(root.path().join(path)).unwrap();
    }
    root
}
fn command(base: &Path) -> Command {
    let mut command = Command::new(env!("CARGO_BIN_EXE_mx"));
    command
        .env_clear()
        .env("PATH", std::env::var_os("PATH").unwrap())
        .env("HOME", base.join("user"))
        .env("MX_HOME", base.join("home"))
        .env("MX_ROOT_OVERRIDE", base.join("runtime"))
        .current_dir(base);
    // The fixture cwd is deleted after every test. Keep cargo-llvm-cov's
    // profiles in the build tree while the rest of the environment stays isolated.
    if let Some(path) = std::env::var_os("LLVM_PROFILE_FILE").map(PathBuf::from)
        && path.is_absolute()
        && path.extension().is_some_and(|ext| ext == "profraw")
        && path
            .parent()
            .is_some_and(|dir| Path::new(env!("CARGO_BIN_EXE_mx")).starts_with(dir))
    {
        command.env("LLVM_PROFILE_FILE", path);
    }
    command
}
fn success(output: Output) -> String {
    assert!(
        output.status.success(),
        "{}",
        String::from_utf8_lossy(&output.stderr)
    );
    String::from_utf8(output.stdout).unwrap()
}
fn list(base: &Path, args: &[&str]) -> Value {
    serde_json::from_str(&success(
        command(base)
            .arg("skills")
            .args(args)
            .args(["--json", "--home", "home", "--project", "project"])
            .output()
            .unwrap(),
    ))
    .unwrap()
}
fn create(base: &Path, root: &str, name: &str) -> PathBuf {
    let folder = base.join(root).join(name);
    fs::create_dir_all(&folder).unwrap();
    fs::write(
        folder.join("SKILL.md"),
        format!(
            "---\nname: {name}\ndescription: >-\n  Test {name}\n  skills.\n---\nPrivate body\n"
        ),
    )
    .unwrap();
    folder
}
fn skill<'a>(catalog: &'a Value, name: &str) -> &'a Value {
    catalog["skills"]
        .as_array()
        .unwrap()
        .iter()
        .find(|s| s["name"] == name)
        .unwrap()
}

#[test]
fn lists_locations_aliases_and_propagates_preferences_to_nested_homes() {
    let temp = fixture();
    let base = temp.path();
    let shared = create(base, "library", "linked");
    symlink(&shared, base.join("user/.agents/skills/shared")).unwrap();
    fs::create_dir_all(base.join("user/.claude/skills")).unwrap();
    symlink(&shared, base.join("user/.claude/skills/also")).unwrap();
    for (path, name) in [
        ("runtime/.agents/skills", "builtin"),
        ("home/.agents/skills", "home"),
        ("user/.codex/skills/.system", "codex"),
        ("user/.claude/skills", "claude"),
        ("user/.cursor/skills", "cursor"),
        ("user/.pi/agent/skills", "pi"),
        ("project/.agents/skills", "project"),
    ] {
        create(base, path, name);
    }
    let catalog = list(base, &["list"]);
    let linked = skill(&catalog, "linked");
    assert_eq!(linked["aliases"].as_array().unwrap().len(), 2);
    assert_eq!(linked["nativeProviders"].as_array().unwrap().len(), 4);
    assert_eq!(linked["description"], "Test linked skills.");
    assert_eq!(linked["source"], "global");
    assert_eq!(catalog["skills"].as_array().unwrap().len(), 8);
    for name in [
        "builtin", "home", "codex", "claude", "cursor", "pi", "project",
    ] {
        assert_eq!(skill(&catalog, name)["source"], name);
    }
    assert_eq!(
        skill(&catalog, "project")["project"],
        base.join("project")
            .canonicalize()
            .unwrap()
            .to_str()
            .unwrap()
    );
    assert!(catalog["warnings"].as_array().unwrap().is_empty());
    let id = linked["id"].as_str().unwrap();
    assert_eq!(
        skill(&list(base, &["disable", id]), "linked")["enabled"],
        false
    );
    for (home, role) in [
        ("home", "orchestrator"),
        ("child", "sub-orchestrator"),
        ("child", "implementer"),
    ] {
        let value: Value = serde_json::from_str(&success(
            command(base)
                .env("MX_HOME", base.join(home))
                .env("MX_ROOT_HOME", base.join("home"))
                .env("MX_TASK_ID", role)
                .args(["skills", "list", "--json"])
                .output()
                .unwrap(),
        ))
        .unwrap();
        assert_eq!(skill(&value, "linked")["enabled"], false);
        assert!(!value.to_string().contains("Private body"));
    }
    assert_eq!(
        skill(&list(base, &["enable", id]), "linked")["enabled"],
        true
    );
    assert!(!base.join("child/config/skills.json").exists());
    assert!(shared.join("SKILL.md").is_file());
    assert!(success(command(base).args(["skills", "list"]).output().unwrap()).contains("enabled"));
    assert!(
        success(command(base).args(["skills", "--help"]).output().unwrap()).contains("disable")
    );
    for args in [
        vec!["--bad"],
        vec!["enable", "unknown"],
        vec!["list", "--project", "missing"],
    ] {
        assert!(
            !command(base)
                .arg("skills")
                .args(args)
                .output()
                .unwrap()
                .status
                .success()
        );
    }
}

#[test]
fn managed_provider_argv_and_imports_are_scoped_to_the_selected_home() {
    let temp = fixture();
    let base = temp.path();
    let folder = create(base, "downloads", "travel");
    fs::write(folder.join("resource.txt"), "companion").unwrap();
    let source = create(base, "user/.agents/skills", "old");
    let catalog = list(base, &["add", "downloads/travel"]);
    assert_eq!(skill(&catalog, "travel")["source"], "custom");
    let id = skill(&catalog, "old")["id"].as_str().unwrap();
    list(base, &["disable", id]);
    let runtime = base.join("runtime");
    fs::write(runtime.join("AGENTS.md"), "fixture\n").unwrap();
    for script in [
        "mx-lock.sh",
        "mx-native-observe.sh",
        "mx-subagent-pretool-check.sh",
        "mx-codex-idle.sh",
        "mx-turnend-guard.sh",
    ] {
        let path = runtime.join("bin").join(script);
        fs::write(&path, "#!/bin/sh\nexit 0\n").unwrap();
        fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
    }
    let real = base.join("provider");
    fs::write(
        &real,
        r#"#!/bin/sh
printf '%s\n' "$@" > "$MX_HOME/argv"
while [ "$#" -gt 0 ]; do
  if [ "$1" = "--plugin-dir" ]; then
      cat "$2/skills/travel/resource.txt" > "$MX_HOME/resource" || exit 1
  fi
  shift
done
sleep 0.08
"#,
    )
    .unwrap();
    fs::set_permissions(&real, fs::Permissions::from_mode(0o700)).unwrap();
    fs::create_dir_all(base.join("user/.codex")).unwrap();
    let config = base.join("user/.codex/config.toml");
    let original = "[[skills.config]]\nname='hidden'\nenabled=false\n[[skills.config]]\npath='/other/SKILL.md'\nenabled=false\n";
    fs::write(&config, original).unwrap();
    for (provider, key) in [
        ("codex", "MX_REAL_CODEX"),
        ("claude", "MX_REAL_CLAUDE"),
        ("cursor", "MX_REAL_CURSOR_AGENT"),
        ("pi", "MX_REAL_PI"),
    ] {
        success(
            command(base)
                .args(["launch-harness", provider])
                .env(key, &real)
                .env("MX_LAUNCH_VALIDATED", "1")
                .output()
                .unwrap(),
        );
        let argv = fs::read_to_string(base.join("home/argv")).unwrap();
        match provider {
            "codex" => {
                assert!(argv.contains("skills.config=[") && argv.contains("/old/SKILL.md"));
                assert!(argv.contains("hidden") && argv.contains("/other/SKILL.md"));
            }
            "pi" => assert!(
                argv.contains("--no-skills")
                    && argv.contains("--skill")
                    && argv.contains("travel")
                    && !argv.contains("/old/")
            ),
            _ => {
                assert!(argv.contains("--plugin-dir"));
                assert_eq!(
                    fs::read_to_string(base.join("home/resource")).unwrap(),
                    "companion"
                );
                fs::remove_file(base.join("home/resource")).unwrap();
                if provider == "claude" {
                    assert!(argv.contains("skillOverrides") && argv.contains("\"old\":\"off\""));
                }
            }
        }
    }
    assert!(source.join("SKILL.md").is_file());
    assert_eq!(fs::read_to_string(&config).unwrap(), original);
    assert!(folder.join("resource.txt").is_file());
}

#[test]
fn source_move_preserves_native_opt_outs_without_importing_checkout_skills() {
    let temp = fixture();
    let base = temp.path().canonicalize().unwrap();
    let root = base.join("runtime");
    let old = create(&base, "runtime/.agents/skills", "old-path");
    create(&base, "runtime/.agents/skills", "local-name");
    create(&base, "user/.agents/skills", "independent");
    create(&base, "user/.agents/skills", "permitted");
    create(&base, "user/.agents/skills", "manual");
    create(&base, "project/.agents/skills", "assigned");
    fs::create_dir_all(base.join("user/.codex")).unwrap();
    fs::create_dir_all(root.join(".claude")).unwrap();
    let config = base.join("user/.codex/config.toml");
    let rules = format!(
        "[[skills.config]]\npath='{}'\nenabled=false\n",
        old.join("SKILL.md").display()
    );
    fs::write(&config, &rules).unwrap();
    fs::write(
        root.join(".claude/settings.local.json"),
        r#"{"skillOverrides":{"local-name":"off","independent":"off","assigned":"off","manual":"user-invocable-only"}}"#,
    )
    .unwrap();
    // Record what Pi actually receives. An explicit --skill would re-enable
    // the file even if the catalog marked it as unavailable.
    let assert_pi_launch = || {
        let args = success(
            command(&base)
                .args(["launch-harness", "pi"])
                .env("MX_REAL_PI", "/bin/echo")
                .env("MX_LAUNCH_VALIDATED", "1")
                .output()
                .unwrap(),
        );
        assert!(args.contains("--no-skills"), "{args}");
        assert!(args.contains("/permitted/SKILL.md"), "{args}");
        assert!(!args.contains("/independent/SKILL.md"), "{args}");
        assert!(!args.contains("/developer-only/"), "{args}");
    };
    fs::write(root.join("AGENTS.md"), "runtime instructions\n").unwrap();
    symlink("/usr/bin/true", root.join("bin/mx-lock.sh")).unwrap();
    let before = list(&base, &["list"]);
    assert_pi_launch();
    let runtime = root.join("cli/Runtime");
    fs::create_dir_all(&runtime).unwrap();
    fs::rename(root.join("AGENTS.md"), runtime.join("AGENTS.md")).unwrap();
    symlink("../../bin", runtime.join("bin")).unwrap();
    fs::rename(root.join(".agents"), runtime.join(".agents")).unwrap();
    create(&base, "runtime/.agents/skills", "developer-only");
    let after = list(&base, &["list"]);
    assert_pi_launch();
    for name in ["old-path", "local-name", "independent", "assigned"] {
        assert_eq!(skill(&before, name)["available"], false);
        assert_eq!(skill(&after, name)["id"], skill(&before, name)["id"]);
        assert_eq!(skill(&after, name)["available"], false);
        assert_eq!(skill(&after, name)["enabled"], false);
    }
    for catalog in [&before, &after] {
        assert_eq!(skill(catalog, "manual")["explicitOnly"], true);
        assert_eq!(skill(catalog, "permitted")["enabled"], true);
    }
    assert!(!after.to_string().contains("developer-only"));
    assert_eq!(fs::read_to_string(config).unwrap(), rules);
}

#[test]
fn native_disables_survive_catalog_lookup_and_cross_provider_launches() {
    let temp = fixture();
    let base = temp.path().canonicalize().unwrap();
    let path = create(&base, "user/.agents/skills", "hidden");
    let explicit = create(&base, "user/.agents/skills", "manual");
    let pi = create(&base, "user/.pi/agent/skills", "pi-hidden");
    let project = create(&base, "project/.agents/skills", "branch");
    create(&base, "user/.claude/skills", "claude-hidden");
    fs::create_dir_all(base.join("user/.codex")).unwrap();
    fs::write(base.join("user/.codex/config.toml"),
        format!("[[skills.config]]\npath='{}'\nenabled=false\n[[skills.config]]\npath='{}'\nenabled=false\n",path.join("SKILL.md").display(),project.join("SKILL.md").display())).unwrap();
    fs::write(
        base.join("user/.claude/settings.json"),
        r#"{"skillOverrides":{"claude-hidden":"off","manual":"user-invocable-only"}}"#,
    )
    .unwrap();
    fs::write(
        base.join("user/.pi/agent/settings.json"),
        format!(r#"{{"skills":["-{}"]}}"#, pi.display()),
    )
    .unwrap();
    let catalog = list(&base, &["list"]);
    for name in ["hidden", "claude-hidden", "pi-hidden", "branch"] {
        assert_eq!(skill(&catalog, name)["available"], false);
        assert_eq!(skill(&catalog, name)["enabled"], false);
        assert!(
            skill(&catalog, name)["reason"]
                .as_str()
                .unwrap()
                .contains("settings")
        );
    }
    assert_eq!(skill(&catalog, "manual")["explicitOnly"], true);
    assert!(explicit.join("SKILL.md").exists());
    let worktree = base.join("worker");
    create(&base, "worker/.agents/skills", "branch");
    let scope = serde_json::json!([[worktree], base.join("project")]);
    let child: Value = serde_json::from_str(&success(
        command(&base)
            .env("MX_HOME", base.join("child"))
            .env("MX_ROOT_HOME", base.join("home"))
            .env("MX_TASK_ID", "worker")
            .env("MX_SKILL_SCOPE", scope.to_string())
            .args(["skills", "list", "--json"])
            .output()
            .unwrap(),
    ))
    .unwrap();
    assert_eq!(skill(&child, "branch")["enabled"], false);
    assert!(
        skill(&child, "branch")["path"]
            .as_str()
            .unwrap()
            .contains("/worker/")
    );
}

#[test]
fn only_the_bound_project_controls_shared_skill_discovery() {
    let tmp = fixture();
    let root = tmp.path().canonicalize().unwrap();
    let global = create(&root, "user/.agents/skills", "shared");
    create(&root, "user/.agents/skills", "global-review");
    let a = root.join("project");
    let b = root.join("other");
    fs::create_dir_all(a.join(".claude")).unwrap();
    fs::create_dir_all(a.join(".codex")).unwrap();
    fs::create_dir(&b).unwrap();
    fs::write(
        a.join(".claude/settings.json"),
        r#"{"skillOverrides":{"global-review":"off"}}"#,
    )
    .unwrap();
    fs::write(
        a.join(".codex/config.toml"),
        format!(
            "[[skills.config]]\npath='{}'\nenabled=false\n",
            global.join("SKILL.md").display()
        ),
    )
    .unwrap();
    let lookup = |cmd: &mut Command| -> Value {
        serde_json::from_str(&success(
            cmd.args(["skills", "list", "--json"]).output().unwrap(),
        ))
        .unwrap()
    };
    assert_eq!(skill(&list(&root, &["list"]), "shared")["enabled"], false);
    for (checkout, enabled) in [(&a, false), (&b, true)] {
        let primary = lookup(command(&root).env("MX_WORKSPACE_PROJECT_PATH", checkout));
        let worker = lookup(command(&root).env("MX_TASK_ID", "worker").env(
            "MX_SKILL_SCOPE",
            serde_json::json!([[checkout], checkout]).to_string(),
        ));
        for name in ["global-review", "shared"] {
            assert_eq!(skill(&primary, name)["enabled"], enabled);
            assert_eq!(skill(&worker, name)["enabled"], enabled);
        }
    }
}

#[test]
fn default_listing_keeps_local_skills_and_warns_when_project_registry_is_corrupt() {
    let temp = fixture();
    let root = temp.path();
    create(root, "home/.agents/skills", "available");
    create(root, "home/.agents/skills", "hidden");
    let broken = create(root, "home/.agents/skills", "invalid");
    fs::write(broken.join("SKILL.md"), "missing header").unwrap();
    let registry = root.join("home/data/projects.json");
    fs::write(&registry, "not JSON").unwrap();
    let initial: Value = serde_json::from_str(&success(
        command(root).args(["skills", "--json"]).output().unwrap(),
    ))
    .unwrap();
    let hidden = skill(&initial, "hidden")["id"].as_str().unwrap();
    assert!(
        initial["warnings"][0]
            .as_str()
            .unwrap()
            .contains("Project registry unavailable")
    );
    let output = command(root)
        .args(["skills", "disable", hidden])
        .output()
        .unwrap();
    assert!(String::from_utf8_lossy(&output.stderr).contains("Project registry unavailable"));
    let text = success(output);
    assert!(text.contains("enabled  home  available"));
    assert!(text.contains("disabled  home  hidden"));
    assert!(text.contains("invalid  home  invalid"));
    assert_eq!(fs::read_to_string(&registry).unwrap(), "not JSON");
    let prefs = root.join("home/config/skills.json");
    let before = fs::read(&prefs).unwrap();
    let invalid = skill(&initial, "invalid")["id"].as_str().unwrap();
    let failure = command(root)
        .args(["skills", "enable", invalid])
        .output()
        .unwrap();
    assert_eq!(failure.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&failure.stderr).contains("Missing YAML"));
    assert_eq!(fs::read(prefs).unwrap(), before);
}

#[test]
fn invalid_worker_scope_and_linked_preferences_do_not_fall_back_to_unscoped_data() {
    let temp = fixture();
    let root = temp.path();
    create(root, "home/.agents/skills", "private");
    let bad_scope = command(root)
        .env("MX_TASK_ID", "worker")
        .env("MX_SKILL_SCOPE", "malformed")
        .args(["skills", "list", "--json"])
        .output()
        .unwrap();
    assert_eq!(bad_scope.status.code(), Some(2));
    assert!(bad_scope.stdout.is_empty());
    assert!(String::from_utf8_lossy(&bad_scope.stderr).contains("Invalid skill project scope"));
    let external = root.join("external");
    fs::write(&external, r#"{"disabled":[]}"#).unwrap();
    symlink(&external, root.join("home/config/skills.json")).unwrap();
    let failure = command(root)
        .args(["skills", "add", "home/.agents/skills/private"])
        .output()
        .unwrap();
    assert_eq!(failure.status.code(), Some(2));
    assert!(String::from_utf8_lossy(&failure.stderr).contains("Expected a regular file"));
    assert_eq!(fs::read_to_string(external).unwrap(), r#"{"disabled":[]}"#);
    assert!(!root.join("home/config/skills").exists());
}

#[test]
fn coordinator_preserves_peer_skills_but_inherits_shared_restrictions() {
    let temp = fixture();
    let base = temp.path().canonicalize().unwrap();
    let a = base.join("project");
    let b = base.join("other");
    create(&base, "user/.agents/skills", "shared");
    for root in ["project/.agents/skills", "other/.agents/skills"] {
        create(&base, root, "local");
    }
    fs::create_dir_all(a.join(".claude")).unwrap();
    fs::write(
        a.join(".claude/settings.json"),
        r#"{"skillOverrides":{"shared":"off","local":"off"}}"#,
    )
    .unwrap();
    let lookup = |projects: &[&Path]| -> Value {
        serde_json::from_str(&success(
            command(&base)
                .env("MX_TASK_ID", "coordinator")
                .env(
                    "MX_SKILL_SCOPE",
                    serde_json::json!([projects, null]).to_string(),
                )
                .args(["skills", "list", "--json"])
                .output()
                .unwrap(),
        ))
        .unwrap()
    };
    for projects in [[a.as_path(), b.as_path()], [b.as_path(), a.as_path()]] {
        let catalog = lookup(&projects);
        assert_eq!(skill(&catalog, "shared")["enabled"], false);
        let local = catalog["skills"]
            .as_array()
            .unwrap()
            .iter()
            .filter(|s| s["name"] == "local")
            .collect::<Vec<_>>();
        assert_eq!(local.len(), 2);
        for row in local {
            assert_eq!(row["enabled"], row["project"] == serde_json::json!(b));
        }
    }
    let restricted = lookup(&[&a]);
    assert_eq!(skill(&restricted, "local")["enabled"], false);
    assert_eq!(skill(&restricted, "shared")["enabled"], false);
    let independent = lookup(&[&b]);
    assert_eq!(skill(&independent, "local")["enabled"], true);
    assert_eq!(skill(&independent, "shared")["enabled"], true);
    fs::create_dir_all(base.join("runtime/.claude")).unwrap();
    fs::write(
        base.join("runtime/.claude/settings.json"),
        r#"{"skillOverrides":{"local":"off"}}"#,
    )
    .unwrap();
    assert_eq!(skill(&lookup(&[&b]), "local")["enabled"], false);
}
