//! Account limits are short-lived provider observations. Neither historical
//! session totals nor model availability can establish an allowance.
mod history;
use super::{AccountUsage, State, now};
use crate::providers::Event;
pub(super) use history::History;

const MAX_AGE_MS: u64 = 60_000;
const STALE: &str = "Usage could not be verified. Refresh usage to check this account.";
const MISMATCH: &str =
    "The provider account changed. Review the connection before refreshing usage.";

fn valid(value: &AccountUsage, at: u64) -> bool {
    let fresh = value.observed_at_ms != 0
        && at
            .checked_sub(value.observed_at_ms)
            .is_some_and(|age| age < MAX_AGE_MS);
    let windows = [
        (value.primary, value.primary_minutes, value.primary_reset_at),
        (
            value.secondary,
            value.secondary_minutes,
            value.secondary_reset_at,
        ),
    ];
    fresh
        && (value.allowed.is_some()
            || value.primary.is_some()
            || value.secondary.is_some()
            || value.details != Default::default())
        && value.details.remaining_percent.is_none_or(|p| p <= 100)
        && windows.iter().all(|(used, minutes, reset)| {
            used.is_none_or(|percent| percent <= 100)
                && minutes.is_none_or(|duration| duration > 0 && i64::try_from(duration).is_ok())
                && reset.is_none_or(|seconds| seconds > at / 1000 && seconds <= 253_402_300_799)
        })
}

/// Recheck on every projection, including after sleep or restart. Values
/// remain tied to the owning Account record and are never a launch grant.
pub(super) fn current(usage: Option<&AccountUsage>) -> Option<AccountUsage> {
    project(usage?.clone(), now())
}

fn project(mut sample: AccountUsage, at: u64) -> Option<AccountUsage> {
    // A rate-limit notification may be newer than the account's daily
    // totals. Never extend their lifetime or use them as an allowance.
    let details = &mut sample.details;
    let today = (at / 86_400_000) as i64;
    let measured = details.daily_tokens_observed_at_ms.is_some_and(|ms| {
        ms != 0
            && ms <= sample.observed_at_ms
            && at.checked_sub(ms).is_some_and(|age| age < MAX_AGE_MS)
    });
    if details.daily_tokens.is_empty() || !measured || details.daily_tokens.len() > 30 {
        details.daily_tokens.clear();
    } else {
        details.daily_tokens.sort_unstable();
        if details.daily_tokens.iter().any(|(day, tokens)| {
            *day > today || *day <= today - 30 || *tokens > i64::MAX as u64 / 10_000
        }) || details
            .daily_tokens
            .windows(2)
            .any(|pair| pair[0].0 == pair[1].0)
        {
            details.daily_tokens.clear();
        }
    }
    if details.daily_tokens.is_empty() {
        details.daily_tokens_observed_at_ms = None;
    }
    valid(&sample, at).then_some(sample)
}

pub(super) fn sample(account: &str, event: &Event) -> Result<AccountUsage, String> {
    observation(account, event)?.ok_or_else(|| STALE.to_owned())
}

fn observation(account: &str, event: &Event) -> Result<Option<AccountUsage>, String> {
    let Event::AccountUsage {
        details,
        account: observed,
        observed_at_ms,
        allowed,
        primary,
        secondary,
        primary_reset_at,
        secondary_reset_at,
        primary_minutes,
        secondary_minutes,
    } = event
    else {
        return Err(STALE.into());
    };
    if account.is_empty() || observed != account {
        return Err(MISMATCH.into());
    }
    let mut details = details.as_ref().clone();
    details.daily_tokens_observed_at_ms =
        (!details.daily_tokens.is_empty()).then_some(*observed_at_ms);
    let value = AccountUsage {
        details,
        observed_at_ms: *observed_at_ms,
        allowed: *allowed,
        primary: *primary,
        secondary: *secondary,
        primary_reset_at: *primary_reset_at,
        secondary_reset_at: *secondary_reset_at,
        primary_minutes: *primary_minutes,
        secondary_minutes: *secondary_minutes,
    };
    Ok(project(value, now()))
}

