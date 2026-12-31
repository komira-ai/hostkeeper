# =============================================================================
# rasdaemon.mojo -- rasdaemon's database read into hardware event records.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/rasdaemon.rs (docs/design/host-health-alerts.md sections 3.1 and 4.5): on a Linux
# host, the source `RasdaemonSource` reads `DATABASE` every `POLL_SECS` seconds, turns each new row of the tables it knows into
# a record of the host's hardware event log, and says whether the database could be read; its worker hands both to the daemon's
# health state.
#
# The tables (`tables`): `mc_event` (memory errors, by DIMM label), `mce_record` (machine checks, by CPU socket), `aer_event`
# (PCIe errors, by device), `mf_event` (memory failures: a page the kernel took out of use) and `disk_errors` (failed block
# requests, by disk). A table the database lacks is passed over: rasdaemon makes the tables of the events it was built to
# record. A table read with no row is read: an empty memory table is a host with no memory error, or one whose firmware
# records them in the BMC's event log only, and is never a source that is not read.
#
# New rows only. The mark kept in the state file (`Mark`) holds the last rowid read of each table (its `id`, an `INTEGER
# PRIMARY KEY`). Each read takes the rows after it, at most `CHUNK` at a time, each chunk a read of its own (`steady`), and at
# most `MAX_ROWS` of a table in one poll, but on the source's first read on this host, which takes every row, so that what is
# older than the history window is history. A table whose last rowid is below the mark was made again (rasdaemon reinstalled,
# its database removed): it is read from its first row, and the read says so in its notes. A record's `event_id` is
# `rasdaemon:<table>:<rowid>@<time>`, the row's time in Unix seconds, so a row read twice is one record, and a row of a database
# made again is not taken for the row of the same id before it.
#
# Severity (section 3.1): an uncorrected or fatal memory error, a machine check whose status has its uncorrected bit, an
# uncorrected or fatal PCIe error and a memory failure are `critical`; a deferred memory error, a type rasdaemon did not write
# before and a machine check with no status are `warning`; a memory event of type `Info` is `info`.
#
# Corrected errors are counted, an hour at a time (section 2.1): the corrected memory errors of one DIMM (by their `err_count`),
# the corrected machine checks of one CPU and the corrected PCIe errors of one device in one hour of their time are one `info`
# record, and the failed requests of one disk in one hour one `warning` record (`io_error`), whose message carries the count,
# whose `raw` is the hour's last row, and whose `event_id` is of the hour's first row. The hour's rows are counted in the mark
# until the hour is over (or, when more than `MAX_PENDING` subjects and hours are counted, at once), so a failing part makes at
# most 24 records a day.
#
# Source states. No database file is `unsupported` (`ABSENT`), and so is a database with none of the tables (`NO_TABLES`); a
# database that cannot be read (WAL mode, written during every attempt, malformed, not SQLite) is `unreadable` with the reason,
# and nothing is held until a read succeeds. The database is never written (`sqlite_read`).
#
# Deviations from the Rust:
#   * `Result<Found, Shut>` is a typed raise of the `SqliteError` of the read, which `read` turns into `unreadable`; the
#     `Shut::Unsupported` case is the field `unsupported` of the private `Scanned`. The constants that are lists (`TABLES`)
#     are functions, and the table of `Kind`s with its `normalize` function pointers is `_kind(index)` and `_normalize`.
#   * The mark is the `Mark` of `rasdaemon_mark`, and the text of a mark that does not parse is that module's.
#   * A text is trimmed and compared as Unicode white space and ASCII capitals: `to_lowercase` of the Rust is Unicode's.
#     A real in a column that is read as text is written by `real_text` of `sqlite_read_format`.
#   * `parse_time` splits at ASCII white space, as `str::split_whitespace` splits at Unicode's.
#   * The `RasdaemonSource` holds `boot_unix` as an `Optional[UInt64]`; the Rust's `get_or_insert_with` is the test of it.
# =============================================================================

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity, SourceStatus

from hostkeeper_steps._sys import join, read_text
from hostkeeper_steps._text import trim, utf8_lossy

