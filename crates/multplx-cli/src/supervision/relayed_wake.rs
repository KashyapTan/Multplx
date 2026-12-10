//! Exact relayed wake groups and transport-scoped receipts.

use std::collections::BTreeMap;
use std::io::{Read, Write};
use std::path::Path;
use std::time::Duration;

use multplx_core::error::CoreError;
use multplx_core::filesystem::{atomic_replace, read_bounded_regular};
use multplx_core::locks::DirectoryLock;
use multplx_core::process::{ProcessIdentity, ProcessProbe, SystemProcessProbe};
use multplx_core::wake::{WakeKind, WakeQueue};

pub(super) const DEFER_RECEIPT: &str = "MX_WATCH_DEFER_RELAYED_RECEIPT";
const IN_FLIGHT: &str = "MX_WATCH_IN_FLIGHT_RELAYED_EVENTS";
const GROUP_PREFIX: &str = "relayed-wake-events: ";
const RECEIPT: &str = ".relayed-wake-handoffs";
const MAX_GROUP_EVENTS: usize = 256;
const MAX_GROUP_BYTES: usize = 16 * 1024;
type Events = BTreeMap<String, usize>;

#[derive(Default, serde::Deserialize, serde::Serialize)]
struct Receipt {
    owner: Option<ProcessIdentity>,
    // Old receipts described an offer before output. They cannot establish delivery.
    #[serde(default)]
    observed: bool,
    events: Events,
}

pub(super) fn owner(state: &Path) -> Option<ProcessIdentity> {
    let bytes = read_bounded_regular(state.join(".lock"), 64).ok()?;
    let pid = std::str::from_utf8(&bytes).ok()?.trim().parse().ok()?;
    SystemProcessProbe::default().identity(pid).ok()
}

fn read_receipt(state: &Path) -> Result<Receipt, String> {
    match read_bounded_regular(state.join(RECEIPT), 4 * 1024 * 1024) {
        Ok(bytes) => serde_json::from_slice(&bytes).map_err(|error| error.to_string()),
        Err(CoreError::Io { source, .. }) if source.kind() == std::io::ErrorKind::NotFound => {
            Ok(Receipt::default())
        }
        Err(error) => Err(error.to_string()),
    }
}

fn pending_records(state: &Path) -> Result<Vec<multplx_core::wake::WakeInboxItem>, String> {
    Ok(WakeQueue::new(state)
        .observe_pending_items()
        .map_err(|error| error.to_string())?
        .into_iter()
        .filter(|item| {
            item.record.kind == WakeKind::Signal && item.record.key.starts_with("message-")
        })
        .collect())
}

pub(super) fn snapshot(state: &Path) -> Result<Option<String>, String> {
    let observer = owner(state);
    let prior = read_receipt(state)?;
    let in_flight = std::env::var(IN_FLIGHT)
        .ok()
        .and_then(|text| serde_json::from_str::<Events>(&text).ok())
        .unwrap_or_default();
    let mut pending = pending_records(state)?;
    pending.retain(|item| {
        let generation = item.disposition_history.len();
        let published = prior.observed
            && prior.owner == observer
            && prior.events.get(&item.event_id) == Some(&generation);
        !published && in_flight.get(&item.event_id) != Some(&generation)
    });
    let current = multplx_domain::lifecycle::parent_channel::current_relayed_wakes(state, &pending);
    let events = pending
        .into_iter()
        .filter(|item| current.contains(&item.record.sequence))
        .take(MAX_GROUP_EVENTS)
        .map(|item| (item.event_id, item.disposition_history.len()))
        .collect::<Events>();
    if events.is_empty() {
        return Ok(None);
    }
    let summary = events.keys().take(8).cloned().collect::<Vec<_>>().join(" ");
    let suffix = if events.len() > 8 {
        format!(" and {} more", events.len() - 8)
    } else {
        String::new()
    };
    let group = serde_json::to_string(&events).map_err(|error| error.to_string())?;
    Ok(Some(format!(
        "signal: relayed parent outcomes {summary}{suffix}\n{GROUP_PREFIX}{group}"
    )))
}

pub(super) fn public_output(text: &str) -> String {
    text.lines()
        .filter(|line| !line.starts_with(GROUP_PREFIX))
        .collect::<Vec<_>>()
        .join("\n")
}

fn parse_group(text: &str) -> Result<Option<Events>, String> {
    let Some(group) = text
        .lines()
        .find_map(|line| line.strip_prefix(GROUP_PREFIX))
    else {
        return Ok(None);
    };
    if group.len() > MAX_GROUP_BYTES {
        return Err("relayed wake group exceeds its byte limit".into());
    }
    let events = serde_json::from_str::<Events>(group).map_err(|error| error.to_string())?;
    if events.is_empty()
        || events.len() > MAX_GROUP_EVENTS
        || events.keys().any(|id| {
            !id.strip_prefix("wake-").is_some_and(|sequence| {
                sequence.len() == 20 && sequence.bytes().all(|b| b.is_ascii_digit())
            })
        })
    {
        return Err("invalid relayed wake group".into());
    }
    Ok(Some(events))
}

