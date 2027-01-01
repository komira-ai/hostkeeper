# =============================================================================
# mac_thermal.mojo -- a Mac's thermal pressure: one sample every minute, judged by a rule over a small mark.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_thermal.rs (docs/host-health-alerts.md sections 3.2, 4.2 and 4.5): the source
# `SOURCE`, one sample every `THERMAL_EVERY_SECS` by `ThermalSource` on a worker of its own (`hardware_sources`), judged by the
# pure rule `judge`.
#
# **A sample.** `PMSET -g therm` (`pmset_argv`, no root needed) says whether macOS limits the machine for heat (`parse_pmset`): a
# thermal or performance warning level above 0, or a CPU speed or scheduler limit under 100. A machine it does not limit is at
# `nominal`, and nothing else is run. One it limits is measured by `POWERMETRICS --samplers thermal -n 1` (`powermetrics_argv`),
# whose `Current pressure level` is the sample (`parse_powermetrics`); `powermetrics` runs at most once every
# `POWERMETRICS_EVERY_SECS`, and a sample within that time of its last run takes what that run gave: its level, or, when it
# failed, its reason (so a `powermetrics` that fails is not run again every minute). Each program runs through a `CommandRunner`
# with a fixed argument list, its output capped, killed at `TOOL_DEADLINE_MS`.
#
# **The rule** (`judge`, over the mark `ThermalMark`, JSON):
#   * `HEAVY_SAMPLES` samples in a row at `heavy` or worse give an `asserted` record `CODE_PRESSURE` (component `thermal`, subject
#     `SUBJECT`): a warning, or critical when one of them was at `trapping` or `sleeping`. A `moderate` or `nominal` sample starts
#     the count again.
#   * While a warning is asserted, a sample at `trapping` or worse gives a second `asserted` record, critical, about the first,
#     which it stands for from then on.
#   * Samples at `nominal` for `NOMINAL_SECS` (from the first of them to the one being judged) end the assertion with a
#     `deasserted` record about it, at its severity, so a queue that folds `info` records never loses it. A sample that is not
#     `nominal` starts that time again.
# A record's `event_id` is `thermal:<level>:<second>` (the level of the sample that asserted) or `thermal:nominal:<second>`; its
# `raw` what the programs printed of it, as one line.
#
# **The source's state**: `ok` when it sampled; `unreadable`, with its reason and the mark kept (no sample: the counts go on from
# where they were), when `pmset` or `powermetrics` does not run or exit 0, or prints nothing this module reads.
#
# Deviations from the Rust:
#   * `ThermalSource` is generic over one `CommandRunner` whose argv carries the program (`pmset_argv`, `powermetrics_argv`), where
#     the Rust holds a `Launchctl` for each program; `mac_health.for_host` gives it a `ProcessRunner`.
#   * `Pressure` is a small integer type with the levels as constants, ordered as the Rust enum is; `parse_pmset` and
#     `parse_powermetrics` raise the reason where the Rust returns `Err`.
#   * The mark is `ThermalMark.to_json` and `ThermalMark.from_text`, written in the order serde writes it (`heavy`, `worst`,
#     `nominal_since`, `asserted`, `null` for what is not there, the level as its lower-case word) and read as serde reads it: a
#     key it does not know is passed over, a key named twice, a value of the wrong type or a word it does not know make the mark
#     no mark (the rule starts again).
#
# Not ported: none.
# =============================================================================

from json import JsonValue, parse_json_value, write_json_string, write_u64_dec

from hostkeeper_config.debug_text import debug_str
from hostkeeper_observe.ports import CommandRunner
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    SourceStatus,
)
from hostkeeper_steps._text import trim

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.health_bounds import MAX_EVENT_ID, MAX_MESSAGE, MAX_RAW, cut
from hostkeeper_daemon_health.kernel_text import contains, lines, lower_ascii, parse_u64, split_once
from hostkeeper_daemon_health.mac_json import member, present, reject_duplicates, uint_of
from hostkeeper_daemon_health.mac_run import run_text

comptime SOURCE = "thermal"
"""The source's token."""

comptime PMSET = "/usr/bin/pmset"
"""The program that says whether macOS limits the machine for heat."""

