//! Home-scoped provider choices. These describe new processes only.
use super::validate;
use crate::filesystem::{atomic_replace, read_bounded_regular};
use crate::locks::DirectoryLock;
use crate::process::SystemProcessProbe;
use serde::{Deserialize, Serialize};
use std::{ffi::OsString, fs, path::Path, time::Duration};

const FILE: &str = "models.json";
const LIMIT: usize = 16 * 1024;

#[derive(Clone, Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct Selection {
    pub harness: String,
    pub model: String,
    pub effort: String,
}

#[derive(Debug, Deserialize, Eq, PartialEq, Serialize)]
#[serde(deny_unknown_fields)]
pub struct ModelDefaults<T> {
    pub primary: Option<T>,
    pub worker: Option<T>,
    pub researcher: Option<T>,
}

impl Selection {
    pub fn validate(&self) -> Result<(), String> {
        validate(&self.harness, &self.model)?;
        if self.model.len() > 512
            || self.model.starts_with('-')
            || self.model.chars().any(char::is_control)
        {
            return Err(
                "use a model ID of at most 512 bytes without control characters or a leading dash"
                    .into(),
            );
        }
        let effort = self.effort.as_str();
        let common = matches!(effort, "default" | "low" | "medium" | "high" | "xhigh");
        let valid = match self.harness.as_str() {
            "codex" => common || matches!(effort, "none" | "minimal"),
            "claude" => common || effort == "max",
            "pi" => common || matches!(effort, "off" | "minimal" | "max"),
            "cursor" => {
                if effort != "default" && (self.model == "default" || self.model.contains('[')) {
                    return Err(
                        "Cursor effort requires an explicit model without bracket options".into(),
                    );
                }
                common || effort == "max"
            }
            other => return Err(format!("no launch template for harness '{other}'")),
        };
        if !valid {
            return Err(format!("unsupported {} effort {effort:?}", self.harness));
        }
        Ok(())
    }

    /// Only add missing options. Native settings and explicit switches can carry
    /// the same value in several forms, including Codex TOML overrides.
    pub fn primary_args(&self, args: &[OsString]) -> Vec<OsString> {
        let mut has_model = false;
        let mut has_effort = false;
        for (index, arg) in args.iter().enumerate() {
            let Some(arg) = arg.to_str() else { continue };
            if arg == "--" {
                break;
            }
            if matches!(
                arg,
                "resume" | "fork" | "--resume" | "--continue" | "--session" | "-r"
            ) || arg.starts_with("--resume=")
                || (arg == "-c" && self.harness != "codex")
                || (arg == "--mx-app-server" && args.len() > 1)
            {
                return Vec::new();
            }
            has_model |= arg == "--model"
                || arg.starts_with("--model=")
                || (self.harness == "codex" && (arg.starts_with("-m") || arg == "--oss"));
            has_effort |= matches!(arg.split('=').next(), Some("--thinking" | "--effort"));
            if self.harness == "codex"
                && let Some(key) = super::config_override(args, index, arg).map(|(key, _)| key)
            {
                has_model |= key == "model";
                has_effort |= key == "model_reasoning_effort";
            }
        }
        let mut extra = Vec::new();
        let mut pair = |flag: &str, value: String| {
            extra.push(OsString::from(flag));
            extra.push(OsString::from(value));
        };
        let config = |key: &str, value: &str| {
            format!("{key}={}", serde_json::to_string(value).expect("string"))
        };
        if !has_model && self.model != "default" {
            match self.harness.as_str() {
                // The managed app-server subcommand accepts -c, not --model.
                "codex" => pair("-c", config("model", &self.model)),
                "cursor" if self.effort != "default" => {
                    pair("--model", format!("{}[effort={}]", self.model, self.effort))
                }
                _ => pair("--model", self.model.clone()),
            }
        }
        if !has_effort && self.effort != "default" {
            match self.harness.as_str() {
                "codex" => pair("-c", config("model_reasoning_effort", &self.effort)),
                "claude" => pair("--effort", self.effort.clone()),
                "pi" => pair("--thinking", self.effort.clone()),
                _ => {}
            }
        }
        extra
    }
}

