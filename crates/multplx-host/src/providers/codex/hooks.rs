//! The vendor owns hook trust and execution. Check the effective inventory
//! before opening any thread. No hook command, output, path or hash is copied
//! into host state, diagnostics or a trust file.
use super::*;

#[derive(Default)]
pub(super) struct Policy {
    pub enabled: bool,
    pub managed: bool,
    pub automatic_approval: bool,
    managed_only: bool,
    required: BTreeMap<String, usize>,
    active: BTreeSet<(String, String)>,
}

impl Policy {
    pub fn failure(&self) -> Error {
        if self.managed {
            Error::ManagedHooks
        } else {
            Error::CodexHooks
        }
    }

    pub fn requirements(&mut self, r: &Value) -> Result<()> {
        let feature = &r["featureRequirements"]["hooks"];
        self.managed_only = r["allowManagedHooksOnly"] == true;
        self.managed = feature == true || !r["hooks"].is_null();
        if !feature.is_null() && feature.as_bool() != Some(self.enabled) {
            return Err(Error::ManagedHooks);
        }
        if r["hooks"].is_null() {
            return Ok(());
        }
        for (event, groups) in r["hooks"].as_object().ok_or(Error::ManagedHooks)? {
            if matches!(event.as_str(), "managedDir" | "windowsManagedDir") {
                continue;
            }
            for group in groups.as_array().ok_or(Error::ManagedHooks)? {
                for handler in group["hooks"].as_array().ok_or(Error::ManagedHooks)? {
                    if handler["type"] != "command" || !self.enabled {
                        return Err(Error::ManagedHooks);
                    }
                    *self.required.entry(event.to_ascii_lowercase()).or_default() += 1;
                }
            }
        }
        Ok(())
    }

    pub fn inspect(&mut self, c: &Config, v: &Value) -> Result<()> {
        let [entry] = v["data"].as_array().ok_or(self.failure())?.as_slice() else {
            return Err(self.failure());
        };
        if entry["cwd"] != json!(c.cwd) || entry["errors"] != json!([]) {
            return Err(self.failure());
        }
        for hook in entry["hooks"].as_array().ok_or(self.failure())? {
            let source = hook["source"].as_str().ok_or(self.failure())?;
            let event = hook["eventName"].as_str().ok_or(self.failure())?;
            if hook["isManaged"] == true {
                self.managed = true;
                if hook["enabled"] != true
                    || hook["trustStatus"] != "managed"
                    || hook["handlerType"] != "command"
                    || !matches!(
                        source,
                        "system"
                            | "mdm"
                            | "cloudRequirements"
                            | "cloudManagedConfig"
                            | "legacyManagedConfigFile"
                            | "legacyManagedConfigMdm"
                    )
                {
                    return Err(Error::ManagedHooks);
                }
                if let Some(count) = self.required.get_mut(&event.to_ascii_lowercase()) {
                    *count = count.saturating_sub(1);
                }
            } else {
                // Disabled or unreviewed entries never grant authority. Codex
                // skips them unless the user reviews the precise hook hash.
                if hook["isManaged"] != false || hook["enabled"].as_bool().is_none() {
                    return Err(self.failure());
                }
                if hook["enabled"] == false
                    || matches!(hook["trustStatus"].as_str(), Some("untrusted" | "modified"))
                {
                    continue;
                }
                if self.managed_only
                    || c.existing_codex.is_none()
                    || !matches!(source, "user" | "project" | "plugin")
                    || hook["trustStatus"] != "trusted"
                    || hook["handlerType"] != "command"
                {
                    return Err(self.failure());
                }
            }
            // A private sign-out never opens a thread. Older connections
            // must be able to leave without granting new hook authority.
            if c.logout {
                continue;
            }
            // PermissionRequest can grant an escalation before Codex asks
            // the host. Even full access retains user-owned MCP decisions.
            // New events must be reviewed before they can run in a thread.
            match event {
                "permissionRequest" => {
                    self.automatic_approval = true;
                    // Sign-in and account checks send no tools or prompts.
                    // Full access without MCP has no interactive policy gates.
                    if !c.probe && (!c.full_access || !c.mcp_servers.is_empty() || c.library_mcp) {
                        return Err(Error::CodexPermissionHook);
                    }
                }
                "preModelRequest" | "postModelRequest" | "preToolUse" | "postToolUse"
                | "preCompact" | "postCompact" | "sessionStart" | "sessionEnd"
                | "userPromptSubmit" | "subagentStart" | "subagentStop" | "stop" | "interrupt" => {}
                _ => return Err(self.failure()),
            }
            if !c.codex_hooks_approved && !setup::preview(c) {
                return Err(Error::CodexHookConsent);
            }
            self.active.insert((source.into(), event.into()));
        }
        if self.required.values().any(|remaining| *remaining != 0) {
            return Err(Error::ManagedHooks);
        }
        Ok(())
    }

    pub fn observe(&self, run: &Value) -> Result<()> {
        if run["handlerType"] != "command"
            || !self
                .active
                .iter()
                .any(|(source, event)| run["source"] == *source && run["eventName"] == *event)
        {
            return Err(self.failure());
        }
        Ok(())
    }
}
