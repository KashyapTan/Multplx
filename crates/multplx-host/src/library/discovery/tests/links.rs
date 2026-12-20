use super::*;

fn link(target: impl AsRef<Path>, alias: &Path) {
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    symlink(target, alias).unwrap();
}

#[test]
fn cross_cli_links_preserve_alias_origin_and_apply_each_sources_policy() {
    let f = Fixture::new();
    skill(&f.home.join(".agents"), "guide");
    link("../.agents/skills", &f.home.join(".claude/skills"));
    link(
        "../../.claude/skills/guide",
        &f.home.join(".cursor/skills/short"),
    );
    let first = f.scan();
    assert_eq!(first.items.len(), 3);
    assert!(first.items.iter().all(|i| i.payload.is_some()));
    let cursor = first.items.iter().find(|i| i.source == "cursor").unwrap();
    assert_eq!(
        cursor.origin,
        origin(&f.home.join(".cursor/skills"), "short", None)
    );
    assert_eq!(cursor.name, "guide");
    assert!(cursor.warnings.iter().any(|w| w.contains("Linked")));
    assert!(
        !serde_json::to_string(cursor)
            .unwrap()
            .contains(f.home.to_str().unwrap())
    );
    let settings = f.home.join(".codex/config.toml");
    let recheck = || refresh(&f.home, None, &[cursor]).items.remove(0);
    for path in [
        ".cursor/skills/short",
        ".claude/skills/guide/SKILL.md",
        ".agents/skills/guide",
    ] {
        write(
            settings.clone(),
            format!("[[skills.config]]\npath='~/{path}'\nenabled=false\n"),
        );
        let item = recheck();
        assert!(item.disabled && item.payload.is_none(), "{path}");
    }
    fs::remove_file(settings).unwrap();
    let policy = f.home.join(".claude/settings.json");
    write(
        policy.clone(),
        r#"{"skillOverrides":{"short":"user-invocable-only"}}"#,
    );
    assert!(recheck().manual);
    write(policy.clone(), r#"{"skillOverrides":{"short":"off"}}"#);
    assert!(recheck().disabled);
    write(policy, "invalid");
    assert!(recheck().payload.is_none());
}

#[test]
fn checkout_opt_out_applies_to_resolved_target_without_using_worker_payload() {
    let f = Fixture::new();
    let worker = f.home.join("worker");
    let target = f.project.join("tools");
    skill(&target, "guide");
    link("../tools/skills", &f.project.join(".claude/skills"));
    let first = f.scan();
    let selected = find(&first, "guide");
    assert!(selected.project && selected.payload.is_some());
    let refresh = || refresh_in_checkout(&f.home, Some(&f.project), Some(&worker), &[selected]);
    write(worker.join("tools/skills/guide/SKILL.md"), "Unreviewed");
    assert_eq!(find(&refresh(), "guide").fingerprint, selected.fingerprint);
    write(
        worker.join(".codex/config.toml"),
        "[[skills.config]]\npath='tools/skills/guide/SKILL.md'\nenabled=false\n",
    );
    assert!(find(&refresh(), "guide").disabled);
}

#[test]
fn broken_cyclic_nested_unsafe_and_escaping_links_never_expand_access() {
    let f = Fixture::new();
    skill(&f.project, "external");
    skill(&f.home.join(".ssh"), "hidden");
    skill(&f.home.join("shared"), "nested");
    let folder = f.home.join(".cursor/skills");
    link("cycle-b", &folder.join("cycle-a"));
    link("cycle-a", &folder.join("cycle-b"));
    link("missing", &folder.join("broken"));
    link(f.project.join("skills/external"), &folder.join("outside"));
    link("../../../project/skills/external", &folder.join("escaped"));
    link("../../.ssh/skills/hidden", &folder.join("private"));
    link("../../shared/skills/nested", &folder.join("nested"));
    link(
        f.project.join("skills/external/SKILL.md"),
        &f.home.join("shared/skills/nested/reference.md"),
    );
    let result = f.scan();
    assert_eq!(result.items.len(), 1);
    assert!(find(&result, "nested").payload.is_none());
    for reason in ["circular", "broken", "same home"] {
        assert!(
            result.warnings.iter().any(|w| w.contains(reason)),
            "{reason}"
        );
    }
    let shared = f.home.join("shared");
    fs::set_permissions(&shared, fs::Permissions::from_mode(0o777)).unwrap();
    assert!(f.scan().items.is_empty());
}

#[test]
fn linked_personal_skill_cannot_import_from_project_or_assigned_checkout() {
    let f = Fixture::new();
    let project = f.home.join("repo");
    skill(&project, "local");
    link(
        project.join("skills/local"),
        &f.home.join(".claude/skills/local"),
    );
    let initial = scan(&f.home, None);
    let selected = find(&initial, "local");
    assert!(scan(&f.home, Some(&project)).items.is_empty());
    assert!(
        refresh_in_checkout(&f.home, Some(&f.project), Some(&project), &[selected])
            .items
            .is_empty()
    );
}

#[test]
fn pinned_directory_survives_replacement_without_switching_content() {
    let f = Fixture::new();
    let dir = f.home.join("shared/skills/guide");
    skill(&f.home.join("shared"), "guide");
    let alias = f.home.join(".claude/skills/guide");
    link(&dir, &alias);
    let inventory = Inventory::new(&f.home, None, None);
    let pinned = inventory.skill_dir(&alias, false).unwrap().unwrap();
    fs::rename(&dir, dir.with_file_name("old")).unwrap();
    skill(&f.home.join("shared"), "guide");
    let replacement = inventory.skill_dir(&alias, false).unwrap().unwrap();
    assert!(!pinned.matches(&replacement));
    fs::write(dir.join("SKILL.md"), "Changed").unwrap();
    assert!(
        skills::inspect_at(pinned.target(), &pinned.file)
            .payload
            .is_some()
    );
    assert!(
        skills::inspect_at(replacement.target(), &replacement.file)
            .payload
            .is_none()
    );
}

#[test]
fn an_unrelated_unreadable_profile_does_not_hide_a_private_link() {
    let f = Fixture::new();
    skill(&f.home.join(".claude"), "guide");
    link(
        "../../.claude/skills/guide",
        &f.home.join(".cursor/skills/guide"),
    );
    write(f.home.join(".codex/config.toml"), "malformed");
    let first = f.scan();
    let cursor = first.items.iter().find(|i| i.source == "cursor").unwrap();
    assert!(cursor.payload.is_some());
    write(f.home.join(".claude/settings.local.json"), "malformed");
    let changed = refresh(&f.home, None, &[cursor]);
    assert!(find(&changed, "guide").payload.is_none());
}
