# =============================================================================
# mac_panic.mojo -- a Mac's kernel panic reports, parsed and classified into records of the host's hardware event log.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/mac_panic.rs (docs/host-health-alerts.md sections 2.2 and 3.2): `parse` reads one
# report of `/Library/Logs/DiagnosticReports`, `classify` judges its panic line, and `PanicReport.event` gives its record.
# Nothing here reads a file or the clock: the reader of the directory is `mac_health`.
#
# **The forms a report takes.**
#   * JSON (`.panic` and `.ips`, macOS 12 and later): a header of one line, a JSON object with `bug_type`, `timestamp` and
#     `incident_id`, then a body, a JSON object with `panicString` (and `incident` and `date`). Only a header whose `bug_type` is
#     `PANIC_BUG_TYPE` is a kernel panic; any other `.ips` report (an app's crash, a hang, a stackshot) is passed over.
#   * Text (`.panic` of an older release): the panic line `panic(cpu ...` among lines of plain text, with no incident id.
#   * Cut short (a report past the reader's cap, or written while the Mac went down): what the header says, and the first panic
#     line found in the bytes there are.
# A `.ips` report whose header does not parse, or whose `bug_type` is not a panic, is not a panic report. A `.panic` report is a
# panic whatever it holds: one with no panic line is a record with no `raw` (class `unreadable`).
#
# **Its id.** The record's `event_id` is `panic:` and the report's `incident_id` in lower case (the header's, else the body's
# `incident`), so the `.panic` and `.ips` reports of one panic, and a report read again, are one record. A report with no usable
# incident id (none, longer than `MAX_INCIDENT`, or holding more than hex digits and dashes) is known by its file's name instead:
# `panic:file:` and the first 8 bytes of the name's SHA-256, as hex.
#
# **Its time.** The header's `timestamp`, else the body's `date` (`2026-10-14 03:12:07.00 +0000`: a date, a time with optional
# fractions, and an offset from UTC); else when the file was last modified, which the reader gives.
#
# **Its class** (`classify`, case not minded), in this order, the first that matches deciding; the first three are judged on the
# panic line alone, the fourth on the lines after it:
#   1. an `SError` or an `AMCC` fault (the memory controller's): hardware, `panic_hardware`, critical;
#   2. a userspace watchdog (`userspace watchdog`, or `no successful checkins from`, naming the process that missed its check-ins):
#      software, `panic_software`, warning;
#   3. any other watchdog (the SoC's): software, warning;
#   4. a kernel extension named in the backtrace that is not Apple's (`Kernel Extensions in backtrace:`, the first line after it
#      whose id does not start with the labels `com` and `apple`): software, warning;
#   5. anything else: software, warning.
# A runaway build can trip a watchdog, so a watchdog is never read as bad hardware.
#
# Deviations from the Rust:
#   * `PanicClass` is a kind and the text it carries (a process or an extension), compared whole; the Rust is an enum.
#   * The JSON is read with komira's `json`; a member of the wrong type refuses the header (or the body) whole, as serde's derive
#     does (`mac_json`). Text splits at ASCII white space and `\n`.
#   * `PanicReport.event` is a `HardwareEvent` of `hostkeeper_proto.host_health`.
#
# Not ported: none.
# =============================================================================

from crypto import hex_lower, sha256
from json import JsonValue, parse_json_bytes

from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
)
from hostkeeper_steps._text import is_ascii_hexdigit, trim, utf8_lossy

from hostkeeper_daemon_health.health_bounds import MAX_EVENT_ID, MAX_MESSAGE, MAX_RAW, cut
from hostkeeper_daemon_health.kernel_text import (
    contains,
    find_from,
    lines,
    lower_ascii,
    part,
    split_once,
    tail_from,
    words,
)
from hostkeeper_daemon_health.mac_json import member, text_member, uint_of

comptime PANIC_BUG_TYPE = "210"
"""The `bug_type` of a kernel panic report."""

comptime PANIC_EXTENSION = ".panic"
"""The extension of a panic report."""

comptime IPS_EXTENSION = ".ips"
"""The extension of a diagnostic report, a panic only when its header says so."""

comptime PANIC_SOURCE = "panic"
"""The source token of a panic record."""

comptime PANIC_HARDWARE = "panic_hardware"
"""The `code` of a panic of suspected bad hardware."""

comptime PANIC_SOFTWARE = "panic_software"
"""The `code` of a panic of software, or of load."""

