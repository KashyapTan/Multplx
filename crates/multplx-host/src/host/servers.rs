//! MCP status belongs to one authenticated execution and expires at exit.
use super::*;
use crate::providers::{ApprovedServer, Config, McpStatus};

pub(super) enum Purpose {
    Turn,
    Verification,
}

/// Saved servers cannot become implicit startup configuration, including
/// during an ID-only upgrade check which does not set the account probe flag.
pub(super) fn prepare(home: &Path, config: &mut Config, purpose: Purpose) -> Result<(), String> {
    config.mcp_servers.clear();
    if config.provider == "cursor" && config.existing_native.is_none() {
        settings::prepare_cursor_profile(home)?;
    }
    if config.provider == "codex" {
        if config.existing_codex.is_none() {
            settings::prepare_codex_profile(home)?;
        }
        // Per-turn approvals live in the Multplx workspace. Never copy
        // settings into a user's CLI profile or attach servers on probes.
        if matches!(purpose, Purpose::Turn)
            && config.role != "side_chat"
            && !config.probe
            && !config.logout
            && !config.usage_only
            && config.account.is_some()
        {
            let policy = crate::providers::policy::McpPolicy::for_config(config);
            config.mcp_servers = settings::codex_servers(home)?
                .into_iter()
                .filter(|server| policy.shared_allowed(server.entry.get("command").is_some()))
                .collect();
        }
    }
    Ok(())
}

type Observed = BTreeMap<String, (String, String, Vec<String>)>;

#[derive(Clone, Default, Serialize, Deserialize)]
pub(super) struct Servers {
    revisions: BTreeMap<String, String>,
    // A large catalog is immutable for this turn. Avoid copying every
    // tool name into each transient workspace snapshot during streaming.
    #[serde(skip)]
    observed: std::sync::Arc<Observed>,
}

impl Servers {
    pub(super) fn approved(entries: &[ApprovedServer]) -> Result<Self, String> {
        let mut servers = Self::default();
        for entry in entries {
            if entry.name.is_empty()
                || entry.revision.is_empty()
                || servers
                    .revisions
                    .insert(entry.name.clone(), entry.revision.clone())
                    .is_some()
            {
                return Err("MCP server approvals changed. Review the server list.".into());
            }
        }
        Ok(servers)
    }

    pub(super) fn revision(&self, server: &str) -> Option<String> {
        self.revisions.get(server).cloned()
    }

    // The adapter has accounted for every approved revision. Failed
    // connections contribute no tools, but do not veto an unrelated prompt.
    pub(super) fn permits_chat(&self) -> bool {
        self.observed.len() == self.revisions.len()
            && self
                .observed
                .values()
                .all(|(_, status, _)| status != "changed")
    }

    pub(super) fn observe(&mut self, observations: Vec<McpStatus>) {
        let mut observed = Observed::new();
        for item in observations {
            if self.revisions.get(&item.name) != Some(&item.revision)
                || observed.contains_key(&item.name)
                || !matches!(
                    item.status.as_str(),
                    "active" | "unavailable" | "slow" | "incomplete" | "auth_required" | "changed"
                )
            {
                self.observed = Default::default();
                return;
            }
            let tools = if item.status == "active" {
                item.tools
            } else {
                vec![]
            };
            observed.insert(item.name, (item.revision, item.status, tools));
        }
        self.observed = observed.into();
    }
}

impl Host {
    pub(super) fn live_servers(&self) -> Vec<McpStatus> {
        let state = self.store.state();
        let Some(account) = state.providers.get("codex") else {
            return Vec::new();
        };
        if self.registry.digest("codex").ok().as_ref() != Some(&account.digest) {
            return Vec::new();
        }
        let mut result = Observed::new();
        for run in self.runs.values() {
            if run.probe.is_some()
                || run.provider != "codex"
                || run.target.session_id.is_none()
                || run.seen_account.as_ref() != Some(&account.identity)
                || state.check(&run.target).is_err()
            {
                continue;
            }
            let chat = &state.chats[&run.target.conversation_id];
            let Some(execution) = &chat.execution else {
                continue;
            };
            if !execution.submitted
                || execution.terminal.is_some()
                || execution.failure.is_some()
                || chat.account.as_ref() != Some(&account.identity)
            {
                continue;
            }
            for (name, observation) in execution.servers.observed.iter() {
                result
                    .entry(name.clone())
                    .and_modify(|prior| {
                        if prior != observation {
                            prior.1 = "changed".into();
                            prior.2.clear();
                        }
                    })
                    .or_insert_with(|| observation.clone());
            }
        }
        result
            .into_iter()
            .map(|(name, (revision, status, tools))| McpStatus {
                name,
                revision,
                status,
                tools,
            })
            .collect()
    }
}

impl State {
    pub(super) fn check_mcp_change(&self, name: &str) -> Result<(), Fault> {
        if self.chats.values().any(|chat| {
            chat.execution
                .as_ref()
                .is_some_and(|execution| execution.servers.revisions.contains_key(name))
        }) {
            return Err(Fault(
                "busy",
                "Wait for turns using this server to finish before changing it.".into(),
            ));
        }
        Ok(())
    }
}

