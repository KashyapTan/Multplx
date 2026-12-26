//! Effective preferences for the disposable native-profile peer.
use super::*;

impl Peer {
    pub(super) fn cli_config(&self, config: &mut Value) {
        let home = self
            .controls
            .parent()
            .unwrap()
            .join("Workspace/artifacts/providers/codex/cli-profile");
        let sibling = self.controls.join("cli-profile");
        let profile = if sibling.exists() { &sibling } else { &home };
        assert_eq!(env::var_os("CODEX_HOME").unwrap(), profile.as_os_str());
        for flag in [
            "agents.enabled=false",
            "features.multi_agent=false",
            "features.multi_agent_v2=false",
            "features.goals=false",
            "features.remote_control=false",
        ] {
            assert!(env::args().any(|arg| arg == flag), "missing {flag}");
        }
        for prefix in [
            "forced_",
            "cli_auth_credentials_store=",
            "features.apps=",
            "features.plugins=",
            "features.hooks=",
            "skills.include_instructions=",
            "projects=",
            "mcp_servers=",
        ] {
            assert!(
                !env::args().any(|arg| arg.starts_with(prefix)),
                "unexpected {prefix}"
            );
        }
        assert_eq!(PathBuf::from(env::var_os("HOME").unwrap()), home);
        assert_eq!(
            env::current_dir().unwrap(),
            home.with_file_name("cli-process")
        );
        config["forced_login_method"] = Value::Null;
        config["features"]["apps"] = json!(true);
        config["features"]["plugins"] = json!(true);
        config["skills"] = json!({"include_instructions":true});
        let file = profile.join("config.toml");
        if file.exists() {
            let prefs: Value = toml_edit::de::from_str(&fs::read_to_string(file).unwrap()).unwrap();
            for key in [
                "shell_environment_policy",
                "plugins",
                "apps",
                "agents",
                "mcp_servers",
                "skills",
                "marketplaces",
            ] {
                if let Some(value) = prefs.get(key) {
                    config[key] = value.clone();
                }
            }
            config["agents"]["enabled"] = json!(false);
            if prefs["mcp_servers"].is_object() {
                self.record("cli-servers-native", Value::Null);
            }
        }
        if self.controls.join("relaxed-shell").exists() {
            config["shell_environment_policy"]["inherit"] = json!("all");
        }
        if self.controls.join("reported-keyring").exists() {
            config["cli_auth_credentials_store"] = json!("keyring");
        }
        if self.controls.join("ambiguous-auth-store").exists() {
            config["cli_auth_credentials_store"] = json!("auto");
        }
    }
}
