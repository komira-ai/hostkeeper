# =============================================================================
# testing_kernel.mojo -- what the tests of the kernel's log and files stand on: the fixtures read, the lines and records built,
# and the records compared by what they say.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/src/kernel_log_tests.rs and kernel_files_tests.rs (`kmsg_lines`, `lines_of`, `rec`,
# `previous`, `kmsg`, `read`, `check_one`, `check_none`, `brief`, `dump`), written once because a Mojo test program cannot share a
# helper file with another test. Production modules never import this one.
#
# Deviations from the Rust:
#   * A generated record has no equality, so two records are the same when `render_event` writes them alike: every field, in
#     the order of the message.
#   * The fixtures are read from the staged path `fixtures/kernel/<name>` (the BUCK `test_data` of the tests), not included by
#     the compiler.
#   * `check_one` and `check_none` take the numbers of the proto enums (`MEMORY`, `INFO`, ...), which this file names.
# =============================================================================

from std.testing import assert_equal

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity
from hostkeeper_steps._sys import read_file, read_text

from hostkeeper_daemon_health.kernel_classify import classify
from hostkeeper_daemon_health.kernel_log import KernelLine, KmsgRecord, line_id, parse_kmsg

comptime BOOT = "6d3a1c0e-9b2f-4e57-a1c4-2f8e7d6b5a49"
"""The boot the lines of the tests are of."""

comptime BOOT_UNIX: UInt64 = 1_795_600_000
"""When it began."""

comptime MEMORY: Int = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime CPU: Int = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime PCIE: Int = HardwareComponent.HARDWARE_COMPONENT_PCIE
comptime DISK: Int = HardwareComponent.HARDWARE_COMPONENT_DISK
comptime BOARD: Int = HardwareComponent.HARDWARE_COMPONENT_BOARD
comptime INFO: Int = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime WARNING: Int = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime CRITICAL: Int = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL


def fixture(name: String) raises -> String:
    """The text of the kernel fixture `name`, staged at `fixtures/kernel/<name>`."""
    return read_text("fixtures/kernel/" + name)


def fixture_bytes(name: String) raises -> List[UInt8]:
    """The bytes of the kernel fixture `name`."""
    return read_file("fixtures/kernel/" + name)


def bytes_of(text: String) -> List[UInt8]:
    """The bytes of `text`."""
    return List[UInt8](text.as_bytes())


def strs(*items: String) -> List[String]:
    """The strings, as a list."""
    var out = List[String]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def kmsg(seq: UInt64, usec: UInt64, text: String) -> KmsgRecord:
    """The `/dev/kmsg` record `seq` of stamp `usec`."""
    return KmsgRecord(seq, usec, text.copy())


def assert_kmsgs(got: List[KmsgRecord], *want: KmsgRecord) raises:
    """Asserts `got` is the records `want`, each as it is."""
    assert_equal(len(got), len(want))
    for i in range(len(want)):
        assert_equal(got[i], want[i])


def kmsg_lines(text: String) -> List[KernelLine]:
    """The lines of a `/dev/kmsg` fixture, of the boot `BOOT`."""
    var out = List[KernelLine]()
    var records = parse_kmsg(text.as_bytes())
    for i in range(len(records)):
        out.append(KernelLine(String(BOOT), records[i].usec, BOOT_UNIX + records[i].usec // 1_000_000, records[i].text.copy()))
    return out^


def lines_of(texts: List[String]) -> List[KernelLine]:
    """Lines of `BOOT` with the texts given, one second apart."""
    var out = List[KernelLine]()
    for i in range(len(texts)):
        var usec = UInt64(i + 1) * 1_000_000
        out.append(KernelLine(String(BOOT), usec, BOOT_UNIX + usec // 1_000_000, texts[i].copy()))
    return out^


def rec(
    line: KernelLine,
    raw: String,
    component: Int,
    severity: Int,
    subject: String,
    code: String,
    message: String,
) -> HardwareEvent:
    """The record a finding of the first line `line` is, of this boot."""
    return HardwareEvent(
        line_id(line),
        line.time_unix,
        False,
        HardwareComponent(component),
        subject.copy(),
        HardwareSeverity(severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String("journal"),
        code.copy(),
        message.copy(),
        raw.copy(),
        String(),
    )


def previous(var event: HardwareEvent) -> HardwareEvent:
    """`event` marked as of the boot before."""
    event.of_previous_boot = True
    return event^


def render_event(event: HardwareEvent) -> String:
    """Every field of `event`, in the order of the message, on one line."""
    return (
        "id=" + event.event_id
        + " time=" + String(event.time_unix)
        + " previous=" + String(event.of_previous_boot)
        + " component=" + String(event.component.value)
        + " subject=" + event.subject
        + " severity=" + String(event.severity.value)
        + " state=" + String(event.state.value)
        + " source=" + event.source
        + " code=" + event.code
        + " message=" + event.message
        + " raw=" + event.raw
        + " about=" + event.about
    )


def render_events(events: List[HardwareEvent]) -> String:
    """The records of `events`, one to a line."""
    var out = String()
    for i in range(len(events)):
        out += render_event(events[i]) + "\n"
    return out^


def events_of(*items: HardwareEvent) -> List[HardwareEvent]:
    """The records, as a list."""
    var out = List[HardwareEvent]()
    for i in range(len(items)):
        out.append(items[i].copy())
    return out^


def assert_events(got: List[HardwareEvent], want: List[HardwareEvent]) raises:
    """Asserts `got` is the records `want`, field by field."""
    assert_equal(render_events(got), render_events(want))


def brief(events: List[HardwareEvent]) -> String:
    """The subject, code and message of each of `events`, one to a line."""
    var out = String()
    for i in range(len(events)):
        out += events[i].subject + " | " + events[i].code + " | " + events[i].message + "\n"
    return out^


def read(texts: List[String]) -> List[HardwareEvent]:
    """The records of `texts` as lines of one boot."""
    return classify(lines_of(texts), False)


def check_one(
    texts: List[String], component: Int, severity: Int, subject: String, code: String, message: String
) raises:
    """Asserts that `texts` are one record of the current boot, first line `texts[0]`, whose raw text is all of them joined by
    ` | `."""
    var lines = lines_of(texts)
    var raw = String()
    for i in range(len(texts)):
        if i > 0:
            raw += " | "
        raw += texts[i]
    assert_events(classify(lines, False), events_of(rec(lines[0], raw, component, severity, subject, code, message)))


def check_none(texts: List[String]) raises:
    """Asserts that `texts` give no record."""
    assert_equal(len(read(texts)), 0)