#[cfg(test)]
#[test]
fn only_current_server_revisions_can_be_live() {
    let entry = ApprovedServer {
        name: "library".into(),
        revision: "revision-2".into(),
        entry: serde_json::json!({}),
        executable_sha256: None,
    };
    let observation = |revision: &str, status: &str| McpStatus {
        name: "library".into(),
        revision: revision.into(),
        status: status.into(),
        tools: vec!["search".into()],
    };
    assert!(Servers::approved(&[]).unwrap().permits_chat());
    let mut servers = Servers::approved(&[entry]).unwrap();
    assert!(!servers.permits_chat());
    servers.observe(vec![observation("revision-1", "active")]);
    assert!(!servers.permits_chat());
    assert!(servers.observed.is_empty());
    for status in ["changed", "unrecognized"] {
        servers.observe(vec![observation("revision-2", status)]);
        assert!(!servers.permits_chat());
    }
    for status in ["unavailable", "slow", "incomplete", "auth_required"] {
        servers.observe(vec![observation("revision-2", status)]);
        assert!(servers.permits_chat());
        assert!(servers.observed["library"].2.is_empty());
    }
    servers.observe(vec![observation("revision-2", "active")]);
    assert!(servers.permits_chat());
    assert_eq!(servers.observed["library"].2, ["search"]);
    let encoded = serde_json::to_string(&servers).unwrap();
    assert!(!encoded.contains("search"));
    let recovered: Servers = serde_json::from_str(&encoded).unwrap();
    assert!(!recovered.permits_chat());
    servers.observe(vec![
        observation("revision-2", "active"),
        observation("revision-2", "active"),
    ]);
    assert!(!servers.permits_chat());
}

#[cfg(test)]
#[test]
fn account_probes_and_saved_session_verification_exclude_even_enabled_servers() {
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let action = SettingsAction::AddMcp {
        server: serde_json::json!({
            "name":"docs","transport":"http","url":"https://example.invalid/mcp",
            "targets":["codex"],"enable_codex":true
        }),
    };
    settings::execute(
        &host.home,
        &host.home.join("artifacts/providers"),
        &[],
        &action,
    )
    .unwrap();
    let mut approved = Config {
        provider: "codex".into(),
        account: Some("fixture".into()),
        ..Default::default()
    };
    prepare(&host.home, &mut approved, Purpose::Turn).unwrap();
    assert!(approved.mcp_servers.is_empty());
    approved.writable = true;
    prepare(&host.home, &mut approved, Purpose::Turn).unwrap();
    assert_eq!(approved.mcp_servers.len(), 1);
    approved.writable = false;
    approved.full_access = true;
    approved.existing_codex = Some("native-profile".into());
    approved.mcp_servers.clear();
    prepare(&host.home, &mut approved, Purpose::Turn).unwrap();
    assert_eq!(approved.mcp_servers.len(), 1);

    let mut verify = approved.clone();
    verify.role = "side_chat".into();
    prepare(&host.home, &mut verify, Purpose::Turn).unwrap();
    assert!(verify.mcp_servers.is_empty());
    let mut verify = approved.clone();
    verify.resume = Some("prior-session".into());
    prepare(&host.home, &mut verify, Purpose::Verification).unwrap();
    assert!(verify.mcp_servers.is_empty());
    for (logout, usage_only) in [(false, false), (true, false), (false, true)] {
        let mut probe = Config {
            probe: true,
            logout,
            usage_only,
            ..approved.clone()
        };
        prepare(&host.home, &mut probe, Purpose::Turn).unwrap();
        assert!(probe.mcp_servers.is_empty());
    }
    let mut unknown = Config {
        account: None,
        ..approved
    };
    prepare(&host.home, &mut unknown, Purpose::Turn).unwrap();
    assert!(unknown.mcp_servers.is_empty());
}

#[cfg(test)]
#[test]
fn cursor_verification_moves_only_owned_legacy_servers_and_keeps_them_inactive() {
    use multplx_core::mcp::{self, Provider};
    let dir = tempfile::tempdir().unwrap();
    let host = Host::open(&dir.path().join("workspace")).unwrap();
    let old = host
        .home
        .join("artifacts/providers/cursor/profile/.cursor/mcp.json");
    let receipt = host.home.join("artifacts/settings/config/mcp.json");
    let request = serde_json::json!({
        "name": "books", "transport": "http", "url": "https://example.invalid",
        "targets": ["cursor"]
    });
    let inventory = mcp::manage(
        mcp::Action::Add,
        request.to_string().as_bytes(),
        &receipt,
        &BTreeMap::from([(Provider::Cursor, old.clone())]),
    )
    .unwrap();
    let revision = inventory["servers"][0]["revision"].as_str().unwrap();
    let mut config = Config {
        provider: "cursor".into(),
        probe: true,
        ..Default::default()
    };
    let execute = |action| {
        settings::execute(
            &host.home,
            &host.home.join("artifacts/providers"),
            &[],
            &action,
        )
    };
    assert_eq!(
        execute(SettingsAction::Mcp).unwrap()["servers"][0]["revision"],
        revision
    );
    assert!(old.exists());
    let mut native = Config {
        existing_native: Some("profile".into()),
        ..config.clone()
    };
    prepare(&host.home, &mut native, Purpose::Verification).unwrap();
    assert!(old.exists());
    prepare(&host.home, &mut config, Purpose::Verification).unwrap();
    assert!(!old.exists());
    assert!(config.mcp_servers.is_empty());
    execute(SettingsAction::RemoveMcp {
        name: "books".into(),
        revision: revision.into(),
    })
    .unwrap();
    prepare(&host.home, &mut config, Purpose::Turn).unwrap();
    assert!(!old.exists());
    std::fs::write(&receipt, b"damaged detached receipt").unwrap();
    prepare(&host.home, &mut config, Purpose::Verification).unwrap();
    std::fs::write(&old, b"{}").unwrap();
    assert!(prepare(&host.home, &mut config, Purpose::Turn).is_err());
    assert_eq!(std::fs::read(&old).unwrap(), b"{}");
}
