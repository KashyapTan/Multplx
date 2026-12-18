//! Eligibility only. The registry authenticates each private package and
//! the adapter verifies protocol, identity and capabilities before use.
use semver::Version;
use std::cmp::Ordering;

fn semantic(value: &str) -> Option<Version> {
    (value.len() <= 96).then(|| Version::parse(value).ok())?
}

pub(crate) fn cursor_agent(value: &str) -> bool {
    let Some((date, build)) = value.split_once('-') else {
        return false;
    };
    let Some((year, rest)) = date.split_once('.') else {
        return false;
    };
    let Some((month, day)) = rest.split_once('.') else {
        return false;
    };
    let valid_date = || {
        time::Date::from_calendar_date(
            year.parse().ok()?,
            time::Month::try_from(month.parse::<u8>().ok()?).ok()?,
            day.parse().ok()?,
        )
        .ok()
    };
    year.len() == 4
        && month.len() == 2
        && day.len() == 2
        && [year, month, day]
            .iter()
            .all(|s| s.bytes().all(|b| b.is_ascii_digit()))
        && valid_date().is_some()
        && !build.is_empty()
        && build.len() <= 64
        && build
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-')
}

pub(super) fn recognized(provider: &str, value: &str) -> bool {
    match provider {
        "codex" | "claude" => semantic(value).is_some(),
        "cursor" => cursor_agent(value),
        _ => false,
    }
}

/// Earliest exercised native protocol contracts. Newer builds must still
/// pass the same permission and protocol handshakes as these releases.
pub(crate) fn supported(provider: &str, value: &str) -> bool {
    let floor = match provider {
        "codex" => "0.174.0",
        "claude" => "2.1.332",
        "cursor" => "2026.10.01",
        _ => return false,
    };
    recognized(provider, value) && !compare(provider, value, floor).is_lt()
}

/// Generic ACP has no role tools or native login. Never treat a semantic
/// version as a date-stamped Cursor Agent package, or vice versa.
pub(crate) fn generic_acp(value: &str) -> bool {
    !cursor_agent(value)
        && semantic(value).is_some_and(|v| {
            v >= Version::new(2, 0, 0)
                && value
                    .split_once('.')
                    .is_some_and(|(major, rest)| major.len() != 4 || !rest.contains('-'))
        })
}

pub(crate) fn compare(provider: &str, a: &str, b: &str) -> Ordering {
    if provider == "cursor" {
        // Hash suffixes identify builds but do not encode their order.
        return a.split('-').next().cmp(&b.split('-').next());
    }
    match (semantic(a), semantic(b)) {
        (Some(a), Some(b)) => a.cmp_precedence(&b),
        _ => a.cmp(b),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn parse_vendor_versions_and_compare_precedence() {
        for id in ["codex", "claude"] {
            for v in ["2.1.352", "30.1.0-rc.12+mac"] {
                assert!(supported(id, v));
            }
            for v in ["1.1", "one", "1.2.03", "2.0.1+../../", "1.0.0\n"] {
                assert!(!supported(id, v));
            }
            assert!(compare(id, "2.10.0", "2.9.99").is_gt());
            assert!(compare(id, "3.0.0-rc.2", "3.0.0-rc.12").is_lt());
            assert!(compare(id, "3.0.0+one", "3.0.0+two").is_eq());
        }
        for (id, lower, first) in [
            ("codex", "0.174.0-beta.1", "0.174.0"),
            ("claude", "2.1.331", "2.1.332"),
            ("cursor", "2026.09.30-00", "2026.10.01-b"),
        ] {
            assert!(recognized(id, lower));
            assert!(!supported(id, lower));
            assert!(supported(id, first));
        }
        assert!(supported("cursor", "2026.12.15-99da7c2"));
        assert!(compare("cursor", "2026.12.15-99da7c2", "2026.10.01-e373342").is_gt());
        assert!(compare("cursor", "2026.12.15-a", "2026.12.15-b").is_eq());
        for v in ["2026.02.29-aaa", "2026.12.15-", "2026.01.23-../", "2.0.0"] {
            assert!(!cursor_agent(v));
        }
        assert!(!supported("other", "2.1.352"));
    }
}
