//! Effective preferences for the disposable shared-profile peer.
use super::*;

impl Peer {
    // Reflect the disposable CLI's filters, native agent limits and plugin
    // choices in config/read. Only apply suppressions issued on the actual
    // host command line. Never pass a server definition through to the log.
    fn cli_preferences(&self, config: &mut Value) {
        let profile = self
            .controls
            .parent()
            .unwrap()
            .join("Workspace/artifacts/providers/codex/cli-profile");
        assert_eq!(env::var_os("CODEX_HOME").unwrap(), profile.as_os_str());
        for flag in [
            "agents.enabled=false",
            "allow_login_shell=false",
            "features.multi_agent=false",
            "features.multi_agent_v2=false",
            "features.plugins=false",
            "features.apps=false",
            "notify=[]",
        ] {
            assert!(env::args().any(|arg| arg == flag), "missing {flag}");
        }
        let file = profile.join("config.toml");
        if file.exists() {
            let prefs: Value = toml_edit::de::from_str(&fs::read_to_string(file).unwrap()).unwrap();
            for key in ["shell_environment_policy", "plugins", "apps", "agents"] {
                if let Some(value) = prefs.get(key) {
                    config[key] = value.clone();
                }
            }
            config["agents"]["enabled"] = json!(false);
            if let Some(servers) = prefs["mcp_servers"].as_object() {
                for name in servers.keys() {
                    assert_eq!(config["mcp_servers"][name]["enabled"], false);
                }
            }
        }
    }

    pub(super) fn cli_config(&self, config: &mut Value) {
        assert!(
            !env::args()
                .any(|a| a.starts_with("forced_") || a.starts_with("cli_auth_credentials_store="))
        );
        if let Some(arg) = env::args().find(|a| a.starts_with("mcp_servers=")) {
            let mut command: Value = toml_edit::de::from_str(&arg).unwrap();
            let servers = command["mcp_servers"].take();
            let disabled = json!({"enabled":false});
            assert!(
                servers
                    .as_object()
                    .unwrap()
                    .values()
                    .all(|row| row == &disabled)
            );
            config["mcp_servers"] = servers;
            self.record("cli-servers-inactive", Value::Null);
        }
        self.cli_preferences(config);
        if self.controls.join("relaxed-shell").exists() {
            config["shell_environment_policy"]["inherit"] = json!("all");
        }
        let home = PathBuf::from(env::var("HOME").unwrap());
        assert!(home.ends_with("cli-process"));
        assert_eq!(env::current_dir().unwrap(), home);
        config["forced_login_method"] = Value::Null;
        config["allow_login_shell"] = json!(false);
        for key in [
            "mcp_connection_sharing",
            "remote_plugin",
            "auth_elicitation",
            "api_key_model_discovery",
            "local_thread_store_compression",
            "background_paginated_rollout_migration",
        ] {
            config["features"][key] = json!(false);
        }
        if self.controls.join("reported-keyring").exists() {
            config["cli_auth_credentials_store"] = json!("keyring");
        }
        if self.controls.join("ambiguous-auth-store").exists() {
            config["cli_auth_credentials_store"] = json!("auto");
        }
    }
}
