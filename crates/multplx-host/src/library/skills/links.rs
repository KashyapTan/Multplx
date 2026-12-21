//! A file link can only alias another inspected member of the same bundle.
//! Do not open its destination. Materialize aliases from already checked bytes.
use super::*;
use rustix::fs::{AtFlags, FileType, readlinkat, statat};
use std::path::Component;
const LINK: &str = "Check the linked file. Use a direct relative link to a regular supporting file inside this skill, or use the original provider.";

pub(super) fn target(dir: &File, name: &str, key: &str) -> Check<Option<String>> {
    let stat = statat(dir, name, AtFlags::SYMLINK_NOFOLLOW).map_err(|_| UNSAFE)?;
    if FileType::from_raw_mode(stat.st_mode) != FileType::Symlink {
        return Ok(None);
    }
    if matches!(key, DOC | POLICY) || stat.st_uid != rustix::process::geteuid().as_raw() {
        return Err(LINK);
    }
    let raw = readlinkat(dir, name, Vec::new()).map_err(|_| LINK)?;
    let mut path = Path::new(key).parent().ok_or(LINK)?.to_owned();
    let mut normal = false;
    for part in Path::new(raw.to_str().map_err(|_| LINK)?).components() {
        match part {
            Component::CurDir => (),
            Component::ParentDir if !normal && path.pop() => (),
            Component::Normal(part) => {
                normal = true;
                path.push(part);
            }
            _ => return Err(LINK),
        }
    }
    let path = path.to_str().ok_or(LINK)?;
    if matches!(path, DOC | POLICY) || path.is_empty() {
        return Err(LINK);
    }
    Ok(Some(path.into()))
}

impl Bundle {
    pub(super) fn materialize_links(&mut self) -> Check<()> {
        for (alias, target) in &self.links {
            if self.links.contains_key(target)
                || alias.starts_with("scripts/") != target.starts_with("scripts/")
                || inline_text(alias) != inline_text(target)
                || alias.to_ascii_lowercase().ends_with(".sql")
                    != target.to_ascii_lowercase().ends_with(".sql")
            {
                return Err(LINK);
            }
            let len = if let Some(text) = self.files.get(target) {
                let len = text.len() as u64;
                self.remaining = self.remaining.checked_sub(len).ok_or(LIMIT)?;
                self.files.insert(alias.clone(), text.clone());
                len
            } else if let Some(bytes) = self.asset_bytes.get(target) {
                let len = bytes.len() as u64;
                if len > self.total {
                    return Err(LIMIT);
                }
                self.asset_bytes.insert(alias.clone(), bytes.clone());
                self.assets
                    .insert(alias.clone(), self.assets[target].clone());
                len
            } else {
                return Err(LINK);
            };
            self.total = self.total.checked_sub(len).ok_or(LIMIT)?;
            if self.executable.contains(target) {
                self.executable.push(alias.clone());
            }
        }
        Ok(())
    }
}