/// Share the bounded storage and stale-write check with the native host.
/// Each runtime validates its own selector syntax and capabilities.
pub type Defaults = ModelDefaults<Selection>;

pub trait ModelSelection: Serialize + serde::de::DeserializeOwned + PartialEq {
    fn validate(&self) -> Result<(), String>;
}

impl ModelSelection for Selection {
    fn validate(&self) -> Result<(), String> {
        Selection::validate(self)
    }
}

impl<T> Default for ModelDefaults<T> {
    fn default() -> Self {
        Self {
            primary: None,
            worker: None,
            researcher: None,
        }
    }
}

impl<T: ModelSelection> ModelDefaults<T> {
    pub fn parse(bytes: &[u8]) -> Result<Self, String> {
        if bytes.len() > LIMIT {
            return Err("models.json exceeds 16 KiB".into());
        }
        let defaults: Self = serde_json::from_slice(bytes)
            .map_err(|error| format!("invalid models.json: {error}"))?;
        for entry in [&defaults.primary, &defaults.worker, &defaults.researcher]
            .into_iter()
            .flatten()
        {
            entry.validate()?;
        }
        Ok(defaults)
    }

    pub fn load(config: &Path) -> Result<Self, String> {
        let path = config.join(FILE);
        match fs::symlink_metadata(&path) {
            Err(error) if error.kind() == std::io::ErrorKind::NotFound => Ok(Self::default()),
            Ok(meta) if meta.is_file() => {
                Self::parse(&read_bounded_regular(&path, LIMIT).map_err(|error| error.to_string())?)
            }
            _ => Err(format!(
                "{} must be a readable regular file",
                path.display()
            )),
        }
    }

    pub fn save(&self, config: &Path, expected: Option<&Self>) -> Result<(), String> {
        let bytes = serde_json::to_vec(self).map_err(|error| error.to_string())?;
        Self::parse(&bytes)?;
        fs::create_dir_all(config).map_err(|error| error.to_string())?;
        if !fs::symlink_metadata(config).is_ok_and(|meta| meta.is_dir()) {
            return Err("model configuration directory must be a real directory".into());
        }
        let _guard = DirectoryLock::acquire_wait(
            config.join(".models.lock"),
            &SystemProcessProbe::default(),
            Duration::from_secs(3),
        )
        .map_err(|error| error.to_string())?;
        if let Some(expected) = expected
            && &Self::load(config)? != expected
        {
            return Err("Model defaults changed elsewhere. Reload settings before saving.".into());
        }
        atomic_replace(config.join(FILE), &bytes, 0o600).map_err(|error| error.to_string())
    }