from hostkeeper_daemon_health.boot_time import parse_boot_time
from hostkeeper_daemon_health.hardware_source import PROC_STAT, HardwareSource, SourceRead
from hostkeeper_daemon_health.rasdaemon_mark import Mark, Pending
from hostkeeper_daemon_health.sqlite_read import Database, exists, steady_max_rowid, steady_rows_after, steady_tables
from hostkeeper_daemon_health.sqlite_read_format import Row, SqliteError, Table, Value, ascii_lower, real_text, to_u64

comptime DATABASE = "/var/lib/rasdaemon/ras-mc_event.db"
"""The rasdaemon database."""

comptime SOURCE = "rasdaemon"
"""The source's token: the `source` of its records and of its state."""

comptime POLL_SECS: UInt64 = 60
"""The seconds between two reads."""

comptime CHUNK: Int = 256
"""The most rows of one read of a table."""

comptime MAX_ROWS: Int = 4096
"""The most rows of a table one poll reads, but the source's first on a host."""

comptime MAX_PENDING: Int = 64
"""The most subjects and hours of corrected errors counted in the mark before they are all made records."""

comptime ABSENT = "no rasdaemon database"
"""The reason of a host with no database."""

comptime NO_TABLES = "no rasdaemon table in its database"
"""The reason of a database with none of the tables."""

comptime MCI_STATUS_UC: UInt64 = 1 << 61
"""The uncorrected bit of a machine check's status (`MCi_STATUS.UC`)."""

comptime HOUR: UInt64 = 60 * 60
"""The seconds of an hour."""

comptime KIND_COUNT: Int = 5
"""How many tables are read."""


def tables() -> List[String]:
    """The tables read, in the order they are read."""
    var out = List[String]()
    out.append("mc_event")
    out.append("mce_record")
    out.append("aer_event")
    out.append("mf_event")
    out.append("disk_errors")
    return out^


struct Found(Copyable, Movable):
    """The records a read made, and the mark it leaves."""

    var events: List[HardwareEvent]
    """The records."""
    var mark: String
    """The `Mark`, as JSON."""

    def __init__(out self, var events: List[HardwareEvent], var mark: String):
        self.events = events^
        self.mark = mark^


struct Reading(Copyable, Movable):
    """What one read of the database came to."""

    var status: SourceStatus
    """Whether it was read."""
    var reason: String
    """Why not; empty when it was."""
    var found: Optional[Found]
    """When it was read: the records and the new mark."""
    var notes: List[String]
    """What the read found worth saying besides its records: a database made again, a mark that does not parse."""

    def __init__(out self, status: SourceStatus, reason: String, var found: Optional[Found], var notes: List[String]):
        self.status = status
        self.reason = reason.copy()
        self.found = found^
        self.notes = notes^


struct Scanned(Copyable, Movable):
    """What a scan of a database that could be opened came to: a source the host lacks, or the records."""

    var unsupported: String
    """The reason when the host has no database or no table of it; empty when it was read."""
    var found: Found
    """The records and the mark; empty when `unsupported`."""

    def __init__(out self, unsupported: String, var found: Found):
        self.unsupported = unsupported.copy()
        self.found = found^


struct Normal(Copyable, Movable):
    """What a row says, before the record's ids and time are added."""

    comptime EVENT: Int = 0
    """A record of its own."""
    comptime CORRECTED: Int = 1
    """Errors counted in their hour: corrected ones, or a disk's failed requests."""

    var kind: Int
    """`EVENT` or `CORRECTED`."""
    var severity: Int
    """`EVENT` only: the record's `HardwareSeverity`."""
    var code: String
    """`EVENT` only: the record's `code`."""
    var subject: String
    """The DIMM, CPU, device or disk."""
    var message: String
    """`EVENT` only: the record's `message`."""
    var raw: String
    """The row, as the record's `raw`."""
    var count: UInt64
    """`CORRECTED` only: how many errors."""

    def __init__(out self, kind: Int, subject: String, raw: String):
        self.kind = kind
        self.severity = 0
        self.code = String()
        self.subject = subject.copy()
        self.message = String()
        self.raw = raw.copy()
        self.count = 0

    @staticmethod
    def event(severity: Int, code: String, subject: String, message: String, raw: String) -> Self:
        """A record of its own."""
        var normal = Self(Self.EVENT, subject, raw)
        normal.severity = severity
        normal.code = code.copy()
        normal.message = message.copy()
        return normal^

    @staticmethod
    def corrected(subject: String, count: UInt64, raw: String) -> Self:
        """Errors counted in their hour."""
        var normal = Self(Self.CORRECTED, subject, raw)
        normal.count = count
        return normal^


