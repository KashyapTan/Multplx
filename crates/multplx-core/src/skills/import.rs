//! Private staging, descriptor-relative source traversal and no-clobber publication.
use rustix::fs::{CWD, Dir, Mode, OFlags, RenameFlags, openat, renameat_with};
use std::ffi::OsStr;
use std::fs::{self, File};
use std::io::{Read, Write};
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::{DirBuilderExt, MetadataExt, PermissionsExt};
use std::path::{Component, Path};

use super::header;

const READ: OFlags = OFlags::RDONLY
    .union(OFlags::CLOEXEC)
    .union(OFlags::NOFOLLOW)
    .union(OFlags::NONBLOCK);

struct Budget<'a> {
    check_name: &'a dyn Fn(&OsStr) -> Result<(), String>,
    entries: usize,
    bytes: u64,
}

impl Budget<'_> {
    fn copy(&mut self, source: File, target: &Path, depth: u8) -> Result<(), String> {
        if self.entries == 0 || depth > 16 {
            return Err("Folder exceeds 2048 entries or 16 levels".into());
        }
        self.entries -= 1;
        let metadata = source.metadata().map_err(|e| e.to_string())?;
        if metadata.is_dir() {
            fs::DirBuilder::new()
                .mode(0o700)
                .create(target)
                .map_err(|e| e.to_string())?;
            for entry in Dir::read_from(&source).map_err(|e| e.to_string())? {
                let entry = entry.map_err(|e| e.to_string())?;
                let name = OsStr::from_bytes(entry.file_name().to_bytes());
                if name == "." || name == ".." {
                    continue;
                }
                if name == ".git" {
                    return Err("Select a skill folder without Git metadata".into());
                }
                (self.check_name)(name)?;
                let child = openat(&source, name, READ, Mode::empty())
                    .map_err(|_| "Cannot import linked or unreadable files")?;
                self.copy(child.into(), &target.join(name), depth + 1)?;
            }
        } else if metadata.is_file() && metadata.nlink() == 1 {
            let mut dest = File::create_new(target).map_err(|e| e.to_string())?;
            let copied = std::io::copy(&mut source.take(self.bytes + 1), &mut dest)
                .map_err(|e| e.to_string())?;
            self.bytes = self
                .bytes
                .checked_sub(copied)
                .ok_or("Skill exceeds 32 MiB")?;
            let mode = if metadata.permissions().mode() & 0o111 == 0 {
                0o600
            } else {
                0o700
            };
            dest.set_permissions(fs::Permissions::from_mode(mode))
                .and_then(|()| dest.flush())
                .map_err(|e| e.to_string())?;
        } else {
            return Err("Select original files and folders without links or special files".into());
        }
        Ok(())
    }
}

fn open_selection(path: &Path) -> Result<File, String> {
    // O_NOFOLLOW on the whole path would still follow parent links, and
    // even a final directory symlink with a trailing slash. Walk by fd.
    #[cfg(target_os = "macos")]
    let normalized = ["/var", "/tmp"].iter().find_map(|prefix| {
        path.strip_prefix(prefix)
            .ok()
            .map(|tail| Path::new("/private").join(&prefix[1..]).join(tail))
    });
    #[cfg(target_os = "macos")]
    let path = normalized.as_deref().unwrap_or(path);
    let mut dir =
        File::open(if path.is_absolute() { "/" } else { "." }).map_err(|e| e.to_string())?;
    for part in path.components() {
        match part {
            Component::RootDir | Component::CurDir => continue,
            Component::Normal(name) => {
                dir = openat(&dir, name, READ, Mode::empty())
                    .map_err(
                        |_| "Select the original readable skill folder or SKILL.md, without links",
                    )?
                    .into();
            }
            _ => return Err("Select the skill directly without parent traversal".into()),
        }
    }
    Ok(dir)
}

/// Called under the home settings lock. File selection deliberately imports
/// only that file, never adjacent files in an unrelated Downloads folder.
pub fn import(home: &Path, path: &Path) -> Result<(), String> {
    import_with(home, path, |_, _| Ok(()))
}

/// The private host records ownership of this exact staged copy before
/// publication. Never claim a pre-existing destination, even on retry.
pub fn import_with(
    home: &Path,
    path: &Path,
    prepare: impl FnOnce(&Path, &str) -> Result<(), String>,
) -> Result<(), String> {
    import_checked(home, path, |_| Ok(()), prepare)
}

/// Reject a disallowed entry before opening it or creating a staged copy.
/// The CLI uses the ordinary unfiltered importer above.
pub fn import_checked(
    home: &Path,
    path: &Path,
    check_name: impl Fn(&OsStr) -> Result<(), String>,
    prepare: impl FnOnce(&Path, &str) -> Result<(), String>,
) -> Result<(), String> {
    let config =
        crate::paths::ExistingRoot::open(home.join("config")).map_err(|e| e.to_string())?;
    let input = open_selection(path)?;
    let folder = input.metadata().map_err(|e| e.to_string())?.is_dir();
    if folder {
        if config
            .as_path()
            .starts_with(path.canonicalize().map_err(|e| e.to_string())?)
        {
            return Err("The selected folder contains this home's config".into());
        }
    } else if path.file_name() != Some(OsStr::new("SKILL.md")) {
        return Err("Select a SKILL.md file or its folder".into());
    }
    let staging = tempfile::Builder::new()
        .prefix(".skills-")
        .tempdir_in(config.as_path())
        .map_err(|e| e.to_string())?;
    let tree = staging.path().join("skill");
    let mut budget = Budget {
        check_name: &check_name,
        entries: 2048,
        bytes: 32 * 1024 * 1024,
    };
    if folder {
        budget.copy(input, &tree, 0)?;
    } else {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&tree)
            .map_err(|e| e.to_string())?;
        budget.copy(input, &tree.join("SKILL.md"), 0)?;
    }
    let name = header(&tree.join("SKILL.md"))?.name;
    let root = config.as_path().join("skills");
    if !root.exists() {
        fs::DirBuilder::new()
            .mode(0o700)
            .create(&root)
            .map_err(|e| e.to_string())?;
    }
    let directory = openat(CWD, &root, READ | OFlags::DIRECTORY, Mode::empty())
        .map_err(|_| "Unsafe config/skills directory")?;
    prepare(&tree, &name)?;
    renameat_with(
        CWD,
        &tree,
        &directory,
        name.as_str(),
        RenameFlags::NOREPLACE,
    )
    .map_err(|e| format!("Cannot import {name} without overwriting an existing skill ({e})"))
}
