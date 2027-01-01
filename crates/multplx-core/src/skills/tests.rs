use super::launch::RuleScope;
use super::*;
use std::os::unix::fs::{PermissionsExt, symlink};

fn write(root: &Path, name: &str, description: &str) -> PathBuf {
    let path = root.join(name);
    fs::create_dir_all(&path).unwrap();
    fs::write(path.join("SKILL.md"),format!("---\nname: {name}\ndescription: '{description}'\ndisable-model-invocation: true\n---\nBODY-NEVER-INCLUDED\n")).unwrap();
    path
}

#[test]
fn import_safely_distinguishes_single_files_from_complete_skill_trees() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let config = home.join("config");
    fs::create_dir(&config).unwrap();
    let input = write(&home, "complete", "Description");
    let script = input.join("scripts/run.sh");
    fs::create_dir(input.join("scripts")).unwrap();
    fs::write(&script, "#!/bin/sh\ntrue").unwrap();
    fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();
    import(&home, &input).unwrap();
    let copied = config.join("skills/complete/scripts/run.sh");
    assert_eq!(fs::read(&copied).unwrap(), fs::read(&script).unwrap());
    assert_eq!(
        fs::metadata(&copied).unwrap().permissions().mode() & 0o777,
        0o700
    );
    assert!(import(&home, &input).is_err());
    let file = write(&home, "single", "Description");
    fs::write(file.join("secret"), "untouched").unwrap();
    import(&home, &file.join("SKILL.md")).unwrap();
    assert!(!config.join("skills/single/secret").exists());
    assert!(file.join("secret").is_file());
    let linked = home.join("linked");
    symlink(&input, &linked).unwrap();
    symlink(&script, file.join("alias")).unwrap();
    for unsafe_path in [
        linked.clone(),
        linked.join(""),
        linked.join("SKILL.md"),
        input.join("../complete"),
        home.clone(),
        script,
        file.clone(),
    ] {
        assert!(
            import(&home, &unsafe_path).is_err(),
            "{}",
            unsafe_path.display()
        );
    }
    let hardlinked = write(&home, "hardlinked", "Description");
    fs::hard_link(&copied, hardlinked.join("foreign")).unwrap();
    assert!(import(&home, &hardlinked).is_err());
    assert!(!config.join("skills/hardlinked").exists());
    let invalid = write(&home, "invalid", "Test");
    fs::write(
        invalid.join("SKILL.md"),
        "---\nname: ../escape\ndescription: Test\n---\nBody",
    )
    .unwrap();
    assert!(import(&home, &invalid).is_err());
    fs::create_dir(invalid.join(".git")).unwrap();
    assert!(import(&home, &invalid).is_err());
    fs::rename(config.join("skills"), home.join("installed")).unwrap();
    symlink(home.join("installed"), config.join("skills")).unwrap();
    let other = write(&home, "other", "Description");
    assert!(import(&home, &other).is_err());
    assert!(!home.join("installed/other").exists());
}

#[test]
fn invalid_frontmatter_and_unsafe_settings_are_loud() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path();
    let config = home.join("config");
    fs::create_dir(&config).unwrap();
    let root = home.join(".agents/skills");
    let damaged = write(&root, "damaged", "invalid");
    let path = damaged.join("SKILL.md");
    for data in [
        "missing".to_owned(),
        "---\n".into(),
        "---\nnot: a-header\n---\n".into(),
        "---\nname: damaged\ndescription: ''\n---\n".into(),
        format!("---\n{}\n---", "x".repeat(34000)),
    ] {
        fs::write(&path, data).unwrap();
        assert!(header(&path).is_err());
    }
    symlink("missing", root.join("dangling")).unwrap();
    let scan = || Catalog::scan(home, home, &[], vec![], None);
    let mut catalog = scan().unwrap();
    assert!(!catalog.warnings.is_empty());
    assert!(!catalog.skills[0].available);
    let id = catalog.skills[0].id.clone();
    assert!(catalog.set_enabled(home, &id, true).is_err());
    assert!(catalog.set_enabled(home, "stale", false).is_err());
    fs::write(home.join(PREFERENCES), "malformed").unwrap();
    assert!(scan().is_err());
    fs::remove_file(home.join(PREFERENCES)).unwrap();
    symlink(&path, home.join(PREFERENCES)).unwrap();
    assert!(scan().is_err());
}

