//! File approval requests carry an item id, not the proposed edit. Only the
//! corresponding live fileChange (or patchUpdated) can supply those details.
use super::*;
use std::path::{Component, Path, PathBuf};

pub(super) const REFUSAL: &str = "Declined file approval because the proposed changes were missing, stale or outside this checkout.";

#[derive(PartialEq)]
pub(super) struct Preview {
    digest: [u8; 32],
    paths: Vec<PathBuf>,
    pub(super) text: String,
}

fn inside(root: &Path, file: &Path) -> bool {
    let Ok(relative) = file.strip_prefix(root) else {
        return false;
    };
    let mut current = root.to_owned();
    for part in relative.components() {
        let Component::Normal(name) = part else {
            return false;
        };
        current.push(name);
        match current.symlink_metadata() {
            Ok(meta) if !meta.is_symlink() => (),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound => (),
            _ => return false,
        }
    }
    current != root
}

fn path(root: &Path, raw: &Value, paths: &mut Vec<PathBuf>) -> Option<String> {
    let name = raw.as_str()?;
    if name.is_empty()
        || name.contains(char::is_control)
        || name.contains(['\u{202e}', '\u{202d}', '\u{2066}', '\u{2067}', '\u{2068}'])
    {
        return None;
    }
    let resolved = root.join(name);
    if !inside(root, &resolved) {
        return None;
    }
    let display = resolved.strip_prefix(root).ok()?.to_str()?.to_owned();
    paths.push(resolved);
    Some(display)
}

impl Preview {
    pub(super) fn new(root: &Path, changes: &Value) -> Option<Self> {
        let files = changes.as_array()?;
        if files.is_empty() || files.len() > 12 {
            return None;
        }
        let mut paths = vec![];
        let mut text = String::new();
        for file in files {
            let name = path(root, &file["path"], &mut paths)?;
            let kind = &file["kind"];
            let operation = match kind["type"].as_str()? {
                "add" => "Add",
                "delete" => "Delete",
                "update" => "Update",
                _ => return None,
            };
            text.push_str(&format!("{operation} {name}"));
            if !kind["move_path"].is_null() {
                let destination = path(root, &kind["move_path"], &mut paths)?;
                text.push_str(&format!(" → {destination}"));
            }
            let diff = file["diff"].as_str()?;
            if diff.trim().is_empty() || diff.contains(['\0', '\r']) {
                return None;
            }
            let mut excerpt = diff.chars();
            let preview: String = excerpt.by_ref().take(1800 / files.len()).collect();
            for line in preview.lines() {
                text.push_str("\n  │ ");
                text.push_str(line);
            }
            if excerpt.next().is_some() {
                text.push_str("\n  │ … (preview truncated)")
            }
            text.push('\n');
            if text.len() > 4096 {
                return None;
            }
        }
        Some(Self {
            digest: Sha256::digest(changes.to_string()).into(),
            paths,
            text,
        })
    }

    pub(super) fn matches(&self, root: &Path, request: &Value) -> bool {
        self.paths.iter().all(|file| inside(root, file))
            && request
                .get("changes")
                .is_none_or(|changes| Self::new(root, changes).as_ref() == Some(self))
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn rechecks_intermediate_symlink_after_review_and_compares_the_whole_diff() {
        let sandbox = tempfile::tempdir().unwrap();
        let root = sandbox.path().canonicalize().unwrap();
        let long = "unchanged line\n".repeat(240);
        let changes =
            json!([{"kind":{"type":"update"},"path":"src/file","diff":format!("{long}+first")}]);
        let preview = Preview::new(&root, &changes).unwrap();
        assert!(preview.text.contains("preview truncated"));
        assert!(preview.matches(&root, &json!({"changes":changes})));
        let different =
            json!([{"kind":{"type":"update"},"path":"src/file","diff":format!("{long}+second")}]);
        assert!(!preview.matches(&root, &json!({"changes":different})));
        std::os::unix::fs::symlink(root.parent().unwrap(), root.join("src")).unwrap();
        assert!(!preview.matches(&root, &Value::Null));
        assert!(Preview::new(&root, &changes).is_none());
    }
}