pub(super) fn still_pending(state: &Path, text: &str) -> Result<bool, String> {
    let Some(events) = parse_group(text)? else {
        return Ok(true);
    };
    Ok(pending_records(state)?
        .into_iter()
        .any(|item| events.get(&item.event_id) == Some(&item.disposition_history.len())))
}

fn record(
    state: &Path,
    expected_owner: Option<ProcessIdentity>,
    events: Events,
) -> Result<(), String> {
    let _lock = DirectoryLock::acquire_wait(
        state.join(".relayed-wake-handoffs.lock"),
        &SystemProcessProbe::default(),
        Duration::from_secs(2),
    )
    .map_err(|error| error.to_string())?;
    if owner(state) != expected_owner {
        return Err("relayed wake owner changed before receipt publication".into());
    }
    let prior = read_receipt(state)?;
    let mut retained = Events::new();
    for item in pending_records(state)? {
        let generation = item.disposition_history.len();
        if events.get(&item.event_id) == Some(&generation)
            || (prior.observed
                && prior.owner == expected_owner
                && prior.events.get(&item.event_id) == Some(&generation))
        {
            retained.insert(item.event_id, generation);
        }
    }
    let bytes = serde_json::to_vec(&Receipt {
        owner: expected_owner,
        observed: true,
        events: retained,
    })
    .map_err(|error| error.to_string())?;
    atomic_replace(state.join(RECEIPT), &bytes, 0o600).map_err(|error| error.to_string())
}

pub(super) fn record_output(
    state: &Path,
    expected_owner: Option<ProcessIdentity>,
    group_source: &str,
) -> Result<(), String> {
    if let Some(group) = parse_group(group_source)? {
        record(state, expected_owner, group)?;
    }
    Ok(())
}

// Pipe publication and a durable receipt have different failure boundaries.
// A writer that fails before flushing leaves the exact group eligible for a
// new handoff. An acknowledged event remains settled through the wake inbox.
pub(super) fn publish(
    state: &Path,
    expected_owner: Option<ProcessIdentity>,
    group_source: &str,
    body: &str,
    mut output: impl Write,
    defer: bool,
) -> Result<(), String> {
    let group = parse_group(group_source)?;
    output
        .write_all(body.as_bytes())
        .and_then(|()| output.flush())
        .map_err(|error| error.to_string())?;
    if !defer && let Some(events) = group {
        record(state, expected_owner, events)?;
    }
    Ok(())
}

pub(super) fn record_native(state: &Path) -> Result<(), String> {
    let observer = owner(state).ok_or("relayed wake receipt has no live session owner")?;
    let probe = SystemProcessProbe::default();
    let mut pid = std::process::id();
    for _ in 0..12 {
        if pid == observer.pid {
            let mut input = String::new();
            std::io::stdin()
                .take((MAX_GROUP_BYTES + GROUP_PREFIX.len() + 2) as u64)
                .read_to_string(&mut input)
                .map_err(|error| error.to_string())?;
            let events = parse_group(&input)?.ok_or("missing relayed wake group")?;
            return record(state, Some(observer), events);
        }
        pid = probe
            .ancestry_row(pid)
            .map_err(|error| error.to_string())?
            .parent_pid;
        if pid <= 1 {
            break;
        }
    }
    Err("relayed wake receipt is outside its session ancestry".into())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn escalation_display_preserves_the_public_signal_without_group_metadata() {
        let signal = "signal: relayed parent outcomes wake-00000000000000000001";
        let output =
            format!("{signal}\nrelayed-wake-events: {{\"wake-00000000000000000001\":0}}\n");
        assert_eq!(public_output(&output), signal);
        assert_eq!(
            parse_group(&output)
                .unwrap()
                .unwrap()
                .get("wake-00000000000000000001"),
            Some(&0)
        );
    }

    #[test]
    fn failed_output_does_not_record_a_relay_group() {
        struct BrokenPipe;
        impl Write for BrokenPipe {
            fn write(&mut self, _: &[u8]) -> std::io::Result<usize> {
                Err(std::io::ErrorKind::BrokenPipe.into())
            }

            fn flush(&mut self) -> std::io::Result<()> {
                Ok(())
            }
        }
        let temp = tempfile::tempdir().unwrap();
        let group = "relayed-wake-events: {\"wake-00000000000000000001\":0}";
        assert!(publish(temp.path(), None, group, "wake", BrokenPipe, false).is_err());
        assert!(!temp.path().join(RECEIPT).exists());
    }
}
