//! Native owner of the ordered session-start digest.

use std::fs;
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use multplx_core::filesystem::{MAX_TASK_METADATA_BYTES, read_bounded_regular};
use multplx_domain::lifecycle::subagent_model::read_meta;
use sha2::{Digest, Sha256};

pub(crate) struct Paths {
    pub(crate) root: PathBuf,
    pub(crate) home: PathBuf,
    pub(crate) data: PathBuf,
    pub(crate) state: PathBuf,
    pub(crate) config: PathBuf,
    pub(crate) source_root: PathBuf,
}

const RULE: &str =
    "================================================================================";
const SUBRULE: &str =
    "--------------------------------------------------------------------------------";
const CONTEXT_EXCERPT_BYTES: usize = 2 * 1024;
const BACKLOG_EXCERPT_BYTES: usize = 4 * 1024;
const TASK_ROWS: usize = 24;
const ORPHAN_STATUS_ROWS: usize = 8;
const STATUS_EXCERPT_BYTES: usize = 256;

fn clip(text: &str, bytes: usize) -> &str {
    &text[..text.floor_char_boundary(bytes.min(text.len()))]
}

fn subsection(output: &mut String, title: &str) {
    output.push_str(&format!("\n{title}\n{SUBRULE}\n"));
}

fn section(output: &mut String, title: &str) {
    output.push_str(&format!("\n{RULE}\n{title}\n{RULE}\n"));
}

fn command_output(paths: &Paths, path: &Path, environment: &[(&str, &str)]) -> (i32, String) {
    let Ok(mut combined) = tempfile::tempfile() else {
        return (
            1,
            format!("error: could not capture {} output\n", path.display()),
        );
    };
    let Ok(stderr) = combined.try_clone() else {
        return (
            1,
            format!("error: could not capture {} output\n", path.display()),
        );
    };
    let mut command = Command::new(path);
    command.stdout(Stdio::from(
        combined.try_clone().expect("clone temporary output"),
    ));
    command.stderr(Stdio::from(stderr));
    command
        .env("MX_ROOT_OVERRIDE", &paths.root)
        .env("MX_RUST_SOURCE_ROOT", &paths.source_root)
        .env("MX_HOME", &paths.home)
        .env("MX_DATA_OVERRIDE", &paths.data)
        .env("MX_STATE_OVERRIDE", &paths.state)
        .env("MX_CONFIG_OVERRIDE", &paths.config);
    for (name, value) in environment {
        command.env(name, value);
    }
    let status = command.status();
    let _ = combined.seek(SeekFrom::Start(0));
    let mut text = String::new();
    let _ = combined.read_to_string(&mut text);
    (
        status.ok().and_then(|status| status.code()).unwrap_or(1),
        text,
    )
}

fn print_file(output: &mut String, path: &Path, label: &str) {
    subsection(output, label);
    print_context_excerpt(output, path, "ABSENT\n");
}

fn print_context_excerpt(output: &mut String, path: &Path, missing: &str) {
    let mut bytes = Vec::new();
    let result = fs::File::open(path).and_then(|file| {
        file.take(CONTEXT_EXCERPT_BYTES as u64 + 1)
            .read_to_end(&mut bytes)
    });
    match result {
        Ok(0) => output.push_str("(present, empty)\n"),
        Ok(_) => {
            let text = String::from_utf8_lossy(&bytes);
            output.push_str(clip(&text, CONTEXT_EXCERPT_BYTES));
            if text.len() > CONTEXT_EXCERPT_BYTES {
                output.push_str(&format!(
                    "\n(Open {} for the full context.)\n",
                    path.display()
                ));
            }
        }
        Err(_) => output.push_str(missing),
    }
}

fn workspace_context(output: &mut String, state: &Path) {
    let Some(value) = std::env::var_os("MX_WORKSPACE_CONTEXT") else {
        return;
    };
    subsection(output, "selected next-request context");
    let path = PathBuf::from(value);
    let expected = state.join("workspace-contexts");
    let valid_parent = path.parent() == Some(expected.as_path());
    let valid_name = path.extension().and_then(|value| value.to_str()) == Some("json");
    let metadata = fs::symlink_metadata(&path);
    match metadata {
        Ok(metadata)
            if valid_parent
                && valid_name
                && metadata.is_file()
                && !metadata.file_type().is_symlink()
                && metadata.len() <= 64 * 1024 =>
        {
            print_context_excerpt(
                output,
                &path,
                "UNAVAILABLE: selected context could not be read\n",
            );
        }
        _ => output.push_str("UNAVAILABLE: selected context pointer was invalid\n"),
    }
}

