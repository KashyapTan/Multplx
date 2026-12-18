//! This check runs only after a request for the selected CLI profile and
//! before provider startup. Use a closed list of harmless settings. Never
//! return parser diagnostics, read credentials or enumerate user history.
use super::Error;
use rustix::fs::{AtFlags, Mode, OFlags, openat, statat};
use rustix::io::Errno;
use rustix::process::geteuid;
use std::{
    fs::{File, Metadata},
    io::Read,
    os::unix::fs::MetadataExt,
    path::Path,
};
use toml_edit::{DocumentMut, Item};

const FLAGS: OFlags = OFlags::NOFOLLOW
    .union(OFlags::CLOEXEC)
    .union(OFlags::NONBLOCK)
    .union(OFlags::RDONLY);
const MAX: u64 = 256 * 1024;

fn owned(meta: &Metadata) -> bool {
    meta.uid() == geteuid().as_raw() && meta.mode() & 0o022 == 0
}

fn absent(file: &File, name: &str) -> bool {
    matches!(
        statat(file, name, AtFlags::SYMLINK_NOFOLLOW),
        Err(Errno::NOENT)
    )
}

pub(super) fn profile(
    path: &Path,
    cwd: &Path,
    home: &Path,
    approved: bool,
) -> Result<(Metadata, String), Error> {
    if !path.is_absolute() || path.canonicalize().as_deref().ok() != Some(path) {
        return Err(Error::Auth);
    }
    let dir = File::from(
        rustix::fs::open(path, FLAGS | OFlags::DIRECTORY, Mode::empty())
            .map_err(|_| Error::Auth)?,
    );
    let meta = dir.metadata().map_err(|_| Error::Policy)?;
    if !owned(&meta)
        || path.to_str().is_none()
        || path
            .parent()
            .and_then(|p| p.metadata().ok())
            .is_none_or(|m| !owned(&m))
    {
        return Err(Error::Policy);
    }
    crate::providers::personal::check(&dir, approved)?;
    for name in ["managed_config.toml", "requirements.toml"] {
        if !absent(&dir, name) {
            return Err(Error::CodexManagedProfile);
        }
    }
    // A script directory is not a registration. Never enumerate its contents.
    // Codex reports effective handlers and trust through hooks/list.
    if !absent(&dir, "hooks") {
        let scripts = File::from(
            openat(&dir, "hooks", FLAGS | OFlags::DIRECTORY, Mode::empty())
                .map_err(|_| Error::CodexHooksDirectory)?,
        );
        if !scripts.metadata().is_ok_and(|m| owned(&m)) {
            return Err(Error::CodexHooksDirectory);
        }
    }
    if !absent(&dir, "hooks.json") {
        let hooks = File::from(
            openat(&dir, "hooks.json", FLAGS, Mode::empty()).map_err(|_| Error::CodexHooks)?,
        );
        let info = hooks.metadata().map_err(|_| Error::CodexHooks)?;
        if !info.is_file() || !owned(&info) || info.nlink() != 1 {
            return Err(Error::CodexHooks);
        }
    }
    let file = match openat(&dir, "config.toml", FLAGS, Mode::empty()) {
        Err(Errno::NOENT) => return Ok((meta, "file".into())),
        Err(_) => return Err(Error::Policy),
        Ok(file) => File::from(file),
    };
    let info = file.metadata().map_err(|_| Error::Policy)?;
    if !info.is_file() || !owned(&info) || info.nlink() != 1 || info.len() > MAX {
        return Err(Error::Policy);
    }
    let mut text = String::new();
    file.take(MAX + 1)
        .read_to_string(&mut text)
        .map_err(|_| Error::Policy)?;
    if text.len() as u64 != info.len() {
        return Err(Error::Policy);
    }
    Ok((meta, allowed(&text, cwd, home)?))
}

fn simple(value: &Item) -> bool {
    value.as_str().is_some_and(|s| {
        !s.is_empty()
            && s.len() <= 128
            && s.bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"-_.".contains(&b))
    })
}

fn records(value: &Item, accept: impl Fn(&str, &Item) -> bool) -> bool {
    value.as_table_like().is_some_and(|t| {
        t.iter().all(|(_, row)| {
            row.as_table_like()
                .is_some_and(|fields| fields.iter().all(|(key, item)| accept(key, item)))
        })
    })
}