comptime POWERMETRICS = "/usr/bin/powermetrics"
"""The program that measures the thermal pressure."""

comptime THERMAL_EVERY_SECS: UInt64 = 60
"""The seconds between two samples."""

comptime POWERMETRICS_EVERY_SECS: UInt64 = 5 * 60
"""The fewest seconds between two runs of `POWERMETRICS`."""

comptime HEAVY_SAMPLES: UInt32 = 5
"""How many samples in a row at `heavy` or worse assert the condition."""

comptime NOMINAL_SECS: UInt64 = 10 * 60
"""How long the samples must stay `nominal` to end it, seconds."""

comptime CODE_PRESSURE = "thermal_pressure"
"""The code of the source's records."""

comptime SUBJECT = "thermal pressure"
"""The subject of the source's records: the whole machine, which macOS limits as one."""

comptime PRESSURE_LINE = "Current pressure level:"
"""The start of the line of `POWERMETRICS` that gives the level."""


def pmset_argv() -> List[String]:
    """`pmset -g therm`, the program first."""
    var out = List[String]()
    out.append(String(PMSET))
    out.append("-g")
    out.append("therm")
    return out^


def powermetrics_argv() -> List[String]:
    """`powermetrics --samplers thermal -n 1`: the thermal sampler, one sample, the program first."""
    var out = List[String]()
    out.append(String(POWERMETRICS))
    out.append("--samplers")
    out.append("thermal")
    out.append("-n")
    out.append("1")
    return out^


struct Pressure(Comparable, ImplicitlyCopyable, Movable):
    """A thermal pressure level, as macOS names them, the least first."""

    comptime NOMINAL = Pressure(0)
    comptime MODERATE = Pressure(1)
    comptime HEAVY = Pressure(2)
    comptime TRAPPING = Pressure(3)
    comptime SLEEPING = Pressure(4)

    var _level: Int

    def __init__(out self, level: Int):
        self._level = level

    def __eq__(self, other: Self) -> Bool:
        return self._level == other._level

    def __ne__(self, other: Self) -> Bool:
        return self._level != other._level

    def __lt__(self, other: Self) -> Bool:
        return self._level < other._level

    def __le__(self, other: Self) -> Bool:
        return self._level <= other._level

    def __gt__(self, other: Self) -> Bool:
        return self._level > other._level

    def __ge__(self, other: Self) -> Bool:
        return self._level >= other._level

    @staticmethod
    def from_word(word: String) -> Optional[Pressure]:
        """The level `word` names, in any case; none for a word this release does not know."""
        var lower = lower_ascii(word)
        for level in range(5):
            if Pressure(level).word() == lower:
                return Optional[Pressure](Pressure(level))
        return Optional[Pressure]()

    def word(self) -> String:
        """Its word, lower case."""
        if self._level == 0:
            return "nominal"
        if self._level == 1:
            return "moderate"
        if self._level == 2:
            return "heavy"
        if self._level == 3:
            return "trapping"
        return "sleeping"

    def severity(self) -> Int:
        """The severity of a condition at this level: critical at `trapping` and `sleeping`."""
        if self >= Pressure.TRAPPING:
            return HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
        return HardwareSeverity.HARDWARE_SEVERITY_WARNING


struct Therm(Copyable, Movable):
    """What `pmset -g therm` says."""

    var limited: Bool
    """Whether macOS limits the machine for heat."""
    var lines: String
    """The lines read, trimmed and joined by `; `."""

    def __init__(out self, limited: Bool, lines: String):
        self.limited = limited
        self.lines = lines.copy()


def _gauge_limits(warning_level: Bool, value: UInt64) -> Bool:
    """Whether `value` of a gauge (a warning level, or a limit in percent) says macOS limits the machine."""
    if warning_level:
        return value >= 1
    return value < 100


