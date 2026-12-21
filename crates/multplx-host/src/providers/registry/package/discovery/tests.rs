use super::super::{CLAUDE, CODEX, CURSOR, LAUNCHER_SIZE};
use super::*;
use std::fs;
use std::fs::File;
use std::os::unix::fs::{PermissionsExt, symlink};
use tempfile::tempdir;

// Sparse, inert stand-ins reproduce the published layout and descriptor,
// not a trusted binary. No global installation or account is inspected.
fn package(prefix: &Path, release: Release) -> PathBuf {
    let root = prefix.join("Caskroom/codex").join(release.version);
    for name in release.files().lines() {
        let path = root.join(name);
        fs::create_dir_all(path.parent().unwrap()).unwrap();
        fs::write(path, b"sample").unwrap();
    }
    let entry = root.join("bin/codex");
    File::create(&entry)
        .unwrap()
        .set_len(release.entry_size)
        .unwrap();
    fs::set_permissions(&entry, fs::Permissions::from_mode(0o755)).unwrap();
    let manifest = serde_json::json!({
        "layoutVersion":1, "version":release.version, "target":"aarch64-apple-darwin",
        "variant":"codex","entrypoint":"bin/codex","execServer":"bin/codex-exec-server",
        "resourcesDir":"codex-resources","pathDir":"codex-path"
    });
    fs::write(root.join("codex-package.json"), format!("{manifest:#}\n")).unwrap();
    entry
}

fn at(prefix: &Path) -> Option<Candidate> {
    discover("codex", None, &[], [prefix.join("bin")].into_iter(), None).candidate
}
#[test]
fn only_the_linked_version_is_offered_and_never_silently_retargeted() {
    let temp = tempdir().unwrap();
    let prefix = temp.path().canonicalize().unwrap();
    let alias = prefix.join("bin/codex");
    assert!(at(&prefix).is_none());
    fs::create_dir(prefix.join("bin")).unwrap();
    let original = package(&prefix, CODEX[0]);
    let next = package(&prefix, CODEX[1]);
    assert!(at(&prefix).is_none());
    symlink(&original, &alias).unwrap();
    let candidate = at(&prefix).unwrap();
    assert!(candidate.path == original && candidate.version == "0.174.0");

    assert_eq!(
        serde_json::to_value(&candidate).unwrap(),
        serde_json::json!({
            "origin":"path","version":"0.174.0","path":original,
        })
    );
    fs::remove_file(&alias).unwrap();
    symlink("../Caskroom/codex/0.177.4/bin/codex", &alias).unwrap();
    let replacement = at(&prefix).unwrap();
    assert_ne!(replacement.path, original);
    assert!(replacement.path == next && replacement.version == "0.177.4");
    fs::write(&next, b"#!/bin/sh").unwrap();
    assert!(at(&prefix).is_none());
}

#[test]
fn altered_metadata_missing_files_and_redirects_do_not_match() {
    let temp = tempdir().unwrap();
    let prefix = temp.path().canonicalize().unwrap();
    let alias = prefix.join("bin/codex");
    fs::create_dir(prefix.join("bin")).unwrap();
    let entry = package(&prefix, CODEX[1]);
    symlink(&entry, &alias).unwrap();
    let base = entry.parent().unwrap().parent().unwrap();
    let manifest = base.join("codex-package.json");
    let descriptor = fs::read(&manifest).unwrap();
    fs::write(&manifest, b"{}").unwrap();
    assert!(at(&prefix).is_none());
    fs::write(&manifest, descriptor).unwrap();
    let helper = base.join("bin/codex-code-mode-host");
    fs::remove_file(&helper).unwrap();
    assert!(at(&prefix).is_none());
    symlink(&entry, &helper).unwrap();
    assert!(at(&prefix).is_none());
    fs::remove_file(&helper).unwrap();
    fs::write(helper, b"sample").unwrap();
    let other = prefix.join("other");
    fs::rename(base, &other).unwrap();
    symlink(&other, base).unwrap();
    assert_eq!(at(&prefix).unwrap().path, other.join("bin/codex"));
}

