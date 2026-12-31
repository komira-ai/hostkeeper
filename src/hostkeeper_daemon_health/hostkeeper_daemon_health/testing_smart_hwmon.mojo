# =============================================================================
# testing_smart_hwmon.mojo -- what the tests of the hwmon source share: a scratch root with its chips, and whole records.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/hwmon.rs (`Root`, `set`, `sensor`, `record`, `read`). A test helper:
# no production module imports it. The comparison of records (`describe`, `assert_events`) and the outcomes (`assert_status`,
# `assert_nothing_but`) are `testing_smart`'s.
#
# Deviations from the Rust: a record is compared through `describe` (the generated `HardwareEvent` has no equality); a read and
# the mark it kept are `Taken`.
# =============================================================================

from std.testing import assert_true

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity

from hostkeeper_steps._sys import join, mkdir_p, write_private

from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.hwmon import CODE_THERMAL, SOURCE, HwmonSource
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime NOW: UInt64 = 1_795_662_000
"""The second the tests read at."""


struct Root(Movable):
    """A scratch root with `sys/class/hwmon`."""

    var dir: Scratch
    """The scratch directory, the host's root."""

    def __init__(out self, var dir: Scratch):
        self.dir = dir^

    @staticmethod
    def new(name: String) raises -> Self:
        """A root in a scratch directory `name`, with `sys/class/hwmon`."""
        var dir = Scratch.new(name)
        mkdir_p(dir.join("sys/class/hwmon"))
        return Self(dir^)

    def path(self) -> String:
        """The root."""
        return self.dir.path.copy()

    def chip(self, n: Int, driver: String) raises -> String:
        """The chip `hwmon<n>` of `driver`: its directory."""
        var dir = self.dir.join("sys/class/hwmon/hwmon" + String(n))
        mkdir_p(dir)
        write_private(join(dir, "name"), (driver + "\n").as_bytes())
        return dir^

    def source(self) -> HwmonSource:
        """A source over the root."""
        return HwmonSource(self.path())


def set_value(chip: String, n: Int, what: String, value: String) raises:
    """Writes `temp<n>_<what>` of `chip` as `value`."""
    write_private(join(chip, "temp" + String(n) + "_" + what), (value + "\n").as_bytes())


def sensor(chip: String, n: Int, label: String, input: Int, crit: Int) raises:
    """A sensor `temp<n>` of `chip` labelled `label`, reading `input` against `crit`."""
    set_value(chip, n, "label", label)
    set_value(chip, n, "input", String(input))
    set_value(chip, n, "crit", String(crit))


def hwmon_record(
    event_id: String,
    subject: String,
    state: HardwareEventState,
    message: String,
    raw: String,
    about: String,
    now: UInt64,
) -> HardwareEvent:
    """A record of the source, as the tests compare it whole: a warning, of the thermal component."""
    return HardwareEvent(
        event_id.copy(),
        now,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_THERMAL),
        subject.copy(),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING),
        state,
        String(SOURCE),
        String(CODE_THERMAL),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


struct Taken(Movable):
    """A done, and the mark it kept."""

    var result: SourceRead
    """The read."""
    var kept: String
    """The mark it kept."""

    def __init__(out self, var made: SourceRead, var kept: String):
        self.result = made^
        self.kept = kept^


def take(mut source: HwmonSource, mark: Optional[String], now: UInt64) raises -> Taken:
    """Reads `source` at `now` after `mark`: the done, and the mark it keeps."""
    var done = source.read(mark, now)
    assert_true(Bool(done.mark), "a read that keeps a mark")
    var kept = done.mark.value().copy()
    return Taken(done^, kept^)


def first_take(mut source: HwmonSource, now: UInt64) raises -> Taken:
    """The first read of `source`, at `now`."""
    return take(source, Optional[String](), now)


def then_take(mut source: HwmonSource, kept: String, now: UInt64) raises -> Taken:
    """The read of `source` at `now` after the one that kept `kept`."""
    return take(source, Optional[String](kept.copy()), now)