comptime BOARD = "board"
"""The subject of a panic record: the Mac's board."""

comptime PANIC_LINE = "panic(cpu"
"""How a panic line starts."""

comptime KEXT_HEADING = "Kernel Extensions in backtrace:"
"""The line before the kernel extensions of a backtrace."""

comptime MAX_INCIDENT: Int = MAX_EVENT_ID - 6
"""The longest incident id used as the record's id: `panic:` and it fit `MAX_EVENT_ID`."""

comptime FILE_ID_PREFIX = "panic:file:"
"""The start of the id of a report known by its file's name."""

comptime _CHECKINS = "no successful checkins from "


struct PanicClass(Copyable, Equatable, Movable):
    """What a panic is, by its panic line."""

    comptime SERROR: Int = 0
    """An SError interrupt: the CPU was told of a fault it could not attribute to an instruction."""
    comptime AMCC: Int = 1
    """A fault the memory controller (AMCC) reported."""
    comptime USERSPACE_WATCHDOG: Int = 2
    """A userspace watchdog: the process named missed its check-ins (empty when not named)."""
    comptime SOC_WATCHDOG: Int = 3
    """The SoC's watchdog, or any other watchdog."""
    comptime KEXT: Int = 4
    """A kernel extension that is not Apple's, named in the backtrace."""
    comptime SOFTWARE: Int = 5
    """Anything else."""
    comptime UNREADABLE: Int = 6
    """A `.panic` report with no panic line to read."""

    var kind: Int
    """Which of the seven this is."""
    var name: String
    """The process or the extension named; empty for the other kinds."""

    def __init__(out self, kind: Int, name: String):
        self.kind = kind
        self.name = name.copy()

    @staticmethod
    def serror() -> Self:
        return Self(Self.SERROR, String())

    @staticmethod
    def amcc() -> Self:
        return Self(Self.AMCC, String())

    @staticmethod
    def userspace_watchdog(process: String) -> Self:
        return Self(Self.USERSPACE_WATCHDOG, process)

    @staticmethod
    def soc_watchdog() -> Self:
        return Self(Self.SOC_WATCHDOG, String())

    @staticmethod
    def kext(kext: String) -> Self:
        return Self(Self.KEXT, kext)

    @staticmethod
    def software() -> Self:
        return Self(Self.SOFTWARE, String())

    @staticmethod
    def unreadable() -> Self:
        return Self(Self.UNREADABLE, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.name == other.name

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def is_hardware(self) -> Bool:
        """Whether it suggests bad hardware."""
        return self.kind == Self.SERROR or self.kind == Self.AMCC

    def code(self) -> String:
        """The record's `code`."""
        if self.is_hardware():
            return String(PANIC_HARDWARE)
        return String(PANIC_SOFTWARE)

    def severity(self) -> Int:
        """The record's severity: critical for hardware, a warning otherwise."""
        if self.is_hardware():
            return HardwareSeverity.HARDWARE_SEVERITY_CRITICAL
        return HardwareSeverity.HARDWARE_SEVERITY_WARNING

    def message(self) -> String:
        """The record's message, at most `MAX_MESSAGE` bytes."""
        var text: String
        if self.kind == Self.SERROR:
            text = "Kernel panic (SError), suspected hardware fault"
        elif self.kind == Self.AMCC:
            text = "Kernel panic (AMCC memory controller fault), suspected hardware fault"
        elif self.kind == Self.USERSPACE_WATCHDOG and self.name.byte_length() == 0:
            text = "Kernel panic (userspace watchdog), software or load"
        elif self.kind == Self.USERSPACE_WATCHDOG:
            text = "Kernel panic (userspace watchdog: " + self.name + "), software or load"
        elif self.kind == Self.SOC_WATCHDOG:
            text = "Kernel panic (SoC watchdog), software or load"
        elif self.kind == Self.KEXT:
            text = "Kernel panic in kernel extension " + self.name
        elif self.kind == Self.SOFTWARE:
            text = "Kernel panic (software)"
        else:
            text = "Kernel panic (its report has no panic line)"
        return cut(text, MAX_MESSAGE)

    def word(self) -> String:
        """The class in one word, as a log line names it."""
        if self.kind == Self.SERROR:
            return "SError"
        if self.kind == Self.AMCC:
            return "AMCC"
        if self.kind == Self.USERSPACE_WATCHDOG:
            return "userspace watchdog"
        if self.kind == Self.SOC_WATCHDOG:
            return "SoC watchdog"
        if self.kind == Self.KEXT:
            return "kernel extension"
        if self.kind == Self.SOFTWARE:
            return "software"
        return "unreadable"


struct PanicReport(Copyable, Movable):
    """One panic report, parsed."""

    var event_id: String
    """The record's `event_id` (the module's header)."""
    var time_unix: UInt64
    """When it happened, Unix seconds."""
    var panic_line: String
    """Its panic line, as the report printed it; empty when it has none."""
    var class_: PanicClass
    """Its class."""

    def __init__(out self, event_id: String, time_unix: UInt64, panic_line: String, var class_: PanicClass):
        self.event_id = event_id.copy()
        self.time_unix = time_unix
        self.panic_line = panic_line.copy()
        self.class_ = class_^

    def event(self, boot_unix: UInt64) -> HardwareEvent:
        """Its record, read in the boot that began at `boot_unix` (0 when not known): `board`, source `PANIC_SOURCE`, by its
        class, `raw` its panic line cut to its bound, and of the boot before when it happened before this boot began."""
        return HardwareEvent(
            self.event_id.copy(),
            self.time_unix,
            boot_unix != 0 and self.time_unix < boot_unix,
            HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_BOARD),
            String(BOARD),
            HardwareSeverity(self.class_.severity()),
            HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
            String(PANIC_SOURCE),
            self.class_.code(),
            self.class_.message(),
            cut(self.panic_line, MAX_RAW),
            String(),
        )


