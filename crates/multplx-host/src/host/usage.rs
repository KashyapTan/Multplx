//! Account limits are short-lived provider observations. Neither historical
//! session totals nor model availability can establish an allowance.
use super::{AccountUsage, State, now};
use crate::providers::Event;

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
        && (value.allowed.is_some() || value.primary.is_some() || value.secondary.is_some())
        && windows.iter().all(|(used, minutes, reset)| {
            used.is_none_or(|percent| percent <= 100)
                && minutes.is_none_or(|duration| duration > 0 && i64::try_from(duration).is_ok())
                && reset.is_none_or(|seconds| seconds > at / 1000 && seconds <= 253_402_300_799)
        })
}

/// Recheck on every projection, including after sleep or restart. Values
/// remain tied to the owning Account record and are never a launch grant.
pub(super) fn current(usage: Option<&AccountUsage>) -> Option<AccountUsage> {
    let at = now();
    usage.filter(|sample| valid(sample, at)).cloned()
}

pub(super) fn sample(account: &str, event: &Event) -> Result<AccountUsage, String> {
    observation(account, event)?.ok_or_else(|| STALE.to_owned())
}

fn observation(account: &str, event: &Event) -> Result<Option<AccountUsage>, String> {
    let Event::AccountUsage {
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
    let value = AccountUsage {
        observed_at_ms: *observed_at_ms,
        allowed: *allowed,
        primary: *primary,
        secondary: *secondary,
        primary_reset_at: *primary_reset_at,
        secondary_reset_at: *secondary_reset_at,
        primary_minutes: *primary_minutes,
        secondary_minutes: *secondary_minutes,
    };
    Ok(valid(&value, now()).then_some(value))
}

impl State {
    /// Called only for an event from the host's current guarded execution.
    /// A late callback cannot overwrite a more recent account observation.
    pub(super) fn record_usage(&mut self, provider: &str, event: &Event) -> Result<(), String> {
        let account = self
            .providers
            .get_mut(provider)
            .filter(|_| provider == "codex")
            .ok_or(MISMATCH)?;
        // Several healthy workers can observe the same account concurrently.
        // Ignore delayed telemetry without failing the worker that supplied it.
        if let Some(value) = observation(&account.identity, event)?
            && account
                .usage
                .as_ref()
                .is_none_or(|old| value.observed_at_ms > old.observed_at_ms)
        {
            account.usage = Some(value);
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
                    output: 2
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
        state.providers.insert("claude".into(), account);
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
