//! The readiness restart policy of a manifest (docs/design/host-updates.md, section 3.9): the
//! rules of `Manifest.readiness`, and the policy the coordinator acts on, with the default
//! applied.

use std::num::{NonZeroU32, NonZeroU64};

use hostkeeper_proto::hostkeeper::release::v1::Manifest;

use crate::manifest::ManifestError;

/// The shortest `restart_after_secs`.
pub const MIN_RESTART_AFTER_SECS: u64 = 60;
/// The longest `restart_after_secs`.
pub const MAX_RESTART_AFTER_SECS: u64 = 3600;
/// The fewest `max_restarts_per_hour` that may be given.
pub const MIN_RESTARTS_PER_HOUR: u32 = 1;
/// The most `max_restarts_per_hour`.
pub const MAX_RESTARTS_PER_HOUR: u32 = 12;
/// The `max_restarts_per_hour` of a readiness that leaves it out.
pub const DEFAULT_RESTARTS_PER_HOUR: u32 = 3;

/// What a manifest's `readiness` asks, with the default applied.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct ReadinessPolicy {
    /// Seconds the service must be seen running and not ready, in every heartbeat, before a
    /// restart is ordered.
    pub restart_after_secs: NonZeroU64,
    /// The most restarts ordered in any hour.
    pub max_per_hour: NonZeroU32,
}

/// The rules of `readiness`: absent passes; present needs a `health_url`, a
/// `restart_after_secs` of 60 to 3600 and, when given, a `max_restarts_per_hour` of 1 to 12.
pub(crate) fn check(manifest: &Manifest) -> Result<(), ManifestError> {
    let Some(readiness) = &manifest.readiness else {
        return Ok(());
    };
    if manifest.health_url.is_none() {
        return Err(ManifestError::ReadinessWithoutHealthUrl);
    }
    let after = readiness.restart_after_secs;
    if !(MIN_RESTART_AFTER_SECS..=MAX_RESTART_AFTER_SECS).contains(&after) {
        return Err(ManifestError::ReadinessRestartAfter(after));
    }
    if let Some(max) = readiness.max_restarts_per_hour
        && !(MIN_RESTARTS_PER_HOUR..=MAX_RESTARTS_PER_HOUR).contains(&max)
    {
        return Err(ManifestError::ReadinessMaxRestarts(max));
    }
    Ok(())
}

/// The policy of `manifest`'s `readiness`, with 3 restarts an hour when it gives none. `None`
/// when the manifest has no `readiness`, or when its `restart_after_secs` or
/// `max_restarts_per_hour` is 0, which [`crate::manifest::check`] refuses.
pub fn readiness_of(manifest: &Manifest) -> Option<ReadinessPolicy> {
    let readiness = manifest.readiness.as_ref()?;
    let restart_after_secs = NonZeroU64::new(readiness.restart_after_secs)?;
    let max_per_hour = NonZeroU32::new(
        readiness
            .max_restarts_per_hour
            .unwrap_or(DEFAULT_RESTARTS_PER_HOUR),
    )?;
    Some(ReadinessPolicy {
        restart_after_secs,
        max_per_hour,
    })
}
