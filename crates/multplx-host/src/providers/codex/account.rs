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
    method: String,
    provider: String,
    organization: bool,
    unclassified: bool,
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

fn label(value: &Value) -> Option<String> {
    value
        .as_str()
        .filter(|s| {
            !s.is_empty()
                && !crate::settings::sensitive(s)
                && s.len() <= 48
                && s.bytes()
                    .all(|b| b.is_ascii_alphanumeric() || matches!(b, b'_' | b'-'))
        })
        .map(str::to_owned)
}

fn amount(value: &Value) -> Option<String> {
    let s = if value.is_number() {
        value.to_string()
    } else {
        value.as_str()?.to_owned()
    };
    (s.len() <= 32
        && s.bytes().all(|b| b.is_ascii_digit() || b == b'.')
        && s.parse::<f64>().is_ok_and(f64::is_finite))
    .then_some(s)
}

impl Identity {
    pub(super) fn read(v: &Value, existing: Option<String>, provider: &str) -> Result<Self> {
        let account = &v["account"];
        let method = key(&account["type"]).map_err(|_| Error::Auth)?;
        if existing.is_none() && (method != "chatgpt" || v["requiresOpenaiAuth"] != true) {
            return Err(Error::Billing);
        }
        let mut user = id(&v["userId"])?;
        let mut workspace = id(&v["workspaceRouting"]["chatgptAccountId"])?;
        if method != "chatgpt" {
            // Never read a token or substitute a profile path for identity.
            correlate(&mut user, &account["userId"])?;
            correlate(&mut workspace, &account["accountId"])?;
            if workspace.is_none() || user.is_none() {
                return Err(Error::AccountMetadata);
            }
        }
        let plan = label(&account["planType"]).unwrap_or_else(|| "unknown".into());
        Ok(Self {
            existing,
            user,
            workspace,
            method,
            provider: provider.to_owned(),
            email: email(&account["email"]),
            label: account["workspaceName"].as_str().and_then(|w| masked(w, 4)),
            plan,
            organization: false,
            unclassified: false,
        })
    }

    pub(super) fn legacy(&self) -> Option<String> {
        if self.method != "chatgpt" || self.provider != "openai" || self.existing.is_none() {
            return None;
        }
        let digest = Sha256::digest(
            json!([
                "codex",
                "openai",
                "chatgpt",
                self.user.as_ref()?,
                self.workspace.as_ref()?
            ])
            .to_string(),
        );
        Some(format!("{digest:x}"))
    }

