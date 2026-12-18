//! A login session, a ChatGPT user and a selected workspace have different
//! lifetimes. Names, plan labels and email addresses are never authority.
use super::*;

#[derive(Default)]
pub(super) struct Identity {
    existing: Option<String>,
    user: Option<String>,
    workspace: Option<String>,
    email: Option<String>,
    label: Option<String>,
    plan: String,
    organization: bool,
}

fn id(value: &Value) -> Result<Option<String>> {
    if value.is_null() {
        return Ok(None);
    }
    key(value).map(Some).map_err(|_| Error::Auth)
}

fn correlate(slot: &mut Option<String>, candidate: &Value) -> Result<()> {
    if let Some(value) = id(candidate)? {
        if slot.as_ref().is_some_and(|existing| existing != &value) {
            return Err(Error::Auth);
        }
        *slot = Some(value);
    }
    Ok(())
}

fn masked(value: &str, count: usize) -> Option<String> {
    let prefix: String = value
        .chars()
        .take_while(|c| c.is_alphanumeric())
        .take(count)
        .collect();
    (!prefix.is_empty()).then(|| format!("{prefix}…"))
}

fn email(value: &Value) -> Option<String> {
    let (local, domain) = value.as_str()?.split_once('@')?;
    Some(format!("{}@{}", masked(local, 2)?, masked(domain, 2)?))
}

impl Identity {
    pub(super) fn read(v: &Value, existing: Option<String>) -> Result<Self> {
        let account = &v["account"];
        if account["type"] != "chatgpt" || v["requiresOpenaiAuth"] != true {
            return Err(Error::Billing);
        }
        // Only display known plan labels. Never show provider-supplied
        // arbitrary text in place of a plan or infer eligibility from it.
        const PLANS: &[&str] = &[
            "free",
            "go",
            "plus",
            "pro",
            "prolite",
            "promax",
            "team",
            "self_serve_business_prolite",
            "self_serve_business_usage_based",
            "business",
            "ent26",
            "enterprise_cbp_automation",
            "enterprise_cbp_usage_based",
            "enterprise",
            "edu",
            "edu_plus",
            "edu_pro",
            "sci",
            "sci_plus",
            "hc_consumption",
            "law",
            "finserv",
        ];
        let plan = account["planType"]
            .as_str()
            .filter(|plan| PLANS.contains(plan))
            .unwrap_or("unknown")
            .to_owned();
        Ok(Self {
            existing,
            user: id(&v["userId"])?,
            workspace: id(&v["workspaceRouting"]["chatgptAccountId"])?,
            email: email(&account["email"]),
            label: account["workspaceName"].as_str().and_then(|w| masked(w, 4)),
            plan,
            organization: false,
        })
    }

    pub(super) fn needs_session(&self) -> bool {
        self.existing.is_some() || self.user.is_none() || self.workspace.is_none()
    }

    pub(super) fn session(&mut self, v: &Value, allow_organization: bool) -> Result<()> {
        let active = id(&v["activeSessionId"])?.ok_or(Error::Auth)?;
        let sessions = v["sessions"].as_array().ok_or(Error::Auth)?;
        let mut selected = sessions.iter().filter(|s| s["isActive"] == true);
        let session = selected.next().ok_or(Error::Auth)?;
        if selected.next().is_some() || session["sessionId"] != active {
            return Err(Error::Auth);
        }
        if self.existing.is_some()
            && (session["userId"].is_null() || session["selectedWorkspaceAccountId"].is_null())
        {
            return Err(Error::Auth);
        }
        correlate(&mut self.user, &session["userId"])?;
        correlate(&mut self.workspace, &session["selectedWorkspaceAccountId"])?;
        if self.email.is_none() {
            self.email = email(&session["email"])
        }
        let workspace = self.workspace.as_deref().ok_or(Error::Auth)?;
        let mut matching = session["workspaces"]
            .as_array()
            .into_iter()
            .flatten()
            .filter(|w| w["accountId"] == workspace);
        let meta = matching.next();
        if self.existing.is_some() {
            if matching.next().is_some() {
                return Err(Error::Auth);
            }
            match meta.and_then(|m| m["kind"].as_str()) {
                Some("personal") => {}
                Some("workspace") if allow_organization => self.organization = true,
                Some("workspace") => return Err(Error::CodexWorkspace),
                _ => return Err(Error::Auth),
            }
        }
        if let Some(meta) = meta {
            if meta["kind"] == "personal" {
                self.label = Some("Personal".into());
            } else if self.label.is_none() {
                self.label = meta["name"].as_str().and_then(|w| masked(w, 4))
            }
        }
        Ok(())
    }

    pub(super) fn binding(&self) -> Result<String> {
        let user = self.user.as_deref().ok_or(Error::Auth)?;
        let workspace = self.workspace.as_deref().ok_or(Error::Auth)?;
        if let Some(profile) = &self.existing {
            let digest = Sha256::digest(
                json!([
                    "codex",
                    "openai",
                    "chatgpt",
                    if self.organization {
                        "cli-organization"
                    } else {
                        "cli"
                    },
                    profile,
                    user,
                    workspace
                ])
                .to_string(),
            );
            return Ok(format!("cli:{digest:x}"));
        }
        let digest =
            Sha256::digest(json!(["codex", "openai", "chatgpt", user, workspace]).to_string());
        Ok(format!("{digest:x}"))
    }

    pub(super) fn display(&self) -> String {
        let email = self.email.as_deref().unwrap_or("ChatGPT");
        let workspace = self.label.as_deref().unwrap_or("Workspace");
        format!("{email} · {workspace} · {}", self.plan.replace('_', " "))
    }

    pub(super) fn usage(&self, v: &Value) -> Result<(Event, Option<bool>)> {
        if let Some(account) = id(&v["accountId"])?
            && self.workspace.as_ref() != Some(&account)
        {
            return Err(Error::Auth);
        }
        // Only the backend can grant ordinary included usage. An unknown
        // allowance is distinct from quota exhaustion. A plan name or a
        // rolling percentage cannot establish billing permission.
        let allowed = match setup::quota(v) {
            Ok(()) => v["ordinaryUsageAllowed"].as_bool(),
            Err(Error::Quota) => Some(false),
            _ => None,
        };
        let limits = &v["rateLimits"];
        let primary = &limits["primary"];
        let secondary = &limits["secondary"];
        let percent = |window: &Value| {
            window["usedPercent"]
                .as_f64()
                .filter(|p| (0.0..=100.0).contains(p))
                .map(|p| p.ceil() as u64)
        };
        let observed_at_ms = std::time::SystemTime::now()
            .duration_since(std::time::UNIX_EPOCH)
            .map_err(|_| Error::Protocol)?
            .as_millis() as u64;
        let usage = Event::AccountUsage {
            account: self.binding()?,
            observed_at_ms,
            allowed,
            primary: percent(primary),
            secondary: percent(secondary),
            primary_reset_at: primary["resetsAt"].as_u64(),
            secondary_reset_at: secondary["resetsAt"].as_u64(),
            primary_minutes: primary["windowDurationMins"].as_u64(),
            secondary_minutes: secondary["windowDurationMins"].as_u64(),
        };
        Ok((usage, allowed))
    }
}