    pub fn assignment(&self, role: &str) -> Option<&T> {
        if role == "researcher" && self.researcher.is_some() {
            self.researcher.as_ref()
        } else {
            self.worker.as_ref()
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::unix::fs::{PermissionsExt, symlink};

    fn selection(harness: &str, model: &str, effort: &str) -> Selection {
        Selection {
            harness: harness.into(),
            model: model.into(),
            effort: effort.into(),
        }
    }

    #[test]
    fn saves_all_roles_atomically_and_rejects_stale_or_invalid_files() {
        let home = tempfile::tempdir().unwrap();
        let config = home.path().join("config");
        let empty = Defaults::load(&config).unwrap();
        let mut settings = Defaults {
            primary: Some(selection("codex", "a", "xhigh")),
            worker: Some(selection("pi", "p/m", "off")),
            researcher: None,
        };
        assert_eq!(settings.assignment("researcher"), settings.worker.as_ref());
        settings.researcher = Some(selection("claude", "sonnet", "max"));
        assert_eq!(
            settings.assignment("researcher"),
            settings.researcher.as_ref()
        );
        for role in ["reviewer", "implementer", "sub-orchestrator"] {
            assert_eq!(settings.assignment(role), settings.worker.as_ref());
        }
        settings.save(&config, Some(&empty)).unwrap();
        assert_eq!(
            fs::metadata(config.join(FILE))
                .unwrap()
                .permissions()
                .mode()
                & 0o777,
            0o600
        );
        assert!(
            empty
                .save(&config, Some(&empty))
                .unwrap_err()
                .contains("changed")
        );
        assert_eq!(Defaults::load(&config).unwrap(), settings);
        empty.save(&config, Some(&settings)).unwrap();
        assert_eq!(Defaults::load(&config).unwrap(), empty);
        fs::write(config.join(FILE), "bad").unwrap();
        assert!(Defaults::load(&config).is_err());
        assert!(Defaults::parse(&vec![b' '; LIMIT + 1]).is_err());
        assert!(Defaults::parse(br#"{"unknown":null}"#).is_err());
        let link = home.path().join("link");
        symlink(&config, &link).unwrap();
        assert!(empty.save(&link, None).is_err());
        fs::remove_file(config.join(FILE)).unwrap();
        symlink(&link, config.join(FILE)).unwrap();
        assert!(Defaults::load(&config).is_err());
        assert!(empty.save(&config, None).is_err());
    }

    #[test]
    fn validates_adapter_efforts_and_single_token_ids() {
        for choice in [
            selection("unknown", "model", "low"),
            selection("pi", "-e", "off"),
            selection("claude", "m\0", "low"),
            selection("claude", "display name", "low"),
            selection("cursor", "default", "high"),
            selection("cursor", "m[effort=low]", "high"),
            selection("codex", "m", "max"),
            selection("claude", "default", "off"),
            selection("pi", &"x".repeat(513), "default"),
        ] {
            assert!(choice.validate().is_err(), "{choice:?}");
        }
        for choice in [
            selection("pi", "provider/id", "max"),
            selection("codex", "m", "minimal"),
            selection("cursor", "model", "high"),
            selection("cursor", "m[effort=low]", "default"),
            selection("claude", "sonnet", "max"),
        ] {
            choice.validate().unwrap();
        }
    }

    #[test]
    fn primary_options_respect_overrides_managed_codex_and_resume() {
        let run = |h: &str, args: &[&str]| {
            selection(h, "custom", "high")
                .primary_args(&args.iter().map(OsString::from).collect::<Vec<_>>())
        };
        assert_eq!(
            run("codex", &["--mx-app-server"]),
            [
                "-c",
                "model=\"custom\"",
                "-c",
                "model_reasoning_effort=\"high\""
            ]
        );
        assert_eq!(
            run("codex", &["--model", "other"]),
            ["-c", "model_reasoning_effort=\"high\""]
        );
        assert_eq!(
            run("codex", &["--config=model_reasoning_effort='low'"]),
            ["-c", "model=\"custom\""]
        );
        assert!(
            run(
                "codex",
                &["-c", "'model'='other'", "-cmodel_reasoning_effort='low'"]
            )
            .is_empty()
        );
        assert!(run("codex", &["--mx-app-server", "existing"]).is_empty());
        assert!(run("codex", &["resume", "thread"]).is_empty());
        assert_eq!(
            run("claude", &[]),
            ["--model", "custom", "--effort", "high"]
        );
        assert!(run("claude", &["--resume"]).is_empty());
        assert!(run("claude", &["--model=other", "--effort", "low"]).is_empty());
        assert_eq!(
            run("pi", &["--", "--resume"]),
            ["--model", "custom", "--thinking", "high"]
        );
        assert_eq!(run("pi", &["--thinking=off"]), ["--model", "custom"]);
        assert_eq!(run("cursor", &[]), ["--model", "custom[effort=high]"]);
        assert!(run("cursor", &["--model", "other"]).is_empty());
        assert!(
            selection("pi", "default", "default")
                .primary_args(&[])
                .is_empty()
        );
    }
}
