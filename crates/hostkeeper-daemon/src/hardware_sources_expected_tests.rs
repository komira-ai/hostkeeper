//! The names the coordinator expects of a host's sources (`hostkeeper_proto::health`'s
//! `EXPECTED_LINUX_SOURCES` and `EXPECTED_MAC_SOURCES`, which `host_not_monitored` is derived from)
//! against the names this daemon's sources report their states by.

use hostkeeper_proto::health::{EXPECTED_LINUX_SOURCES, EXPECTED_MAC_SOURCES};

/// Proves: each expected Linux source is, in order, the BMC's event log, rasdaemon, SMART and the
/// kernel's log, and each expected Mac source the panic reports, `diskutil`, thermal pressure and
/// `system_profiler`, as this daemon names them in `HostHealth.sources`.
///
/// Catches: a source renamed in the daemon and not in the coordinator's list (whose host would
/// never be told not monitored again), or the other way round (every host of the platform told
/// so for good).
#[test]
fn the_expected_sources_are_the_names_the_daemon_reports() {
    assert_eq!(
        EXPECTED_LINUX_SOURCES,
        [
            crate::sel_source::SOURCE,
            crate::rasdaemon::SOURCE,
            crate::smart::SOURCE,
            crate::kernel_log::SOURCE,
        ]
    );
    assert_eq!(
        EXPECTED_MAC_SOURCES,
        [
            crate::mac_panic::PANIC_SOURCE,
            crate::mac_disk::SOURCE,
            crate::mac_thermal::SOURCE,
            crate::mac_health::CAPACITY_SOURCE,
        ]
    );
}
