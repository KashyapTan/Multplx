//! Only provider-reported account metadata crosses the CLI boundary.
use super::*;
use time::{OffsetDateTime, format_description::well_known::Rfc3339};

pub(super) struct Identity {
    pub(super) binding: String,
    pub(super) legacy: Option<String>,
    pub(super) prior_cli: Option<String>,
    provider: String,
    method: String,
    key_source: Option<String>,
    pub(super) plan: Option<String>,
    user: Option<String>,
    email: Option<String>,
    org: Option<String>,
    pub(super) name: Option<String>,
}

fn text(v: &Value) -> Option<&str> {
    v.as_str()
        .filter(|v| !v.trim().is_empty() && v.len() <= 512 && !v.chars().any(char::is_control))
}

pub(super) fn label(v: &Value) -> Option<String> {
    text(v)
        .filter(|s| {
            s.len() <= 80
                && !crate::library::skills::sensitive(s)
                && s.chars()
                    .all(|c| c.is_alphanumeric() || " +.-_()".contains(c))
        })
        .map(str::to_owned)
}

pub(super) fn instant(v: &Value) -> Option<OffsetDateTime> {
    OffsetDateTime::parse(v.as_str()?, &Rfc3339).ok()
}

fn first<'a>(v: &'a Value, fields: &[&str]) -> Option<&'a str> {
    fields.iter().find_map(|k| text(&v[*k]))
}
fn user(v: &Value) -> Option<&str> {
    first(
        v,
        &[
            "userId",
            "accountId",
            "user_id",
            "account_id",
            "accountUuid",
            "userUuid",
        ],
    )
}
fn organization(v: &Value) -> Option<&str> {
    first(
        v,
        &[
            "orgId",
            "organizationId",
            "organizationUuid",
            "organization_id",
            "org_id",
            "teamId",
            "team_id",
        ],
    )
}
fn key_source(v: &Value) -> Option<&str> {
    text(&v["apiKeySource"]).filter(|s| *s != "none")
}

impl Identity {
    pub(super) fn read(c: &Config, code: i32, v: &Value) -> Result<Option<Self>, Error> {
        let profile = c.claude_home.as_ref().unwrap_or(&c.home);
        if let Some(actual) = v.get("configDirectory")
            && actual.as_str() != Some(profile.to_str().ok_or(Error::InvalidConfig)?)
        {
            return Err(Error::Auth);
        }
        let can_sign_in =
            (c.native_login || c.private_login) && !c.usage_only && c.probe && c.account.is_none();
        if code == 1 && v["loggedIn"] == false && v["authMethod"] == "none" {
            return if can_sign_in {
                Ok(None)
            } else {
                Err(Error::Auth)
            };
        }
        if code != 0 || v["loggedIn"] != true {
            return Err(v["error"]
                .as_str()
                .and_then(super::super::driver::environment::failure)
                .unwrap_or(Error::Auth));
        }
        let method = text(&v["authMethod"])
            .filter(|s| *s != "none")
            .ok_or(Error::Auth)?;
        let provider = text(&v["apiProvider"]).ok_or(Error::AccountMetadata)?;
        let key = key_source(v);
        if method == "claude.ai" && key.is_some() {
            return Err(Error::Billing);
        }
        if !v["loginExpiresAt"].is_null()
            && instant(&v["loginExpiresAt"]).ok_or(Error::InvalidAuth)? <= OffsetDateTime::now_utc()
        {
            return if can_sign_in && v["storedClaudeAiLogin"] == true && method == "claude.ai" {
                Ok(None)
            } else {
                Err(Error::InvalidAuth)
            };
        }
        let email = text(&v["email"]).filter(|e| {
            e.split_once('@')
                .is_some_and(|(a, b)| !a.is_empty() && !b.is_empty() && !b.contains('@'))
        });
        let user = user(v);
        // A key source, cloud vendor or display name cannot identify a user.
        // Keep the new identifier domain separate from old string subjects.
        // Even an ID that looks exactly like an email is not an email pin.
        let subject = match user {
            Some(id) => json!({"userId":id}),
            None => json!(email.ok_or(Error::AccountMetadata)?),
        };
        let org = organization(v);
        let name = first(v, &["orgName", "organizationName", "teamName"]);
        if name.is_some() && org.is_none() {
            return Err(Error::AccountMetadata);
        }
        let digest = |pin: Option<&str>, subject: Value| {
            let fields = match key {
                Some(source) => json!(["claude", provider, method, pin, subject, org, source]),
                None => json!(["claude", provider, method, pin, subject, org]),
            };
            format!("{:x}", Sha256::digest(fields.to_string()))
        };
        let legacy = if provider == "firstParty"
            && method == "claude.ai"
            && key.is_none()
            && org.is_some()
            && c.existing_native.is_some()
        {
            email.map(|email| digest(None, json!(email)))
        } else {
            None
        };
        // Older Claude CLI bindings used verified email, organization and
        // profile. An alias is migration evidence only, never a turn grant.
        let prior_cli = match (&legacy, user, email) {
            (Some(_), Some(_), Some(email)) => Some(format!(
                "cli:{}",
                digest(c.existing_native.as_deref(), json!(email))
            )),
            _ => None,
        };
        let hash = digest(c.existing_native.as_deref(), subject);
        let binding = if c.existing_native.is_some() {
            format!("cli:{hash}")
        } else {
            hash
        };
        if c.account
            .as_ref()
            .is_some_and(|expected| *expected != binding)
        {
            return Err(if c.existing_native.is_some() {
                Error::AccountChanged
            } else {
                Error::Auth
            });
        }
        Ok(Some(Self {
            binding,
            legacy,
            prior_cli,
            plan: label(&v["subscriptionType"]),
            provider: provider.into(),
            method: method.into(),
            key_source: key.map(str::to_owned),
            user: user.map(str::to_owned),
            email: email.map(str::to_owned),
            org: org.map(str::to_owned),
            name: name.map(str::to_owned),
        }))
    }

