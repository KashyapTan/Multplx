//! The app-server's optional ChatGPT activity endpoint returns total tokens
//! by date. It is independent of usage limits and of per-thread pricing.
use super::*;
use std::time::{Duration, Instant};
use time::{Date, OffsetDateTime};

pub(super) struct Pending {
    quota: Event,
    deadline: Instant,
}

fn day(value: &str) -> Option<i64> {
    let mut parts = value.split('-');
    let mut digits = |width| {
        let part = parts.next()?;
        (part.len() == width && part.bytes().all(|c| c.is_ascii_digit()))
            .then(|| part.parse::<u16>().ok())?
    };
    let year = digits(4)?;
    let month = digits(2)? as u8;
    let day = digits(2)? as u8;
    if parts.next().is_some() {
        return None;
    }
    let date = Date::from_calendar_date(year.into(), month.try_into().ok()?, day).ok()?;
    Some(
        date.midnight()
            .assume_utc()
            .unix_timestamp()
            .div_euclid(86_400),
    )
}

fn buckets(result: &Value, today: i64) -> Option<Vec<(i64, u64)>> {
    let rows = result["dailyUsageBuckets"].as_array()?;
    if !result["summary"].is_object() || rows.len() > 4096 {
        return None;
    }
    let mut days = BTreeMap::new();
    let mut total = 0i64;
    for row in rows {
        let date = day(row["startDate"].as_str()?)?;
        if !(today - 29..=today).contains(&date) {
            continue;
        }
        let count = row["tokens"].as_i64()?;
        if count < 0 || days.insert(date, count as u64).is_some() {
            return None;
        }
        total = total.checked_add(count)?;
    }
    Some(days.into_iter().collect())
}

impl Adapter {
    pub(super) fn read_usage(&mut self, quota: Event) -> Outputs {
        self.usage_probe = Some(Pending {
            quota,
            deadline: Instant::now() + Duration::from_secs(5),
        });
        Ok(vec![self.request(Rpc::TokenUsage, json!({}))])
    }

    pub(super) fn usage_response(&mut self, frame: &Value) -> Outputs {
        if let Some(error) = frame.get("error") {
            // Unsupported and temporarily unavailable usage is not evidence
            // of account exhaustion. Keep the separately verified quota.
            if let Some(error @ (Error::InvalidAuth | Error::OrganizationPolicy)) =
                provider_error(error)
            {
                return Err(error);
            }
            if error["code"] == 401 {
                return Err(Error::InvalidAuth);
            }
            return self.finish_usage();
        }
        let result = &frame["result"];
        self.identity.check_usage_scope(result)?;
        let today = OffsetDateTime::now_utc()
            .unix_timestamp()
            .div_euclid(86_400);
        let Some(daily) = buckets(result, today).filter(|rows| !rows.is_empty()) else {
            return self.finish_usage();
        };
        let pending = self.usage_probe.as_mut().ok_or(Error::Protocol)?;
        let Event::AccountUsage { details, .. } = &mut pending.quota else {
            return Err(Error::Protocol);
        };
        details.daily_tokens = daily;
        // The daily response has no mandatory account ID. Pin both sides
        // of the read before publishing any user or workspace totals.
        Ok(vec![
            self.request(Rpc::Account, json!({"refreshToken":false})),
        ])
    }

    pub(super) fn finish_usage(&mut self) -> Outputs {
        let pending = self.usage_probe.take().ok_or(Error::Protocol)?;
        self.phase = Phase::Done;
        Ok(vec![event(pending.quota), event(Event::Probed)])
    }

    pub(super) fn expire_usage(&mut self, now: Instant) -> Vec<Output> {
        // Once a nonempty response requires an identity recheck, the usual
        // fail-closed handshake deadline applies instead.
        if self
            .usage_probe
            .as_ref()
            .is_some_and(|pending| now >= pending.deadline)
            && self.waiting.get(&self.next) == Some(&Rpc::TokenUsage)
        {
            self.waiting.remove(&self.next);
            return self.finish_usage().unwrap_or_default();
        }
        vec![]
    }
}