fn sparse(path: &Path, size: u64) {
    fs::create_dir_all(path.parent().unwrap()).unwrap();
    File::create(path).unwrap().set_len(size).unwrap();
    fs::set_permissions(path, fs::Permissions::from_mode(0o700)).unwrap();
}

fn local(home: &Path, id: &str) -> Detection {
    discover(id, Some(home), &[home], std::iter::empty(), None)
}

#[test]
fn finder_without_path_finds_newest_and_offers_eligible_alternatives() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let cask = home.join("Caskroom/claude-code/2.1.332/claude");
    let user = home.join(".local/share/claude/versions/2.1.352");
    let old = user.with_file_name("2.1.331");
    let future = user.with_file_name("2.1.1000");
    let alias = home.join(".local/bin/claude");
    let absent = local(&home, "claude");
    assert!(absent.candidate.is_none() && absent.rejected.is_empty());
    assert_eq!(absent.cli_profile, Some(false));
    fs::create_dir(home.join(".claude")).unwrap();
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    sparse(&cask, CLAUDE.entry_size);
    for file in [&user, &old, &future] {
        sparse(file, 1024);
    }
    symlink(&user, &alias).unwrap();
    let choices = local(&home, "claude");
    assert_eq!(choices.cli_profile, Some(true));
    assert_eq!(choices.candidate.as_ref().unwrap().version, "2.1.1000");
    assert_eq!(choices.alternatives.len(), 2);
    assert!(choices.matches(&user, "2.1.352"));
    assert!(choices.matches(&cask, "2.1.332"));
    assert!(!choices.matches(&cask, "2.1.352"));
    assert_eq!(choices.rejected[0].reason, "too_old");
    assert_eq!(choices.rejected[0].version, "2.1.331");
    fs::remove_file(&future).unwrap();
    fs::write(&cask, b"#!/bin/sh").unwrap();
    let choices = local(&home, "claude");
    assert_eq!(choices.candidate.unwrap().path, user);
    assert!(choices.alternatives.is_empty());
    fs::remove_file(&user).unwrap();
    symlink("/dev/null", &user).unwrap();
    assert!(local(&home, "claude").candidate.is_none());
}

#[test]
fn path_aliases_are_data_and_never_shell_commands() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let dir = home.join("tool bin");
    let launcher = dir.join("claude");
    let binary = home.join("tool/2.1.352/claude");
    let marker = home.join("called");
    let path = || {
        discover(
            "claude",
            None,
            &[],
            [PathBuf::from("."), dir.clone()].into_iter(),
            None,
        )
    };
    sparse(&launcher, 1);
    fs::write(
        &launcher,
        format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
    )
    .unwrap();
    assert_eq!(path().rejected[0].reason, "shim");
    assert!(!marker.exists());
    fs::remove_file(&launcher).unwrap();
    sparse(&binary, 1024);
    symlink(&binary, &launcher).unwrap();
    assert!(path().matches(&binary, "2.1.352"));
    fs::remove_file(&launcher).unwrap();
    assert!(!path().matches(&binary, "2.1.352"));
}

