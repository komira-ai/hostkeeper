# =============================================================================
# test_alerts_not_monitored.mojo -- `host_not_monitored` of a host's health (health.mojo).
# =============================================================================
#
# Ports the four tests of crates/hostkeeper-coordinator/src/alerts_not_monitored_tests.rs:
# `each_expected_linux_source_not_read_is_one_warning`, `each_expected_mac_source_not_read_is_one_warning_and_a_reason_is_optional`,
# `a_read_source_an_unknown_status_and_an_unexpected_source_raise_nothing` and `a_health_with_no_sources_says_nothing_of_them`.
# Every one is ported.
#
# New: the expected sources are held to the tokens the daemon reports (`expected_linux_sources`, `expected_mac_sources` of
# health_bounds.mojo, which `host_not_monitored` reads).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import Baseline, FilesystemUse, HardwareEvent, HostHealth, SourceState, SourceStatus
from hostkeeper_proto.operator import AlertKind, AlertSeverity

from hostkeeper_coordinator_alerts.health import HealthAlert, host_not_monitored
from hostkeeper_coordinator_alerts.health_bounds import expected_linux_sources, expected_mac_sources


def _state(source: String, status: Int, reason: String) -> SourceState:
    return SourceState(source.copy(), SourceStatus(status), reason.copy())


def _got(var found: Optional[List[HealthAlert]]) -> List[HealthAlert]:
    """The alerts `found` holds."""
    return found.take()


def _reporting(var sources: List[SourceState]) -> HostHealth:
    """A health that reports `sources` and nothing else."""
    return HostHealth(
        List[HardwareEvent](), Optional[Baseline](), "b7c1", 0, False, sources^, List[FilesystemUse]()
    )


def _is(alert: HealthAlert, source: String, message: String) -> Bool:
    """Whether `alert` is the `host_not_monitored` warning of `source` with `message`, cordoning nothing."""
    return (
        alert.kind.number() == AlertKind.ALERT_KIND_HOST_NOT_MONITORED
        and alert.severity.number() == AlertSeverity.ALERT_SEVERITY_WARNING
        and alert.finding == "not_monitored/" + source
        and alert.message == message
        and not alert.cordons
    )


# Proves: a Linux host of a group whose config package does not carry the tools (no smartmontools, no rasdaemon, no
# `/var/log/journal`), and with no BMC device, is one warning for each of the four sources, in the order the health lists them, each
# with its finding, its status and the daemon's reason in its message, none cordoning; a source it reads (hwmon, sysfs) is none.
# Catches: the kind left off, an expected source dropped from the rule, two sources folded into one alert, a not-monitored host
# cordoned, or a message that loses why.
def test_each_expected_linux_source_not_read_is_one_warning() raises:
    var unsupported = SourceStatus.SOURCE_STATUS_UNSUPPORTED
    var unreadable = SourceStatus.SOURCE_STATUS_UNREADABLE
    var ok = SourceStatus.SOURCE_STATUS_OK
    var sources = List[SourceState]()
    sources.append(_state("smart", unsupported, "smartctl is not installed"))
    sources.append(_state("hwmon", ok, ""))
    sources.append(_state("rasdaemon", unsupported, "no rasdaemon database"))
    sources.append(_state("journal", unsupported, "no persistent journal"))
    sources.append(_state("sysfs", ok, ""))
    sources.append(_state("sel", unreadable, "/dev/ipmi0 does not answer"))
    var found = host_not_monitored(_reporting(sources^))
    assert_true(Bool(found))
    var alerts = found.take()
    assert_equal(len(alerts), 4)
    assert_true(_is(alerts[0], "smart", "smart is not monitored, unsupported: smartctl is not installed"))
    assert_true(_is(alerts[1], "rasdaemon", "rasdaemon is not monitored, unsupported: no rasdaemon database"))
    assert_true(_is(alerts[2], "journal", "journal is not monitored, unsupported: no persistent journal"))
    assert_true(_is(alerts[3], "sel", "sel is not monitored, unreadable: /dev/ipmi0 does not answer"))