def is_candidate(name: String) -> Bool:
    """Whether a file named `name` may be a panic report: a `.panic` or a `.ips` report."""
    return name.endswith(PANIC_EXTENSION) or name.endswith(IPS_EXTENSION)


def _object(text: String) -> Optional[JsonValue]:
    """`text` as a JSON object; none when it is anything else."""
    try:
        var value = parse_json_bytes(List[UInt8](text.as_bytes()))
        if value.is_object():
            return Optional[JsonValue](value^)
    except:
        pass
    return Optional[JsonValue]()


struct _Header(Movable):
    var bug_type: JsonValue
    var timestamp: Optional[String]
    var incident_id: Optional[String]

    def __init__(out self, var bug_type: JsonValue, var timestamp: Optional[String], var incident_id: Optional[String]):
        self.bug_type = bug_type^
        self.timestamp = timestamp^
        self.incident_id = incident_id^


struct _Body(Movable):
    var panic_string: Optional[String]
    var incident: Optional[String]
    var date: Optional[String]

    def __init__(out self, var panic_string: Optional[String], var incident: Optional[String], var date: Optional[String]):
        self.panic_string = panic_string^
        self.incident = incident^
        self.date = date^


def _header(text: String) -> Optional[_Header]:
    var json = _object(trim(text))
    if not json:
        return Optional[_Header]()
    var ok = True
    var timestamp = text_member(json.value(), "timestamp", ok)
    var incident = text_member(json.value(), "incident_id", ok)
    if not ok:
        return Optional[_Header]()
    return Optional[_Header](_Header(member(json.value(), "bug_type"), timestamp^, incident^))


def _body(text: String) -> Optional[_Body]:
    var json = _object(trim(text))
    if not json:
        return Optional[_Body]()
    var ok = True
    var panic_string = text_member(json.value(), "panicString", ok)
    var incident = text_member(json.value(), "incident", ok)
    var date = text_member(json.value(), "date", ok)
    if not ok:
        return Optional[_Body]()
    return Optional[_Body](_Body(panic_string^, incident^, date^))


def _is_panic_bug_type(value: JsonValue) -> Bool:
    """Whether a header's `bug_type` is `PANIC_BUG_TYPE`, as a string or as a number."""
    if value.is_string():
        try:
            return value.as_string() == PANIC_BUG_TYPE
        except:
            return False
    var number = uint_of(value)
    return Bool(number) and number.value() == 210


