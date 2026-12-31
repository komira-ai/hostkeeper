//! `host_not_monitored` of a host's health (`alerts_health.rs`): which sources raise it (an
//! expected one unsupported or unreadable), which never do (one read, one of no status or of a
//! status this release does not know, one the host is not expected to have), its exact finding
//! and message, no cordon, and no word from a health that lists no source.

use hostkeeper_proto::health::{EXPECTED_LINUX_SOURCES, EXPECTED_MAC_SOURCES};
use hostkeeper_proto::hostkeeper::agent::v1 as agent;
use hostkeeper_proto::hostkeeper::operator::v1 as proto;

use super::{HealthAlert, host_not_monitored};

/// The state of `source`: `status`, for `reason`.
fn state(source: &str, status: agent::SourceStatus, reason: &str) -> agent::SourceState {
    agent::SourceState {
        source: source.to_owned(),
        status: status.into(),
        reason: reason.to_owned(),
    }
}

/// A health that reports `sources` and nothing else.
fn reporting(sources: Vec<agent::SourceState>) -> agent::HostHealth {
    agent::HostHealth {
        boot_id: "b7c1".to_owned(),
        sources,
        ..agent::HostHealth::default()
    }
}

/// The `host_not_monitored` alert of `source` with `message`.
fn not_monitored(source: &str, message: &str) -> HealthAlert {
    HealthAlert {
        kind: proto::AlertKind::HostNotMonitored,
        severity: proto::AlertSeverity::Warning,
        finding: format!("not_monitored/{source}"),
        message: message.to_owned(),
        cordons: false,
    }
}

/// Proves: a Linux host of a group whose config package does not carry the tools (no
/// smartmontools, no rasdaemon, no `/var/log/journal`), and with no BMC device, is one warning for
/// each of the four sources, in the order the health lists them, each with its finding, its status
/// and the daemon's reason in its message, none cordoning; a source it reads (hwmon, sysfs) is
/// none.
///
/// Catches: the kind left off, an expected source dropped from the rule, two sources folded into
/// one alert, a not-monitored host cordoned, or a message that loses why.
#[test]
fn each_expected_linux_source_not_read_is_one_warning() {
    use agent::SourceStatus::{Ok, Unreadable, Unsupported};
    let health = reporting(vec![
        state("smart", Unsupported, "smartctl is not installed"),
        state("hwmon", Ok, ""),
        state("rasdaemon", Unsupported, "no rasdaemon database"),
        state("journal", Unsupported, "no persistent journal"),
        state("sysfs", Ok, ""),
        state("sel", Unreadable, "/dev/ipmi0 does not answer"),
    ]);
    assert_eq!(
        host_not_monitored(&health),
        Some(vec![
            not_monitored(
                "smart",
                "smart is not monitored, unsupported: smartctl is not installed"
            ),
            not_monitored(
                "rasdaemon",
                "rasdaemon is not monitored, unsupported: no rasdaemon database"
            ),
            not_monitored(
                "journal",
                "journal is not monitored, unsupported: no persistent journal"
            ),
            not_monitored(
                "sel",
                "sel is not monitored, unreadable: /dev/ipmi0 does not answer"
            ),
        ])
    );
}

/// Proves: each expected source of a Mac not read is one warning, and one with no reason says its
/// status alone.
///
/// Catches: the Mac's sources left out of the rule, and a message that ends in a dangling colon.
#[test]
fn each_expected_mac_source_not_read_is_one_warning_and_a_reason_is_optional() {
    use agent::SourceStatus::{Unreadable, Unsupported};
    let health = reporting(
        EXPECTED_MAC_SOURCES
            .iter()
            .map(|source| state(source, Unreadable, ""))
            .chain([state(
                "diskutil",
                Unsupported,
                "disk0 reports no SMART status",
            )])
            .collect(),
    );
    assert_eq!(
        host_not_monitored(&health),
        Some(vec![
            not_monitored("panic", "panic is not monitored, unreadable"),
            not_monitored("diskutil", "diskutil is not monitored, unreadable"),
            not_monitored("thermal", "thermal is not monitored, unreadable"),
            not_monitored(
                "system_profiler",
                "system_profiler is not monitored, unreadable"
            ),
            not_monitored(
                "diskutil",
                "diskutil is not monitored, unsupported: disk0 reports no SMART status"
            ),
        ])
    );
}

/// Proves: a host that reads every expected source is no alert, and so is a source of no status,
/// one of a status this release does not know (a later daemon's), and one the host is not expected
/// to have (hwmon, the kernel's files, SMBIOS, a name no daemon gives) whatever its status; such a
/// health still says the host's sources (an empty list, which ends the alerts it had).
///
/// Catches: a read source raised, an unknown status read as not monitored, and a source the design
/// does not expect (a virtual machine's SMBIOS) raising an alert on every host that lacks it.
#[test]
fn a_read_source_an_unknown_status_and_an_unexpected_source_raise_nothing() {
    use agent::SourceStatus::{Ok, Unreadable, Unspecified, Unsupported};
    let mut sources: Vec<agent::SourceState> = EXPECTED_LINUX_SOURCES
        .iter()
        .chain(EXPECTED_MAC_SOURCES.iter())
        .map(|source| state(source, Ok, ""))
        .collect();
    sources.push(state("smart", Unspecified, "said nothing"));
    sources.push(agent::SourceState {
        status: 9,
        ..state("rasdaemon", Ok, "a later status")
    });
    for source in ["hwmon", "sysfs", "smbios", "shutdown", "SMART", "smart "] {
        sources.push(state(source, Unsupported, "not here"));
        sources.push(state(source, Unreadable, "cannot read"));
    }
    assert_eq!(host_not_monitored(&reporting(sources)), Some(Vec::new()));
}

/// Proves: a health that lists no source (an older daemon's, or a heartbeat that left the sources
/// out to keep its bound) says nothing of them: no list, not an empty one.
///
/// Catches: a heartbeat over its bound read as every source monitored, which would end and raise
/// the host's alerts again at each such heartbeat.
#[test]
fn a_health_with_no_sources_says_nothing_of_them() {
    assert_eq!(host_not_monitored(&reporting(Vec::new())), None);
}