struct Kind(Copyable, Movable):
    """A table read, and how its rows are said."""

    var table: String
    """The table's name."""
    var component: Int
    """The record's `HardwareComponent`."""
    var counted_severity: Int
    """The severity of the record of its errors counted in an hour."""
    var corrected_code: String
    """The `code` of that record."""
    var corrected_what: String
    """What its message calls the errors."""

    def __init__(
        out self, table: String, component: Int, counted_severity: Int, corrected_code: String, corrected_what: String
    ):
        self.table = table.copy()
        self.component = component
        self.counted_severity = counted_severity
        self.corrected_code = corrected_code.copy()
        self.corrected_what = corrected_what.copy()


comptime _MEMORY = HardwareComponent.HARDWARE_COMPONENT_MEMORY
comptime _CPU = HardwareComponent.HARDWARE_COMPONENT_CPU
comptime _PCIE = HardwareComponent.HARDWARE_COMPONENT_PCIE
comptime _DISK = HardwareComponent.HARDWARE_COMPONENT_DISK
comptime _INFO = HardwareSeverity.HARDWARE_SEVERITY_INFO
comptime _WARNING = HardwareSeverity.HARDWARE_SEVERITY_WARNING
comptime _CRITICAL = HardwareSeverity.HARDWARE_SEVERITY_CRITICAL


def _kind(index: Int) -> Kind:
    """The table `index` of `tables` and how its rows are said."""
    if index == 0:
        return Kind("mc_event", _MEMORY, _INFO, "memory_corrected", "corrected errors")
    if index == 1:
        return Kind("mce_record", _CPU, _INFO, "cpu_corrected", "corrected machine checks")
    if index == 2:
        return Kind("aer_event", _PCIE, _INFO, "pcie_corrected", "corrected PCIe errors")
    if index == 3:
        return Kind("mf_event", _MEMORY, _INFO, "memory_corrected", "corrected errors")
    return Kind("disk_errors", _DISK, _WARNING, "io_error", "I/O errors")


struct Cols(Copyable, Movable):
    """A row's values by their column's name."""

    var table: Table
    """The table, for its columns."""
    var row: Row
    """The row."""

    def __init__(out self, table: Table, row: Row):
        self.table = table.copy()
        self.row = row.copy()

    def value(self, name: String) -> Value:
        """The value of the column `name`; null when the table has no such column."""
        var index = self.table.column(name)
        if index:
            return self.row.get(index.value())
        return Value.null()

    def text(self, name: String) -> String:
        """The column as text, trimmed (a blob's bytes as UTF-8, a number in decimal); empty when it is null."""
        var value = self.value(name)
        if value.kind == Value.TEXT:
            return trim(value.text)
        if value.kind == Value.BLOB:
            return trim(utf8_lossy(Span(value.blob)))
        if value.kind == Value.INTEGER:
            return String(value.int_value)
        if value.kind == Value.REAL:
            return real_text(value.real_value)
        return String()

    def int(self, name: String) -> Optional[Int64]:
        """The column as an integer, a text one parsed; none when it is not one."""
        var value = self.value(name)
        if value.kind == Value.INTEGER:
            return Optional[Int64](value.int_value)
        if value.kind == Value.TEXT:
            return parse_i64(trim(value.text))
        return None

    def int_or_zero(self, name: String) -> Int64:
        """`int`, or 0 when the column holds none."""
        var n = self.int(name)
        if n:
            return n.value()
        return 0