#[test]
fn launch_scopes_preserve_paths_without_mixing_worktree_revisions() {
    let tmp = tempfile::tempdir().unwrap();
    let home = tmp.path().canonicalize().unwrap();
    let runtime = home.join("runtime");
    let user = home.join("personal");
    let checkout = home.join("checkout");
    let tree = home.join("tree");
    let plugins = home.join("artifacts");
    fs::create_dir(&plugins).unwrap();
    let local = write(
        &checkout.join(".agents/skills"),
        "target",
        "dirty borrowed checkout",
    );
    write(
        &tree.join(".agents/skills"),
        "target",
        "actual worktree revision",
    );
    write(&user, "global", "User library");
    write(&home.join("config/skills"), "custom", "From Settings");
    write(&runtime.join(".agents/skills"), "operate", "Built-in");
    symlink(local, tree.join(".agents/skills/escape")).unwrap();
    let globals = || vec![(user.clone(), "global", &["codex", "pi"][..])];
    let mut original = Catalog::scan(
        &runtime,
        &home,
        std::slice::from_ref(&checkout),
        globals(),
        None,
    )
    .unwrap();
    let id = original
        .skills
        .iter()
        .find(|s| s.name == "target")
        .unwrap()
        .id
        .clone();
    let current = || {
        Catalog::scan(
            &runtime,
            &home,
            std::slice::from_ref(&tree),
            globals(),
            Some(checkout.clone()),
        )
        .unwrap()
    };
    let catalog = current();
    assert!(catalog.warnings.iter().any(|s| s.contains("outside")));
    assert!(catalog.context().contains("actual worktree revision"));
    assert!(!catalog.context().contains("dirty borrowed"));
    assert!(!catalog.context().contains("BODY-NEVER-INCLUDED"));
    assert!(catalog.context().contains("\"explicit_only\":true"));
    for harness in PROVIDERS {
        let worker = catalog.project(harness, &tree, Some(&plugins)).unwrap();
        assert!(worker.context.contains("global") && worker.context.contains("operate"));
        assert!(worker.context.contains("custom"));
        if *harness == "pi" {
            assert!(
                worker
                    .arguments
                    .iter()
                    .any(|s| s.contains("/custom/SKILL.md"))
            );
            assert!(!worker.arguments.iter().any(|s| s.contains("checkout")));
        }
    }
    original.set_enabled(&home, &id, false).unwrap();
    let filtered = current();
    assert!(!filtered.context().contains("actual worktree revision"));
    assert!(filtered.skills.iter().any(|s| s.id == id && !s.enabled));
    for harness in ["claude", "cursor", "pi"] {
        let worker = filtered.project(harness, &tree, Some(&plugins)).unwrap();
        assert!(!worker.context.contains("actual worktree revision"));
        if harness == "claude" {
            assert_eq!(worker.claude_overrides["target"], "off");
        }
        if harness == "pi" {
            assert_eq!(worker.arguments[0], "--no-skills");
            assert!(!worker.arguments.iter().any(|s| s.contains("/target/")));
        }
    }
    let native = home.join("provider");
    fs::create_dir(&native).unwrap();
    fs::write(
        native.join("config.toml"),
        "[[skills.config]]\nname='global'\nenabled=false\n",
    )
    .unwrap();
    let mut restricted = current();
    restricted.apply_native("Codex", &native, RuleScope::Universal, None);
    assert!(!restricted.context().contains("User library"));
    assert!(
        !restricted
            .project("pi", &tree, Some(&plugins))
            .unwrap()
            .arguments
            .iter()
            .any(|s| s.contains("/global/"))
    );
    fs::write(native.join("config.toml"), "[").unwrap();
    fs::write(native.join("settings.json"), "{").unwrap();
    restricted.apply_native("Codex", &native, RuleScope::Universal, None);
    restricted.apply_native("Claude", &native, RuleScope::Universal, None);
    assert!(restricted.warnings.len() >= 3);
    original.set_enabled(&home, &id, true).unwrap();
    assert!(current().context().contains("actual worktree revision"));
    assert!(catalog.project("invalid", &tree, None).is_err());
}

