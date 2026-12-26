//! Settings inspection only. The client cannot specify a filename. Never
//! read environment bindings, open links, unpack assets or launch helpers.
use super::*;
use serde_json::{Value, json};

fn readable(text: &str) -> bool {
    !text
        .chars()
        .any(|c| c.is_control() && !matches!(c, '\n' | '\r' | '\t'))
        && !sensitive(text)
        && !text.contains("/Users/")
        && !text.contains("/home/")
}

fn preview(
    document: &str,
    files: &BTreeMap<String, String>,
    mut limited: bool,
) -> Result<Value, String> {
    if !readable(document) || document.len() as u64 > DOC_BYTES {
        return Err(UNAVAILABLE.into());
    }
    let mut references = Vec::new();
    // Leave space for frame overhead, filenames, and the QUOTED document.
    let mut budget = crate::protocol::MAX_FRAME_BYTES - 160 * 1024;
    for (path, text) in files {
        if !path
            .split('/')
            .all(|name| safe_component(name) && !private_file(name) && !name.starts_with('.'))
            || !readable(text)
            || text.len() > 256 * 1024
        {
            limited = true;
            continue;
        }
        let member = json!({"path":path, "text":text});
        let size = serde_json::to_vec(&member).map_err(|_| UNSAFE)?.len() + 1;
        if size <= budget {
            budget -= size;
            references.push(member);
        } else {
            limited = true;
        }
    }
    Ok(json!({"document":document, "references":references, "limited":limited}))
}

pub(crate) fn preview_document(text: &str) -> Result<Value, String> {
    preview(text, &BTreeMap::new(), false)
}

impl Skill {
    pub(crate) fn preview(&self) -> Result<Value, String> {
        let document = self
            .document
            .as_ref()
            .or(self.preview_document.as_ref())
            .ok_or(UNAVAILABLE)?;
        preview(document, &self.references, !self.assets.is_empty())
    }
}

