//! A memory-only projection. Do not retain provider output, arguments, secrets,
//! account keys or conversation details as part of a diagnostic.
use super::{Fault, Host, now};
use crate::providers::{Error, driver::environment};
use serde::Serialize;
use serde_json::{Value, json};
use std::sync::atomic::{AtomicU64, Ordering};
use std::time::Instant;

pub(super) const PROJECT_PROFILE_OVERLAP: &str = "project_profile_overlap";

// Host-local references only. Request IDs can be supplied by a client.
static NEXT_FAILURE: AtomicU64 = AtomicU64::new(1);

#[derive(Serialize)]
pub(super) struct Failure {
    operation: &'static str,
    stage: &'static str,
    elapsed_ms: Option<u64>,
    timeout_ms: Option<u64>,
    correlation_id: u64,
    category: &'static str,
    capability: &'static str,
    retryable: bool,
    recommendation: &'static str,
    at_ms: u64,
}

impl Failure {
    pub(super) fn probe(error: &Error, usage: bool, discovery: bool) -> Self {
        Self::new(
            error,
            if discovery {
                "discovery"
            } else if usage {
                "usage"
            } else {
                "verification"
            },
        )
    }

    pub(super) fn execution(error: &Error) -> Self {
        Self::new(error, "execution")
    }

    pub(super) fn installation(error: &Error) -> Self {
        Self::new(error, "installation")
    }

    pub(super) fn recovery(error: &Error) -> Self {
        Self::new(error, "recovery")
    }

    pub(super) fn measured(mut self, stage: &'static str, started: Instant) -> Self {
        if self.timeout_ms.is_none() {
            self.stage = stage;
        }
        self.elapsed_ms = started.elapsed().as_millis().try_into().ok();
        self
    }

