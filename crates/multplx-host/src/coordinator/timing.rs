//! Awake-time waits owned by the host, independent of provider turn capacity.
//!
//! Only the authenticated tool path can arm a wait. Persist the arm with its
//! request receipt. Persist a fired observation *before* attempting delivery.
//! Commit completion, evidence, report and parent inbox together, discarding
//! that staged copy on failure. Never dispatch a provider call from a timer.

use crate::protocol::{BatchItem, Target};
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use std::collections::BTreeMap;

const SECOND: u64 = 1_000_000_000;

#[derive(Clone, Debug, Default, Serialize, Deserialize)]
pub struct Timing {
    // Conversation IDs are unique in this root. Every transition additionally
    // checks the full target. Closed slots fence replay until superseded.
    slots: BTreeMap<String, Slot>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Slot {
    arm: Arm,
    current: Target,
    turn_ended: Option<Stamp>,
    phase: Phase,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Arm {
    actor: Target,
    request_id: String,
    start: Stamp,
    deadline_ns: u64,
    hold_seconds: u64,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
enum Phase {
    Waiting,
    Fired(Stamp),
    Interrupted,
    Cancelled,
    Published(Box<Publication>),
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Publication {
    id: String,
    fired: Option<Stamp>,
    done_committed: Option<Stamp>,
    interrupted: bool,
    parent_received: Option<(Target, Option<Stamp>)>,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
struct Stamp {
    clock: String,
    boot_id: String,
    precision_ns: u64,
    ticks_ns: u64,
    display_unix_ms: Option<u64>,
}

impl Stamp {
    fn follows(&self, previous: &Stamp) -> bool {
        self.clock == previous.clock
            && self.boot_id == previous.boot_id
            && self.precision_ns == previous.precision_ns
            && self.ticks_ns >= previous.ticks_ns
    }
}

// CLOCK_MONOTONIC on Darwin includes sleep. CLOCK_UPTIME_RAW and Linux
// CLOCK_MONOTONIC both pause during suspend and survive host restarts.
#[cfg(any(target_os = "macos", target_os = "linux"))]
fn now() -> Option<Stamp> {
    use nix::sys::time::TimeValLike;
    use nix::time::ClockId;
    use std::sync::OnceLock;
    use std::time::SystemTime;
    static BOOT: OnceLock<String> = OnceLock::new();

    #[cfg(target_os = "macos")]
    let (id, clock) = (
        ClockId::from_raw(nix::libc::CLOCK_UPTIME_RAW),
        "CLOCK_UPTIME_RAW",
    );
    #[cfg(target_os = "linux")]
    let (id, clock) = (ClockId::CLOCK_MONOTONIC, "CLOCK_MONOTONIC");

    // Processes never survive an OS reboot. Cache only a successful lookup.
    if BOOT.get().is_none() {
        #[cfg(target_os = "macos")]
        let uuid = {
            use sysctl::{Ctl, Sysctl};
            Ctl::new("kern.bootsessionuuid").ok()?.value_string().ok()?
        };
        #[cfg(target_os = "linux")]
        let uuid = std::fs::read_to_string("/proc/sys/kernel/random/boot_id").ok()?;
        let uuid = uuid.trim();
        if uuid.len() != 36
            || !uuid.bytes().enumerate().all(|(i, b)| match i {
                8 | 13 | 18 | 23 => b == b'-',
                _ => b.is_ascii_hexdigit(),
            })
        {
            return None;
        }
        // Only a comparable fingerprint belongs in the report.
        let _ = BOOT.set(format!("{:x}", Sha256::digest(uuid.as_bytes())));
    }

    Some(Stamp {
        clock: clock.into(),
        boot_id: BOOT.get()?.clone(),
        precision_ns: id.res().ok()?.num_nanoseconds().try_into().ok()?,
        ticks_ns: id.now().ok()?.num_nanoseconds().try_into().ok()?,
        display_unix_ms: SystemTime::now()
            .duration_since(SystemTime::UNIX_EPOCH)
            .ok()
            .and_then(|d| d.as_millis().try_into().ok()),
    })
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn now() -> Option<Stamp> {
    None
}

#[derive(Debug)]
pub struct Completion {
    pub id: String,
    pub artifact: String,
    pub summary: String,
    pub interrupted: bool,
}

impl Slot {
    fn active(&self) -> bool {
        matches!(
            self.phase,
            Phase::Waiting | Phase::Fired(_) | Phase::Interrupted
        )
    }

    fn pending(&self) -> bool {
        matches!(self.phase, Phase::Fired(_) | Phase::Interrupted)
    }
}

impl Timing {
    /// Actor and accepted item come from authenticated execution custody and
    /// tree.item(actor). Never take an actor or duration from tool arguments.
    pub fn arm(&mut self, actor: &Target, item: &BatchItem, id: &str) -> Result<(), String> {
        self.arm_at(actor, item, id, now())
    }

    fn arm_at(
        &mut self,
        actor: &Target,
        item: &BatchItem,
        id: &str,
        start: Option<Stamp>,
    ) -> Result<(), String> {
        actor.validate()?;
        if actor.session_id.is_none()
            || actor.turn_id.is_none()
            || actor.task_id == "main"
            || actor.task_id != item.id
            || item.role != "researcher"
            || !(1..=86_400).contains(&item.hold_seconds)
            || id.is_empty()
            || id.len() > 512
            || id.chars().any(|c| c.is_control() || c.is_whitespace())
        {
            return Err("Hold requires an active researcher turn and a bounded assignment.".into());
        }
        if let Some(slot) = self.slots.get(&actor.conversation_id) {
            if slot.current == *actor
                && slot.arm.actor == *actor
                && slot.arm.request_id == id
                && slot.arm.hold_seconds == item.hold_seconds
                && slot.active()
            {
                return Ok(());
            }
            let old = &slot.current;
            if slot.active()
                || old.home_id != actor.home_id
                || old.task_id != actor.task_id
                || old.generation > actor.generation
                || (old.generation == actor.generation && old.revision >= actor.revision)
            {
                return Err("This assignment already has a hold receipt.".into());
            }
        }
        let start = start.ok_or("Awake clock unavailable. Hold was not armed.")?;
        let deadline_ns = start
            .ticks_ns
            .checked_add(item.hold_seconds * SECOND)
            .ok_or("Hold deadline out of range.")?;
        self.slots.insert(
            actor.conversation_id.clone(),
            Slot {
                arm: Arm {
                    actor: actor.clone(),
                    request_id: id.into(),
                    start,
                    deadline_ns,
                    hold_seconds: item.hold_seconds,
                },
                current: actor.clone(),
                turn_ended: None,
                phase: Phase::Waiting,
            },
        );
        Ok(())
    }

    fn matching(&mut self, actor: &Target) -> Option<&mut Slot> {
        self.slots
            .get_mut(&actor.conversation_id)
            .filter(|slot| slot.current == *actor)
    }

    /// Only the verified store owner may rotate a lease on recovery. No
    /// execution, session or turn replacement can inherit an active hold.
    pub fn recover(&mut self, previous: &Target, current: &Target) -> bool {
        let Some(slot) = self.matching(previous) else {
            return false;
        };
        let mut rotated = previous.clone();
        rotated.epoch = current.epoch;
        rotated.owner_id.clone_from(&current.owner_id);
        if rotated != *current
            || previous.epoch >= current.epoch
            || previous.owner_id == current.owner_id
            || current.validate().is_err()
        {
            return false;
        }
        slot.current = rotated;
        true
    }

    /// Called only on a verified terminal event, before clearing the turn.
    pub fn turn_ended(&mut self, actor: &Target) -> bool {
        let Some(slot) = self.matching(actor) else {
            return false;
        };
        if slot.current.turn_id.take().is_none() {
            return false;
        }
        slot.turn_ended = now();
        true
    }

    pub fn active(&self, current: &Target) -> bool {
        self.slots
            .get(&current.conversation_id)
            .is_some_and(|slot| slot.current == *current && slot.active())
    }

    pub fn cancel(&mut self, current: &Target) -> bool {
        let Some(slot) = self.matching(current).filter(|s| s.active()) else {
            return false;
        };
        slot.phase = Phase::Cancelled;
        true
    }

    /// No writes on ordinary event-loop wakes. A lost wake is harmless.
    pub fn tick(&mut self) -> bool {
        if !self
            .slots
            .values()
            .any(|slot| matches!(slot.phase, Phase::Waiting))
        {
            return false;
        }
        self.tick_at(now())
    }

    fn tick_at(&mut self, observation: Option<Stamp>) -> bool {
        let mut changed = false;
        for slot in self.slots.values_mut() {
            if !matches!(slot.phase, Phase::Waiting) {
                continue;
            }
            let arm = &slot.arm;
            slot.phase = match &observation {
                Some(t) if t.follows(&arm.start) && t.ticks_ns < arm.deadline_ns => continue,
                Some(t) if t.follows(&arm.start) => Phase::Fired(t.clone()),
                _ => Phase::Interrupted,
            };
            changed = true;
        }
        changed
    }

    /// Read independently of tick's return value, including after recovery.
    pub fn pending(&self) -> Vec<String> {
        self.slots
            .iter()
            .filter(|(_, slot)| slot.pending())
            .map(|(id, _)| id.clone())
            .collect()
    }

    /// The report owner resolves the direct parent and stages the inbox entry
    /// first. This observation is distinct from delivery to a provider.
    pub fn parent_received(&mut self, current: &Target, id: &str, parent: &Target) -> bool {
        let Some(slot) = self.matching(current) else {
            return false;
        };
        let Phase::Published(record) = &mut slot.phase else {
            return false;
        };
        if record.id != id
            || record.parent_received.is_some()
            || parent.validate().is_err()
            || current.owner_id != parent.owner_id
            || current.epoch != parent.epoch
            || current.conversation_id == parent.conversation_id
            || current.home_id == parent.home_id
        {
            return false;
        }
        record.parent_received = Some((parent.clone(), now()));
        true
    }

    /// Sample at the owner transaction accepting the report. Both the
    /// observation and this acceptance survive only if the host commits.
    pub fn complete(&mut self, current: &Target) -> Result<Completion, String> {
        self.complete_at(current, now())
    }

    fn complete_at(
        &mut self,
        current: &Target,
        accepted: Option<Stamp>,
    ) -> Result<Completion, String> {
        let slot = self
            .matching(current)
            .filter(|s| s.pending())
            .ok_or("No pending hold for this exact assignment.")?;
        let arm = &slot.arm;
        let digest = Sha256::digest(serde_json::to_vec(arm).map_err(|e| e.to_string())?);
        let id = format!("hold-{digest:x}");
        let fired = match &slot.phase {
            Phase::Fired(t) => Some(t),
            _ => None,
        };
        let measurement = fired.zip(accepted.as_ref()).filter(|(f, a)| {
            a.follows(f)
                && f.follows(&arm.start)
                && f.ticks_ns >= arm.deadline_ns
                && (1..=86_400).contains(&arm.hold_seconds)
                && arm.start.ticks_ns.checked_add(arm.hold_seconds * SECOND)
                    == Some(arm.deadline_ns)
        });
        let (summary, artifact) = if let Some((f, a)) = measurement {
            let elapsed = f.ticks_ns - arm.start.ticks_ns;
            let overshoot = f.ticks_ns - arm.deadline_ns;
            let delay = a.ticks_ns - f.ticks_ns;
            let seconds = |ns: u64| ns as f64 / SECOND as f64;
            let summary = format!(
                "Runtime hold completed in {:.3} s of awake time. Overshoot {:.3} s. Report delay {:.3} s. This receipt verifies elapsed time only. It contains no command output or worker answer.",
                seconds(elapsed),
                seconds(overshoot),
                seconds(delay)
            );
            let artifact = serde_json::to_string_pretty(&serde_json::json!({
                "version": 1, "source": "runtime", "sleep_policy": "pause",
                "arm": arm, "fired": f, "hold_elapsed_ns": elapsed, "overshoot_ns": overshoot,
                "done_committed": a, "report_delay_ns": delay, "turn_ended": slot.turn_ended,
                "target": current,
            }))
            .map_err(|e| e.to_string())?;
            (summary, artifact)
        } else {
            (
                "Runtime hold interrupted. Awake time could not be verified across clock readings."
                    .into(),
                String::new(),
            )
        };
        let interrupted = measurement.is_none();
        slot.phase = Phase::Published(Box::new(Publication {
            id: id.clone(),
            fired: fired.cloned(),
            done_committed: accepted,
            interrupted,
            parent_received: None,
        }));
        Ok(Completion {
            id,
            summary,
            artifact,
            interrupted,
        })
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    fn at(ms: u64) -> Stamp {
        Stamp {
            clock: "awake".into(),
            boot_id: "boot".into(),
            precision_ns: 1,
            ticks_ns: ms * 1_000_000,
            display_unix_ms: Some(ms),
        }
    }

    fn armed() -> (Timing, Target) {
        let target = Target {
            home_id: "worker".into(),
            owner_id: "owner".into(),
            epoch: 2,
            conversation_id: "chat".into(),
            task_id: "research".into(),
            attempt_id: "attempt".into(),
            generation: 1,
            revision: 1,
            execution_id: "execution".into(),
            session_id: Some("session".into()),
            turn_id: Some("turn".into()),
        };
        let item = BatchItem {
            id: target.task_id.clone(),
            name: "Worker".into(),
            role: "researcher".into(),
            text: "Wait two minutes.".into(),
            provider: "codex".into(),
            model: "fixture".into(),
            project_id: None,
            hold_seconds: 120,
        };
        let mut timing = Timing::default();
        assert!(timing.arm_at(&target, &item, "call", None).is_err());
        assert!(
            timing
                .arm_at(
                    &target,
                    &item,
                    "call",
                    Some(Stamp {
                        ticks_ns: u64::MAX,
                        ..at(0)
                    })
                )
                .is_err()
        );
        timing
            .arm_at(&target, &item, "call", Some(at(10_000)))
            .unwrap();
        timing
            .arm_at(&target, &item, "call", Some(at(11_000)))
            .unwrap();
        (timing, target)
    }

    #[test]
    fn wall_jump_suspend_and_reporting_delay_do_not_change_the_hold() {
        let (mut timers, worker) = armed();
        // Eight hours of sleep advances only the display clock. It can also go backwards.
        for wall in [Some(28_810_000), Some(0), None] {
            assert!(!timers.tick_at(Some(Stamp {
                display_unix_ms: wall,
                ..at(10_000)
            })));
        }
        assert!(!timers.tick_at(Some(at(129_999))));
        assert!(timers.complete_at(&worker, Some(at(130_000))).is_err());
        assert!(timers.tick_at(Some(at(130_040))));
        // Loss between first observation and committed delivery.
        let mut recovered: Timing =
            serde_json::from_slice(&serde_json::to_vec(&timers).unwrap()).unwrap();
        let lost = timers.complete_at(&worker, Some(at(132_000))).unwrap();
        assert!(!recovered.tick_at(Some(at(144_960))));
        assert_eq!(recovered.pending(), ["chat"]);
        let report = recovered.complete_at(&worker, Some(at(144_970))).unwrap();
        assert_eq!(report.id, lost.id);
        assert!(!report.interrupted);
        assert!(report.summary.contains("120.040 s"));
        assert!(report.summary.contains("14.930 s"));
        let artifact: serde_json::Value = serde_json::from_str(&report.artifact).unwrap();
        assert_eq!(artifact["arm"]["deadline_ns"], 130 * SECOND);
        assert_eq!(artifact["hold_elapsed_ns"], 120_040_000_000u64);
        assert_eq!(artifact["overshoot_ns"], 40_000_000);
        assert_eq!(artifact["report_delay_ns"], 14_930_000_000u64);
        assert!(artifact["turn_ended"].is_null());
        assert!(recovered.pending().is_empty());
        assert!(!recovered.cancel(&worker));
        assert!(recovered.complete_at(&worker, Some(at(155_000))).is_err());
    }

    #[test]
    fn missing_clock_reboot_or_regression_interrupts_instead_of_firing() {
        for bad in [
            None,
            Some(at(9_999)),
            Some(Stamp {
                boot_id: "reboot".into(),
                ..at(500_000)
            }),
            Some(Stamp {
                clock: "other".into(),
                ..at(500_000)
            }),
            Some(Stamp {
                precision_ns: 2,
                ..at(500_000)
            }),
        ] {
            for already_fired in [false, true] {
                let (mut timers, worker) = armed();
                if already_fired {
                    assert!(timers.tick_at(Some(at(130_000))));
                } else {
                    assert!(timers.tick_at(bad.clone()));
                }
                let result = timers
                    .complete_at(
                        &worker,
                        if already_fired {
                            bad.clone()
                        } else {
                            Some(at(700_000))
                        },
                    )
                    .unwrap();
                assert!(result.interrupted);
                assert!(result.artifact.is_empty());
                assert!(timers.pending().is_empty());
            }
        }
    }

    #[test]
    fn cancellation_after_expiry_fences_uncommitted_report() {
        let (mut timers, worker) = armed();
        assert!(timers.tick_at(Some(at(130_000))));
        let mut wrong = worker.clone();
        wrong.revision += 1;
        assert!(timers.complete_at(&wrong, Some(at(131_000))).is_err());
        assert!(!timers.cancel(&wrong));
        assert!(timers.cancel(&worker));
        assert!(timers.pending().is_empty());
        assert!(timers.complete_at(&worker, Some(at(132_000))).is_err());
    }
}