#[test]
fn linked_skills_merge_provenance_and_large_catalogs_preserve_lookup() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let sources = root.join("library");
    let global = root.join("global");
    let linked = write(&sources, "same", "shared");
    let aliases = root.join(".claude/skills");
    fs::create_dir_all(&aliases).unwrap();
    symlink(&linked, aliases.join("same")).unwrap();
    write(&global, "same", "second");
    for index in 0..60 {
        write(&global, &format!("skill-{index:02}"), &"é".repeat(150));
    }
    let catalog = Catalog::scan(
        &root,
        &root,
        &[],
        vec![
            (sources, "global", &["codex"]),
            (global, "global", &["codex"]),
        ],
        None,
    )
    .unwrap();
    assert_eq!(catalog.skills.len(), 62);
    assert_eq!(catalog.skills[0].aliases.len(), 1);
    assert!(
        catalog.skills[0].native_providers.contains("claude")
            && catalog.skills[0].native_providers.contains("codex")
    );
    assert!(catalog.skills[0].reason.contains("Duplicate"));
    assert!(catalog.context().len() <= 13 * 1024);
    assert!(catalog.context().contains("More enabled"));
}

#[test]
fn project_filters_affect_launch_context_and_pi_arguments_only_inside_assignment() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let a = root.join("a");
    let b = root.join("b");
    let globals = root.join("personal");
    write(&globals, "global-review", "Shared review");
    write(&globals, "global-other", "Other capability");
    write(&a.join(".agents/skills"), "local", "Local capability");
    write(&b.join(".agents/skills"), "local", "Different capability");
    let config = a.join(".claude");
    fs::create_dir(&config).unwrap();
    fs::write(
        config.join("settings.json"),
        r#"{"skillOverrides":{"global-review":"off","local":"off"}}"#,
    )
    .unwrap();
    for assignment in [false, true] {
        let mut catalog = Catalog::scan(
            &root,
            &root,
            &[a.clone(), b.clone()],
            vec![(globals.clone(), "global", &["codex"])],
            None,
        )
        .unwrap();
        catalog.apply_native(
            "Claude",
            &config,
            if assignment {
                RuleScope::Assignment(&a)
            } else {
                RuleScope::Checkout(&a)
            },
            None,
        );
        let master = catalog.project("pi", &a, None).unwrap();
        assert_eq!(master.context.contains("Shared review"), !assignment);
        assert_eq!(
            master.arguments.iter().any(|s| s.contains("global-review")),
            !assignment
        );
        assert!(master.context.contains("Other capability"));
        assert!(!master.context.contains("Local capability"));
        assert!(master.context.contains("Different capability"));
        let path = |project: &Path| {
            project
                .join(".agents/skills/local/SKILL.md")
                .display()
                .to_string()
        };
        assert!(master.arguments.contains(&path(&b)));
        assert!(!master.arguments.contains(&path(&a)));
        let context_row = master
            .context
            .lines()
            .find(|s| s.contains("Different capability"))
            .unwrap();
        let item: serde_json::Value = serde_json::from_str(context_row).unwrap();
        assert_eq!(item["project"], serde_json::json!(b));
        // Global/runtime rules still take precedence over both projects.
        catalog.apply_native("Claude", &config, RuleScope::Universal, None);
        assert!(!catalog.context().contains("Different capability"));
    }
}

#[test]
fn damaged_aliases_warn_without_hiding_valid_skills() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let library = home.join(".agents/skills");
    write(&library, "healthy", "Still available");
    write(&library, "invalid\npath", "Skip this skill");
    fs::create_dir_all(home.join(".cursor")).unwrap();
    fs::write(home.join(".cursor/skills"), "wrong type").unwrap();
    for (name, target) in [("missing", "nowhere"), ("misdirected", "notes.txt")] {
        let folder = library.join(name);
        fs::create_dir(&folder).unwrap();
        if name == "misdirected" {
            fs::write(folder.join(target), "unrelated private data").unwrap();
        }
        symlink(target, folder.join("SKILL.md")).unwrap();
    }
    let catalog = Catalog::scan(home, home, &[], vec![], None).unwrap();
    assert_eq!(catalog.skills.len(), 1);
    assert_eq!(catalog.skills[0].name, "healthy");
    for message in [
        "Cannot read",
        "Cannot resolve",
        "non-skill file",
        "invalid skill path",
    ] {
        assert!(
            catalog.warnings.iter().any(|w| w.contains(message)),
            "{message}"
        );
    }
    assert!(!catalog.context().contains("private data"));
}

