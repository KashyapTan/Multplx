//! A memory-only projection. Do not retain provider output, arguments, secrets,
//! account keys or conversation details as part of a diagnostic.
use super::{Fault, Host, now};
use crate::providers::{Error, driver::environment};
use serde::Serialize;
use serde_json::{Value, json};

#[derive(Serialize)]
pub(super) struct Failure {
    operation: &'static str,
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

    fn new(error: &Error, operation: &'static str) -> Self {
        use Error::*;
        // Project only static labels. A future error with a payload cannot
        // accidentally pass provider text to diagnostics or a bug report.
        let (category, capability, retryable, recommendation) = match error {
            Auth => (
                "signed_out",
                "Sign-in",
                false,
                "Sign in to the original account and verify again.",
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
        Self {
            operation,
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
        let usage = state
            .verified_account(provider)
            .filter(|account| {
                installation
                    .as_ref()
                    .is_some_and(|cli| cli.sha256 == account.digest)
            })
            .and_then(|account| account.usage.as_ref());
        Ok(json!({
            "provider": provider,
            "checked_at_ms": now(),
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
    fn diagnostics_distinguish_failures_without_error_payloads() {
        let mut categories = std::collections::BTreeSet::new();
        for error in [
            Error::Auth,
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