fn manual_backlog(path: &Path, reason: &str, limit: usize) -> String {
    let mut output = format!(
        "compact backlog listing ({reason}; max {limit} item(s); indented task bodies omitted)\n"
    );
    let raw = fs::read_to_string(path).unwrap_or_default();
    let mut in_section = false;
    let mut total = 0usize;
    let mut shown = 0usize;
    for line in raw.lines() {
        if line.starts_with("## ") {
            in_section = matches!(line.trim(), "## In flight" | "## Queued" | "## Done");
            if in_section {
                output.push_str(line);
                output.push('\n');
            }
        } else if in_section && (line.starts_with("- ") || line.starts_with("* ")) {
            total += 1;
            if shown < limit {
                output.push_str(line);
                output.push('\n');
                shown += 1;
            }
        }
    }
    if total == 0 {
        output.push_str("(no backlog item title lines found)\n");
    } else {
        output.push_str(&format!(
            "(shown {shown} of {total} backlog item title line(s))\n"
        ));
        if total > shown {
            output.push_str(&format!("(truncated {} item(s); increase MX_SESSION_START_BACKLOG_LIMIT for a larger startup listing)\n", total - shown));
        }
    }
    output
}

fn backlog(output: &mut String, paths: &Paths, limit: usize) {
    subsection(output, "data/backlog.md");
    let path = paths.data.join("backlog.md");
    let Ok(metadata) = fs::metadata(&path) else {
        output.push_str("ABSENT\n");
        return;
    };
    if metadata.len() == 0 {
        output.push_str("(present, empty)\n");
        return;
    }
    let start = output.len();
    let mode =
        fs::read_to_string(paths.config.join("backlog-backend")).unwrap_or_else(|_| "owned".into());
    if mode.trim() == "owned" || mode.trim().is_empty() {
        output.push_str(&format!(
            "compact backlog listing (owned backend; max {limit} item(s); task bodies omitted)\n"
        ));
        match multplx_domain::backlog::BacklogStore::new(&path).list(limit) {
            Ok(listing) => output.push_str(&listing),
            Err(error) => {
                output.push_str(
                    "owned backlog compact listing failed; falling back to title-line rendering.\n",
                );
                output.push_str(&format!("{error}\n"));
                output.push_str(&manual_backlog(&path, "fallback", limit));
            }
        }
    } else {
        let reason = if mode.trim() == "manual" {
            "manual backend"
        } else {
            "unknown backend"
        };
        output.push_str(&manual_backlog(&path, reason, limit));
    }
    if output.len() - start > BACKLOG_EXCERPT_BYTES {
        let excerpt = clip(&output[start..], BACKLOG_EXCERPT_BYTES);
        let end = excerpt.rfind('\n').unwrap_or(excerpt.len());
        output.truncate(start + end);
        output.push_str("\n(Run `bin/mx-backlog.sh list` for remaining rows, or inspect the backlog in manual mode.)\n");
    }
    output.push_str("Full task bodies remain available on demand: bin/mx-backlog.sh show <id>, or data/backlog.md in manual mode.\n");
}

fn meta_value(raw: &str, key: &str) -> String {
    raw.lines()
        .rev()
        .filter_map(|line| line.split_once('='))
        .find_map(|(name, value)| (name == key).then(|| value.to_owned()))
        .unwrap_or_default()
}

fn endpoint_alive(backend: &str, target: &str, id: &str) -> bool {
    match backend {
        "tmux" => Command::new("tmux")
            .args(["display-message", "-p", "-t", target, "#{pane_id}"])
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success()),
        "herdr" => target.split_once(':').is_some_and(|(session, pane)| {
            !session.is_empty()
                && !pane.is_empty()
                && Command::new("herdr")
                    .args(["pane", "get", pane, "--session", session])
                    .stdout(Stdio::null())
                    .stderr(Stdio::null())
                    .status()
                    .is_ok_and(|s| s.success())
        }),
        "cmux" => Command::new("cmux")
            .args(["pane", "read", "--pane", target, "--lines", "1"])
            .env("MX_EXPECTED_LABEL", format!("mx-{id}"))
            .stdout(Stdio::null())
            .stderr(Stdio::null())
            .status()
            .is_ok_and(|s| s.success()),
        _ => false,
    }
}

