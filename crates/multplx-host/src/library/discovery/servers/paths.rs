//! Resolve reviewed path expressions against the scanned source, never the
//! current process directory or a worker checkout.
use super::{INVALID, Result, Value, mcp, sensitive, strings};
use std::path::Path;

pub(super) struct Roots<'a> {
    pub home: Option<&'a Path>,
    pub project: Option<&'a Path>,
}

impl Roots<'_> {
    pub fn expand(&self, text: &str) -> Result<String> {
        for (prefix, base) in [
            ("~", self.home),
            ("${userHome}", self.home),
            ("${workspaceFolder}", self.project),
        ] {
            let Some(rest) = text.strip_prefix(prefix) else {
                continue;
            };
            if !rest.is_empty() && !rest.starts_with('/') {
                continue;
            }
            let dir = base
                .and_then(Path::to_str)
                .ok_or("Use an absolute path or select the project that defines this path.")?;
            return Ok(format!("{dir}{rest}"));
        }
        Ok(text.to_string())
    }

    fn command(&self, command: &str, cwd: Option<&str>) -> Result<String> {
        if let Some(dir) = cwd.filter(|_| !command.starts_with('/') && command.contains('/')) {
            return mcp::resolve(Path::new(dir).join(command).to_str().ok_or(INVALID)?);
        }
        let result = mcp::resolve(command);
        if result.is_err()
            && let Some(home) = self.home
            && !command.starts_with(['.', '-'])
            && !command.contains('/')
        {
            // GUI launches often lack the interactive shell's PATH. Search
            // known install locations only and pin the actual file as usual.
            for dir in [
                ".local/bin",
                ".cargo/bin",
                ".bun/bin",
                ".volta/bin",
                ".local/share/pnpm",
            ] {
                let path = home.join(dir).join(command);
                if path.is_file() {
                    return mcp::resolve(path.to_str().ok_or(INVALID)?);
                }
            }
        }
        result
    }

    pub fn launch(&self, entry: &Value) -> Result<(String, Vec<String>, Option<String>)> {
        let command = self.expand(entry["command"].as_str().ok_or(INVALID)?)?;
        let mut args = entry
            .get("args")
            .map(strings)
            .transpose()?
            .unwrap_or_default();
        for arg in &mut args {
            *arg = self.expand(arg)?;
        }
        if command.is_empty() || sensitive(&command) || args.iter().any(|s| sensitive(s)) {
            return Err("Move credentials out of arguments. Use named environment variables and pass literal arguments without shell expressions.".into());
        }
        let relative = (!command.starts_with('/') && command.contains('/'))
            || args
                .iter()
                .find(|arg| !arg.starts_with('-'))
                .is_some_and(|arg| {
                    let path = Path::new(arg);
                    path.is_relative()
                        && matches!(
                            path.extension().and_then(|s| s.to_str()),
                            Some(
                                "py" | "mjs"
                                    | "cjs"
                                    | "js"
                                    | "ts"
                                    | "sh"
                                    | "rb"
                                    | "php"
                                    | "pl"
                                    | "lua"
                            )
                        )
                });
        let cwd = if let Some(value) = entry.get("cwd") {
            let path = self.expand(value.as_str().ok_or(INVALID)?)?;
            let dir = match self.project {
                Some(base) if !path.starts_with('/') => base.join(path),
                _ => path.into(),
            };
            Some(mcp::working_directory(dir.to_str().ok_or(INVALID)?)?)
        } else if relative && let Some(dir) = self.project.and_then(Path::to_str) {
            Some(mcp::working_directory(dir)?)
        } else {
            None
        };
        let command = self.command(&command, cwd.as_deref())?;
        if sensitive(&command) || cwd.as_deref().is_some_and(sensitive) {
            return Err(super::SECRET.into());
        }
        Ok((command, args, cwd))
    }
}
