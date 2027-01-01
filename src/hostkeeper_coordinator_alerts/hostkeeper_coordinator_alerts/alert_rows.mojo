# =============================================================================
# alert_rows.mojo -- the rows of `alerts`: what the book notes an observation in, and the keys, the record of what an observation made.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/alerts_rows.rs (`key`, `rowed_keys`, `observed`) and the interface of
# store/postgres/alert_rows.rs (`Key`, `PgAlerts::firsts`, `PgAlerts::note`), which pg_alerts.mojo implements over Postgres (migration
# `0025`; docs/design/coordinator-multi-instance.md, section 9, job `alerts`): of any number of coordinators that observe the same
# alerts, the one whose insert made an alert's row logs it. An alert is its subject, six texts (the kind's log token, the service or
# the host group, the host, the version, the request, the other host), empty where it names none.
#
# Only the alerts of the kinds `Kind.noted_in_rows` says are in the rows: the rows' key has no finding, and a coordinator of the
# release before deletes the rows of the kinds it does not derive. The other alerts (host health's) take the book's memory path,
# whatever the rows are.
#
# Differences from the Rust:
# - `PgAlerts` is a trait, `AlertRows`, with a Postgres implementation (pg_alerts.mojo), `MemoryAlertRows` (the table in memory, of
#   the same meaning, whose reads and writes a test can make fail) and `NoRows` (the book that has no rows); the Rust's `Option<PgAlerts>`
#   is an `Optional[R]` in the book. An error is an `AlertRowsFailure`, the Rust's `String`.
# - `observed` takes the list the lines are recorded in (`logged`): komira's log has no capture, so what an observation logged is
#   kept beside it, as `alert_line` gives it.
# - `Book.list_with` and `Book.over` are in book.mojo.
#
# Not here (step H14's): the store the rows are opened over in a running coordinator (the program's wiring).
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, warn

from hostkeeper_coordinator_alerts.alerts import Alert, Observed, alert_line, log_alert

comptime _MODULE = "hostkeeper_coordinator_alerts.alert_rows"

comptime I64_MAX: UInt64 = 9_223_372_036_854_775_807
"""The largest second a row's column holds: a later one is kept at this."""


struct Key(Copyable, Equatable, Movable, Writable):
    """The subject of an alert as its row's key: kind, service, host, version, request, other host."""

    var kind: String
    """The kind's log token."""
    var service: String
    """The service, or the host group of an alert that names one."""
    var host: String
    """The host."""
    var version: String
    """The version."""
    var request: String
    """The request."""
    var other_host: String
    """The other host."""

    def __init__(
        out self,
        kind: String,
        service: String = String(),
        host: String = String(),
        version: String = String(),
        request: String = String(),
        other_host: String = String(),
    ):
        self.kind = kind.copy()
        self.service = service.copy()
        self.host = host.copy()
        self.version = version.copy()
        self.request = request.copy()
        self.other_host = other_host.copy()

    def parts(self) -> List[String]:
        """The six texts, in the order of the columns."""
        var out = List[String]()
        out.append(self.kind.copy())
        out.append(self.service.copy())
        out.append(self.host.copy())
        out.append(self.version.copy())
        out.append(self.request.copy())
        out.append(self.other_host.copy())
        return out^

    def flat(self) -> String:
        """The key as one text in which no two keys agree: each of the six texts after its length."""
        var out = String()
        var parts = self.parts()
        for i in range(len(parts)):
            out += String(parts[i].byte_length()) + ":" + parts[i]
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.flat() == other.flat()

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes the six texts."""
        writer.write("Key(", ", ".join(self.parts()), ")")


struct Noted(Copyable, Equatable, Movable, Writable):
    """What noting an alert in the rows answered: its first observed second and whether this note made its row."""

    var first_unix: UInt64
    """The first observed second the row holds."""
    var made: Bool
    """Whether this note made the row: the alert is new, and the coordinator that noted it logs it."""

    def __init__(out self, first_unix: UInt64, made: Bool):
        self.first_unix = first_unix
        self.made = made

    def __eq__(self, other: Self) -> Bool:
        return self.first_unix == other.first_unix and self.made == other.made

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Writes both."""
        writer.write("Noted(", self.first_unix, ", ", self.made, ")")