#[test]
fn cursor_works_with_shadowed_aliases_and_never_runs_grok() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let bin = home.join(".local/bin");
    let dispatcher = home.join(".grok/bin/agent-host");
    sparse(&dispatcher, 10);
    fs::create_dir_all(&bin).unwrap();
    for alias in ["cursor-agent", "agent"] {
        symlink(&dispatcher, bin.join(alias)).unwrap();
    }
    let empty = local(&home, "cursor");
    assert!(empty.candidate.is_none());
    assert_eq!(empty.rejected[0].reason, "grok");
    assert_eq!(empty.rejected.len(), 1);
    assert_eq!(fs::read_link(bin.join("agent")).unwrap(), dispatcher);
    let versions = home.join(".local/share/cursor-agent/versions");
    let current = versions.join("2026.12.15-99da7c2");
    let old = versions.join("2026.09.30-old");
    for dir in [&current, &old] {
        for name in [
            "cursor-agent",
            "node",
            "cursor-agent-worker-sea",
            "index.js",
        ] {
            sparse(&dir.join(name), 1024);
        }
    }
    let choices = local(&home, "cursor");
    assert_eq!(choices.candidate.as_ref().unwrap().origin, "vendor");
    assert!(choices.matches(&current.join("cursor-agent"), "2026.12.15-99da7c2"));
    assert!(
        choices
            .rejected
            .iter()
            .any(|r| r.reason == "too_old" && r.version == "2026.09.30-old")
    );
    fs::remove_file(current.join("index.js")).unwrap();
    symlink(&dispatcher, current.join("index.js")).unwrap();
    let bad = local(&home, "cursor");
    assert!(bad.candidate.is_none());
    assert!(
        bad.rejected
            .iter()
            .any(|r| r.reason == "layout" && r.version == "2026.12.15-99da7c2")
    );
}

#[test]
fn cursor_pin_retains_launcher_digest_and_no_follow_checks() {
    let temp = tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let launcher = root.join("cursor-agent");
    sparse(&launcher, LAUNCHER_SIZE);
    sparse(&root.join("node"), CURSOR.entry_size);
    sparse(&root.join("cursor-agent-worker-sea"), 161835888);
    sparse(&root.join("index.js"), 8200126);
    let fixture = Release {
        metadata_sha256: "5eebf4d5a9061c19c2ff04fa54c5bab61039354420847de2548a93fea74c458c",
        ..CURSOR
    };
    let dir = File::open(&root).unwrap();
    assert!(pins::cursor(&dir, CURSOR).is_none());
    assert!(pins::cursor(&dir, fixture).is_some());
    fs::remove_file(root.join("node")).unwrap();
    symlink(&launcher, root.join("node")).unwrap();
    assert!(pins::cursor(&dir, fixture).is_none());
}

#[test]
fn codex_npm_resolves_native_package_without_invoking_javascript() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let root = home.join(".npm-global/lib/node_modules/@openai/codex");
    let shim = root.join("bin/codex.js");
    let alias = home.join(".npm-global/bin/codex");
    sparse(&shim, 32);
    fs::create_dir_all(alias.parent().unwrap()).unwrap();
    symlink(&shim, &alias).unwrap();
    let pkg = root.join("node_modules/@openai/codex-darwin-arm64/vendor/aarch64-apple-darwin");
    let entry = pkg.join("bin/codex");
    sparse(&entry, 2048);
    let manifest = pkg.join("codex-package.json");
    for (version, accepted) in [("0.173.99", false), ("0.200.1", true)] {
        fs::write(&manifest,serde_json::json!({
            "layoutVersion":1,"version":version,"target":"aarch64-apple-darwin","variant":"codex","entrypoint":"bin/codex"
        }).to_string()).unwrap();
        let choices = local(&home, "codex");
        assert_eq!(choices.matches(&entry, version), accepted);
        if !accepted {
            assert_eq!(choices.rejected[0].reason, "too_old");
        }
    }
    let app = home.join("Applications/Codex.app/Contents/Resources/codex");
    fs::create_dir_all(app.parent().unwrap()).unwrap();
    fs::rename(pkg, &app).unwrap();
    assert_eq!(
        local(&home, "codex").candidate.unwrap().origin,
        "application"
    );
}

#[test]
#[ignore = "Optional passive discovery against a dedicated fixture directory with public macOS packages"]
fn verify_discovery_report_installations() {
    let home = PathBuf::from(std::env::var_os("MULTPLX_VERIFY_DISCOVERY").unwrap())
        .canonicalize()
        .unwrap();
    for (id, version) in [
        ("codex", "0.179.0"),
        ("claude", "2.1.352"),
        ("cursor", "2026.12.15-99da7c2"),
    ] {
        let choices = local(&home, id);
        println!("{id}: {}", serde_json::to_string(&choices).unwrap());
        assert_eq!(choices.candidate.unwrap().version, version);
    }
}