def parse_i64(text: String) -> Optional[Int64]:
    """`text.parse::<i64>().ok()`: an optional sign and digits, nothing else, within 64 bits."""
    var bytes = text.as_bytes()
    var count = len(bytes)
    var start = 0
    var negative = False
    if count > 0 and (bytes[0] == UInt8(ord("+")) or bytes[0] == UInt8(ord("-"))):
        negative = bytes[0] == UInt8(ord("-"))
        start = 1
    if start >= count:
        return None
    var magnitude = UInt64(0)
    for i in range(start, count):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        var digit = UInt64(b - UInt8(ord("0")))
        if magnitude > (UInt64.max - digit) // 10:
            return None
        magnitude = magnitude * 10 + digit
    if negative:
        if magnitude > (UInt64(1) << 63):
            return None
        if magnitude == (UInt64(1) << 63):
            return Optional[Int64](Int64.min)
        return Optional[Int64](-Int64(magnitude))
    if magnitude > UInt64(Int64.max):
        return None
    return Optional[Int64](Int64(magnitude))


def _or(text: String, fallback: String) -> String:
    """`text`, or `fallback` when it is empty."""
    if text.byte_length() == 0:
        return fallback.copy()
    return text.copy()


def _hex18(n: UInt64) -> String:
    """`format!("{n:#018x}")`: `0x` and 16 lowercase hex digits."""
    var digits = String("0123456789abcdef")
    var out = List[UInt8]()
    var bytes = digits.as_bytes()
    for i in range(16):
        out.append(bytes[Int((n >> UInt64(60 - 4 * i)) & 0xF)])
    return "0x" + String(unsafe_from_utf8=Span(out))


def _memory(c: Cols) -> Normal:
    """A row of `mc_event`, by its `err_type`."""
    var label = c.text("label")
    var subject = _or(label, "mc" + String(c.int_or_zero("mc")))
    var count = UInt64(1)
    var asked = c.int("err_count")
    if asked and asked.value() > 0:
        count = UInt64(asked.value())
    var kind = c.text("err_type")
    var raw = (
        c.text("timestamp")
        + " | "
        + kind
        + " | count "
        + String(count)
        + " | "
        + c.text("err_msg")
        + " | "
        + label
        + " | "
        + c.text("driver_detail")
    )
    var lower = ascii_lower(kind)
    if lower == "corrected":
        return Normal.corrected(subject, count, raw)
    if lower == "uncorrected" or lower == "fatal":
        return Normal.event(
            _CRITICAL,
            "memory_uncorrectable",
            subject,
            "Uncorrectable memory error on " + subject + ": " + String(count) + " reported",
            raw,
        )
    if lower == "deferred":
        return Normal.event(
            _WARNING,
            "memory_deferred",
            subject,
            "Deferred memory error on " + subject + ": " + String(count) + " reported",
            raw,
        )
    if lower == "info":
        return Normal.event(_INFO, "memory_info", subject, "Memory event on " + subject + ": " + c.text("err_msg"), raw)
    return Normal.event(
        _WARNING,
        "memory_error",
        subject,
        "Memory error (" + kind + ") on " + subject + ": " + String(count) + " reported",
        raw,
    )


def _machine_check(c: Cols) -> Normal:
    """A row of `mce_record`, by its status's uncorrected bit."""
    var subject = "CPU " + String(c.int_or_zero("socketid"))
    var bank = c.int_or_zero("bank")
    var found = c.int("status")
    var status_text = String("none")
    if found:
        status_text = _hex18(to_u64(found.value()))
    var raw = (
        c.text("timestamp")
        + " | cpu "
        + String(c.int_or_zero("cpu"))
        + " | bank "
        + String(bank)
        + " "
        + c.text("bank_name")
        + " | status "
        + status_text
        + " | "
        + c.text("error_msg")
        + " | "
        + c.text("mcistatus_msg")
        + " | "
        + c.text("mc_location")
    )
    if not found:
        return Normal.event(
            _WARNING,
            "cpu_machine_check",
            subject,
            "Machine check on " + subject + ", bank " + String(bank) + ", with no status",
            raw,
        )
    if (to_u64(found.value()) & MCI_STATUS_UC) != 0:
        return Normal.event(
            _CRITICAL,
            "cpu_machine_check",
            subject,
            "Uncorrected machine check on " + subject + ", bank " + String(bank),
            raw,
        )
    return Normal.corrected(subject, 1, raw)


