//! The memory an inventory record says is installed in its server
//! (`docs/design/host-health-alerts.md`, section 4.3): `Enrollment.UpdateRecord` sets it, and
//! every record `Enrollment` answers (`ListRecords`, `AddRecord`, `UpdateRecord`, `OpenRecord`)
//! says it as `installed_memory_bytes` and `memory_modules`.
//!
//! The memory is not a field of the record in the ops file: the coordinator keeps it with the
//! host's capacity baseline ([`crate::baseline`]), which judges a host's memory against it, under
//! the host id the record names, so the release before reads the ops file as it always did and a
//! record removed and added again names the memory it had. A record whose host has none answers 0
//! and 0.

use std::collections::BTreeMap;

use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use crate::service::Coordinator;

/// The installed memory (bytes, modules) the coordinator holds of each host, by host id.
pub(super) struct Memories(BTreeMap<String, (u64, u32)>);

impl Memories {
    /// Says in `shown` the memory its host id has; it keeps the 0 and 0 it has for a host with
    /// none.
    pub(super) fn fill(&self, shown: &mut proto::InventoryRecord) {
        if let Some((bytes, modules)) = self.0.get(&shown.host_id) {
            shown.installed_memory_bytes = *bytes;
            shown.memory_modules = *modules;
        }
    }
}

impl Coordinator {
    /// The installed memory of every host that has a baseline. A baseline store that cannot be
    /// read gives none, with a warning: the records are answered with no memory rather than not
    /// at all.
    pub(super) fn installed_memories(&self) -> Memories {
        let held = self.health.baselines.all().unwrap_or_else(|why| {
            tracing::warn!(%why, "the installed memory of the records is not known: they say none");
            BTreeMap::new()
        });
        Memories(
            held.into_iter()
                .map(|(host, baseline)| {
                    (
                        host,
                        (baseline.installed_memory_bytes, baseline.memory_modules),
                    )
                })
                .collect(),
        )
    }
}

/// The installed memory `request` gives: none when it gives neither field (the record's is left
/// as it is), else both, where the bytes are 0 exactly when the modules are (0 and 0 clears it).
pub(super) fn memory_of(
    request: &proto::UpdateRecordRequest,
) -> Result<Option<(u64, u32)>, proto::EnrollmentRefusal> {
    match (request.installed_memory_bytes, request.memory_modules) {
        (None, None) => Ok(None),
        (Some(bytes), Some(modules)) if (bytes == 0) == (modules == 0) => {
            Ok(Some((bytes, modules)))
        }
        _ => Err(proto::EnrollmentRefusal::InvalidRequest),
    }
}

/// What the audit line of an update says of the memory it set.
pub(super) fn describe(bytes: u64, modules: u32) -> String {
    if bytes == 0 {
        "installed memory cleared".to_owned()
    } else {
        format!("installed memory {bytes} bytes in {modules} modules")
    }
}

#[cfg(test)]
#[path = "inventory_memory_tests.rs"]
mod tests;