struct AlertRowsFailure(Copyable, Equatable, Movable, Writable):
    """Why the alert rows could not be read or written: the store's own words."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait AlertRows(Copyable, Deinitable, Movable):
    """The rows of `alerts` a book notes its observations in."""

    def firsts(self, found: List[Key]) raises AlertRowsFailure -> List[Optional[UInt64]]:
        """The first observed second of each of `found` that has a row, read and nothing written. Raises why the rows could
        not be read."""
        ...

    def note(self, found: List[Key], at_unix: UInt64) raises AlertRowsFailure -> List[Noted]:
        """Of an observation of `found` at `at_unix`: each one's first observed second, and whether this note made its row (it
        is new, and this coordinator logs it). The rows of the alerts not in `found` are deleted (they cleared), in the same
        step; a subject found twice is new once; a second past what the column holds is kept at its largest. Raises why the
        rows could not be written: nothing was noted."""
        ...


struct NoRows(AlertRows):
    """The rows of a book that has none: a book over `NoRows` notes in its memory alone, and never asks it."""

    def __init__(out self):
        pass

    def firsts(self, found: List[Key]) raises AlertRowsFailure -> List[Optional[UInt64]]:
        raise AlertRowsFailure("there are no alert rows")

    def note(self, found: List[Key], at_unix: UInt64) raises AlertRowsFailure -> List[Noted]:
        raise AlertRowsFailure("there are no alert rows")


struct _Table(Movable):
    """The rows of a `MemoryAlertRows`: the first second of each key, by its `flat` text."""

    var held: Dict[String, UInt64]
    var fail_reads: Bool
    var fail_writes: Bool

    def __init__(out self):
        self.held = Dict[String, UInt64]()
        self.fail_reads = False
        self.fail_writes = False


struct MemoryAlertRows(AlertRows):
    """The rows of `alerts` in memory, of the meaning the table has in Postgres. Its copies are one table, as two coordinators
    are over one database."""

    var _table: ArcPointer[_Table]

    def __init__(out self):
        self._table = ArcPointer[_Table](_Table())

    def fail_reads(self, fail: Bool):
        """Makes every read of this table (and of its copies) fail, or not."""
        self._table[].fail_reads = fail

    def fail_writes(self, fail: Bool):
        """Makes every note in this table (and in its copies) fail, or not."""
        self._table[].fail_writes = fail

    def held(self) -> Int:
        """The number of rows the table holds."""
        return len(self._table[].held)

    def firsts(self, found: List[Key]) raises AlertRowsFailure -> List[Optional[UInt64]]:
        if self._table[].fail_reads:
            raise AlertRowsFailure("the alert rows could not be read")
        var out = List[Optional[UInt64]]()
        for i in range(len(found)):
            out.append(self._table[].held.get(found[i].flat()))
        return out^

    def note(self, found: List[Key], at_unix: UInt64) raises AlertRowsFailure -> List[Noted]:
        if self._table[].fail_writes:
            raise AlertRowsFailure("the alert rows could not be written")
        var at = min(at_unix, I64_MAX)
        var kept = Dict[String, UInt64]()
        var flats = List[String]()
        for i in range(len(found)):
            flats.append(found[i].flat())
        for i in range(len(flats)):
            var first = self._table[].held.get(flats[i])
            if first:
                kept[flats[i]] = first.value()
        var made = Dict[String, Bool]()
        for i in range(len(flats)):
            if flats[i] not in kept:
                kept[flats[i]] = at
                made[flats[i]] = True
        self._table[].held = kept^
        var out = List[Noted]()
        for i in range(len(flats)):
            # A subject found twice is new once.
            var new = flats[i] in made
            if new:
                _ = made.pop(flats[i], False)
            out.append(Noted(self._table[].held.get(flats[i]).value(), new))
        return out^


def key(alert: Alert) -> Key:
    """The key of `alert`'s subject in the rows: the group stands for the service where the alert names one."""
    ref subject = alert.subject
    var service = subject.service.copy()
    if subject.group != "":
        service = subject.group.copy()
    return Key(
        String(subject.kind.log_token()), service, subject.host, subject.version, subject.request, subject.other_host
    )


def rowed_keys(alerts: List[Alert]) -> List[Key]:
    """The keys of the alerts of `alerts` the rows hold (`Kind.noted_in_rows`), in their order: the only alerts that reach the
    rows."""
    var out = List[Key]()
    for i in range(len(alerts)):
        if alerts[i].subject.kind.noted_in_rows():
            out.append(key(alerts[i]))
    return out^


def logged_alert(alert: Alert, mut logged: List[String]):
    """Logs `alert` (the error line with its `alert=` field) and records the text of the line in `logged`."""
    log_alert(alert)
    logged.append(alert_line(alert))


def observed[
    R: AlertRows
](rows: Optional[R], alerts: List[Alert], unix: UInt64, mut logged: List[String]) -> Optional[List[Observed]]:
    """The observation at `unix` of the alerts of `alerts` that the rows hold, as `rows` note them, each alert this coordinator
    made the row of logged (and recorded in `logged`), in their order; none without rows or when they could not be written. The
    other alerts are not noted."""
    if not rows:
        return Optional[List[Observed]]()
    var noted: List[Noted]
    try:
        noted = rows.value().note(rowed_keys(alerts), unix)
    except why:
        warn["the alert rows could not be written: the alerts are judged by this coordinator's memory", _MODULE](
            Field("why", ArgStr(String(why)))
        )
        return Optional[List[Observed]]()
    var out = List[Observed]()
    var next = 0
    for i in range(len(alerts)):
        if not alerts[i].subject.kind.noted_in_rows():
            continue
        if noted[next].made:
            logged_alert(alerts[i], logged)
        out.append(Observed(alerts[i].copy(), noted[next].first_unix))
        next += 1
    return Optional[List[Observed]](out^)