    fn new(error: &Error, operation: &'static str) -> Self {
        use Error::*;
        // Project only static labels. A future error with a payload cannot
        // accidentally pass provider text to diagnostics or a bug report.
        let (category, capability, retryable, recommendation) = match error {
            AccountChanged => (
                "account_changed",
                "Account binding",
                false,
                "Restore the original CLI account and workspace, then verify the connection.",
            ),
            Auth => (
                "signed_out",
                "Sign-in",
                false,
                "Sign in to the original account and verify again.",
            ),
            CursorAlias => (
                "cursor_alias",
                "Command resolution",
                false,
                "Check that the selected command still points to Cursor Agent, then recheck the installation.",
            ),
            CursorPackage => (
                "cursor_package",
                "Package integrity",
                false,
                "Repair the changed Cursor Agent package before verifying the installation.",
            ),
            CursorRuntime => (
                "cursor_runtime",
                "Runtime markers",
                false,
                "Close Cursor Agent and recheck the installation. Repair it if verification still fails.",
            ),
            CursorEntitlement => (
                "cursor_entitlement",
                "Model access",
                false,
                "Choose an available model or ask your administrator about account access.",
            ),
            CursorWorkspace => (
                "workspace_trust",
                "Workspace trust",
                false,
                "Review the selected directory in Cursor Agent and approve it only if you trust its contents.",
            ),
            CursorCredential => (
                "credential_mode",
                "Cursor Agent credentials",
                false,
                "Cursor Agent startup can clear a saved API key. Multplx stopped because a key was present or could not be ruled out. Check CLI OAuth sign-in and Keychain access.",
            ),
            InvalidAuth => (
                "invalid_auth",
                "Credentials",
                false,
                "Check your CLI sign-in method and renew the original login.",
            ),
            Environment => (
                "environment",
                "Environment",
                false,
                "Check your macOS user account, CLI profile directory and the environment available to the app.",
            ),
            CodexSandboxLaunch => (
                "environment",
                "Codex sandbox",
                false,
                "Check access to project instructions and whether macOS or your organization blocks the Codex sandbox helper.",
            ),
            Certificate => (
                "certificate",
                "TLS",
                false,
                "Check the trusted certificate chain used by the CLI with your administrator.",
            ),
            Proxy => (
                "proxy",
                "Proxy",
                false,
                "Check the system proxy and your organization’s network settings.",
            ),
            Deadline(_) => (
                "timeout",
                "CLI deadline",
                operation != "execution" && operation != "recovery",
                "Check CLI activity and pending work before retrying the timed-out operation.",
            ),
            Timeout => (
                "timeout",
                "Network",
                true,
                "Check your network connection and try again.",
            ),
            Outage => (
                "outage",
                "Service",
                true,
                "Check provider service status and retry later.",
            ),
            // Losing the transport during a turn does not prove that the
            // provider never received it. Do not invite a blind retry.
            Transport if operation == "execution" => (
                "transport",
                "Connection",
                false,
                "Check the CLI connection and reconcile pending work in the conversation before retrying.",
            ),
            Transport => (
                "transport",
                "Connection",
                true,
                "Check the CLI process and network connection, then retry.",
            ),
            AccountMetadata => (
                "metadata",
                "Account details",
                true,
                "Check the network, proxy and trusted certificates, then retry account verification.",
            ),
            OrganizationPolicy | CodexManagedProfile | CodexLoginPolicy | CodexLocalPolicy
            | ClaudePolicy | CodexWorkspace => (
                "organization_policy",
                "Organization policy",
                false,
                "Confirm the active workspace and required settings with your administrator.",
            ),
            ProjectProfileOverlap => (
                PROJECT_PROFILE_OVERLAP,
                "Project folder",
                false,
                "Start a new session with a project folder separate from the provider’s CLI profile.",
            ),
            Policy => (
                "permission",
                "Permissions",
                false,
                "Check the active policy and choose a more restrictive permission mode.",
            ),
            ManagedHooks | CodexHooks | CodexHookConsent | CodexPermissionHook
            | CodexHooksDirectory => (
                "hooks",
                "Hooks",
                false,
                "Review hook permissions and mandatory policies with your administrator.",
            ),
            CodexMcpIsolation | CodexSkillIsolation | ClaudeInventory | CodexApps => (
                "tools",
                "Integrations",
                false,
                "Review the provider’s integration policy and refresh tool discovery.",
            ),
            // Driver controls can become stale even on a current installation.
            Stale if operation == "execution" => (
                "recovery",
                "Execution",
                false,
                "Refresh the conversation and verify the current turn and pending actions before continuing.",
            ),
            InvalidConfig | Protocol if operation == "installation" => (
                "installation",
                "Package verification",
                false,
                "Check the selected executable and its reported product and version, then verify the package again.",
            ),
            Unsupported | Stale => (
                "installation",
                "CLI",
                false,
                "Check the selected installation and choose a compatible version.",
            ),
            Model => (
                "model",
                "Models",
                false,
                "Refresh the model catalog and verify access to the selected model.",
            ),
            Quota => (
                "quota",
                "Usage limit",
                true,
                "Refresh usage and check the next reset with the provider.",
            ),
            Billing | ClaudePlan => (
                "billing",
                "Spending",
                false,
                "Check the provider’s spending restrictions and account permissions.",
            ),
            Compaction => (
                "compaction",
                "Context",
                false,
                "Check the retained session and current provider access before compacting again.",
            ),
            ResumeOversize => (
                "recovery",
                "Session history",
                false,
                "The saved session exceeded the size limit for verification. Choose New provider session to continue.",
            ),
            Resume | Uncertain => (
                "recovery",
                "Session",
                false,
                "Check session recovery and reconcile pending work before retrying.",
            ),
            Busy => (
                "busy",
                "Provider",
                true,
                "Wait for the active operation to finish, then retry.",
            ),
            Oversize => (
                "oversize",
                "CLI response size",
                false,
                "The CLI response exceeded the supported limit. Review the provider catalog and report repeated failures.",
            ),
            Protocol => (
                "protocol",
                "CLI response",
                true,
                "Check the CLI version and retry. Report repeated failures.",
            ),
            InvalidConfig | CodexPreference(_) | CodexNotify | CursorAmbient(_) => (
                "configuration",
                "Configuration",
                false,
                "Review the CLI configuration and permissions, then validate the profile.",
            ),
        };
        let (stage, timeout_ms) = match error {
            Deadline(kind) => (kind.stage(), Some(kind.seconds() * 1000)),
            _ => (operation, None),
        };
        Self {
            operation,
            stage,
            timeout_ms,
            elapsed_ms: None,
            correlation_id: NEXT_FAILURE.fetch_add(1, Ordering::Relaxed),
            category,
            capability,
            retryable,
            recommendation,
            at_ms: now(),
        }
    }
}

