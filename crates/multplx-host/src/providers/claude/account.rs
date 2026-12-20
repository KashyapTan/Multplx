//! Authenticate via the vendor's JSON status result. An SDK AccountInfo
//! alone has neither a required tokenSource nor a stable organization ID.
use super::*;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

pub(super) struct Identity {
    pub(super) binding: String,
    pub(super) plan: String,
    email: String,
    org: String,
    name: Option<String>,
}

fn text(v: &Value) -> Result<&str, Error> {
    v.as_str()
        .filter(|v| !v.trim().is_empty() && v.len() <= 512 && !v.chars().any(char::is_control))
        .ok_or(Error::Auth)
}

fn instant(v: &Value) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(v.as_str()?, &Rfc3339).ok()
}

fn no_key(v: &Value) -> Result<(), Error> {
    if v["apiProvider"] != "firstParty"
        || (!v["apiKeySource"].is_null() && v["apiKeySource"] != "none")
    {
        return Err(Error::Billing);
    }
    Ok(())
}

impl Identity {
    pub(super) fn read(c: &Config, code: i32, v: &Value) -> Result<Option<Self>, Error> {
        let profile = c.claude_home.as_ref().unwrap_or(&c.home);
        if v["configDirectory"].as_str() != Some(profile.to_str().ok_or(Error::InvalidConfig)?) {
            return Err(Error::Auth);
        }
        let can_sign_in = c.private_login
            && !c.usage_only
            && !c.logout
            && c.probe
            && c.claude_home.is_none()
            && c.existing_native.is_none()
            && c.account.is_none();
        if can_sign_in && code == 1 && v["loggedIn"] == false && v["authMethod"] == "none" {
            return Ok(None);
        }
        if code != 0 || v["loggedIn"] != true {
            return Err(Error::Auth);
        }
        no_key(v)?;
        if v["authMethod"] != "claude.ai" {
            return Err(Error::Billing);
        }
        if v.get("storedClaudeAiLogin").is_some_and(|b| b != true) {
            return Err(Error::Auth);
        }
        // An expired stored login can be renewed by an explicit private
        // Connect. Never use a malformed date or a borrowed profile to
        // authorize a browser flow, or accept an expired identity.
        let expired = !v["loginExpiresAt"].is_null()
            && instant(&v["loginExpiresAt"]).ok_or(Error::Auth)? <= OffsetDateTime::now_utc();
        // Managed organizations can install server policy hooks before
        // initialize. Do not start a session under an unqualified plan.
        let plan = text(&v["subscriptionType"]).map_err(|_| Error::Billing)?;
        if !matches!(plan, "pro" | "max" | "ultra") {
            return Err(Error::ClaudePlan);
        }
        let email = text(&v["email"])?;
        if !email
            .split_once('@')
            .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('@'))
        {
            return Err(Error::Auth);
        }
        let org = token(&v["orgId"]).map_err(|_| Error::Auth)?;
        let name = if v["orgName"].is_null() {
            None
        } else {
            Some(text(&v["orgName"])?.to_owned())
        };
        let digest = Sha256::digest(
            json!([
                "claude",
                "firstParty",
                "claude.ai",
                c.existing_native,
                email,
                org
            ])
            .to_string(),
        );
        let binding = if c.existing_native.is_some() {
            format!("cli:{digest:x}")
        } else {
            format!("{digest:x}")
        };
        if c.account
            .as_ref()
            .is_some_and(|expected| *expected != binding)
        {
            return Err(Error::Auth);
        }
        if expired {
            return if can_sign_in && v["storedClaudeAiLogin"] == true {
                Ok(None)
            } else {
                Err(Error::Auth)
            };
        }
        Ok(Some(Self {
            binding,
            plan: plan.into(),
            email: email.into(),
            org: org.into(),
            name,
        }))
    }

    pub(super) fn confirm(&self, v: &Value) -> Result<(), Error> {
        no_key(v)?;
        let org = text(&v["organization"])?;
        if (!v["tokenSource"].is_null() && v["tokenSource"] != "claude.ai")
            || v["subscriptionType"] != self.plan
            || v["email"] != self.email
            || (org != self.org && self.name.as_deref() != Some(org))
            || (!v["orgId"].is_null() && v["orgId"] != self.org)
        {
            return Err(Error::Auth);
        }
        Ok(())
    }

    pub(super) fn display(&self) -> String {
        let mask = |s: &str| {
            s.chars()
                .take_while(|c| c.is_alphanumeric())
                .take(2)
                .collect::<String>()
        };
        if let Some((local, domain)) = self.email.split_once('@') {
            let (a, b) = (mask(local), mask(domain));
            if !a.is_empty() && !b.is_empty() {
                return format!("{a}…@{b}… · Claude · {}", self.plan);
            }
        }
        format!("Claude · {}", self.plan)
    }

    pub(super) fn usage(&self, limits: &Value) -> Option<Event> {
        let now = OffsetDateTime::now_utc();
        let window = |name: &str| {
            let w = &limits[name];
            let used = w["utilization"]
                .as_f64()
                .filter(|p| (0.0..=100.0).contains(p))
                .map(|p| p.ceil() as u64);
            let reset = instant(&w["resets_at"])
                .filter(|t| *t > now)
                .map(|t| t.unix_timestamp() as u64);
            (used, reset)
        };
        let (primary, primary_reset_at) = window("five_hour");
        let (secondary, secondary_reset_at) = window("seven_day");
        if primary.is_none() && secondary.is_none() {
            return None;
        }
        Some(Event::AccountUsage {
            account: self.binding.clone(),
            observed_at_ms: (now.unix_timestamp_nanos() / 1_000_000) as u64,
            // Utilization alone cannot establish permission to spend.
            allowed: None,
            primary,
            secondary,
            primary_reset_at,
            secondary_reset_at,
            primary_minutes: primary.map(|_| 300),
            secondary_minutes: secondary.map(|_| 10080),
        })
    }
}
