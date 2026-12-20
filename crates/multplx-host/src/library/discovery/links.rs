//! Exception to the no-follow rule only for a skill collection or its entries.
//! Resolve links as data. Each step re-enters through the same verified base,
//! and only a descriptor for the final directory reaches the bundle reader.
use super::{Candidate, Inventory, Policy, Root, open, open_relative};
use rustix::fs::{AtFlags, FileType, readlinkat, statat};
use sha2::{Digest, Sha256};
use std::fs::File;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::MetadataExt;
use std::path::{Component, Path, PathBuf};

const SCOPE: &str = "Keep skill links inside the same home or project, outside private settings and other checkouts.";
const UNSAFE: &str = "Use a readable, privately owned skill folder. Link only the skills folder or a skill directly inside it.";
const BROKEN: &str = "Repair the broken skill link and scan again.";
const CYCLE: &str = "Replace the circular or long skill link chain with a direct link.";
pub(super) const CHANGED: &str = "The linked skill changed during review. Scan again.";

pub(super) struct Directory {
    pub file: File,
    paths: Vec<PathBuf>,
    pin: String,
}

impl Directory {
    pub fn target(&self) -> &Path {
        self.paths.last().unwrap()
    }

    pub fn linked(&self) -> bool {
        self.paths.len() > 1
    }

    pub fn matches(&self, other: &Self) -> bool {
        self.pin == other.pin
    }

    pub fn bind(&self, item: &mut Candidate) {
        if self.linked() {
            // Keep the alias as the stable source ID for revocation. Bind its
            // entire route to the review without disclosing local paths.
            let mut hash = Sha256::new();
            hash.update(&self.pin);
            hash.update(&item.fingerprint);
            item.fingerprint = format!("{:x}", hash.finalize());
            item.warnings.push(format!(
                "Linked skill folder (target {}). Review again if the link changes.",
                &self.pin[..12]
            ));
        }
    }

    pub fn policy(
        &self,
        policy: &Policy,
        item: &mut Candidate,
        inventory: &Inventory<'_>,
        roots: &[Root],
    ) {
        for path in &self.paths {
            // Each provider in the chain can restrict access. A personal
            // library outside those profiles follows shared-skill policy.
            let linked_source = self.linked().then(|| {
                roots
                    .iter()
                    .find(|root| path.parent() == Some(root.dir.join("skills").as_path()))
                    .map_or("shared", |root| root.source)
            });
            policy.skill_path(path, item, linked_source);
            if item.project
                && let (Some(checkout), Some(base)) = (inventory.checkout, inventory.project)
                && let Ok(relative) = path.strip_prefix(base)
            {
                policy.skill_path(&checkout.join(relative), item, linked_source);
            }
        }
    }
}

fn destination(base: &Path, parent: &Path, link: &Path) -> Result<PathBuf, &'static str> {
    // Only leading ".." components relative to an already walked parent
    // can be collapsed without changing the meaning of a path through links.
    let mut path = parent.to_path_buf();
    let mut parts = link.components();
    if link.is_absolute() {
        return link
            .strip_prefix(base)
            .map(|p| base.join(p))
            .map_err(|_| SCOPE);
    }
    while let Some(Component::CurDir | Component::ParentDir) = parts.clone().next() {
        if parts.next() == Some(Component::ParentDir) && (path == base || !path.pop()) {
            return Err(SCOPE);
        }
    }
    Ok(path.join(parts.as_path()))
}

fn check_target(relative: &Path) -> Result<(), &'static str> {
    if relative.as_os_str().is_empty() || relative.components().count() > 64 {
        return Err(SCOPE);
    }
    let collection = relative.iter().any(|name| name == "skills");
    for part in relative.components() {
        let Component::Normal(name) = part else {
            return Err(SCOPE);
        };
        let name = name.to_str().ok_or(SCOPE)?.to_ascii_lowercase();
        if matches!(
            name.as_str(),
            ".ssh" | ".gnupg" | ".aws" | ".kube" | ".git" | "keychains"
        ) || (name.starts_with('.') && !collection)
        {
            return Err(SCOPE);
        }
    }
    Ok(())
}