// Disabled by explicit adapter arguments and verified again in config/read.
// Only allow selection metadata. No inline handlers or execution settings.
fn marketplace(value: &Item) -> bool {
    let Some(t) = value.as_table_like() else {
        return false;
    };
    let Some(source) = t.get("source").and_then(Item::as_str) else {
        return false;
    };
    let reviewed = match t.get("source_type").and_then(Item::as_str) {
        Some("local") => Path::new(source).is_absolute() && !source.contains(char::is_control),
        Some("git") => source
            .strip_prefix("https://github.com/")
            .is_some_and(|repo| {
                repo.split('/').count() == 2
                    && repo.split('/').all(|name| {
                        !matches!(name, "" | "." | "..")
                            && name
                                .bytes()
                                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
                    })
            }),
        _ => false,
    };
    reviewed
        && t.iter().all(|(key, item)| match key {
            "source" | "source_type" => true,
            "auto_update" => item.is_bool(),
            "last_updated" | "last_revision" | "ref" => item.is_str(),
            "sparse_paths" => item
                .as_array()
                .is_some_and(|a| a.iter().all(|i| i.is_str())),
            _ => false,
        })
}

fn allowed(text: &str, cwd: &Path, home: &Path) -> Result<String, Error> {
    let config = text.parse::<DocumentMut>().map_err(|_| Error::Policy)?;
    if config.contains_key("forced_login_method")
        || config.contains_key("forced_chatgpt_workspace_id")
    {
        return Err(Error::CodexLoginPolicy);
    }
    if let Some(notify) = config.get("notify")
        && !notify
            .as_array()
            .is_some_and(|a| a.iter().all(|item| item.is_str()))
    {
        return Err(Error::CodexNotify);
    }
    if config.contains_key("apps") {
        let parsed = toml_edit::de::from_document::<serde_json::Value>(config.clone())
            .map_err(|_| Error::CodexApps)?;
        if !crate::providers::codex::app_preferences(&parsed["apps"]) {
            return Err(Error::CodexApps);
        }
    }
    config
        .iter()
        .all(|(key, value)| match key {
            // Disabled for this process and verified on effective config readback.
            "apps" | "notify" => true,
            "model"
            | "review_model"
            | "model_reasoning_effort"
            | "plan_mode_reasoning_effort"
            | "model_reasoning_summary"
            | "model_verbosity"
            | "personality" => simple(value),
            "cli_auth_credentials_store" => {
                matches!(value.as_str(), Some("file" | "auto" | "keyring"))
            }
            "check_for_update_on_startup"
            | "suppress_unstable_features_warning"
            | "hide_agent_reasoning" => value.is_bool(),
            "model_provider" => value.as_str() == Some("openai"),
            "service_tier" => value.as_str() == Some("default"),
            "file_opener" => simple(value),
            "model_context_window" | "model_auto_compact_token_limit" => {
                value.as_integer().is_some_and(|v| v > 0)
            }
            // The reviewed app-server releases treat desktop as opaque
            // preferences. TUI has executable providers, so name inert
            // appearance fields individually.
            "desktop" => value.is_table_like(),
            "tui" => value.as_table_like().is_some_and(|t| {
                t.iter().all(|(k, v)| match k {
                    "theme" | "alternate_screen" => simple(v),
                    "animations"
                    | "show_tooltips"
                    | "show_server_version_notice"
                    | "screen_reader_detection_done"
                    | "status_line_use_colors" => v.is_bool(),
                    "notifications" if v.is_bool() => true,
                    "notifications" | "status_line" | "terminal_title" => {
                        v.as_array().is_some_and(|a| a.iter().all(|s| s.is_str()))
                    }
                    _ => false,
                })
            }),
            "history" => value.as_table_like().is_some_and(|t| {
                t.iter().all(|(k, v)| match k {
                    "persistence" => matches!(v.as_str(), Some("save-all" | "none")),
                    "max_bytes" => v.as_integer().is_some_and(|n| n > 0),
                    _ => false,
                })
            }),
            "projects" => value.as_table_like().is_some_and(|projects| {
                projects.iter().all(|(path, entry)| {
                    let path = Path::new(path);
                    entry.as_table_like().is_some_and(|t| t.len() == 1)
                        && path.is_absolute()
                        && match entry.get("trust_level").and_then(Item::as_str) {
                            Some("untrusted") => true,
                            Some("trusted") => !cwd.starts_with(path) && !home.starts_with(path),
                            _ => false,
                        }
                })
            }),
            "notice" => value.as_table_like().is_some_and(|t| {
                t.iter().all(|(key, v)| {
                    (key.starts_with("hide_") && v.is_bool())
                        || (key == "model_migrations"
                            && v.as_table_like()
                                .is_some_and(|m| m.iter().all(|(_, v)| simple(v))))
                })
            }),
            "features" => value.as_table_like().is_some_and(|t| {
                t.iter().all(|(name, v)| {
                    v.as_bool() == Some(false)
                        || (v.is_bool() && matches!(name, "hooks" | "plugins" | "apps"))
                })
            }),
            "plugins" => records(value, |key, item| match key {
                "enabled" | "auto_provision" => item.is_bool(),
                "remote_plugin_id" | "release_id" => item.is_str(),
                _ => false,
            }),
            "hooks" => value.as_table_like().is_some_and(|t| {
                t.iter().all(|(event, rows)| {
                    event == "state"
                        && records(rows, |key, item| match key {
                            "enabled" => item.is_bool(),
                            "trusted_hash" | "trusted_content_hash" => item.is_str(),
                            _ => false,
                        })
                })
            }),
            "marketplaces" => value
                .as_table_like()
                .is_some_and(|t| t.iter().all(|(_, row)| marketplace(row))),
            _ => false,
        })
        .then(|| {
            config
                .get("cli_auth_credentials_store")
                .and_then(Item::as_str)
                .unwrap_or("file")
                .to_owned()
        })
        .ok_or(Error::Policy)
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::os::unix::fs::{PermissionsExt, symlink};

    #[test]
    fn only_harmless_preferences_and_unrelated_trust_are_accepted() {
        let accepts = |text| {
            allowed(
                text,
                Path::new("/sandbox/work"),
                Path::new("/workspace/cli-process"),
            )
            .is_ok()
        };
        assert!(accepts(
            r#"model="gpt-6.1"
model_reasoning_effort="high"
personality="pragmatic"
model_provider="openai"
service_tier="default"
desktop.theme="dark"
tui.status_line=["model-with-reasoning","current-dir"]
tui.notifications=false
history.persistence="save-all"
cli_auth_credentials_store="file"
[features]
plugins=true
apps=true
hooks=true
[plugins."test@synthetic"]
enabled=true
[hooks.state.synthetic]
enabled=true
trusted_hash="synthetic"
[marketplaces.local-sample]
source_type="local"
source="/synthetic-only/no-marketplace"
[marketplaces.sample]
source_type="git"
source="https://github.com/synthetic-only/no-marketplace"
auto_update=true
[projects."/elsewhere"]
trust_level="trusted"
[projects."/sandbox/work"]
trust_level="untrusted"
[notice]
hide_full_access_warning=true
[notice.model_migrations]
"gpt-5"="gpt-6.1"
"#
        ));
        for mode in ["file", "auto", "keyring"] {
            assert_eq!(
                allowed(
                    &format!("cli_auth_credentials_store='{mode}'"),
                    Path::new("/sandbox/work"),
                    Path::new("/workspace/cli-process")
                )
                .as_deref(),
                Ok(mode)
            );
        }
        for blocked in [
            "model = [",
            "model_provider='other'",
            "tui.status_line_provider=['other']",
            "service_tier='fast'",
            "cli_auth_credentials_store='ephemeral'",
            "forced_login_method='chatgpt'",
            "forced_chatgpt_workspace_id='other'",
            "chatgpt_base_url='https://example.invalid'",
            "profile='custom'",
            "features.remote_control=true",
            "hooks.command='other'",
            "plugins.test.command='other'",
            "marketplaces.test={source_type='git',source='https://user@github.com/owner/repo'}",
            "mcp_servers.docs.command='other'",
            "notify='other'",
            "developer_instructions='other'",
            "projects.'/sandbox'.trust_level='trusted'",
            "projects.'/workspace'.trust_level='trusted'",
            "projects.'/elsewhere'.model_provider='other'",
        ] {
            assert!(!accepts(blocked));
        }
    }

    #[test]
    fn approved_document_does_not_grant_settings_or_project_trust() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join(".codex");
        fs::create_dir(&dir).unwrap();
        fs::write(dir.join("AGENTS.md"), "Prefer short answers.").unwrap();
        let check = |approved| profile(&dir, &root.join("work"), &root.join("home"), approved);
        assert!(check(false).is_err());
        assert_eq!(check(true).unwrap().1, "file");
        let config = dir.join("config.toml");
        fs::write(&config,"cli_auth_credentials_store='keyring'\n[history]\npersistence='save-all'\n[projects.'/elsewhere']\ntrust_level='trusted'").unwrap();
        assert_eq!(check(true).unwrap().1, "keyring");
        for unsafe_config in [
            "hooks.command='other'".to_owned(),
            "developer_instructions='other'".to_owned(),
            format!(
                "projects.'{}'.trust_level='trusted'",
                root.join("work").display()
            ),
        ] {
            fs::write(&config, unsafe_config).unwrap();
            assert!(check(true).is_err());
        }
        fs::remove_file(config).unwrap();
        fs::write(dir.join("AGENTS.override.md"), "").unwrap();
        assert!(check(true).is_err());
    }

    #[test]
    fn missing_unowned_linked_or_unsafe_inputs_prevent_launch() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join("profile");
        let check = || profile(&dir, &root.join("work"), &root.join("home"), false);
        assert!(check().is_err());
        fs::create_dir(&dir).unwrap();
        assert!(check().is_ok());
        let config = dir.join("config.toml");
        fs::write(&config, "model='gpt-6'").unwrap();
        assert!(check().is_ok());
        fs::set_permissions(&config, fs::Permissions::from_mode(0o666)).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        let external = root.join("unrelated");
        fs::write(&external, "").unwrap();
        symlink(&external, &config).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        fs::hard_link(&external, &config).unwrap();
        assert!(check().is_err());
        fs::remove_file(&config).unwrap();
        let hooks = dir.join("hooks.json");
        fs::write(&hooks, "{}").unwrap();
        assert!(check().is_ok());
        fs::remove_file(&hooks).unwrap();
        symlink(&external, &hooks).unwrap();
        assert!(check().is_err());
        fs::remove_file(&hooks).unwrap();
        for name in ["AGENTS.md", "AGENTS.override.md"] {
            fs::write(dir.join(name), "").unwrap();
            assert!(check().is_err());
            fs::remove_file(dir.join(name)).unwrap();
        }
        fs::remove_dir(&dir).unwrap();
        symlink(root.join("other"), &dir).unwrap();
        assert!(check().is_err());
    }

    #[test]
    fn notification_and_connector_preferences_never_grant_execution() {
        let temp = tempfile::tempdir().unwrap();
        let root = temp.path().canonicalize().unwrap();
        let dir = root.join(".codex");
        fs::create_dir(&dir).unwrap();
        let check = || profile(&dir, &root.join("work"), &root.join("home"), false).map(|(_, s)| s);
        let scripts = dir.join("hooks");
        let config = dir.join("config.toml");
        for prefs in [
            "notify=['private-notifier']",
            "apps._default.enabled=true",
            "apps.foo.tools.bar.approval_mode='prompt'",
        ] {
            fs::write(&config, prefs).unwrap();
            assert_eq!(check(), Ok("file".into()));
        }
        fs::remove_file(&config).unwrap();
        fs::create_dir(&scripts).unwrap();
        assert!(check().is_ok());
        fs::write(
            &config,
            "notify=['private-notifier']\n[apps.foo]\nenabled=true",
        )
        .unwrap();
        assert!(check().is_ok());
        fs::set_permissions(&scripts, fs::Permissions::from_mode(0o777)).unwrap();
        assert_eq!(check(), Err(Error::CodexHooksDirectory));
        fs::remove_dir(&scripts).unwrap();
        symlink(&root, &scripts).unwrap();
        assert_eq!(check(), Err(Error::CodexHooksDirectory));
        fs::remove_file(&scripts).unwrap();
        for (prefs, error) in [
            ("apps.foo.command='private'", Error::CodexApps),
            ("notify=[{command='private'}]", Error::CodexNotify),
            ("forced_login_method='chatgpt'", Error::CodexLoginPolicy),
            (
                "forced_chatgpt_workspace_id='private'",
                Error::CodexLoginPolicy,
            ),
        ] {
            fs::write(&config, prefs).unwrap();
            assert_eq!(check(), Err(error));
            assert!(!error.to_string().contains("private"));
        }
    }
}