def parse_pmset(text: String) raises -> Therm:
    """Reads what `pmset -g therm` printed: the lines `<Thermal|Performance> warning level set to <n>.` (a level above 0 limits),
    `CPU_Speed_Limit = <n>` and `CPU_Scheduler_Limit = <n>` (under 100 limits), and the notes that no warning level has been
    recorded. Raises why it gives no answer: none of those lines, or one whose number does not read."""
    var limited = False
    var kept = List[String]()
    for raw in lines(text):
        var line = trim(raw)
        var number = Optional[String]()
        var warning_level = False
        if line.endswith("."):
            var rest = String(line[byte = 0 : line.byte_length() - 1])
            var split = split_once(rest, " warning level set to ")
            if split:
                number = Optional[String](split.value().after.copy())
                warning_level = True
        if not number:
            var split = split_once(line, "=")
            if split:
                var key = trim(split.value().before)
                if key == "CPU_Speed_Limit" or key == "CPU_Scheduler_Limit":
                    number = Optional[String](split.value().after.copy())
        var noted = line.startswith("Note: No ") and contains(line, " warning level ")
        if number:
            var value = parse_u64(trim(number.value()))
            if not value:
                raise Error("pmset printed " + debug_str(line) + ", which has no number")
            limited = limited or _gauge_limits(warning_level, value.value())
        elif not noted:
            continue
        kept.append(line^)
    if len(kept) == 0:
        raise Error("pmset printed no thermal state")
    var joined = String()
    for i in range(len(kept)):
        if i > 0:
            joined += "; "
        joined += kept[i]
    return Therm(limited, joined)


def parse_powermetrics(text: String) raises -> Pressure:
    """Reads the level of what `powermetrics --samplers thermal` printed: its line `PRESSURE_LINE`. Raises why it gives no
    level: no such line, or a word this release does not know."""
    var word = String()
    var found = False
    for raw in lines(text):
        var line = trim(raw)
        if line.startswith(PRESSURE_LINE):
            word = trim(String(line[byte = PRESSURE_LINE.byte_length() : line.byte_length()]))
            found = True
            break
    if not found:
        raise Error("powermetrics printed no pressure level")
    var level = Pressure.from_word(word)
    if not level:
        raise Error("powermetrics printed the level " + debug_str(word))
    return level.value()