impl Inventory<'_> {
    pub(super) fn skill_dir(
        &self,
        path: &Path,
        project: bool,
    ) -> Result<Option<Directory>, &'static str> {
        let base = if project {
            self.project.ok_or(SCOPE)?
        } else {
            self.home
        };
        let mut paths = vec![path.to_owned()];
        let mut pin = Sha256::new();
        let mut reserved = Vec::new();
        let mut through_collection = false;
        'chain: loop {
            if paths.len() > 9 {
                return Err(CYCLE);
            }
            let path = paths.last().unwrap();
            let relative = path.strip_prefix(base).map_err(|_| SCOPE)?;
            if paths.len() == 2 {
                // Case and Unicode aliases of a project on macOS must not
                // turn its contents into a personal grant.
                for root in [self.checkout, self.project.filter(|_| !project)]
                    .into_iter()
                    .flatten()
                {
                    let meta = open(root, true)
                        .and_then(|dir| dir.metadata())
                        .map_err(|_| SCOPE)?;
                    reserved.push((meta.dev(), meta.ino()));
                }
            }
            if paths.len() > 1 {
                check_target(relative)?;
                if self.checkout.is_some_and(|p| path.starts_with(p))
                    || (!project && self.project.is_some_and(|p| path.starts_with(p)))
                {
                    return Err(SCOPE);
                }
            }
            pin.update(path.as_os_str().as_bytes());
            pin.update([0]);
            let mut file = open(base, true).map_err(|_| UNSAFE)?;
            let mut parent = base.to_path_buf();
            let mut parts = relative.components();
            while let Some(part) = parts.next() {
                let Component::Normal(name) = part else {
                    return Err(SCOPE);
                };
                let stat = match statat(&file, name, AtFlags::SYMLINK_NOFOLLOW) {
                    Ok(s) => s,
                    Err(rustix::io::Errno::NOENT) if paths.len() == 1 => return Ok(None),
                    Err(rustix::io::Errno::NOENT) => return Err(BROKEN),
                    Err(_) => return Err(UNSAFE),
                };
                let kind = FileType::from_raw_mode(stat.st_mode);
                if kind == FileType::Symlink {
                    // A cross-provider alias may itself go through another
                    // linked skills collection. Never follow a profile link.
                    if stat.st_uid != rustix::process::geteuid().as_raw() {
                        return Err(UNSAFE);
                    }
                    through_collection = match parts.clone().count() {
                        0 => false,
                        1 if name == "skills" || through_collection => true,
                        _ => return Err(UNSAFE),
                    };
                    let raw = readlinkat(&file, name, Vec::new()).map_err(|_| BROKEN)?;
                    let link = Path::new(std::ffi::OsStr::from_bytes(raw.as_bytes()));
                    let target = destination(base, &parent, link)?.join(parts.as_path());
                    if paths.contains(&target) {
                        return Err(CYCLE);
                    }
                    pin.update(stat.st_dev.to_le_bytes());
                    pin.update(stat.st_ino.to_le_bytes());
                    pin.update(raw.as_bytes_with_nul());
                    paths.push(target);
                    continue 'chain;
                }
                if kind != FileType::Directory
                    && paths.len() == 1
                    && parts.as_path().as_os_str().is_empty()
                {
                    return Ok(None);
                }
                file = open_relative(&file, Path::new(name), true).map_err(|_| UNSAFE)?;
                if !reserved.is_empty() {
                    let meta = file.metadata().map_err(|_| UNSAFE)?;
                    if reserved.contains(&(meta.dev(), meta.ino())) {
                        return Err(SCOPE);
                    }
                }
                parent.push(name);
            }
            let meta = file.metadata().map_err(|_| UNSAFE)?;
            pin.update(meta.dev().to_le_bytes());
            pin.update(meta.ino().to_le_bytes());
            return Ok(Some(Directory {
                file,
                paths,
                pin: format!("{:x}", pin.finalize()),
            }));
        }
    }
}