/// An unknown allowance is neither a denial nor evidence that an earlier
/// explicit denial was lifted. Do not extend the lifetime of old data.
pub(super) fn merge(slot: &mut Option<AccountUsage>, mut incoming: AccountUsage) {
    if let Some(old) = current(slot.as_ref()) {
        let spend = old.details.spend_limit_reached == Some(true);
        let rate = old.details.rate_limit_reached == Some(true);
        let unresolved = spend && incoming.details.spend_limit_reached.is_none()
            || rate && incoming.details.rate_limit_reached.is_none()
            || !spend && !rate && old.allowed == Some(false) && incoming.allowed.is_none();
        if incoming.observed_at_ms <= old.observed_at_ms || unresolved {
            return;
        }
        if incoming.details.daily_tokens.is_empty() {
            incoming.details.daily_tokens = old.details.daily_tokens;
            incoming.details.daily_tokens_observed_at_ms = old.details.daily_tokens_observed_at_ms;
        }
    }
    *slot = Some(incoming);
}

impl State {
    /// Called only for an event from the host's current guarded execution.
    /// A late callback cannot overwrite a more recent account observation.
    pub(super) fn record_usage(&mut self, provider: &str, event: &Event) -> Result<(), String> {
        let account = self.providers.get_mut(provider).ok_or(MISMATCH)?;
        if account.verification_required {
            // A concurrent worker observed an account change. Its hold is
            // authoritative until a new verification completes.
            return Ok(());
        }
        // Several healthy workers can observe the same account concurrently.
        // Ignore delayed telemetry without failing the worker that supplied it.
        if let Some(value) = observation(&account.identity, event)? {
            merge(&mut account.usage, value);
        }
        Ok(())
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{host::setup::Account, store::Lease};

    fn event(identity: &str, at: u64, allowed: Option<bool>) -> Event {
        Event::AccountUsage {
            details: Default::default(),
            account: identity.into(),
            observed_at_ms: at,
            allowed,
            primary: Some(0),
            secondary: None,
            primary_reset_at: None,
            secondary_reset_at: None,
            primary_minutes: None,
            secondary_minutes: None,
        }
    }

    #[test]
    fn unknown_allowance_stays_unknown_and_historical_totals_never_qualify() {
        let result = sample("a", &event("a", now(), None)).unwrap();
        assert_eq!(result.allowed, None);
        assert_eq!(result.primary, Some(0));
        assert_eq!(result.primary_minutes, None);
        assert!(
            sample(
                "a",
                &Event::Usage {
                    input: 1,
                    output: 2,
                    detail: Default::default(),
                }
            )
            .is_err()
        );
        assert!(sample("a", &event("b", now(), Some(true))).is_err());
        assert!(sample("", &event("", now(), Some(true))).is_err());
        assert!(sample("a", &event("a", now() - MAX_AGE_MS, Some(true))).is_err());
        assert!(sample("a", &event("a", u64::MAX, Some(true))).is_err());
    }

    #[test]
    fn snapshots_expire_on_reset_or_age_and_reject_invalid_metadata() {
        let mut value = sample("a", &event("a", now(), Some(false))).unwrap();
        let at = value.observed_at_ms;
        assert!(valid(&value, at + MAX_AGE_MS - 1));
        assert!(!valid(&value, at + MAX_AGE_MS));
        assert!(!valid(&value, at - 1));
        value.secondary_reset_at = Some(at / 1000 + 1);
        assert!(valid(&value, at));
        assert!(!valid(&value, at + 1_000));
        value.secondary_reset_at = Some(1);
        assert_eq!(current(Some(&value)), None);
        value.secondary_reset_at = None;
        value.primary = Some(101);
        assert!(!valid(&value, at));
        value.primary = None;
        value.allowed = None;
        assert!(!valid(&value, at));
    }

    #[test]
    fn enterprise_budget_is_independent_of_rolling_allowance() {
        let at = now() - 10;
        let mut previous = sample("a", &event("a", at, Some(false))).unwrap();
        previous.details.spend_limit_reached = Some(true);
        previous.primary = None;
        let mut slot = Some(previous.clone());
        let mut latest = previous.clone();
        latest.allowed = None;
        latest.observed_at_ms = at + 1;
        latest.details.spend_limit_reached = None;
        latest.details.subscription = Some("Organization".into());
        merge(&mut slot, latest.clone());
        assert_eq!(slot, Some(previous));
        latest.details.spend_limit_reached = Some(false);
        latest.details.remaining_percent = Some(68);
        latest.details.currency = Some("USD".into());
        assert!(valid(&latest, now()));
        merge(&mut slot, latest.clone());
        assert_eq!(slot, Some(latest));
    }

    #[test]
    fn account_history_and_quota_have_independent_freshness_and_no_cross_login_fallback() {
        let at = now() - 50;
        let day = (at / 86_400_000) as i64;
        let mut first = event("first", at, Some(true));
        let Event::AccountUsage { details, .. } = &mut first else {
            unreachable!()
        };
        details.daily_tokens = vec![(day, 200), (day - 1, 50)];
        assert!(sample("second", &first).is_err());
        let mut slot = Some(sample("first", &first).unwrap());
        let update = sample("first", &event("first", at + 10, Some(true))).unwrap();
        merge(&mut slot, update);
        let active = current(slot.as_ref()).unwrap();
        assert_eq!(active.details.daily_tokens, vec![(day - 1, 50), (day, 200)]);
        assert_eq!(active.details.daily_tokens_observed_at_ms, Some(at));
        assert_eq!(active.observed_at_ms, at + 10);
        let latest = project(active, at + MAX_AGE_MS).unwrap();
        assert!(latest.details.daily_tokens.is_empty());
        assert!(latest.details.daily_tokens_observed_at_ms.is_none());
        assert_eq!(latest.primary, Some(0));
        let mut invalid = event("second", at, Some(false));
        for rows in [
            vec![(day, 1), (day, 1)],
            vec![(day + 1, 10)],
            vec![(day - 30, 1)],
            vec![(day, u64::MAX)],
        ] {
            let Event::AccountUsage { details, .. } = &mut invalid else {
                unreachable!()
            };
            details.daily_tokens = rows;
            let value = sample("second", &invalid).unwrap();
            assert!(value.details.daily_tokens.is_empty());
            assert_eq!(value.allowed, Some(false));
        }
    }

    #[test]
    fn callbacks_are_scoped_and_monotonic_and_duplicates_do_not_extend_life() {
        let mut state = State::initial(&Lease {
            root_id: "root".into(),
            owner_id: "owner".into(),
            epoch: 1,
        });
        let account = Account {
            identity: "a".into(),
            ..Default::default()
        };
        state.providers.insert("codex".into(), account.clone());
        state.providers.insert(
            "claude".into(),
            Account {
                identity: "b".into(),
                ..account
            },
        );
        let at = now();
        let first = event("a", at, Some(false));
        assert!(state.record_usage("claude", &first).is_err());
        state.record_usage("codex", &first).unwrap();
        let original = state.providers["codex"].usage.clone();
        assert_eq!(original.as_ref().unwrap().allowed, Some(false));
        state.record_usage("codex", &first).unwrap();
        for observation in [
            event("a", at - 1, Some(true)),
            event("a", at, Some(true)),
            event("a", at - MAX_AGE_MS, Some(true)),
        ] {
            state.record_usage("codex", &observation).unwrap();
        }
        for observation in [event("b", at, Some(true)), Event::SignedOut] {
            assert!(state.record_usage("codex", &observation).is_err());
        }
        assert_eq!(state.providers["codex"].usage, original);
        assert!(state.providers["claude"].usage.is_none());
    }
}