fn status_tail(output: &mut String, path: &Path, limit: usize) {
    output.push_str(&format!("status tail (last {limit} line(s), wake-EVENT history, not current state; full log: {}):\n", path.display()));
    if limit == 0 {
        return;
    }
    let read = || -> std::io::Result<(Vec<u8>, bool)> {
        let mut file = fs::File::open(path)?;
        let start = file.metadata()?.len().saturating_sub(4096);
        file.seek(SeekFrom::Start(start))?;
        let mut bytes = Vec::new();
        file.take(4096).read_to_end(&mut bytes)?;
        Ok((bytes, start != 0))
    };
    if let Ok((bytes, cut)) = read() {
        let raw = String::from_utf8_lossy(&bytes);
        let mut lines = raw.lines().rev().take(limit).collect::<Vec<_>>();
        let mut remaining = STATUS_EXCERPT_BYTES;
        let mut included = 0;
        let mut truncated = cut;
        for line in &mut lines {
            if remaining == 0 {
                break;
            }
            let excerpt = clip(line, remaining - 1);
            if excerpt.is_empty() && !line.is_empty() {
                break;
            }
            truncated |= excerpt.len() < line.len();
            remaining -= excerpt.len() + 1;
            *line = excerpt;
            included += 1;
        }
        if truncated || included < lines.len() {
            output.push_str("(Open the full status log for omitted text.)\n");
        }
        for line in lines[..included].iter().rev() {
            output.push_str(line);
            output.push('\n');
        }
    }
}