    pub(super) fn confirm_source(&self, v: &Value) -> Result<(), Error> {
        if v.get("apiKeySource").is_some() && key_source(v) != self.key_source.as_deref()
            || v.get("apiProvider").is_some() && v["apiProvider"] != self.provider
        {
            return Err(Error::Billing);
        }
        Ok(())
    }

    pub(super) fn confirm(&mut self, v: &Value) -> Result<(), Error> {
        self.confirm_source(v)?;
        if self.method == "claude.ai" && text(&v["tokenSource"]).is_some_and(|s| s != "claude.ai")
            || v.get("authMethod").is_some_and(|s| s != &self.method)
            || self.key_source.as_deref() != key_source(v)
            || v["apiProvider"] != self.provider
        {
            return Err(Error::Auth);
        }
        let same_user = user(v).is_some() && user(v) == self.user.as_deref();
        let same_email = text(&v["email"]).is_some() && text(&v["email"]) == self.email.as_deref();
        if !same_user && !same_email
            || self.user.is_some() && user(v).is_some() && !same_user
            || self.email.is_some() && text(&v["email"]).is_some() && !same_email
        {
            return Err(Error::Auth);
        }
        if let Some(id) = organization(v) {
            if Some(id) != self.org.as_deref() {
                return Err(Error::Auth);
            }
        } else if self.org.is_some() {
            let display = first(v, &["organization", "teamName", "orgName"]).ok_or(Error::Auth)?;
            if Some(display) != self.org.as_deref() && Some(display) != self.name.as_deref() {
                return Err(Error::Auth);
            }
        }
        if !same_email {
            self.legacy = None;
            self.prior_cli = None;
        }
        self.plan = label(&v["subscriptionType"]).or_else(|| self.plan.take());
        Ok(())
    }

    pub(super) fn display(&self) -> String {
        let mask = |s: &str| {
            s.chars()
                .take_while(|c| c.is_alphanumeric())
                .take(2)
                .collect::<String>()
        };
        let mut display = String::new();
        if let Some((local, domain)) = self.email.as_deref().and_then(|s| s.split_once('@')) {
            let (a, b) = (mask(local), mask(domain));
            if !a.is_empty() && !b.is_empty() {
                display = format!("{a}…@{b}… · ");
            }
        }
        match self.plan.as_deref() {
            Some(plan) if plan.starts_with("Claude ") => display.push_str(plan),
            Some(plan) => display.push_str(&format!("Claude · {plan}")),
            None => display.push_str("Claude"),
        }
        display
    }
}