struct Assertion(Copyable, Equatable, Movable):
    """The open condition."""

    var event_id: String
    """Its last `asserted` record's `event_id`."""
    var critical: Bool
    """Whether it is critical."""

    def __init__(out self, event_id: String, critical: Bool):
        self.event_id = event_id.copy()
        self.critical = critical

    def __eq__(self, other: Self) -> Bool:
        return self.event_id == other.event_id and self.critical == other.critical

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct ThermalMark(Copyable, Equatable, Movable):
    """What the rule keeps between samples."""

    var heavy: UInt32
    """The samples in a row at `heavy` or worse."""
    var worst: Optional[Pressure]
    """The worst of them; none when there are none."""
    var nominal_since: Optional[UInt64]
    """When the samples in a row at `nominal` began; none when the last sample was not."""
    var asserted: Optional[Assertion]
    """The open condition; none when none is."""

    def __init__(out self):
        self.heavy = 0
        self.worst = Optional[Pressure]()
        self.nominal_since = Optional[UInt64]()
        self.asserted = Optional[Assertion]()

    def __eq__(self, other: Self) -> Bool:
        if self.heavy != other.heavy:
            return False
        if Bool(self.worst) != Bool(other.worst) or (self.worst and self.worst.value() != other.worst.value()):
            return False
        if Bool(self.nominal_since) != Bool(other.nominal_since):
            return False
        if self.nominal_since and self.nominal_since.value() != other.nominal_since.value():
            return False
        if Bool(self.asserted) != Bool(other.asserted):
            return False
        return not self.asserted or self.asserted.value() == other.asserted.value()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def to_json(self) -> String:
        """The mark as the text the source keeps it as, as serde writes it."""
        var buf = List[UInt8]()
        buf.extend(String('{"heavy":').as_bytes())
        write_u64_dec(buf, UInt64(self.heavy))
        buf.extend(String(',"worst":').as_bytes())
        if self.worst:
            write_json_string(buf, self.worst.value().word())
        else:
            buf.extend(String("null").as_bytes())
        buf.extend(String(',"nominal_since":').as_bytes())
        if self.nominal_since:
            write_u64_dec(buf, self.nominal_since.value())
        else:
            buf.extend(String("null").as_bytes())
        buf.extend(String(',"asserted":').as_bytes())
        if self.asserted:
            buf.extend(String('{"event_id":').as_bytes())
            write_json_string(buf, self.asserted.value().event_id)
            buf.extend(String(',"critical":').as_bytes())
            buf.extend(String("true" if self.asserted.value().critical else "false").as_bytes())
            buf.append(UInt8(ord("}")))
        else:
            buf.extend(String("null").as_bytes())
        buf.append(UInt8(ord("}")))
        return String(unsafe_from_utf8=Span(buf))

    @staticmethod
    def parse(text: String) raises -> Self:
        """The mark `text` holds; raises when it is not a mark."""
        var doc = parse_json_value(text)
        if not doc.is_object():
            raise Error("a mark is an object")
        var names = List[String]()
        names.append("heavy")
        names.append("worst")
        names.append("nominal_since")
        names.append("asserted")
        reject_duplicates(doc, names)
        var out = Self()
        var heavy = present(doc, "heavy")
        if heavy:
            var count = uint_of(heavy.value())
            if not count or count.value() > UInt64(UInt32.max):
                raise Error("heavy is a count")
            out.heavy = UInt32(count.value())
        var worst = member(doc, "worst")
        if not worst.is_null():
            var level = Pressure.from_word(worst.as_string())
            if not level or lower_ascii(worst.as_string()) != worst.as_string():
                raise Error("worst is a level")
            out.worst = level^
        var since = member(doc, "nominal_since")
        if not since.is_null():
            var seconds = uint_of(since)
            if not seconds:
                raise Error("nominal_since is a time")
            out.nominal_since = seconds^
        var asserted = member(doc, "asserted")
        if not asserted.is_null():
            if not asserted.is_object():
                raise Error("asserted is an object")
            var inner = List[String]()
            inner.append("event_id")
            inner.append("critical")
            reject_duplicates(asserted, inner)
            var open = Assertion(String(), False)
            var id = present(asserted, "event_id")
            if id:
                open.event_id = id.value().as_string()
            var critical = present(asserted, "critical")
            if critical:
                open.critical = critical.value().as_bool()
            out.asserted = Optional[Assertion](open^)
        return out^

    @staticmethod
    def from_text(text: Optional[String]) -> Self:
        """The mark `text` holds; the empty mark when there is none or it is not a mark."""
        if text:
            try:
                return Self.parse(text.value())
            except:
                pass
        return Self()


def _record(
    event_id: String, now: UInt64, severity: Int, state: Int, message: String, raw: String, about: String
) -> HardwareEvent:
    """One record of the thermal pressure."""
    return HardwareEvent(
        cut(event_id, MAX_EVENT_ID),
        now,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_THERMAL),
        String(SUBJECT),
        HardwareSeverity(severity),
        HardwareEventState(state),
        String(SOURCE),
        String(CODE_PRESSURE),
        cut(message, MAX_MESSAGE),
        cut(raw, MAX_RAW),
        about.copy(),
    )