fn state_digest(output: &mut String, paths: &Paths, status_limit: usize) {
    subsection(output, "Work under way (state/*.meta)");
    let mut metas = fs::read_dir(&paths.state)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "meta"))
        .collect::<Vec<_>>();
    metas.sort_by_cached_key(|path| {
        (
            std::cmp::Reverse(
                fs::metadata(path)
                    .and_then(|metadata| metadata.modified())
                    .ok(),
            ),
            path.clone(),
        )
    });
    if metas.is_empty() {
        output.push_str("(none)\n");
    } else {
        output.push_str(&format!("Retrieve a task's full record with `mx task-model inspect <task-id> --full --authority-state {}`.\n", crate::launch_shell_word(&paths.state.to_string_lossy())));
    }
    for meta in metas.iter().take(TASK_ROWS) {
        let id = meta.file_stem().unwrap_or_default().to_string_lossy();
        output.push_str(&format!("\n--- {id} ---\n"));
        let raw = match read_bounded_regular(meta, MAX_TASK_METADATA_BYTES) {
            Ok(raw) => String::from_utf8_lossy(&raw).into_owned(),
            Err(_) => {
                output.push_str(&format!("Metadata unreadable: {}\n", meta.display()));
                String::new()
            }
        };
        if raw.lines().any(|line| line.starts_with("canonical_model=")) {
            match read_meta(&id, &raw) {
                Ok(task) => {
                    let decisions = task
                        .schedule
                        .decisions
                        .iter()
                        .filter(|decision| decision.answer.is_none())
                        .count();
                    let revision = task
                        .accepted_brief_revision
                        .map_or_else(|| "unaccepted".into(), |revision| revision.to_string());
                    output.push_str(&format!(
                        "{:?} · {:?} · brief {revision} · {decisions} unanswered decision(s)\n",
                        task.role, task.schedule.state
                    ));
                    if let Some(condition) = task.schedule.waiting_condition {
                        output.push_str(&format!(
                            "Waiting for {}\n",
                            clip(condition.lines().next().unwrap_or(""), 120)
                        ));
                    }
                }
                Err(_) => output.push_str(
                    "Canonical metadata could not be parsed. Inspect this task directly.\n",
                ),
            }
        }
        for (key, budget) in [
            ("kind", 24),
            ("harness", 24),
            ("project", 80),
            ("pr", 160),
            ("worktree", 384),
        ] {
            let value = meta_value(&raw, key);
            if !value.is_empty() {
                output.push_str(&format!("{key}={} ", clip(&value, budget)));
            }
        }
        if !raw.is_empty() {
            output.push('\n');
        }
        let window = meta_value(&raw, "window");
        if window.is_empty() {
            output.push_str("endpoint: unknown (no window recorded)\n");
        } else {
            let backend = {
                let value = meta_value(&raw, "backend");
                if value.is_empty() {
                    "tmux".into()
                } else {
                    value
                }
            };
            let target = window.clone();
            let state = if endpoint_alive(&backend, &target, &id) {
                "alive"
            } else {
                "dead"
            };
            output.push_str(&format!(
                "endpoint: {state} (backend={} window={})\n",
                clip(&backend, 20),
                clip(&window, 80)
            ));
        }
        let status = paths.state.join(format!("{id}.status"));
        if status.is_file() {
            status_tail(output, &status, status_limit);
        } else {
            output.push_str(&format!(
                "status tail: (no status file yet: {})\n",
                status.display()
            ));
        }
    }
    if metas.len() > TASK_ROWS {
        output.push_str(&format!(
            "({} older task records omitted. Their .meta files are in {}.)\n",
            metas.len() - TASK_ROWS,
            paths.state.display()
        ));
    }
    subsection(
        output,
        "Orphan status logs (state/*.status without matching .meta)",
    );
    let mut statuses = fs::read_dir(&paths.state)
        .into_iter()
        .flatten()
        .flatten()
        .map(|entry| entry.path())
        .filter(|path| path.extension().is_some_and(|ext| ext == "status"))
        .collect::<Vec<_>>();
    statuses.sort();
    let mut found = 0;
    for status in statuses {
        let id = status.file_stem().unwrap_or_default().to_string_lossy();
        if paths.state.join(format!("{id}.meta")).is_file() {
            continue;
        }
        found += 1;
        if found > ORPHAN_STATUS_ROWS {
            continue;
        }
        output.push_str(&format!("\n--- {id} ---\n"));
        status_tail(output, &status, status_limit);
    }
    if found == 0 {
        output.push_str("(none)\n");
    } else if found > ORPHAN_STATUS_ROWS {
        output.push_str(&format!(
            "({} additional orphan logs omitted. Full logs are in {}.)\n",
            found - ORPHAN_STATUS_ROWS,
            paths.state.display()
        ));
    }
}

fn sha256(path: &Path) -> Option<String> {
    let bytes = fs::read(path).ok()?;
    Some(format!("sha256:{:x}", Sha256::digest(bytes)))
}

fn pi_loaded(marker: &Path, extension: &Path, lock: &Path) -> bool {
    let marker = fs::read_to_string(marker).ok();
    let lock = fs::read_to_string(lock).ok();
    let Some((marker, lock, version)) = marker
        .zip(lock)
        .zip(sha256(extension))
        .map(|((a, b), c)| (a, b, c))
    else {
        return false;
    };
    let mut lines = marker.lines();
    lines.next() == Some(version.as_str())
        && lines
            .next()
            .is_some_and(|pid| Some(pid) == lock.lines().next())
}