# Proves: each expected source of a Mac not read is one warning, and one with no reason says its status alone.
# Catches: the Mac's sources left out of the rule, and a message that ends in a dangling colon.
def test_each_expected_mac_source_not_read_is_one_warning_and_a_reason_is_optional() raises:
    var sources = List[SourceState]()
    var macs = expected_mac_sources()
    for i in range(len(macs)):
        sources.append(_state(macs[i], SourceStatus.SOURCE_STATUS_UNREADABLE, ""))
    sources.append(_state("diskutil", SourceStatus.SOURCE_STATUS_UNSUPPORTED, "disk0 reports no SMART status"))
    var alerts = _got(host_not_monitored(_reporting(sources^)))
    assert_equal(len(alerts), 5)
    assert_true(_is(alerts[0], "panic", "panic is not monitored, unreadable"))
    assert_true(_is(alerts[1], "diskutil", "diskutil is not monitored, unreadable"))
    assert_true(_is(alerts[2], "thermal", "thermal is not monitored, unreadable"))
    assert_true(_is(alerts[3], "system_profiler", "system_profiler is not monitored, unreadable"))
    assert_true(
        _is(alerts[4], "diskutil", "diskutil is not monitored, unsupported: disk0 reports no SMART status")
    )


# Proves: a host that reads every expected source is no alert, and so is a source of no status, one of a status this release does not
# know (a later daemon's), and one the host is not expected to have (hwmon, the kernel's files, SMBIOS, a name no daemon gives)
# whatever its status; such a health still says the host's sources (an empty list, which ends the alerts it had).
# Catches: a read source raised, an unknown status read as not monitored, and a source the design does not expect (a virtual machine's
# SMBIOS) raising an alert on every host that lacks it.
def test_a_read_source_an_unknown_status_and_an_unexpected_source_raise_nothing() raises:
    var sources = List[SourceState]()
    var linux = expected_linux_sources()
    for i in range(len(linux)):
        sources.append(_state(linux[i], SourceStatus.SOURCE_STATUS_OK, ""))
    var macs = expected_mac_sources()
    for i in range(len(macs)):
        sources.append(_state(macs[i], SourceStatus.SOURCE_STATUS_OK, ""))
    sources.append(_state("smart", SourceStatus.SOURCE_STATUS_UNSPECIFIED, "said nothing"))
    sources.append(_state("rasdaemon", 9, "a later status"))
    var unexpected = List[String]()
    unexpected.append("hwmon")
    unexpected.append("sysfs")
    unexpected.append("smbios")
    unexpected.append("shutdown")
    unexpected.append("SMART")
    unexpected.append("smart ")
    for i in range(len(unexpected)):
        sources.append(_state(unexpected[i], SourceStatus.SOURCE_STATUS_UNSUPPORTED, "not here"))
        sources.append(_state(unexpected[i], SourceStatus.SOURCE_STATUS_UNREADABLE, "cannot read"))
    var found = host_not_monitored(_reporting(sources^))
    assert_true(Bool(found))
    assert_equal(len(found.take()), 0)


# Proves: a health that lists no source (an older daemon's, or a heartbeat that left the sources out to keep its bound) says nothing of
# them: no list, not an empty one.
# Catches: a heartbeat over its bound read as every source monitored, which would end and raise the host's alerts again at each such
# heartbeat.
def test_a_health_with_no_sources_says_nothing_of_them() raises:
    assert_false(Bool(host_not_monitored(_reporting(List[SourceState]()))))


# Proves: the sources a Linux host is expected to have are the four the daemon reads, in the order of the design, and a Mac's the four
# it reads.
# Catches: a source renamed in one place only, which would silence (or invent) an alert for every host.
def test_the_expected_sources_are_the_ones_the_daemons_report() raises:
    assert_equal(expected_linux_sources(), ["sel", "rasdaemon", "smart", "journal"])
    assert_equal(expected_mac_sources(), ["panic", "diskutil", "thermal", "system_profiler"])


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
