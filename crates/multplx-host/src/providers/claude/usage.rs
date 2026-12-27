//! Usage is optional. Only a provider denial can establish a restriction.
use super::{
    account::{Identity, instant, label},
    *,
};
use crate::protocol::UsageDetails;
use time::OffsetDateTime;

fn amount(v: &Value) -> Option<String> {
    if v.is_number() {
        return Some(v.to_string());
    }
    let text = v.as_str()?;
    (text.len() <= 32 && text.parse::<f64>().is_ok_and(f64::is_finite)).then(|| text.to_owned())
}

fn details(v: &Value) -> UsageDetails {
    let limits = &v["rate_limits"];
    let extra = limits
        .get("extra_usage")
        .filter(|e| e.is_object())
        .unwrap_or(&v["extra_usage"]);
    let sources = [
        extra,
        &extra["spend"],
        &extra["limits"],
        &v["spend"],
        &v["limits"],
        &limits["spend"],
        limits,
        v,
    ];
    let numeric = |keys: &[&str]| {
        sources
            .iter()
            .find_map(|s| keys.iter().find_map(|k| amount(&s[k])))
    };
    let flag = |key: &str| sources.iter().filter_map(|s| s[key].as_bool()).max();
    let scope = sources.iter().find_map(|s| label(&s["scope"])).or_else(|| {
        sources
            .iter()
            .find_map(|s| s["usage_scopes"].as_array())
            .and_then(|scopes| {
                let names: Vec<_> = scopes
                    .iter()
                    .filter_map(|o| label(o).or_else(|| label(&o["scope"])))
                    .take(4)
                    .collect();
                (!names.is_empty()).then(|| names.join(", "))
            })
    });
    let spending_limit = numeric(&["spending_limit", "spend_limit", "monthly_limit", "limit"]);
    let consumed = numeric(&[
        "consumed",
        "used_credits",
        "amount_spent",
        "spent",
        "used",
        "spend",
    ]);
    let remaining_percent = sources
        .iter()
        .find_map(|s| {
            s["remaining_percent"]
                .as_f64()
                .or_else(|| s["utilization"].as_f64().map(|used| 100.0 - used))
        })
        .filter(|p| (0.0..=100.0).contains(p))
        .map(|p| p.floor() as u64);
    UsageDetails {
        billing_model: sources.iter().find_map(|s| label(&s["billing_model"])),
        currency: sources
            .iter()
            .find_map(|s| label(&s["currency"]))
            .filter(|s| s.len() == 3 && s.bytes().all(|b| b.is_ascii_alphabetic())),
        spending_limit,
        consumed,
        remaining_percent,
        remaining: numeric(&["remaining", "remaining_amount", "remaining_credits"]),
        credit_balance: numeric(&["credit_balance", "balance"]),
        scope,
        spend_limit_reached: flag("spend_limit_reached").max(flag("spending_limit_reached")),
        rate_limit_reached: flag("rate_limit_reached"),
        has_credits: flag("has_credits"),
        unlimited: flag("unlimited"),
        extra_usage_enabled: extra["is_enabled"].as_bool(),
        ..Default::default()
    }
}

impl Identity {
    pub(super) fn usage(&self, response: &Value) -> (Option<Event>, Option<Error>) {
        let now = OffsetDateTime::now_utc();
        let limits = &response["rate_limits"];
        let window = |name: &str| {
            let w = &limits[name];
            if response["rate_limits_available"] == false
                || !w["resets_at"].is_null() && instant(&w["resets_at"]).is_none_or(|t| t <= now)
            {
                return (None, None);
            }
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
        let mut details = details(response);
        details.organization = self.name.as_deref().and_then(|name| {
            let prefix: String = name
                .chars()
                .take_while(|c| c.is_alphanumeric())
                .take(2)
                .collect();
            (!prefix.is_empty()).then(|| format!("{prefix}…"))
        });
        details.subscription = self
            .plan
            .clone()
            .or_else(|| label(&response["subscription_type"]));
        let restriction = if details.spend_limit_reached == Some(true)
            || response["account_on_hold"] == true
            || response["usage_allowed"] == false
            || matches!(
                response["error"].as_str(),
                Some("billing_error" | "account_on_hold" | "spend_limit_reached")
            ) {
            Some(Error::Billing)
        } else if details.rate_limit_reached == Some(true)
            || response["error"] == "rate_limit"
            || limits["status"] == "rejected"
        {
            Some(Error::Quota)
        } else {
            None
        };
        if restriction.is_none()
            && primary.is_none()
            && secondary.is_none()
            && details == UsageDetails::default()
        {
            return (None, None);
        }
        (
            Some(Event::AccountUsage {
                account: self.binding.clone(),
                observed_at_ms: (now.unix_timestamp_nanos() / 1_000_000) as u64,
                allowed: restriction.map(|_| false),
                details: Box::new(details),
                primary,
                secondary,
                primary_reset_at,
                secondary_reset_at,
                primary_minutes: primary.map(|_| 300),
                secondary_minutes: secondary.map(|_| 10080),
            }),
            restriction,
        )
    }
}