impl Host {
    pub(super) fn provider_diagnostics(&mut self, provider: &str) -> Result<Value, Fault> {
        if !matches!(provider, "codex" | "claude" | "cursor") {
            return Err(Fault(
                "invalid_request",
                "Select a supported provider.".into(),
            ));
        }
        self.recheck()?;
        self.current_diagnostics(provider)
    }

    // Tool inspections read the already verified host state, without
    // mutating the store during a staged agent transaction.
    pub(super) fn current_diagnostics(&self, provider: &str) -> Result<Value, Fault> {
        let installation = self.registry.installation(provider);
        let (custom_certificate, proxy) = environment::network_status();
        let recovery = self.validate_session_recovery(provider);
        let state = self.store.state();
        let checked_at_ms = now();
        let usage = state
            .verified_account(provider)
            .filter(|account| account.source() == super::AuthSource::Cli)
            .filter(|account| {
                installation
                    .as_ref()
                    .is_some_and(|cli| cli.sha256 == account.digest)
            })
            .and_then(|account| account.usage.as_ref())
            .filter(|reading| (1..=checked_at_ms).contains(&reading.observed_at_ms));
        Ok(json!({
            "provider": provider,
            "checked_at_ms": checked_at_ms,
            "executable": installation.as_ref().and_then(|i| i.path.to_str()),
            "origin": installation.as_ref().map(|i| &i.origin),
            "custom_certificate": custom_certificate,
            "upgrade_blocked": state.upgrades.blocked(provider).is_some(),
            "last_usage_at_ms": usage.map(|u| u.observed_at_ms),
            "proxy": proxy,
            "last_failure": self.last_failure.get(provider),
            "recovery_ready": recovery.is_ok(),
            "recovery": recovery.unwrap_or_else(|fault| fault.1),
        }))
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::protocol::{Reply, Request, Target, VERSION};

    fn open_host() -> (tempfile::TempDir, Host, Target) {
        let temp = tempfile::TempDir::new().unwrap();
        let mut host = Host::open(&temp.path().join("workspace")).unwrap();
        let hello = json!({"v":VERSION, "op":"hello", "id":"hello"});
        let request = Request::decode(hello.to_string().as_bytes()).unwrap();
        let Ok(Reply::Snapshot { snapshot, .. }) = host.handle(&request) else {
            panic!("hello failed")
        };
        let target = snapshot
            .agents
            .into_iter()
            .find(|a| a.target.task_id == "main")
            .unwrap()
            .target;
        (temp, host, target)
    }

    fn inspect(host: &mut Host, target: &Target, id: &str, action: Value) -> Result<Value, Fault> {
        let frame =
            json!({"v":VERSION, "id":id, "op":"settings", "target":target, "action":action});
        let request = Request::decode(frame.to_string().as_bytes()).unwrap();
        let Reply::Settings {
            value,
            id: returned,
        } = host.handle(&request)?
        else {
            panic!("expected settings reply")
        };
        assert_eq!(returned, id);
        Ok(value)
    }

    #[test]
    fn diagnostics_actions_match_the_failed_operation_and_never_echo_input() {
        let (_temp, mut host, target) = open_host();
        let before = host.store.cursor();
        let cases = [
            (
                "cursor",
                Error::CursorWorkspace,
                "workspace_trust",
                "Workspace trust",
                false,
                "trust its contents",
            ),
            (
                "codex",
                Error::Policy,
                "permission",
                "Permissions",
                false,
                "permission mode",
            ),
            (
                "codex",
                Error::CodexPermissionHook,
                "hooks",
                "Hooks",
                false,
                "administrator",
            ),
            (
                "claude",
                Error::ClaudeInventory,
                "tools",
                "Integrations",
                false,
                "refresh tool discovery",
            ),
            (
                "codex",
                Error::Unsupported,
                "installation",
                "CLI",
                false,
                "compatible version",
            ),
            ("cursor", Error::Busy, "busy", "Provider", true, "finish"),
            (
                "cursor",
                Error::CursorAmbient("private-fixture-command"),
                "configuration",
                "Configuration",
                false,
                "validate the profile",
            ),
            (
                "codex",
                Error::Stale,
                "recovery",
                "Execution",
                false,
                "current turn",
            ),
            (
                "claude",
                Error::Transport,
                "transport",
                "Connection",
                false,
                "reconcile pending work",
            ),
        ];
        for (index, (provider, error, category, capability, retryable, advice)) in
            cases.into_iter().enumerate()
        {
            host.last_failure
                .insert(provider.into(), Failure::execution(&error));
            host.diagnostics
                .insert(provider.into(), "private-fixture-provider-output".into());
            let action = json!({"kind":"provider_diagnostics","provider":provider});
            let report = inspect(&mut host, &target, &format!("check-{index}"), action)
                .map_err(|e| e.1)
                .unwrap();
            assert_eq!(report["provider"], provider);
            let failure = &report["last_failure"];
            assert_eq!(failure["operation"], "execution");
            assert_eq!(failure["category"], category);
            assert_eq!(failure["capability"], capability);
            assert_eq!(failure["retryable"], retryable);
            assert!(failure["recommendation"].as_str().unwrap().contains(advice));
            assert!(
                failure["at_ms"].as_u64().unwrap() <= report["checked_at_ms"].as_u64().unwrap()
            );
            assert!(!report.to_string().contains("private-fixture"));
        }
        assert_eq!(host.store.cursor(), before);
        assert!(host.runs.is_empty());
        let verification = Failure::probe(&Error::Stale, false, false);
        assert_eq!(verification.category, "installation");
        let discovery = Failure::probe(&Error::Transport, true, true);
        assert!(discovery.retryable);
        assert!(discovery.recommendation.contains("network"));
    }

    #[test]
    fn account_fences_distinguish_policy_identity_and_rejected_credentials() {
        use crate::providers::{Event, Observation};
        let mut account = crate::host::setup::Account {
            identity: "cli:one".into(),
            cli_profile: Some("local".into()),
            ..Default::default()
        };
        for event in [
            Observation::Failure(Error::AccountChanged),
            Observation::Event(Event::Blocked(Error::AccountChanged)),
        ] {
            assert!(account.fence_identity("codex", &event));
            assert_eq!(account.verification_reason, Some("account_changed"));
            assert!(account.verification_required);
            assert!(account.login_advice().is_none());
            assert_eq!(account.identity, "cli:one");
        }
        assert_eq!(
            Failure::execution(&Error::AccountChanged).category,
            "account_changed"
        );
        assert_eq!(Failure::execution(&Error::Auth).category, "signed_out");
        account.hold_login(&Observation::Event(Event::Account("cli:two".into())));
        assert_eq!(account.verification_reason, Some("account_changed"));
        account.hold_login(&Observation::Failure(Error::CodexManagedProfile));
        assert_eq!(account.verification_reason, Some("provider_policy"));
        assert_eq!(account.login_advice(), None);
        account.hold_login(&Observation::Failure(Error::InvalidAuth));
        assert_eq!(account.verification_reason, None);
        assert!(account.login_advice().is_some());
        assert!(
            !serde_json::to_string(&account)
                .unwrap()
                .contains("verification_reason")
        );
    }

    #[test]
    fn diagnostics_keep_verified_observation_times_but_withhold_private_context() {
        let (temp, mut host, target) = open_host();
        let candidate = temp.path().join("private-fixture-cli");
        std::fs::write(&candidate, b"inert test data").unwrap();
        host.registry.adopt("codex", &candidate).unwrap();
        let digest = host.registry.digest("codex").unwrap();
        let observed = now() - 120_000;
        let sample = serde_json::from_value(json!({
            "observed_at_ms":observed, "allowed":true,
            "details":{"organization":"private-fixture-workspace","remaining":"123.456"}
        }))
        .unwrap();
        let mut state = host.store.state().clone();
        state.providers.insert(
            "codex".into(),
            crate::host::setup::Account {
                identity: "cli:private-fixture-binding".into(),
                cli_profile: Some("private-fixture-profile".into()),
                display: Some("private-fixture-label".into()),
                usage: Some(sample),
                digest: digest.clone(),
                ..Default::default()
            },
        );
        host.store.commit(state).unwrap();
        host.last_failure.insert(
            "codex".into(),
            Failure::probe(
                &Error::CodexPreference("private-fixture-preference"),
                false,
                false,
            ),
        );
        let local = json!({"kind":"provider_diagnostics","provider":"codex"});
        let projected = inspect(&mut host, &target, "local", local.clone())
            .map_err(|e| e.1)
            .unwrap();
        assert!(projected["executable"].is_string());
        assert_eq!(projected["last_usage_at_ms"], observed);
        assert_eq!(projected["last_failure"]["operation"], "verification");
        let action = json!({"kind":"application", "request":{
            "action":"external", "request":{"action":"inspect", "operation":"diagnostics",
            "arguments":{"provider":"codex"}}}});
        // The CLI is not authorized in a new workspace. A diagnostic read
        // must respect that boundary even if it omits all private fields.
        assert!(matches!(inspect(&mut host, &target, "external", action),
            Err(Fault(_, message)) if message.contains("authorization")));
        let request = crate::application::Request::Inspect {
            operation: "diagnostics".into(),
            arguments: [("provider".into(), json!("codex"))].into(),
        };
        let mut next = host.store.state().clone();
        let remote = host
            .agent_application(&mut next, &target, "agent", &request)
            .unwrap();
        let rows = remote["providers"].as_array().unwrap();
        assert_eq!(rows.len(), 1);
        assert_eq!(rows[0]["last_failure"], projected["last_failure"]);
        assert_eq!(rows[0]["last_usage_at_ms"], observed);
        assert!(rows[0].get("executable").is_none());
        assert!(!remote.to_string().contains("private-fixture"));
        assert!(!remote.to_string().contains("123.456"));
        assert!(!remote.to_string().contains(temp.path().to_str().unwrap()));
        for (index, (verified, pin, timestamp)) in [
            (false, digest.as_str(), observed),
            (true, "old-release", observed),
            (true, digest.as_str(), 0),
            (true, digest.as_str(), u64::MAX),
        ]
        .into_iter()
        .enumerate()
        {
            let mut state = host.store.state().clone();
            let account = state.providers.get_mut("codex").unwrap();
            account.verification_required = !verified;
            account.digest = pin.to_owned();
            account.usage.as_mut().unwrap().observed_at_ms = timestamp;
            host.store.commit(state).unwrap();
            let result = inspect(&mut host, &target, &format!("stale-{index}"), local.clone())
                .map_err(|e| e.1)
                .unwrap();
            assert!(result["last_usage_at_ms"].is_null());
        }
        // A binding without a CLI profile pin, or a legacy private account
        // with the same CLI digest, must never lend its last reading.
        for identity in ["cli:private-fixture-binding", "private-fixture-legacy"] {
            let mut state = host.store.state().clone();
            let account = state.providers.get_mut("codex").unwrap();
            account.identity = identity.into();
            account.cli_profile = None;
            account.usage.as_mut().unwrap().observed_at_ms = observed;
            host.store.commit(state).unwrap();
            let result = host.current_diagnostics("codex").map_err(|e| e.1).unwrap();
            assert!(result["last_usage_at_ms"].is_null());
        }
        let mut stale = target;
        stale.revision += 1;
        assert!(matches!(
            inspect(&mut host, &stale, "wrong-target", local),
            Err(Fault("stale_target", _))
        ));
        assert!(host.runs.is_empty());
    }

    #[test]
    fn local_check_never_starts_a_provider_or_exports_profile_data() {
        let temp = tempfile::TempDir::new().unwrap();
        let mut host = Host::open(&temp.path().join("workspace")).unwrap();
        assert!(host.provider_diagnostics("unsupported").is_err());
        host.last_failure
            .insert("codex".into(), Failure::probe(&Error::Proxy, true, true));
        let result = host.provider_diagnostics("codex").map_err(|e| e.1).unwrap();
        assert_eq!(result["last_failure"]["operation"], "discovery");
        assert_eq!(result["last_failure"]["category"], "proxy");
        assert!(result["proxy"].is_boolean());
        assert!(result["custom_certificate"].is_boolean());
        assert!(result["recovery_ready"].is_boolean());
        assert!(result.get("account").is_none());
        assert!(result.get("environment").is_none());
        assert!(host.runs.is_empty());
        assert!(
            host.provider_diagnostics("claude")
                .map_err(|e| e.1)
                .unwrap()["last_failure"]
                .is_null()
        );
    }

    #[test]
    fn diagnostic_timing_preserves_real_deadlines_without_guessing_network_timeouts() {
        use crate::providers::Deadline;
        assert_eq!(
            Failure::installation(&Error::InvalidConfig).category,
            "installation"
        );
        let start = Instant::now();
        let timeout = Error::Deadline(Deadline::Discovery);
        let failure = Failure::probe(&timeout, true, true).measured("driver", start);
        assert_eq!(failure.category, "timeout");
        assert_eq!(failure.stage, "discovery");
        assert_eq!(
            failure.timeout_ms,
            Some(Deadline::Discovery.seconds() * 1000)
        );
        assert!(failure.elapsed_ms.is_some());
        let network = Failure::execution(&Error::Timeout).measured("driver", start);
        assert_eq!(network.stage, "driver");
        assert_eq!(network.timeout_ms, None);
        assert_ne!(network.correlation_id, failure.correlation_id);
        for (error, category) in [
            (Error::CursorAlias, "cursor_alias"),
            (Error::CursorPackage, "cursor_package"),
            (Error::CursorRuntime, "cursor_runtime"),
            (Error::CursorEntitlement, "cursor_entitlement"),
        ] {
            let entry = Failure::installation(&error).measured("package", start);
            assert_eq!(entry.category, category);
            assert!(!entry.retryable);
            assert_eq!(Failure::recovery(&error).operation, "recovery");
        }
    }

    #[test]
    fn diagnostics_distinguish_failures_without_error_payloads() {
        let mut categories = std::collections::BTreeSet::new();
        for error in [
            Error::Auth,
            Error::AccountChanged,
            Error::CursorCredential,
            Error::InvalidAuth,
            Error::Environment,
            Error::Certificate,
            Error::Proxy,
            Error::OrganizationPolicy,
            Error::Timeout,
            Error::Outage,
            Error::AccountMetadata,
            Error::Quota,
            Error::Billing,
            Error::Model,
            Error::Protocol,
            Error::Oversize,
            Error::CodexPreference("sensitive fixture"),
        ] {
            let item = Failure::probe(&error, true, false);
            assert!(categories.insert(item.category));
            assert_eq!(item.operation, "usage");
            assert!(!item.recommendation.is_empty());
            assert!(!json!(item).to_string().contains("sensitive fixture"));
        }
        let sandbox = Failure::execution(&Error::CodexSandboxLaunch);
        assert_eq!(sandbox.category, "environment");
        assert_eq!(sandbox.capability, "Codex sandbox");
        assert!(!sandbox.retryable);
        assert!(Failure::execution(&Error::Timeout).retryable);
        assert_eq!(Failure::execution(&Error::Uncertain).operation, "execution");
        assert!(!Failure::probe(&Error::OrganizationPolicy, false, false).retryable);
    }
}