def parse(name: String, bytes: Span[UInt8, _], modified_unix: UInt64) -> Optional[PanicReport]:
    """The report named `name`, whose bytes (perhaps cut short) are `bytes` and whose file was last modified at `modified_unix`;
    none when it is not a panic report (the module's header)."""
    var text = utf8_lossy(bytes)
    var first = text.copy()
    var rest = String()
    var split = split_once(text, "\n")
    if split:
        first = split.value().before.copy()
        rest = split.value().after.copy()
    var header = _header(first)
    if not name.endswith(PANIC_EXTENSION):
        # A `.ips` report: a panic only by its header.
        if not header or not _is_panic_bug_type(header.value().bug_type):
            return Optional[PanicReport]()
    var body = Optional[_Body]()
    if header:
        body = _body(rest)
    var candidates = List[String]()
    if header and header.value().incident_id:
        candidates.append(header.value().incident_id.value())
    if body and body.value().incident:
        candidates.append(body.value().incident.value())
    var event_id = String()
    var found = False
    for i in range(len(candidates)):
        var id = _incident_event_id(candidates[i])
        if id:
            event_id = id.value().copy()
            found = True
            break
    if not found:
        event_id = file_event_id(name)
    var times = List[String]()
    if header and header.value().timestamp:
        times.append(header.value().timestamp.value())
    if body and body.value().date:
        times.append(body.value().date.value())
    var time_unix = modified_unix
    for i in range(len(times)):
        var parsed = parse_timestamp(times[i])
        if parsed:
            time_unix = parsed.value()
            break
    var panic_text = Optional[String]()
    if body and body.value().panic_string:
        var s = body.value().panic_string.value()
        var at = find_from(s, PANIC_LINE, 0)
        if at >= 0:
            panic_text = Optional[String](tail_from(s, at))
    var panic_line = String()
    var class_ = PanicClass.unreadable()
    if panic_text:
        var all = lines(panic_text.value())
        if len(all) > 0:
            panic_line = all[0].copy()
        class_ = classify(panic_text.value())
    else:
        var scanned = _scan_panic_line(text)
        if scanned:
            panic_line = scanned.value().copy()
            class_ = classify(panic_line)
    return Optional[PanicReport](PanicReport(event_id, time_unix, panic_line, class_^))


def _incident_event_id(id: String) -> Optional[String]:
    """The record id of the incident `id`: `panic:` and it in lower case; none when it is empty, past `MAX_INCIDENT` or holds
    more than hex digits and dashes."""
    var trimmed = trim(id)
    var bytes = trimmed.as_bytes()
    if len(bytes) == 0 or len(bytes) > MAX_INCIDENT:
        return Optional[String]()
    for b in bytes:
        if not is_ascii_hexdigit(b) and b != UInt8(ord("-")):
            return Optional[String]()
    return Optional[String]("panic:" + lower_ascii(trimmed))


def file_event_id(name: String) -> String:
    """The record id of the report named `name`: `FILE_ID_PREFIX` and the first 8 bytes of the name's SHA-256, as hex."""
    var digest = sha256(name.as_bytes())
    return String(FILE_ID_PREFIX) + hex_lower(Span(digest)[0:8])


def _scan_panic_line(text: String) -> Optional[String]:
    """The first panic line of `text`, read as it lies in the file: from `PANIC_LINE` to the end of its line, or to a JSON-escaped
    line end (`\\n`) when the line lies inside a JSON string, whose escaped quotes are read as quotes."""
    var at = find_from(text, PANIC_LINE, 0)
    if at < 0:
        return Optional[String]()
    var all = lines(tail_from(text, at))
    var line = String()
    if len(all) > 0:
        line = all[0].copy()
    var escaped = find_from(line, "\\n", 0)
    if escaped >= 0:
        line = part(line, 0, escaped)
    return Optional[String](line.replace('\\"', '"'))


def classify(panic: String) -> PanicClass:
    """The class of the panic whose text (its panic line, and the lines after it when the report has them) is `panic` (the
    module's header)."""
    var all = lines(panic)
    var first = String()
    if len(all) > 0:
        first = all[0].copy()
    var lower = lower_ascii(first)
    if contains(lower, "serror"):
        return PanicClass.serror()
    if contains(lower, "amcc"):
        return PanicClass.amcc()
    var checkins = find_from(lower, _CHECKINS, 0)
    if contains(lower, "userspace watchdog") or checkins >= 0:
        var process = String()
        if checkins >= 0:
            var named = words(tail_from(first, checkins + _CHECKINS.byte_length()))
            if len(named) > 0:
                process = named[0].copy()
        return PanicClass.userspace_watchdog(cut(process, 48))
    if contains(lower, "watchdog"):
        return PanicClass.soc_watchdog()
    var kext = _foreign_kext(all)
    if kext:
        return PanicClass.kext(kext.value())
    return PanicClass.software()