pub(crate) fn run(paths: &Paths, harness: &str) -> String {
    let status_limit = std::env::var("MX_SESSION_START_STATUS_TAIL")
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(5);
    let backlog_limit = std::env::var("MX_SESSION_START_BACKLOG_LIMIT")
        .ok()
        .and_then(|v| v.parse().ok())
        .filter(|v: &usize| *v > 0)
        .unwrap_or(80);
    let bin = paths.source_root.join("bin");
    let mut output = String::new();
    section(
        &mut output,
        &format!("SESSION START - {}", paths.home.display()),
    );
    subsection(&mut output, "LOCK");
    let (lock_status, lock_output) = command_output(paths, &bin.join("mx-lock.sh"), &[]);
    output.push_str(&lock_output);
    if !lock_output.ends_with('\n') {
        output.push('\n');
    }
    let read_only = lock_status != 0;
    if read_only {
        let bar = "●━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━";
        output.push_str(&format!("{bar}\n●  READ-ONLY SESSION - SYSTEM LOCK OWNERSHIP WAS NOT VERIFIED\n●  {}\n●  Skipping every mutating step: PR-check migration, stale Herdr child cleanup,\n●  standing-agent sync, system sync, and wake-queue drain. Detect-only bootstrap\n●  diagnostics and the rest of this read-only-safe digest still ran below.\n●  Operate read-only until this resolves - do not spawn, steer, merge, or\n●  otherwise mutate system state from this session.\n{bar}\n", lock_output.trim_end()));
    }
    subsection(&mut output, "BOOTSTRAP");
    let mut boot = String::new();
    if read_only {
        boot = command_output(
            paths,
            &bin.join("mx-bootstrap.sh"),
            &[("MX_BOOTSTRAP_DETECT_ONLY", "1")],
        )
        .1;
    } else {
        boot.push_str(&command_output(paths, &bin.join("mx-herdr-session-cleanup.sh"), &[]).1);
        boot.push_str(&command_output(paths, &bin.join("mx-bootstrap.sh"), &[]).1);
    }
    if boot.is_empty() {
        output.push_str("(silent - all good)\n");
    } else {
        output.push_str(&boot);
        if !boot.ends_with('\n') {
            output.push('\n');
        }
    }
    subsection(&mut output, "WAKE QUEUE");
    if read_only {
        let queued = multplx_core::wake::WakeQueue::new(&paths.state)
            .observe_unfinished_count()
            .unwrap_or(0);
        let unnotified =
            multplx_domain::operational_input::RequestStore::new(&paths.state, &paths.home)
                .observe_unnotified_count()
                .unwrap_or(0);
        output.push_str(&format!("skipped (read-only session) - {queued} unfinished wake item(s) and {unnotified} accepted request(s) awaiting wake publication remain visible because this session lacks verified system-lock ownership.\n"));
        output.push_str(
            &command_output(
                paths,
                &bin.join("mx-guard.sh"),
                &[("MX_GUARD_READ_ONLY", "1")],
            )
            .1,
        );
    } else {
        let drained = command_output(paths, &bin.join("mx-wake-drain.sh"), &[]).1;
        let pending = multplx_core::wake::WakeQueue::new(&paths.state)
            .observe_unfinished_count()
            .unwrap_or(0);
        if drained.is_empty() {
            if pending == 0 {
                output.push_str("(no unfinished wakes)\n");
            } else {
                output.push_str(&format!("{pending} claimed or waiting wake item(s) remain unfinished; inspect event IDs with `mx wake list --unfinished`.\n"));
            }
        } else {
            output.push_str(&drained);
            if !drained.ends_with('\n') {
                output.push('\n');
            }
            output.push_str("Claimed wakes remain unfinished until `mx wake disposition` records an outcome and `mx wake ack` acknowledges it.\n");
        }
    }
    let afk = paths.state.join(".afk").exists();
    if harness == "pi" {
        let watch = paths.root.join(".pi/extensions/mx-primary-pi-watch.ts");
        let turn = paths
            .root
            .join(".pi/extensions/mx-primary-turnend-guard.ts");
        if !pi_loaded(
            &paths.state.join(".pi-watch-extension-loaded"),
            &watch,
            &paths.state.join(".lock"),
        ) || !pi_loaded(
            &paths.state.join(".pi-turnend-extension-loaded"),
            &turn,
            &paths.state.join(".lock"),
        ) {
            output.push_str(&format!("PI_WATCH_EXTENSION: not loaded - approve Pi project trust once per clone, then restart plain pi so {} and {} auto-load for turn-end guard and background wake coverage; use -e {} -e {} only if project hooks are not trusted\n", turn.display(), watch.display(), turn.display(), watch.display()));
        }
    }
    let supervision = multplx_domain::session::supervision_instructions(
        &[
            "--harness".into(),
            harness.into(),
            "--read-only".into(),
            usize::from(read_only).to_string(),
            "--afk".into(),
            usize::from(afk).to_string(),
        ],
        harness,
        &paths.source_root,
        &paths.root,
    );
    output.push_str(&supervision.stdout);
    section(&mut output, "CONTEXT");
    workspace_context(&mut output, &paths.state);
    print_file(
        &mut output,
        &paths.data.join("projects.md"),
        "data/projects.md",
    );
    match multplx_core::agent_home::registry_path(&paths.data) {
        Ok(path) => {
            let selected = path.strip_prefix(&paths.data).unwrap_or(&path);
            print_file(
                &mut output,
                &path,
                &format!("Standing agent routes (data/{})", selected.display()),
            );
        }
        Err(error) => output.push_str(&format!("Standing agent routes unavailable: {error}\n")),
    }
    print_file(
        &mut output,
        &paths.data.join("maintainer.md"),
        "data/maintainer.md",
    );
    print_file(
        &mut output,
        &paths.data.join("maintainer-shared.md"),
        "data/maintainer-shared.md (shared, parent-authoritative, read-only in standing-agent homes)",
    );
    print_file(
        &mut output,
        &paths.data.join("learnings.md"),
        "data/learnings.md",
    );
    let owner_home = std::env::var_os("MX_ROOT_HOME")
        .map(PathBuf::from)
        .filter(|p| p.is_absolute())
        .unwrap_or_else(|| paths.home.clone());
    match multplx_core::skills::Catalog::primary(&paths.source_root, &owner_home) {
        Ok(catalog) => output.push_str(&catalog.context()),
        Err(error) => output.push_str(&format!(
            "Skill settings unavailable ({error}). Reconcile before using skills.\n"
        )),
    }
    section(&mut output, "SYSTEM STATE");
    backlog(&mut output, paths, backlog_limit);
    state_digest(&mut output, paths, status_limit);
    subsection(&mut output, "AFK");
    output.push_str(if afk {
        "present - away-mode supervision is active; the daemon owns the watcher.\n"
    } else {
        "absent\n"
    });
    section(&mut output, "NEXT STEP");
    if read_only {
        output.push_str("This session did not acquire the system lock. Stay read-only: do not arm,\ndrain, spawn, steer, merge, or repair system state from here. Only a session\nwith verified system-lock ownership may perform mutable follow-up.\n\n");
    } else if afk {
        output.push_str("Away mode is active. Follow the supervision operating instructions block above:\nload /afk and ensure the daemon is running, because the daemon owns watcher\nsupervision.\n\n");
    } else {
        output.push_str(&format!("Follow the supervision operating instructions block above for harness '{harness}'.\nThis script never starts supervision itself.\n\n"));
    }
    output.push_str("The digest above is complete for this session start. Use the listed paths and\ncommands to retrieve omitted details from data/maintainer-shared.md, data/learnings.md,\nother context files, task records or backlog bodies when needed.\nDo NOT bulk-read state/*.status now either: their bounded tails were just\nprinted with full log paths for targeted follow-up when older wake-event\nhistory is actually needed. Rebuild missing context only where AGENTS.md requires it.\n");
    output
}