def _pcie(c: Cols) -> Normal:
    """A row of `aer_event`, by its `err_type`."""
    var subject = _or(c.text("dev_name"), "pcie")
    var kind = c.text("err_type")
    var raw = c.text("timestamp") + " | " + subject + " | " + kind + " | " + c.text("err_msg")
    var lower = ascii_lower(kind)
    if lower == "corrected":
        return Normal.corrected(subject, 1, raw)
    if lower == "uncorrected (fatal)":
        return Normal.event(_CRITICAL, "pcie_fatal", subject, "Fatal PCIe error on " + subject, raw)
    if lower == "uncorrected (non-fatal)":
        return Normal.event(_CRITICAL, "pcie_uncorrected", subject, "Uncorrected PCIe error on " + subject, raw)
    return Normal.event(_WARNING, "pcie_error", subject, "PCIe error (" + kind + ") on " + subject, raw)


def _memory_failure(c: Cols) -> Normal:
    """A row of `mf_event`: a page of memory the kernel took out of use."""
    var pfn = c.text("pfn")
    var page_type = c.text("page_type")
    var result = c.text("action_result")
    return Normal.event(
        _CRITICAL,
        "memory_failure",
        "memory",
        "Memory failure at page " + pfn + " (" + page_type + "): " + result,
        c.text("timestamp") + " | pfn " + pfn + " | " + page_type + " | " + result,
    )


def _disk_error(c: Cols) -> Normal:
    """A row of `disk_errors`: a block request that failed, counted by its disk."""
    var subject = _or(c.text("dev"), "disk")
    var raw = (
        c.text("timestamp")
        + " | "
        + subject
        + " | sector "
        + c.text("sector")
        + " | "
        + c.text("nr_sector")
        + " sectors | "
        + c.text("error")
        + " | "
        + c.text("rwbs")
        + " | "
        + c.text("cmd")
    )
    return Normal.corrected(subject, 1, raw)


def _normalize(index: Int, c: Cols) -> Normal:
    """What the row of table `index` of `tables` says."""
    if index == 0:
        return _memory(c)
    if index == 1:
        return _machine_check(c)
    if index == 2:
        return _pcie(c)
    if index == 3:
        return _memory_failure(c)
    return _disk_error(c)


def _numbers(text: String, sep: String) -> Optional[List[Int64]]:
    """The three integers of `text` split at `sep`; none when it is not three of them."""
    var parts = text.split(sep)
    if len(parts) != 3:
        return None
    var out = List[Int64]()
    for i in range(3):
        var n = parse_i64(String(parts[i]))
        if not n:
            return None
        out.append(n.value())
    return Optional[List[Int64]](out^)


