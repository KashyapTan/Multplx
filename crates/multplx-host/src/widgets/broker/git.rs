//! Only aggregate staged file counts leave the host. Avoid walking untracked
//! files, running clean filters or asking Git to inspect submodules.
use super::{Failure, Refresh};
use crate::projects;
use multplx_domain::project_registry::{ProjectBinding, inspect_checkout_with_git};
use serde_json::{Value, json};
use std::time::{Duration, Instant};

pub(super) const UNAVAILABLE: &str =
    "Select an available registered project to read staged changes.";

pub(super) fn fetch(binding: &ProjectBinding, cancelled: &dyn Fn() -> bool) -> Refresh {
    inspect(binding, cancelled)
        .map(|data| (data, 15))
        .ok_or_else(|| Failure::retry(UNAVAILABLE))
}

fn inspect(binding: &ProjectBinding, cancelled: &dyn Fn() -> bool) -> Option<Value> {
    let deadline = Instant::now() + Duration::from_secs(8);
    let git = projects::git().ok()?.with_deadline(deadline);
    let path = &binding.canonical_path;
    let verify = || {
        if cancelled() || !binding.at_registered_location() {
            return None;
        }
        let mut current = inspect_checkout_with_git(path, &git).ok()?;
        let head = std::mem::replace(
            &mut current.starting_revision,
            binding.starting_revision.clone(),
        );
        if &current != binding || projects::local_only(&git, path).is_err() || cancelled() {
            return None;
        }
        Some(head)
    };
    let head = verify()?;
    let rows = git
        .run(
            path,
            &[
                "--no-pager",
                "diff",
                "--cached",
                "--no-renames",
                "--no-ext-diff",
                "--no-textconv",
                "--ignore-submodules=all",
                "--name-status",
                "-z",
                "HEAD",
                "--",
            ],
        )
        .ok()?;
    if rows.len() > 512 * 1024 || verify()? != head {
        return None;
    }
    counts(&rows)
}

fn counts(rows: &str) -> Option<Value> {
    let mut rows = rows.split_terminator('\0');
    let (mut added, mut modified, mut deleted, mut other) = (0, 0, 0, 0);
    while let Some(change) = rows.next() {
        if rows.next()?.is_empty() {
            return None;
        }
        match change {
            "A" => added += 1,
            "M" => modified += 1,
            "D" => deleted += 1,
            "U" | "T" | "X" | "B" => other += 1,
            _ => return None,
        }
    }
    Some(json!({
        "staged":added+modified+deleted+other,
        "added":added,"modified":modified,"deleted":deleted,"other":other
    }))
}
