//! Offline inventory only. Cursor's mcp list and session/new can start
//! servers. Neither is safe for a discovery probe.
use super::*;
use crate::protocol::NativeCapability;
use rustix::fs::{Mode, OFlags, open};
use std::{fs, io::Read};

fn names(root: &Path, kind: &str, out: &mut Vec<NativeCapability>, budget: &mut usize) {
    let Ok(entries) = root.read_dir() else {
        return;
    };
    for entry in entries.take(*budget).flatten() {
        *budget -= 1;
        if out.len() >= NativeCapability::MAX_ITEMS - 1 {
            break;
        }
        let path = entry.path();
        let Ok(file_type) = entry.file_type() else {
            continue;
        };
        let name = if kind == "command"
            && file_type.is_file()
            && path.extension().is_some_and(|ext| ext == "md")
        {
            path.file_stem()
        } else if kind == "plugin" && file_type.is_dir() {
            if path.ends_with("cache") || path.ends_with("local") {
                continue;
            }
            path.file_name()
        } else {
            continue;
        };
        if let Some(name) = name
            .and_then(|n| n.to_str())
            .filter(|n| identifier(n) && !n.starts_with('.'))
        {
            add(out, kind, name);
        }
    }
}

fn add(out: &mut Vec<NativeCapability>, kind: &str, name: &str) {
    if out.len() >= NativeCapability::MAX_ITEMS - 1 {
        return;
    }
    out.push(NativeCapability {
        id:format!("{kind}.{name}"),kind:kind.into(),name:name.into(),
        installed:Some(true),
        invocation:(kind=="command").then(||format!("/{name}")),
        description:"Configured in Cursor Agent. Availability depends on the active session and provider policy.".into(),
        ..Default::default()
    });
}

pub(super) fn discover(config: &Config) -> Vec<NativeCapability> {
    let Some(root) = config.cursor_home.as_deref() else {
        return vec![];
    };
    let mut out = vec![];
    let mut budget = 2 * NativeCapability::MAX_ITEMS;
    names(&root.join("commands"), "command", &mut out, &mut budget);
    names(&root.join("plugins"), "plugin", &mut out, &mut budget);
    names(&root.join("plugins/local"), "plugin", &mut out, &mut budget);
    if let Ok(markets) = root.join("plugins/cache").read_dir() {
        for market in markets
            .take(128)
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|ty| ty.is_dir()))
        {
            names(&market.path(), "plugin", &mut out, &mut budget);
        }
    }
    // No command bodies, plugin metadata or credential references.
    #[derive(serde::Deserialize)]
    #[serde(rename_all = "camelCase")]
    struct Hooks {
        hooks: std::collections::BTreeMap<String, serde::de::IgnoredAny>,
    }
    let flags = OFlags::RDONLY | OFlags::NOFOLLOW | OFlags::NONBLOCK | OFlags::CLOEXEC;
    if let Ok(fd) = open(root.join("hooks.json"), flags, Mode::empty())
        && let file = fs::File::from(fd)
        && file
            .metadata()
            .is_ok_and(|m| m.is_file() && m.len() <= 1024 * 1024)
        && let Ok(hooks) = serde_json::from_reader::<_, Hooks>(file.take(1024 * 1024 + 1))
    {
        for name in hooks.hooks.keys().filter(|n| identifier(n)) {
            add(&mut out, "hook", name);
        }
    }
    out.sort_by(|a, b| a.id.cmp(&b.id));
    out.dedup_by(|a, b| a.id == b.id);
    // Pre-launch observations cannot establish every managed or remote
    // integration that Cursor will make available to a session.
    out.push(NativeCapability {
        partial: true,
        ..Default::default()
    });
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn offline_inventory_keeps_large_hook_sets_without_command_bodies() {
        let home = tempfile::tempdir().unwrap();
        let hooks: serde_json::Map<_, _> = (0..1200)
            .map(|index| {
                (
                    format!("hook_{index}"),
                    json!([{"command":"private payload"}]),
                )
            })
            .collect();
        fs::write(
            home.path().join("hooks.json"),
            json!({"hooks":hooks}).to_string(),
        )
        .unwrap();
        let rows = discover(&Config {
            cursor_home: Some(home.path().to_owned()),
            ..Default::default()
        });
        assert_eq!(rows.iter().filter(|row| row.kind == "hook").count(), 1200);
        assert!(rows.last().is_some_and(|r| r.partial));
        assert!(rows.iter().all(|r| !r.selectable && r.accessible.is_none()));
        assert!(
            !serde_json::to_string(&rows)
                .unwrap()
                .contains("private payload")
        );
    }
}
