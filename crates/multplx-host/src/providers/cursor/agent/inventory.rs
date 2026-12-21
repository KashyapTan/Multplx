//! Offline inventory only. Cursor's mcp list and session/new can start
//! servers. Neither is safe for a discovery probe.
use super::*;
use crate::protocol::NativeCapability;
use rustix::fs::{Mode, OFlags, open};
use std::{fs, io::Read};

fn names(root: &Path, kind: &str, out: &mut Vec<NativeCapability>) {
    let Ok(entries) = root.read_dir() else {
        return;
    };
    for entry in entries.take(1024).flatten() {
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
    if out.len() >= 512 {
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
    names(&root.join("commands"), "command", &mut out);
    names(&root.join("plugins"), "plugin", &mut out);
    names(&root.join("plugins/local"), "plugin", &mut out);
    if let Ok(markets) = root.join("plugins/cache").read_dir() {
        for market in markets
            .take(128)
            .flatten()
            .filter(|e| e.file_type().is_ok_and(|ty| ty.is_dir()))
        {
            names(&market.path(), "plugin", &mut out);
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