#[test]
fn unversioned_claude_requires_native_metadata_and_ranks_after_identified_candidates() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let binary = home.join("bin/claude");
    sparse(&binary, 1);
    let id = b"<string>com.anthropic.claude-code</string>";
    let mut header = vec![
        0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0,
    ];
    for bytes in [id.as_slice(), header.as_slice()] {
        fs::write(&binary, bytes).unwrap();
        assert!(local(&home, "claude").candidate.is_none());
    }
    header.extend_from_slice(id);
    fs::write(&binary, &header).unwrap();
    let found = local(&home, "claude");
    assert!(found.matches(&binary, "unversioned"));
    assert_eq!(found.candidate.unwrap().origin, "path");
    let known = home.join(".local/share/claude/versions/2.1.352");
    sparse(&known, 1024);
    let choices = local(&home, "claude");
    assert_eq!(choices.candidate.unwrap().path, known);
    assert_eq!(choices.alternatives[0].path, binary);
    fs::write(&binary, b"#!/bin/sh").unwrap();
    assert!(!local(&home, "claude").matches(&binary, "unversioned"));
}

#[test]
fn cursor_homebrew_dist_package_and_previous_flat_cask_are_both_discovered() {
    let temp = tempdir().unwrap();
    let prefix = temp.path().canonicalize().unwrap();
    let newest = "2026.12.15-99da7c2";
    let older = "2026.11.03-abc1234";
    let dist = prefix
        .join("Caskroom/cursor-cli")
        .join(newest)
        .join("dist-package");
    let flat = prefix.join("Caskroom/cursor-agent").join(older);
    for dir in [&dist, &flat] {
        for name in [
            "cursor-agent",
            "node",
            "index.js",
            "cursor-agent-worker-sea",
        ] {
            sparse(&dir.join(name), 1024);
        }
    }
    let entry = dist.join("cursor-agent");
    let bin = prefix.join("bin");
    fs::create_dir(&bin).unwrap();
    symlink(
        Path::new("../Caskroom/cursor-cli")
            .join(newest)
            .join("dist-package/cursor-agent"),
        bin.join("cursor-agent"),
    )
    .unwrap();
    // The same hint serves manual selection and auto-detection.
    assert_eq!(Release::hint("cursor", &entry).as_deref(), Some(newest));
    let from_path = discover("cursor", None, &[], [bin.clone()].into_iter(), None);
    assert!(from_path.matches(&entry, newest));
    for linked in [true, false] {
        if !linked {
            fs::remove_file(bin.join("cursor-agent")).unwrap();
        }
        let choices = local(&prefix, "cursor");
        assert_eq!(choices.candidate.unwrap().path, entry);
        assert_eq!(choices.alternatives.len(), 1);
        assert_eq!(choices.alternatives[0].path, flat.join("cursor-agent"));
    }
    fs::remove_file(dist.join("node")).unwrap();
    let choices = local(&prefix, "cursor");
    assert_eq!(choices.candidate.unwrap().version, older);
    assert!(
        choices
            .rejected
            .iter()
            .any(|r| r.version == newest && r.reason == "layout")
    );
}

#[test]
fn path_beats_newer_versions_and_symlinked_parent_is_revalidated() {
    let temp = tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let first = root.join("selected/2.1.352/claude");
    let newer = root.join("other/11.0.0/claude");
    let too_old = root.join("old/2.1.331/claude");
    for file in [&first, &newer, &too_old] {
        sparse(file, 16);
    }
    let alias = root.join("on path");
    symlink(first.parent().unwrap(), &alias).unwrap();
    let lookup = || {
        discover(
            "claude",
            None,
            &[],
            [
                too_old.parent().unwrap().to_owned(),
                alias.clone(),
                newer.parent().unwrap().to_owned(),
            ]
            .into_iter(),
            None,
        )
    };
    let found = lookup();
    assert_eq!(found.active(), Some((first.as_path(), "2.1.352")));
    assert_eq!(
        found.alias(&first, "2.1.352").unwrap(),
        alias.join("claude")
    );
    assert_eq!(found.alternatives[0].path, newer);
    assert_eq!(found.rejected[0].reason, "too_old");
    fs::remove_file(&alias).unwrap();
    symlink(newer.parent().unwrap(), &alias).unwrap();
    assert_eq!(lookup().active(), Some((newer.as_path(), "11.0.0")));
}

