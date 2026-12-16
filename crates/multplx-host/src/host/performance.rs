use super::{Reply, Target};

// Measure the authenticated owner itself, including in background service
// mode. No saved samples, timer, subprocess walk or client-supplied PID.
#[cfg(target_os = "macos")]
pub(super) fn read(id: String, target: &Target) -> Option<Reply> {
    use libproc::pid_rusage::{RUsageInfoV0, pidrusage};
    use nix::{sys::time::TimeValLike, time::ClockId};

    let usage = pidrusage::<RUsageInfoV0>(std::process::id().try_into().ok()?).ok()?;
    let nanos = |clock: ClockId| clock.now().ok()?.num_nanoseconds().try_into().ok();
    Some(Reply::Performance {
        id,
        owner_id: target.owner_id.clone(),
        observed_at_ms: super::now(),
        monotonic_ns: nanos(ClockId::CLOCK_MONOTONIC)?,
        cpu_ns: nanos(ClockId::CLOCK_PROCESS_CPUTIME_ID)?,
        footprint_bytes: usage.ri_phys_footprint,
    })
}

#[cfg(not(target_os = "macos"))]
pub(super) fn read(_: String, _: &Target) -> Option<Reply> {
    None
}