pub(crate) fn preview_folder(path: &Path) -> Result<Value, String> {
    let root = discovery::open(path, true).map_err(|_| UNSAFE)?;
    let mut text = String::new();
    discovery::open_relative(&root, Path::new(DOC), false)
        .map_err(|_| UNSAFE)?
        .take(DOC_BYTES + 1)
        .read_to_string(&mut text)
        .map_err(|_| UNSAFE)?;
    // Legacy skills only authorize documentation within references/.
    // Ignore every other neighboring file, including provider settings.
    let empty = BTreeMap::new();
    if let Err(err) = discovery::open_relative(&root, Path::new("references"), true) {
        return preview(&text, &empty, err.kind() != std::io::ErrorKind::NotFound);
    }
    let mut bundle = Bundle::empty();
    if bundle.collect(&root, "references/", 0).is_err() {
        return preview(&text, &empty, true);
    }
    preview(
        &text,
        &bundle.files,
        !bundle.links.is_empty() || !bundle.assets.is_empty(),
    )
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::SettingsAction;
    use std::{fs, os::unix::fs::symlink};

    const DOC_TEXT: &str =
        "---\nname: notes\ndescription: Read notes\n---\n# Notes\n\n  Keep  spacing.\n";

    #[test]
    fn preview_folder_is_bounded_and_never_follows_references() {
        let temp = tempfile::tempdir().unwrap();
        let dir = temp.path().canonicalize().unwrap();
        fs::create_dir_all(dir.join("references/topic")).unwrap();
        fs::write(dir.join(DOC), DOC_TEXT).unwrap();
        fs::write(dir.join("unrelated.txt"), "private neighbor").unwrap();
        fs::write(dir.join("references/topic/read.md"), "  **Read**\r\n").unwrap();
        let view = preview_folder(&dir).unwrap();
        assert_eq!(view["document"], DOC_TEXT);
        assert_eq!(
            view["references"],
            json!([{"path":"references/topic/read.md","text":"  **Read**\r\n"}])
        );
        assert!(!view.to_string().contains("private neighbor"));
        symlink("../../unrelated.txt", dir.join("references/topic/link.md")).unwrap();
        let view = preview_folder(&dir).unwrap();
        assert_eq!(view["limited"], true);
        assert!(!view.to_string().contains("private neighbor"));
        fs::write(dir.join("references/.env"), "private environment").unwrap();
        assert!(
            !preview_folder(&dir)
                .unwrap()
                .to_string()
                .contains("private environment")
        );
        fs::write(dir.join(DOC), "password: literal-example-credential").unwrap();
        assert!(preview_folder(&dir).is_err());
        fs::write(dir.join(DOC), "x".repeat(DOC_BYTES as usize + 1)).unwrap();
        assert!(preview_folder(&dir).is_err());
        fs::remove_file(dir.join(DOC)).unwrap();
        symlink("unrelated.txt", dir.join(DOC)).unwrap();
        assert!(preview_folder(&dir).is_err());
    }

    #[test]
    fn single_file_import_never_grants_a_later_neighbor() {
        let temp = tempfile::tempdir().unwrap();
        let base = temp.path().canonicalize().unwrap();
        let root = base.join("workspace");
        crate::store::private_directory(&root).unwrap();
        let source = base.join("notes");
        fs::create_dir_all(source.join("references")).unwrap();
        fs::write(source.join(DOC), DOC_TEXT).unwrap();
        fs::write(source.join("references/private.md"), "Outside grant").unwrap();
        let call = |action| {
            crate::settings::execute(&root, &root.join("artifacts/providers"), &[], &action)
        };
        call(SettingsAction::ImportSkill {
            path: source.join(DOC).to_str().unwrap().into(),
        })
        .unwrap();
        let row = &call(SettingsAction::Skills).unwrap()["skills"][0];
        let request = || SettingsAction::ViewSkill {
            library: false,
            project_id: None,
            skill_id: row["id"].as_str().unwrap().into(),
            revision: Some(row["revision"].as_str().unwrap().into()),
        };
        assert!(request().is_read());
        let preview = call(request()).unwrap();
        assert_eq!(preview["document"], DOC_TEXT);
        assert_eq!(preview["references"], json!([]));
        let added = root.join("artifacts/settings/config/skills/notes/references");
        crate::store::private_directory(&added).unwrap();
        fs::write(added.join("private.md"), "Outside grant").unwrap();
        assert!(call(request()).is_err());
    }

    #[test]
    fn library_viewer_checks_revision_and_never_persists_or_executes_helpers() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap().join("workspace");
        crate::store::private_directory(&root).unwrap();
        let dir = root.join("test-user/.claude/skills/notes");
        fs::create_dir_all(dir.join("references")).unwrap();
        fs::write(dir.join(DOC), DOC_TEXT).unwrap();
        fs::write(dir.join("references/check.md"), "First").unwrap();
        let scan = || {
            crate::library::execute(
                &root,
                None,
                &SettingsAction::LibraryScan { project_id: None },
            )
            .unwrap()
        };
        let row = &scan()["items"][0];
        let read = |row: &Value| {
            crate::library::view_skill(
                &root,
                &[],
                None,
                row["id"].as_str().unwrap(),
                row["revision"].as_str().unwrap(),
            )
        };
        let preview = read(row).unwrap();
        assert_eq!(preview["document"], DOC_TEXT);
        assert_eq!(preview["references"][0]["text"], "First");
        fs::write(dir.join("references/check.md"), "Changed").unwrap();
        assert!(read(row).is_err());
        fs::create_dir(dir.join("scripts")).unwrap();
        let marker = root.join("ran");
        fs::write(
            dir.join("scripts/check.sh"),
            format!("#!/bin/sh\ntouch '{}'\n", marker.display()),
        )
        .unwrap();
        let changed = read(&scan()["items"][0]).unwrap();
        assert_eq!(changed["limited"], true);
        assert!(!changed.to_string().contains("touch"));
        assert!(!marker.exists());
        assert!(!root.join("artifacts/settings/tools-v1.json").exists());
    }
}
