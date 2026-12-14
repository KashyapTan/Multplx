//! Groups are named indexes over remembered checkouts, never synthetic projects.
use std::collections::{HashMap, HashSet};
use std::path::Path;

use super::{ProjectBinding, ProjectCatalog, read_catalog, resolve_record, select_checkout};

#[derive(Clone, Debug, Eq, PartialEq, serde::Serialize, serde::Deserialize)]
#[serde(deny_unknown_fields)]
pub struct ProjectGroup {
    pub name: String,
    pub checkout_ids: Vec<String>,
}

pub enum GroupChange<'a> {
    Create,
    Rename(&'a str),
    Delete,
    Add(&'a str),
    Remove(&'a str),
}

pub fn valid_name(name: &str) -> Result<(), String> {
    if name.trim() != name
        || name.is_empty()
        || name.starts_with('-')
        || name.chars().count() > 80
        || !name
            .chars()
            .all(|c| c.is_alphanumeric() || " ._-".contains(c))
    {
        return Err("Use 1-80 letters, digits, spaces, dots, underscores or hyphens. No surrounding spaces or leading hyphen.".into());
    }
    Ok(())
}

impl ProjectCatalog {
    pub(super) fn validate_groups(&self) -> Result<(), String> {
        if self.groups.is_empty() {
            return Ok(());
        }
        let mut names = HashSet::new();
        let owners: HashMap<_, _> = self
            .projects
            .iter()
            .flat_map(|p| {
                p.checkouts
                    .iter()
                    .map(move |c| (&c.checkout_id, &p.project_id))
            })
            .collect();
        for group in &self.groups {
            valid_name(&group.name)?;
            if !names.insert(group.name.to_lowercase()) {
                return Err(format!("A group named {:?} already exists.", group.name));
            }
            let mut members = HashSet::new();
            for id in &group.checkout_ids {
                let project = owners
                    .get(id)
                    .ok_or("Group references an unknown checkout.")?;
                if !members.insert(project) {
                    return Err("This project already belongs to the group. Remove its current checkout before adding another.".into());
                }
            }
        }
        Ok(())
    }

    fn group_index(&self, name: &str) -> Result<usize, String> {
        let key = name.to_lowercase();
        self.groups
            .iter()
            .position(|g| g.name.to_lowercase() == key)
            .ok_or_else(|| format!("Unknown project group {name:?}."))
    }

    /// Keep context restricted to selected checkouts, including in private homes.
    pub fn group_context(&self, selectors: &[String]) -> String {
        if self.groups.is_empty() {
            return String::new();
        }
        let selected: HashSet<_> = selectors
            .iter()
            .filter_map(|selector| {
                select_checkout(self, selector)
                    .ok()
                    .map(|(_, c)| &c.checkout_id)
            })
            .collect();
        let mut result = String::new();
        for group in &self.groups {
            let ids: Vec<_> = group
                .checkout_ids
                .iter()
                .filter(|id| selected.contains(id))
                .map(String::as_str)
                .collect();
            if !ids.is_empty() {
                if result.is_empty() {
                    result.push_str("\n# Project groups\nGroup names are context only. Each task still requires its own authorized project, checkout and base.\n");
                }
                result.push_str(&format!(
                    "- {} · {} of {} checkouts selected · {}\n",
                    group.name,
                    ids.len(),
                    group.checkout_ids.len(),
                    ids.join(", ")
                ));
            }
        }
        result
    }
}

/// Resolve the entire group or return an error. Every base comes from the live checkout.
pub fn resolve_group(home: &Path, name: &str) -> Result<Vec<ProjectBinding>, String> {
    let catalog = read_catalog(home)?;
    let group = &catalog.groups[catalog.group_index(name)?];
    if group.checkout_ids.is_empty() {
        return Err(format!("Project group {name:?} has no members."));
    }
    // Keep the original records pinned even if another writer concurrently
    // unregisters a member and reuses its old ID as an alias.
    group
        .checkout_ids
        .iter()
        .map(|id| {
            let (project, checkout) = select_checkout(&catalog, id)?;
            resolve_record(home, project, checkout)
        })
        .collect()
}

/// Serialize with registration, location repair and forgetting. Removals deliberately
/// use remembered identities so that disconnected locations can be ungrouped.
pub fn change_group(
    home: &Path,
    name: &str,
    change: GroupChange<'_>,
) -> Result<ProjectCatalog, String> {
    valid_name(name)?;
    let data = home.join("data");
    std::fs::create_dir_all(&data).map_err(|e| e.to_string())?;
    let _lock = multplx_core::locks::DirectoryLock::acquire_wait(
        data.join(".projects.lock"),
        &multplx_core::process::SystemProcessProbe::default(),
        std::time::Duration::from_secs(5),
    )
    .map_err(|e| e.to_string())?;
    std::fs::create_dir_all(home.join("state")).map_err(|e| e.to_string())?;
    crate::lifecycle::subagent_model::require_writer_version(&home.join("state"))?;
    let mut catalog = read_catalog(home)?;
    match change {
        GroupChange::Create => catalog.groups.push(ProjectGroup {
            name: name.into(),
            checkout_ids: Vec::new(),
        }),
        GroupChange::Rename(new_name) => {
            let index = catalog.group_index(name)?;
            catalog.groups[index].name = new_name.into();
        }
        GroupChange::Delete => {
            catalog.groups.remove(catalog.group_index(name)?);
        }
        GroupChange::Add(selector) | GroupChange::Remove(selector) => {
            let index = catalog.group_index(name)?;
            let (project, checkout) = select_checkout(&catalog, selector)?;
            let id = checkout.checkout_id.clone();
            if matches!(change, GroupChange::Add(_)) {
                resolve_record(home, project, checkout)?;
                catalog.groups[index].checkout_ids.push(id);
            } else {
                let ids = &mut catalog.groups[index].checkout_ids;
                let position = ids
                    .iter()
                    .position(|member| *member == id)
                    .ok_or("This checkout is not in the group.")?;
                ids.remove(position);
            }
        }
    }
    catalog.save(&data)?;
    Ok(catalog)
}