    pub(super) fn needs_session(&self) -> bool {
        self.method == "chatgpt"
            && (self.existing.is_some() || self.user.is_none() || self.workspace.is_none())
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
                None if allow_organization
                    && (meta.is_some() || session["workspaces"].is_null()) =>
                {
                    self.unclassified = true
                }
                _ => return Err(Error::Auth),
            }
        }
        if let Some(meta) = meta {
            if meta["canAccessWithSession"] == false || meta["isDeactivated"] == true {
                return Err(Error::OrganizationPolicy);
            }
            if meta["kind"] == "personal" {
                self.label = Some("Personal".into());
            } else if self.label.is_none() {
                self.label = meta["name"].as_str().and_then(|w| masked(w, 4))
            }
        }
        Ok(())
    }

    pub(super) fn missing_catalog(&mut self) -> Result<()> {
        if self.user.is_none() || self.workspace.is_none() {
            return Err(Error::AccountMetadata);
        }
        self.unclassified = true;
        Ok(())
    }

    // Old pins incorporated a workspace-kind tag. Missing optional kind
    // metadata must not rotate a pin. Every candidate is recomputed with
    // the same verified provider, profile, user and workspace identifiers.
    pub(super) fn preserve_scope(&mut self, expected: &str) -> Result<()> {
        if self.binding()? == expected {
            return Ok(());
        }
        if self.unclassified {
            self.unclassified = false;
            if self.binding()? == expected {
                return Ok(());
            }
            self.organization = true;
        } else {
            self.unclassified = true;
        }
        if self.binding()? == expected {
            Ok(())
        } else {
            Err(Error::AccountChanged)
        }
    }

    pub(super) fn binding(&self) -> Result<String> {
        let user = self.user.as_deref().ok_or(Error::Auth)?;
        let workspace = self.workspace.as_deref().ok_or(Error::Auth)?;
        if let Some(profile) = &self.existing {
            let digest = Sha256::digest(
                json!([
                    "codex",
                    self.provider,
                    self.method,
                    if self.unclassified {
                        "cli-unclassified"
                    } else if self.organization {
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
        let email = self
            .email
            .as_deref()
            .unwrap_or(if self.method == "chatgpt" {
                "ChatGPT"
            } else {
                "Codex"
            });
        let workspace = self.label.as_deref().unwrap_or("Workspace");
        format!("{email} · {workspace} · {}", self.plan.replace('_', " "))
    }

    pub(super) fn supports_usage(&self) -> bool {
        self.provider == "openai"
            && matches!(
                self.method.as_str(),
                "chatgpt" | "chatgptAuthTokens" | "agentIdentity" | "personalAccessToken"
            )
    }

    pub(super) fn check_usage_scope(&self, v: &Value) -> Result<()> {
        for (key, selected) in [("accountId", &self.workspace), ("userId", &self.user)] {
            if let Some(id) = id(&v[key])?
                && selected.as_ref() != Some(&id)
            {
                return Err(Error::Auth);
            }
        }
        Ok(())
    }

    pub(super) fn usage(&self, v: &Value) -> Result<(Event, Option<bool>)> {
        self.check_usage_scope(v)?;
        // Only the backend can grant ordinary included usage. An unknown
        // allowance is distinct from quota exhaustion. A plan name or a
        // rolling percentage cannot establish billing permission.
        let allowed = match setup::quota(v) {
            Ok(()) => v["ordinaryUsageAllowed"].as_bool(),
            Err(Error::Quota) => Some(false),
            _ => None,
        };
        let limits = &v["rateLimits"];
        // Only the named Codex bucket is comparable to the legacy default.
        // Never combine usage from separate metered models.
        let codex = &v["rateLimitsByLimitId"]["codex"];
        let windows = if limits["primary"].is_null()
            && limits["secondary"].is_null()
            && (codex["limitId"].is_null() || codex["limitId"] == "codex")
        {
            codex
        } else {
            limits
        };
        let primary = &windows["primary"];
        let secondary = &windows["secondary"];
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
        let individual = &limits["individualLimit"];
        let credits = &limits["credits"];
        let unit = label(&individual["unit"]);
        // The spend cap and the available credits are separate. Codex
        // reports a placeholder percentage of 100 for an unlimited cap.
        let uncapped = individual["limit"] == "unlimited" || individual["unlimited"] == true;
        let details = crate::protocol::UsageDetails {
            organization: self.organization.then(|| self.label.clone()).flatten(),
            subscription: (self.plan != "unknown").then(|| self.plan.clone()),
            billing_model: unit.clone().or_else(|| label(&limits["billingModel"])),
            currency: unit
                .filter(|s| s.len() == 3 && s.bytes().all(|b| b.is_ascii_alphabetic()))
                .map(|s| s.to_ascii_uppercase()),
            spending_limit: if uncapped {
                Some("Unlimited".into())
            } else {
                amount(&individual["limit"])
            },
            consumed: amount(&individual["used"]),
            remaining: if uncapped {
                None
            } else {
                amount(&individual["remaining"])
            },
            scope: individual.is_object().then(|| "individual".to_owned()),
            remaining_percent: individual["remainingPercent"]
                .as_u64()
                .filter(|p| *p <= 100 && !uncapped),
            spend_limit_reached: limits["spendControlReached"].as_bool(),
            rate_limit_reached: if !limits["rateLimitReachedType"].is_null() {
                Some(true)
            } else {
                limits["rateLimitReached"].as_bool()
            },
            credit_balance: amount(&credits["balance"]),
            has_credits: credits["hasCredits"].as_bool(),
            unlimited: credits["unlimited"].as_bool(),
            ..Default::default()
        };
        let usage = Event::AccountUsage {
            details: Box::new(details),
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