def _foreign_kext(all: List[String]) -> Optional[String]:
    """The first kernel extension of the backtrace that is not Apple's: the first word of a line after `KEXT_HEADING`, up to its
    version's `(`; the list ends at its first blank line."""
    var start = -1
    for i in range(len(all)):
        if trim(all[i]) == KEXT_HEADING:
            start = i + 1
            break
    if start < 0:
        return Optional[String]()
    for i in range(start, len(all)):
        var line = trim(all[i])
        if line.byte_length() == 0:
            break
        var kext = line.copy()
        var paren = find_from(line, "(", 0)
        if paren >= 0:
            kext = trim(part(line, 0, paren))
        if kext.byte_length() > 0 and not _is_apple(kext):
            return Optional[String](cut(kext, 64))
    return Optional[String]()


def _is_apple(kext: String) -> Bool:
    """Whether the first two dot-separated labels of `kext` are `com` and `apple`."""
    var labels = kext.split(".")
    return len(labels) >= 2 and labels[0] == "com" and labels[1] == "apple"


def _number(text: String, width: Int) -> Optional[Int]:
    """`text` as a number of exactly `width` ASCII digits."""
    var bytes = text.as_bytes()
    if len(bytes) != width:
        return Optional[Int]()
    var value = 0
    for b in bytes:
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return Optional[Int]()
        value = value * 10 + Int(b - UInt8(ord("0")))
    return Optional[Int](value)


def parse_timestamp(text: String) -> Optional[UInt64]:
    """`2026-10-14 03:12:07.00 +0000` (a report's `timestamp` or `date`) as Unix seconds: a date, a time with optional fractions
    (dropped), and an offset from UTC as `+HHMM` or `-HHMM`; none when it reads otherwise, or is before the Unix epoch."""
    var w = words(text)
    if len(w) != 3:
        return Optional[UInt64]()
    var ymd = w[0].split("-")
    if len(ymd) != 3:
        return Optional[UInt64]()
    var year = _number(String(ymd[0]), 4)
    var month = _number(String(ymd[1]), 2)
    var day = _number(String(ymd[2]), 2)
    if not year or not month or not day:
        return Optional[UInt64]()
    if month.value() < 1 or month.value() > 12 or day.value() < 1 or day.value() > 31:
        return Optional[UInt64]()
    var whole = String(w[1].split(".")[0])
    var hms = whole.split(":")
    if len(hms) != 3:
        return Optional[UInt64]()
    var hour = _number(String(hms[0]), 2)
    var minute = _number(String(hms[1]), 2)
    var second = _number(String(hms[2]), 2)
    if not hour or not minute or not second:
        return Optional[UInt64]()
    if hour.value() > 23 or minute.value() > 59 or second.value() > 60:
        return Optional[UInt64]()
    var offset = w[2].copy()
    var obytes = offset.as_bytes()
    var sign = 0
    if len(obytes) > 0 and obytes[0] == UInt8(ord("+")):
        sign = 1
    elif len(obytes) > 0 and obytes[0] == UInt8(ord("-")):
        sign = -1
    else:
        return Optional[UInt64]()
    var digits = String(offset[byte=1 : offset.byte_length()])
    if digits.byte_length() != 4:
        return Optional[UInt64]()
    for b in digits.as_bytes():
        if b >= 0x80:
            return Optional[UInt64]()
    var off_hours = _number(String(digits[byte=0:2]), 2)
    var off_minutes = _number(String(digits[byte=2:4]), 2)
    if not off_hours or not off_minutes:
        return Optional[UInt64]()
    var local = (
        _days_from_civil(year.value(), month.value(), day.value()) * 86_400
        + hour.value() * 3600
        + minute.value() * 60
        + second.value()
    )
    var unix = local - sign * (off_hours.value() * 3600 + off_minutes.value() * 60)
    if unix < 0:
        return Optional[UInt64]()
    return Optional[UInt64](UInt64(unix))


def _days_from_civil(year: Int, month: Int, day: Int) -> Int:
    """The days from the Unix epoch to the proleptic Gregorian date `year`-`month`-`day`."""
    var y = year
    if month <= 2:
        y = year - 1
    var era = y // 400
    var year_of_era = y - era * 400
    var month_from_march = (month + 9) % 12
    var day_of_year = (153 * month_from_march + 2) // 5 + day - 1
    var day_of_era = year_of_era * 365 + year_of_era // 4 - year_of_era // 100 + day_of_year
    return era * 146_097 + day_of_era - 719_468