#[test]
fn codex_standalone_needs_an_executable_mach_o_before_signature_verification() {
    let temp = tempdir().unwrap();
    let root = temp.path().canonicalize().unwrap();
    let file = root.join("bin/codex");
    sparse(&file, 1);
    fs::write(&file, b"#!/bin/sh\nexit 0\n").unwrap();
    assert!(at(&root).is_none());
    fs::write(
        &file,
        [
            0xcf, 0xfa, 0xed, 0xfe, 0x0c, 0, 0, 1, 0, 0, 0, 0, 2, 0, 0, 0,
        ],
    )
    .unwrap();
    assert_eq!(at(&root).unwrap().version, "unversioned");
}

#[test]
fn unusable_path_falls_back_to_the_vendor_without_running_or_downloading_anything() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let bin = home.join("bin");
    sparse(&bin.join("agent-host-2.0.25"), 16);
    symlink("agent-host-2.0.25", bin.join("agent")).unwrap();
    sparse(&bin.join("cursor-agent"), 16);
    let vendor = home.join(".local/share/cursor-agent/versions/2028.02.29-next");
    for name in [
        "cursor-agent",
        "node",
        "index.js",
        "cursor-agent-worker-sea",
    ] {
        sparse(&vendor.join(name), 32);
    }
    let search = || discover("cursor", Some(&home), &[], [bin.clone()].into_iter(), None);
    let found = search();
    let candidate = found.candidate.unwrap();
    assert!(candidate.requires_download);
    assert_eq!(candidate.origin, "vendor");
    assert_eq!(candidate.path, vendor.join("cursor-agent"));
    assert!(found.rejected.iter().any(|r| r.reason == "grok"));
    assert!(found.rejected.iter().any(|r| r.reason == "shim"));
    fs::rename(&vendor, vendor.with_file_name("2026.12.15-99da7c2")).unwrap();
    assert!(!search().candidate.unwrap().requires_download);
    assert_eq!(
        fs::read_link(bin.join("agent")).unwrap(),
        Path::new("agent-host-2.0.25")
    );
    assert!(!home.join(".cursor").exists());
}

#[test]
fn cursor_aliases_use_the_resolved_package_in_each_search_location() {
    let temp = tempdir().unwrap();
    let home = temp.path().canonicalize().unwrap();
    let prefix = home.join("prefix");
    let bin = home.join("custom");
    let package = home.join("cli/2027.01.14-release");
    for name in [
        "cursor-agent",
        "node",
        "index.js",
        "cursor-agent-worker-sea",
    ] {
        sparse(&package.join(name), 32);
    }
    let entry = package.join("cursor-agent");
    let dispatcher = home.join("alternate/agent-host-2.1");
    sparse(&dispatcher, 16);
    for dir in [&bin, &prefix.join("bin"), &home.join("bin")] {
        fs::create_dir_all(dir).unwrap();
        for (good, redirected) in [("agent", "cursor-agent"), ("cursor-agent", "agent")] {
            let alias = dir.join(good);
            symlink(&entry, &alias).unwrap();
            symlink(&dispatcher, dir.join(redirected)).unwrap();
            let result = discover(
                "cursor",
                Some(&home),
                &[&prefix],
                [bin.clone()].into_iter(),
                None,
            );
            assert_eq!(
                result.alias(&entry, "2027.01.14-release"),
                Some(alias.clone())
            );
            assert!(result.rejected.iter().any(|r| r.reason == "grok"));
            assert!(result.alternatives.is_empty());
            fs::remove_file(alias).unwrap();
            fs::remove_file(dir.join(redirected)).unwrap();
        }
    }
}
