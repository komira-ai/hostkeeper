# =============================================================================
# testing_ras_events.mojo -- what the tests of `rasdaemon` stand on: the seconds they read at, the rows they insert, the records
# they expect, and the read of a database that must have been read.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/rasdaemon.rs (`found`, `first_read`, `record`, `ids`, `mc`, `shut`, the
# constants `NOW`, `BOOT` and `T1` to `T6`). No production module imports this one.
#
# Deviations from the Rust: a `Reading` and a record are compared as the text `render` of `testing_ras` writes of every field of a
# record (the generated `HardwareEvent` has no equality); `found` gives the `Found` and `mark_of` its mark parsed.
# =============================================================================

from std.testing import assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity, SourceStatus

from hostkeeper_daemon_health.rasdaemon import Found, Reading, SOURCE, read
from hostkeeper_daemon_health.rasdaemon_mark import Mark
from hostkeeper_daemon_health.testing_ras import render

comptime NOW: UInt64 = 1795662000
"""The second the tests read at: a day of the autumn of 2026, 03:00:00 UTC."""
comptime HOUR_NOW: UInt64 = NOW // 3600
"""The hour of `NOW`."""
comptime BOOT: UInt64 = 1795000000
"""When the boot began, before every row of the tests but one."""

comptime T1 = "2026-11-26 01:15:00 +0000"
comptime T1_UNIX: UInt64 = 1795655700
comptime T2 = "2026-11-26 01:20:00 +0000"
comptime T2_UNIX: UInt64 = 1795656000
comptime T3 = "2026-11-26 01:59:59 +0000"
comptime T4 = "2026-11-26 02:10:00 +0000"
comptime T4_UNIX: UInt64 = 1795659000
comptime T5 = "2026-11-26 03:00:12 +0000"
"""In the hour of `NOW`."""
comptime T5_UNIX: UInt64 = 1795662012
comptime T6 = "2026-11-26 03:30:00 +0000"

comptime MEMORY = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime CPU = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime PCIE = HardwareComponent.HARDWARE_COMPONENT_PCIE
comptime DISK = HardwareComponent.HARDWARE_COMPONENT_DISK
comptime INFO = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime WARNING = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime CRITICAL = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL


def record(
    table: String,
    rowid: Int64,
    time: UInt64,
    component: Int,
    severity: Int,
    code: String,
    subject: String,
    message: String,
    raw: String,
) -> HardwareEvent:
    """The record of the row `rowid` of `table` at `time`."""
    return HardwareEvent(
        String(SOURCE) + ":" + table + ":" + String(rowid) + "@" + String(time),
        time,
        False,
        HardwareComponent(component),
        subject,
        HardwareSeverity(severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String(SOURCE),
        code,
        message,
        raw,
        String(),
    )


def assert_events(got: List[HardwareEvent], expect: List[HardwareEvent]) raises:
    """Asserts the records are the records, one by one, every field of each."""
    assert_equal(len(got), len(expect))
    for i in range(len(got)):
        assert_equal(render(got[i]), render(expect[i]))


def ids(events: List[HardwareEvent]) -> List[String]:
    """The `event_id` of each record."""
    var out = List[String]()
    for i in range(len(events)):
        out.append(events[i].event_id.copy())
    return out^


def found(reading: Reading) raises -> Found:
    """The records and the mark of a read that read the database."""
    assert_equal(reading.status.value, SourceStatus.SOURCE_STATUS_OK)
    assert_equal(reading.reason, "")
    assert_true(Bool(reading.found), "a read that read")
    return reading.found.value().copy()


def mark_of(read_found: Found) raises -> Mark:
    """The mark of a read, which is JSON."""
    return Mark.from_json(read_found.mark)


def first_read(path: String) raises -> Found:
    """The first read on a host: no mark."""
    return found(read(path, Optional[String](), BOOT, NOW))


def mc(time: String, count: String, kind: String, label: String) -> String:
    """A row of `mc_event` (the `label` as SQL: quoted, or `NULL`)."""
    return (
        "INSERT INTO mc_event (timestamp, err_count, err_type, err_msg, label, mc, driver_detail) VALUES ('"
        + time
        + "', "
        + count
        + ", '"
        + kind
        + "', 'ecc', "
        + label
        + ", 0, NULL);"
    )


def shut(reading: Reading) -> String:
    """What a read that found nothing says: its status, its reason and whether it holds a read."""
    return String(reading.status.value) + " | " + reading.reason + " | " + String(Bool(reading.found))