def parse_time(text: String) -> Optional[UInt64]:
    """The rasdaemon time, `YYYY-MM-DD HH:MM:SS +ZZZZ` (its zone optional), in Unix seconds; none when it is not one, or is before
    1970."""
    var words = text.split()
    if len(words) < 2:
        return None
    var zone = String("+0000")
    if len(words) > 2:
        zone = String(words[2])
    var date = _numbers(String(words[0]), "-")
    if not date:
        return None
    var clock = _numbers(String(words[1]), ":")
    if not clock:
        return None
    var year = date.value()[0]
    var month = date.value()[1]
    var day = date.value()[2]
    var hour = clock.value()[0]
    var minute = clock.value()[1]
    var second = clock.value()[2]
    if month < 1 or month > 12 or day < 1 or day > 31 or hour < 0 or hour > 23 or minute < 0 or minute > 59:
        return None
    if second < 0 or second > 60:
        return None
    var zone_bytes = zone.as_bytes()
    var sign = Int64(1)
    if zone_bytes[0] == UInt8(ord("-")):
        sign = -1
    elif zone_bytes[0] != UInt8(ord("+")):
        return None
    if len(zone_bytes) != 5:
        return None
    var offset = Int64(0)
    for i in range(1, 5):
        if zone_bytes[i] < UInt8(ord("0")) or zone_bytes[i] > UInt8(ord("9")):
            return None
        offset = offset * 10 + Int64(zone_bytes[i] - UInt8(ord("0")))
    offset = sign * ((offset // 100) * 3600 + (offset % 100) * 60)
    # Days from the Unix epoch of the civil date (the proleptic Gregorian calendar, March-based).
    if month <= 2:
        year -= 1
    var era = year // 400
    var of_era = year - era * 400
    var of_year = (153 * ((month + 9) % 12) + 2) // 5 + day - 1
    var of_era_day = of_era * 365 + of_era // 4 - of_era // 100 + of_year
    var days = era * 146097 + of_era_day - 719468
    var seconds = days * 86400 + hour * 3600 + minute * 60 + second - offset
    if seconds < 0:
        return None
    return Optional[UInt64](UInt64(seconds))


def event_id(table: String, rowid: Int64, time_unix: UInt64) -> String:
    """`rasdaemon:<table>:<rowid>@<time>`."""
    return String(SOURCE) + ":" + table + ":" + String(rowid) + "@" + String(time_unix)


def _event(
    kind: Kind,
    id: String,
    time: UInt64,
    of_previous: Bool,
    subject: String,
    severity: Int,
    code: String,
    message: String,
    raw: String,
) -> HardwareEvent:
    """A record of the table `kind`."""
    return HardwareEvent(
        id,
        time,
        of_previous,
        HardwareComponent(kind.component),
        subject,
        HardwareSeverity(severity),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        String(SOURCE),
        code,
        message,
        raw,
        String(),
    )


def count_in(mut pending: List[Pending], added: Pending):
    """Counts `added` in the count of its table, subject and hour, or as a count of its own."""
    for i in range(len(pending)):
        if pending[i].table == added.table and pending[i].subject == added.subject and pending[i].hour == added.hour:
            var sum = pending[i].count + added.count
            if sum < pending[i].count:
                sum = UInt64.max
            pending[i].count = sum
            pending[i].raw = added.raw.copy()
            return
    pending.append(added.copy())


def read(database: String, mark: Optional[String], boot_unix: UInt64, now_unix: UInt64) -> Reading:
    """Reads the database at `database` after `mark` (none on the source's first read on this host), in the boot that began at
    `boot_unix`, at `now_unix` (the module's header)."""
    var notes = List[String]()
    try:
        var scanned = _scan(database, mark, boot_unix, now_unix, notes)
        if scanned.unsupported.byte_length() > 0:
            return Reading(
                SourceStatus(SourceStatus.SOURCE_STATUS_UNSUPPORTED), scanned.unsupported, Optional[Found](), notes^
            )
        return Reading(
            SourceStatus(SourceStatus.SOURCE_STATUS_OK), String(), Optional[Found](scanned.found.copy()), notes^
        )
    except e:
        return Reading(SourceStatus(SourceStatus.SOURCE_STATUS_UNREADABLE), String(e), Optional[Found](), notes^)


def _scan(
    database: String, mark: Optional[String], boot_unix: UInt64, now_unix: UInt64, mut notes: List[String]
) raises SqliteError -> Scanned:
    """The records of the database at `database` after `mark`, or why the host has none."""
    if not exists(database):
        return Scanned(ABSENT, Found(List[HardwareEvent](), String()))
    var db = Database.open(database)
    var found_tables = steady_tables(db)
    var present = List[Int]()
    var present_tables = List[Table]()
    for index in range(KIND_COUNT):
        var table = found_tables.get(_kind(index).table)
        if table:
            present.append(index)
            present_tables.append(table.value().copy())
    if len(present) == 0:
        return Scanned(NO_TABLES, Found(List[HardwareEvent](), String()))
    var cursor = Mark()
    if mark:
        try:
            cursor = Mark.from_json(mark.value())
        except e:
            notes.append("rasdaemon: its mark does not parse (" + String(e) + "); read from the first rows")
            cursor = Mark()
    var budget = Int.max
    if mark:
        budget = MAX_ROWS
    var events = List[HardwareEvent]()
    for slot in range(len(present)):
        var index = present[slot]
        var kind = _kind(index)
        var table = present_tables[slot].copy()
        var after = Int64(0)
        var kept = cursor.id_of(kind.table)
        if kept:
            after = kept.value()
        var last = Int64(0)
        var largest = steady_max_rowid(db, table.root)
        if largest:
            last = largest.value()
        if last < after:
            notes.append(
                "rasdaemon: "
                + kind.table
                + " has no row after "
                + String(after)
                + ", its last is "
                + String(last)
                + ": the database was made again; read from its first row"
            )
            after = 0
        var read_rows = 0
        while True:
            var rows = steady_rows_after(db, table.root, after, CHUNK)
            for r in range(len(rows)):
                var row = rows[r].copy()
                var cols = Cols(table, row)
                var time = UInt64(0)
                var parsed = parse_time(cols.text("timestamp"))
                if parsed:
                    time = parsed.value()
                var of_previous = time >= 1 and time < boot_unix
                var normal = _normalize(index, cols)
                if normal.kind == Normal.EVENT:
                    events.append(
                        _event(
                            kind,
                            event_id(kind.table, row.rowid, time),
                            time,
                            of_previous,
                            normal.subject,
                            normal.severity,
                            normal.code,
                            normal.message,
                            normal.raw,
                        )
                    )
                else:
                    count_in(
                        cursor.pending,
                        Pending(kind.table, normal.subject, time // HOUR, row.rowid, time, normal.count, normal.raw),
                    )
            if len(rows) > 0:
                after = rows[len(rows) - 1].rowid
            read_rows += len(rows)
            if len(rows) < CHUNK:
                break
            if read_rows >= budget:
                break
        cursor.set_id(kind.table, after)
    var hour = now_unix // HOUR
    var flush_all = len(cursor.pending) > MAX_PENDING
    var due = List[Pending]()
    var kept_pending = List[Pending]()
    for i in range(len(cursor.pending)):
        if flush_all or cursor.pending[i].hour != hour:
            due.append(cursor.pending[i].copy())
        else:
            kept_pending.append(cursor.pending[i].copy())
    cursor.pending = kept_pending^
    for i in range(len(due)):
        var pending = due[i].copy()
        for index in range(KIND_COUNT):
            var kind = _kind(index)
            if kind.table == pending.table:
                events.append(
                    _event(
                        kind,
                        event_id(kind.table, pending.first_id, pending.first_unix),
                        pending.first_unix,
                        pending.first_unix >= 1 and pending.first_unix < boot_unix,
                        pending.subject,
                        kind.counted_severity,
                        kind.corrected_code,
                        String(pending.count) + " " + kind.corrected_what + " on " + pending.subject + " in the hour",
                        pending.raw,
                    )
                )
                break
    return Scanned(String(), Found(events^, cursor.to_json()))


struct RasdaemonSource(HardwareSource, Movable):
    """The rasdaemon database as a source of the host's hardware, read with `read` in the boot that began at the `btime` of the
    host's `PROC_STAT`, which its first read reads (0 when it cannot be read, which marks no record of the boot before)."""

    var root: String
    """The host's root: the `DATABASE` is under it."""
    var boot_unix: Optional[UInt64]
    """The boot's start, once the first read has looked."""

    def __init__(out self, root: String):
        """The source of the host whose root is `root`: its `DATABASE` under it. Nothing is read before the first read."""
        self.root = root.copy()
        self.boot_unix = Optional[UInt64]()

    def name(self) -> String:
        """The source's token."""
        return String(SOURCE)

    def every_secs(self) -> UInt64:
        """The seconds between two reads."""
        return POLL_SECS

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        """One `read`; a read that found the mark it was given gives no mark, so the state file is not written again for a
        database with nothing new."""
        if not self.boot_unix:
            var boot: UInt64
            try:
                boot = parse_boot_time(read_text(join(self.root, PROC_STAT)))
            except:
                boot = 0
            self.boot_unix = Optional[UInt64](boot)
        var full = String(DATABASE)
        var database = join(self.root, String(full[byte=1:]))
        var reading = read(database, mark, self.boot_unix.value(), now_unix)
        var new_mark = Optional[String]()
        var events = List[HardwareEvent]()
        if reading.found:
            var found = reading.found.value().copy()
            if not mark or mark.value() != found.mark:
                new_mark = Optional[String](found.mark.copy())
            events = found.events.copy()
        return SourceRead(reading.status, reading.reason, new_mark^, events^)