#[cfg(test)]
mod tests {
    use super::*;
    use multplx_domain::lifecycle::subagent_model::{
        ArtifactKind, AssignmentRole, TaskRecord, WorkState, write_meta,
    };

    fn fixture_paths(home: &Path) -> Paths {
        let paths = Paths {
            root: home.to_owned(),
            home: home.to_owned(),
            data: home.join("data"),
            state: home.join("state"),
            config: home.join("config"),
            source_root: home.to_owned(),
        };
        for directory in [&paths.data, &paths.state, &paths.config] {
            fs::create_dir(directory).unwrap();
        }
        paths
    }

    #[test]
    fn large_task_records_and_status_history_leave_a_complete_compact_digest() {
        let temp = tempfile::tempdir().unwrap();
        let paths = fixture_paths(temp.path());
        for index in 0..19 {
            let id = format!("task-{index:02}");
            let mut task = TaskRecord::new(
                id.clone(),
                AssignmentRole::Implementer,
                ArtifactKind::Implementation,
                false,
                "root".into(),
                "root".into(),
                paths.home.to_string_lossy().into_owned(),
            );
            task.schedule.state = WorkState::WaitingHuman;
            task.schedule.waiting_condition = Some("the fixture decision".into());
            task.briefs[0].scope = "large-brief-payload ".repeat(15_000);
            let metadata = write_meta("kind=delivery\nharness=codex\n", &task).unwrap();
            fs::write(paths.state.join(format!("{id}.meta")), metadata).unwrap();
            fs::write(
                paths.state.join(format!("{id}.status")),
                format!(
                    "working: {}\nneeds-decision: fixture choice\n",
                    "é".repeat(20_000)
                ),
            )
            .unwrap();
        }
        let mut output = String::new();
        state_digest(&mut output, &paths, 5);
        assert!(output.len() < 15_000, "digest length {}", output.len());
        assert!(!output.contains("large-brief-payload"));
        assert_eq!(output.matches("needs-decision: fixture choice").count(), 19);
        assert_eq!(
            output.matches("Waiting for the fixture decision").count(),
            19
        );
        assert!(output.contains("mx task-model inspect <task-id> --full --authority-state"));
        assert!(output.contains(&paths.state.join("task-18.status").display().to_string()));
    }