def judge(mut mark: ThermalMark, level: Pressure, raw: String, now: UInt64) -> List[HardwareEvent]:
    """Judges the sample `level`, taken at `now` and printed as `raw`, against `mark` (the module's header): the records, with
    `mark` moved on."""
    var events = List[HardwareEvent]()
    if level == Pressure.NOMINAL:
        mark.heavy = 0
        mark.worst = Optional[Pressure]()
        if not mark.nominal_since:
            mark.nominal_since = Optional[UInt64](now)
        var since = mark.nominal_since.value()
        var elapsed = UInt64(0)
        if now > since:
            elapsed = now - since
        if elapsed >= NOMINAL_SECS and mark.asserted:
            var open = mark.asserted.take()
            var severity = HardwareSeverity.HARDWARE_SEVERITY_WARNING
            if open.critical:
                severity = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
            events.append(
                _record(
                    String(SOURCE) + ":nominal:" + String(now),
                    now,
                    severity,
                    HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED,
                    "Thermal pressure back to nominal for " + String(NOMINAL_SECS // 60) + " minutes",
                    raw,
                    open.event_id,
                )
            )
        return events^
    mark.nominal_since = Optional[UInt64]()
    if level < Pressure.HEAVY:
        mark.heavy = 0
        mark.worst = Optional[Pressure]()
        return events^
    if mark.heavy < UInt32.max:
        mark.heavy += 1
    var worst = level
    if mark.worst and mark.worst.value() > level:
        worst = mark.worst.value()
    mark.worst = Optional[Pressure](worst)
    if not mark.asserted and mark.heavy >= HEAVY_SAMPLES:
        var id = cut(String(SOURCE) + ":" + level.word() + ":" + String(now), MAX_EVENT_ID)
        events.append(
            _record(
                id,
                now,
                worst.severity(),
                HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
                "Thermal pressure "
                + Pressure.HEAVY.word()
                + " or worse for "
                + String(mark.heavy)
                + " samples in a row, at worst "
                + worst.word(),
                raw,
                String(),
            )
        )
        mark.asserted = Optional[Assertion](Assertion(id, worst >= Pressure.TRAPPING))
    elif mark.asserted and not mark.asserted.value().critical and level >= Pressure.TRAPPING:
        var about = mark.asserted.value().event_id.copy()
        var id = cut(String(SOURCE) + ":" + level.word() + ":" + String(now), MAX_EVENT_ID)
        events.append(
            _record(
                id,
                now,
                HardwareSeverity.HARDWARE_SEVERITY_CRITICAL,
                HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED,
                "Thermal pressure now " + level.word(),
                raw,
                about,
            )
        )
        mark.asserted = Optional[Assertion](Assertion(id, True))
    return events^


struct _Measured(Copyable, Movable):
    """When `powermetrics` last ran, and the level it gave or why it gave none."""

    var at: UInt64
    var level: Pressure
    var why: Optional[String]
    """Why it gave no level; none when it gave one."""

    def __init__(out self, at: UInt64, level: Pressure, why: Optional[String]):
        self.at = at
        self.level = level
        self.why = why.copy()


struct _Sample(Movable):
    var level: Pressure
    var raw: String

    def __init__(out self, level: Pressure, var raw: String):
        self.level = level
        self.raw = raw^


struct ThermalSource[R: CommandRunner](HardwareSource, Movable):
    """The thermal pressure, through `pmset` and `powermetrics`."""

    var runner: Self.R
    """What runs both programs, the program first in each argv."""
    var measured: Optional[_Measured]
    """When `powermetrics` last ran; none before it ran."""

    def __init__(out self, var runner: Self.R):
        """The pressure `pmset` and `powermetrics` (the programs `pmset_argv` and `powermetrics_argv` name) print."""
        self.runner = runner^
        self.measured = Optional[_Measured]()

    def name(self) -> String:
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        return THERMAL_EVERY_SECS

    def _sample(mut self, now: UInt64) raises -> _Sample:
        """The sample at `now` and its `raw` line; raises why there is none."""
        var therm = parse_pmset(run_text(self.runner, pmset_argv(), "pmset"))
        if not therm.limited:
            return _Sample(Pressure.NOMINAL, therm.lines.copy())
        var recent = False
        if self.measured:
            recent = now >= self.measured.value().at and now - self.measured.value().at < POWERMETRICS_EVERY_SECS
        if not recent:
            var measured = _Measured(now, Pressure.NOMINAL, Optional[String]())
            try:
                measured.level = parse_powermetrics(run_text(self.runner, powermetrics_argv(), "powermetrics"))
            except e:
                measured.why = Optional[String](String(e))
            self.measured = Optional[_Measured](measured^)
        if self.measured.value().why:
            raise Error(self.measured.value().why.value())
        var level = self.measured.value().level
        return _Sample(level, therm.lines + "; " + String(PRESSURE_LINE) + " " + level.word())

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        var sample: _Sample
        try:
            sample = self._sample(now_unix)
        except e:
            return SourceRead.unreadable(String(e))
        var before = ThermalMark.from_text(mark)
        var kept = before.copy()
        var events = judge(kept, sample.level, sample.raw, now_unix)
        var next = Optional[String]()
        if kept != before:
            next = Optional[String](kept.to_json())
        return SourceRead(SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), next^, events^)
