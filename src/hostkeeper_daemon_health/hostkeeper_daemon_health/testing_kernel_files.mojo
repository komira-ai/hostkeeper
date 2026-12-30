# =============================================================================
# testing_kernel_files.mojo -- what the tests of the kernel's files stand on: the records of a taint flag, a remount and a pstore
# dump built whole, and the mounts and dumps they read.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/src/kernel_files_tests.rs (`taint_record`, `sda1`, `mount`, `asserted_record`,
# `deasserted_record`, `dump`, `pstore_record`), written once because a Mojo test program cannot share a helper file with another
# test. Production modules never import this one; the comparison of records is `testing_kernel.assert_events`.
#
# Deviations from the Rust: `RemountMark` has no equality, so a mark is compared by `mark_text`, which writes it as one line.
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity

from hostkeeper_daemon_health.kernel_files import Dump, Ext4Errors, Mount, RemountMark, taint_flags
from hostkeeper_daemon_health.kernel_log import digest8

comptime RW = "/dev/sda1 /data ext4 rw,relatime 0 0\n"
"""A mount table whose one filesystem is writable."""

comptime RO = "/dev/sda1 /data ext4 ro,relatime 0 0\n"
"""The same, read-only."""


def bit(n: Int) -> UInt64:
    """The bit `n` of a taint word."""
    return UInt64(1) << UInt64(n)


def dump(name: String, mtime: UInt64, text: String) -> Dump:
    """The dump `name` written at `mtime`."""
    return Dump(name.copy(), mtime, text.copy())


def sysfs_event(
    event_id: String,
    time_unix: UInt64,
    previous: Bool,
    component: Int,
    subject: String,
    severity: Int,
    state: Int,
    code: String,
    message: String,
    raw: String,
    about: String,
) -> HardwareEvent:
    """A record of the source `sysfs`."""
    return HardwareEvent(
        event_id.copy(),
        time_unix,
        previous,
        HardwareComponent(component),
        subject.copy(),
        HardwareSeverity(severity),
        HardwareEventState(state),
        String("sysfs"),
        code.copy(),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


def taint_record(letter: String, code: String, tainted: UInt64) -> HardwareEvent:
    """The record of the taint flag `letter`, read in the boot `boot1` at 500."""
    var flags = taint_flags()
    var found = 0
    for i in range(len(flags)):
        if flags[i].letter == letter:
            found = i
    var subject = String("CPU")
    if letter == "B":
        subject = String("memory")
    return sysfs_event(
        "sysfs:taint:boot1:" + letter,
        500,
        False,
        flags[found].component,
        subject,
        flags[found].severity,
        HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
        code,
        flags[found].message,
        "/proc/sys/kernel/tainted: " + String(tainted),
        String(),
    )


def sda1(count: UInt64, last_error_unix: UInt64) -> Ext4Errors:
    """The error counter of `sda1`."""
    return Ext4Errors(String("sda1"), count, last_error_unix)


def mount(device: String, point: String, kind: String, options: String) -> Mount:
    """The mount `device` at `point`, as its mount table line says."""
    var parts = options.split(",")
    return Mount(
        device.copy(),
        point.copy(),
        String(parts[0]) == "ro",
        device + " " + point + " " + kind + " " + options + " 0 0",
    )


def mount_text(mounts: List[Mount]) -> String:
    """The mounts of `mounts`, one to a line, every field."""
    var out = String()
    for i in range(len(mounts)):
        out += (
            mounts[i].device + " | " + mounts[i].point + " | " + String(mounts[i].read_only) + " | " + mounts[i].line + "\n"
        )
    return out^


def mark_text(mark: RemountMark) -> String:
    """What `mark` holds, as one line: its writable points, then each assertion."""
    var out = String("writable:")
    for i in range(len(mark.writable)):
        out += " " + mark.writable[i]
    out += "; read_only:"
    for i in range(len(mark.read_only)):
        out += " " + mark.read_only[i].point + "=" + mark.read_only[i].event_id + "/" + mark.read_only[i].subject
    return out^


def asserted_record(now: UInt64) -> HardwareEvent:
    """The assertion of `/data` read-only on `sda1`, read at `now` in the boot `boot1`."""
    return sysfs_event(
        "sysfs:ro:boot1:" + digest8("/data") + ":" + String(now),
        now,
        False,
        HardwareComponent.HARDWARE_COMPONENT_DISK,
        "sda1",
        HardwareSeverity.HARDWARE_SEVERITY_CRITICAL,
        HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
        "filesystem_read_only",
        "/data (sda1) was remounted read-only",
        "/dev/sda1 /data ext4 ro,relatime 0 0",
        String(),
    )


def deasserted_record(now: UInt64, assertion_now: UInt64, message: String, raw: String) -> HardwareEvent:
    """The deassertion, at `now`, of the assertion made at `assertion_now`."""
    var about = asserted_record(assertion_now).event_id.copy()
    return sysfs_event(
        about + ":end",
        now,
        False,
        HardwareComponent.HARDWARE_COMPONENT_DISK,
        "sda1",
        HardwareSeverity.HARDWARE_SEVERITY_INFO,
        HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
        "filesystem_read_only",
        message,
        raw,
        about,
    )


def pstore_record(dumped: Dump, previous: Bool, severity: Int, code: String, message: String, raw: String) -> HardwareEvent:
    """The record of `dump`, whole."""
    return sysfs_event(
        "sysfs:pstore:" + String(dumped.mtime) + ":" + digest8(dumped.name),
        dumped.mtime,
        previous,
        HardwareComponent.HARDWARE_COMPONENT_BOARD,
        "board",
        severity,
        HardwareEventState.HARDWARE_EVENT_STATE_EVENT,
        code,
        message,
        raw,
        String(),
    )
