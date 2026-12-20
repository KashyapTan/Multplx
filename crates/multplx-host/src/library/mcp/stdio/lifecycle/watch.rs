//! The idle pass never scans a tree, opens credentials or hashes programs.
//! Only a changed profile or environment file triggers full revalidation.
use crate::library::{self, Candidate, discovery};
use std::{
    collections::BTreeMap,
    os::unix::fs::MetadataExt,
    path::{Path, PathBuf},
};

type Stamp = Option<(u64, u64, i64, i64)>;
pub(super) type Pass = BTreeMap<PathBuf, Stamp>;
pub(super) struct Inputs(Pass);

fn stamp(path: &Path) -> Stamp {
    let meta = path.symlink_metadata().ok()?;
    Some((meta.dev(), meta.ino(), meta.ctime(), meta.ctime_nsec()))
}

impl Inputs {
    pub(super) fn new(home: &Path, item: &Candidate) -> Self {
        let mut files = library::user_home(home)
            .map(|user| discovery::supervised_files(&user, item))
            .unwrap_or_default();
        if let Some(file) = &item.env_file {
            files.push(PathBuf::from(&file.path));
        }
        Self(
            files
                .into_iter()
                .map(|path| {
                    let identity = stamp(&path);
                    (path, identity)
                })
                .collect(),
        )
    }

    pub(super) fn changed(&mut self, pass: &mut Pass) -> bool {
        let mut changed = false;
        for (path, previous) in &mut self.0 {
            let current = *pass.entry(path.clone()).or_insert_with(|| stamp(path));
            changed |= current != *previous;
            *previous = current;
        }
        changed
    }
}