    #[test]
    fn long_context_and_backlog_have_bounded_excerpts_and_exact_lookup_paths() {
        let temp = tempfile::tempdir().unwrap();
        let paths = fixture_paths(temp.path());
        let context = paths.data.join("maintainer-shared.md");
        fs::write(
            &context,
            format!("Visible prefix\n{}\nOmitted detail", "é🧰".repeat(500)),
        )
        .unwrap();
        let mut output = String::new();
        print_file(&mut output, &context, "Shared preferences");
        assert!(output.contains("Visible prefix"));
        assert!(output.contains(&format!("Open {} for the full context", context.display())));
        assert!(!output.contains("Omitted detail"));
        assert!(!output.contains('\u{fffd}'));
        assert!(output.len() < CONTEXT_EXCERPT_BYTES + 512);

        fs::write(paths.config.join("backlog-backend"), "manual\n").unwrap();
        let mut items = String::from("# Backlog\n\n## Queued\n");
        for index in 0..80 {
            items.push_str(&format!(
                "- [ ] queued-{index:02} - {}\n",
                "task details ".repeat(9)
            ));
        }
        fs::write(paths.data.join("backlog.md"), items).unwrap();
        output.clear();
        backlog(&mut output, &paths, 80);
        assert!(output.contains("queued-00"));
        assert!(!output.contains("queued-79"));
        assert!(output.contains("bin/mx-backlog.sh list"));
        assert!(output.contains("bin/mx-backlog.sh show <id>"));
        assert!(output.len() < BACKLOG_EXCERPT_BYTES + 512);
    }

    #[test]
    fn digest_keeps_recent_tasks_and_reports_omitted_orphan_logs() {
        use std::fs::FileTimes;
        use std::time::{Duration, UNIX_EPOCH};

        let temp = tempfile::tempdir().unwrap();
        let paths = fixture_paths(temp.path());
        for index in 0..=TASK_ROWS {
            let path = paths.state.join(format!("task-{index:02}.meta"));
            let mut file = fs::File::create(path).unwrap();
            use std::io::Write;
            writeln!(file, "kind=delivery\nharness=codex\nproject=fixture\nbackend=fixture\nwindow=test-pane\nworktree=/fixture/worktree").unwrap();
            if index == TASK_ROWS {
                writeln!(file, "canonical_model={{broken").unwrap();
            }
            file.set_times(
                FileTimes::new().set_modified(UNIX_EPOCH + Duration::from_secs(index as u64 + 1)),
            )
            .unwrap();
        }
        for index in 0..=ORPHAN_STATUS_ROWS {
            fs::write(
                paths.state.join(format!("orphan-{index:02}.status")),
                "omitted status text\n",
            )
            .unwrap();
        }
        let mut output = String::new();
        state_digest(&mut output, &paths, 0);
        assert_eq!(output.matches("\n--- task-").count(), TASK_ROWS);
        assert_eq!(output.matches("\n--- orphan-").count(), ORPHAN_STATUS_ROWS);
        assert!(!output.contains("--- task-00 ---"));
        assert!(output.contains("worktree=/fixture/worktree"));
        assert!(output.contains("Canonical metadata could not be parsed"));
        assert!(output.contains("1 older task records omitted"));
        assert!(output.contains("1 additional orphan logs omitted"));
        assert!(!output.contains("omitted status text"));
    }
}
