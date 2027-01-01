//! Read-only ownership checks for a live Side Chat borrowing its source's
//! checkout. Never reconstruct a guard or signal a process from these IDs.

use super::ProcessProof;
use multplx_core::process::SystemProcessProbe;
use rustix::process::{Pid, getpgid, getsid};

fn pid(raw: u32) -> Option<Pid> {
    Pid::from_raw(i32::try_from(raw).ok()?).filter(|_| raw > 1)
}

// Walk only the occupants' ancestors. No process list, arguments or environment.
#[cfg(target_os = "macos")]
fn parent(id: u32) -> Option<u32> {
    use libproc::{bsd_info::BSDInfo, proc_pid::pidinfo};
    let info = pidinfo::<BSDInfo>(i32::try_from(id).ok()?, 0).ok()?;
    (info.pbi_pid == id).then_some(info.pbi_ppid)
}

#[cfg(target_os = "linux")]
fn parent(id: u32) -> Option<u32> {
    let status = std::fs::read(format!("/proc/{id}/status")).ok()?;
    let value = status
        .split(|&b| b == b'\n')
        .find_map(|row| row.strip_prefix(b"PPid:"))?;
    std::str::from_utf8(value).ok()?.trim().parse().ok()
}

#[cfg(not(any(target_os = "macos", target_os = "linux")))]
fn parent(_: u32) -> Option<u32> {
    None
}

fn bound(proof: &ProcessProof, probe: &SystemProcessProbe) -> Option<Pid> {
    let guard = pid(proof.guard_pid)?;
    let child = pid(proof.child_pid)?;
    (proof.session == proof.guard_pid
        && proof.group == proof.child_pid
        && parent(proof.guard_pid)? == std::process::id()
        && parent(proof.child_pid)? == proof.guard_pid
        && getsid(Some(guard)).ok()? == guard
        && getsid(Some(child)).ok()? == guard
        && getpgid(Some(child)).ok()? == child
        && probe.launch_identity(proof.guard_pid).ok()?.marker == proof.guard_lifetime
        && probe.launch_identity(proof.child_pid).ok()?.marker == proof.child_lifetime)
        .then_some(guard)
}

// Codex tools can lead a separate session. Its live leader must also be
// on the path to the provider. Orphans and unrelated readers stay blocked.
fn descendant(
    mut id: u32,
    root: u32,
    mut leader: Option<u32>,
    lookup: impl Fn(u32) -> Option<u32>,
) -> bool {
    for _ in 0..64 {
        if id == root {
            return leader.is_none();
        }
        if leader == Some(id) {
            leader = None;
        }
        let Some(next) = lookup(id) else {
            return false;
        };
        if next <= 1 || next == id {
            return false;
        }
        id = next;
    }
    false
}

pub(crate) fn owns_occupants(proofs: &[ProcessProof], occupants: &[u32]) -> bool {
    if proofs.is_empty() || occupants.is_empty() {
        return false;
    }
    let probe = SystemProcessProbe::default();
    let providers: Vec<_> = proofs
        .iter()
        .filter_map(|proof| Some((bound(proof, &probe)?, proof.child_pid)))
        .collect();
    occupants.iter().all(|&id| {
        pid(id)
            .and_then(|pid| getsid(Some(pid)).ok())
            .is_some_and(|session| {
                providers.iter().any(|&(guard, root)| {
                    let leader =
                        (session != guard).then_some(session.as_raw_nonzero().get() as u32);
                    descendant(id, root, leader, parent)
                })
            })
    })
}

#[test]
fn parent_chain_must_reach_the_actual_provider() {
    let lookup = |id| match id {
        50 => Some(5),
        51 | 54 => Some(50),
        52 => Some(51),
        53 => Some(52),
        55 => Some(1),
        56 => Some(56),
        _ => None,
    };
    assert!(descendant(51, 51, None, lookup));
    assert!(descendant(53, 51, None, lookup));
    assert!(descendant(53, 51, Some(52), lookup));
    assert!(!descendant(53, 51, Some(54), lookup));
    for id in [50, 54, 55, 56, 57] {
        assert!(!descendant(id, 51, None, lookup));
    }
    assert!(!owns_occupants(&[], &[53]));
}