#[test]
fn import_rejects_excessive_depth_without_leaving_partial_installation() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let config = home.join("config");
    fs::create_dir(&config).unwrap();
    let input = write(home, "nested", "Nested resources");
    let deep = (0..17).fold(input.clone(), |dir, _| dir.join("child"));
    fs::create_dir_all(deep).unwrap();
    assert!(import(home, &input).unwrap_err().contains("16 levels"));
    assert_eq!(fs::read_dir(&config).unwrap().count(), 0);
    import(home, &input.join("SKILL.md")).unwrap();
    assert!(config.join("skills/nested/SKILL.md").is_file());
    assert!(!config.join("skills/nested/child").exists());
}

#[test]
fn empty_and_oversized_projections_do_not_supply_partial_launch_arguments() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let empty = Catalog::scan(home, home, &[], vec![], None).unwrap();
    let launch = empty.project("pi", home, None).unwrap();
    assert!(launch.context.is_empty() && launch.arguments.is_empty());
    let library = home.join("a".repeat(180)).join("b".repeat(180));
    for i in 0..260 {
        write(&library, &format!("skill-{i}"), "Long resource paths");
    }
    let catalog =
        Catalog::scan(home, home, &[], vec![(library, "global", &["codex"])], None).unwrap();
    assert_eq!(catalog.skills.len(), 260);
    assert!(matches!(catalog.project("pi",home,None), Err(reason) if reason.contains("96 KiB")));
    assert!(
        catalog
            .project("cursor", home, None)
            .unwrap()
            .arguments
            .is_empty()
    );
}

#[test]
fn old_builtin_disable_paths_are_match_only_and_project_the_current_path() {
    let tmp = tempfile::tempdir().unwrap();
    let root = tmp.path().canonicalize().unwrap();
    let runtime = root.join("cli/Runtime");
    let current = write(
        &runtime.join(".agents/skills"),
        "disabled",
        "Not for the provider",
    );
    fs::create_dir_all(runtime.join(".claude")).unwrap();
    symlink("../.agents/skills", runtime.join(".claude/skills")).unwrap();
    let config = root.join("profile");
    fs::create_dir(&config).unwrap();
    for previous in [
        ".agents/skills/disabled",
        ".claude/skills/disabled/SKILL.md",
    ] {
        let old = root.join(previous);
        fs::write(
            config.join("config.toml"),
            format!(
                "[[skills.config]]\npath='{}'\nenabled=false\n",
                old.display()
            ),
        )
        .unwrap();
        let mut catalog = Catalog::scan(&root, &root, &[], vec![], None).unwrap();
        catalog.apply_native("Codex", &config, RuleScope::Universal, None);
        let projection = catalog.project("codex", &runtime, None).unwrap();
        let arguments = projection.arguments.join(" ");
        assert!(arguments.contains(current.join("SKILL.md").to_str().unwrap()));
        assert!(!arguments.contains(old.to_str().unwrap()));
        assert!(!projection.context.contains("Not for the provider"));
        let claude = catalog.project("claude", &runtime, None).unwrap();
        assert_eq!(claude.claude_overrides["disabled"], "off");
    }
}

#[test]
fn linked_native_restrictions_apply_without_mutating_their_source() {
    let temp = tempfile::tempdir().unwrap();
    let home = temp.path();
    let file = home.join("managed.json");
    let rules = r#"{"skillOverrides":{"private":"off"}}"#;
    fs::write(&file, rules).unwrap();
    symlink(&file, home.join("settings.json")).unwrap();
    write(
        &home.join(".agents/skills"),
        "private",
        "Sensitive operations",
    );
    let mut catalog = Catalog::scan(home, home, &[], vec![], None).unwrap();
    catalog.apply_native("Claude", home, RuleScope::Universal, None);
    assert!(!catalog.skills[0].available);
    assert!(!catalog.context().contains("Sensitive operations"));
    assert_eq!(fs::read_to_string(file).unwrap(), rules);
    assert!(home.join("settings.json").is_symlink());
}
