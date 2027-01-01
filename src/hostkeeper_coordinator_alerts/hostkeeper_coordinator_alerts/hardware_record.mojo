# =============================================================================
# hardware_record.mojo -- one record of a host's hardware event log, its place in the log's order, and what a page of the log asks for.
# =============================================================================
#
# Ports the data of crates/hostkeeper-coordinator/src/hardware_log.rs (docs/design/host-health-alerts.md, section 2): `Record`, with
# its JSON (one line in struct order, as serde writes it), the tokens of its component, severity and state, `Place` and its page
# token, and `Query` with the filters that select a page and the order that sorts it.
#
# A record is keyed by its host and its `event_id`. A record's component, severity and state are kept as tokens (`memory`,
# `warning`, `asserted`): the names of their values in `hostkeeper.agent.v1` without the prefix, in lower case, and `unspecified`
# for a value this release does not know. A token this release does not know (a later release's) is answered unspecified, and the
# record is shown by its `message`.
#
# The log lists newest first: by the time the source gives, then by host id and `event_id`, both descending, each compared byte by
# byte, so every store gives one order. A page token names the last record of a page as `<time_unix>.<host id>.<event_id>` (a host
# id holds no `.`), and the next page starts after it.
#
# Differences from the Rust:
# - The tokens are read from a table of the names of the values (`unspecified` first, then each value in the order of its number)
#   where the Rust reads them from prost's `as_str_name` and `from_str_name`; a test holds the tables to the enums' numbers.
# - `Record.of` takes the event as the generated `HardwareEvent`, whose enum fields are structs over a number.
# - `Query.limit` is an `Int`: `NO_LIMIT` for a page of the whole log (the Rust's `usize::MAX`).
# - `Query.page_of` takes the records as a list, and sorts them with a merge sort on their places.
# =============================================================================

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    parse_document,
    req_string,
    req_u64,
    bool_or,
    string_or,
    struct_object,
    write_text,
)
from hostkeeper_coordinator_store.ordered import key_less

from hostkeeper_proto.hardware import HardwareRecord
from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.health_bounds import MAX_EVENT_ID

comptime NO_LIMIT: Int = 4_611_686_018_427_387_904
"""A `Query.limit` that asks for every record."""

comptime UNSPECIFIED: StaticString = "unspecified"
"""The token of a value this release does not know."""


def component_tokens() -> List[String]:
    """The tokens of `HardwareComponent`'s values, at the numbers of the values: the name without `HARDWARE_COMPONENT_`, in lower
    case."""
    return ["unspecified", "memory", "cpu", "pcie", "disk", "thermal", "power", "board", "host"]


def severity_tokens() -> List[String]:
    """The tokens of `HardwareSeverity`'s values, at the numbers of the values, least bad first after `unspecified`: those at or
    after one are at least as bad."""
    return ["unspecified", "info", "warning", "critical"]


def state_tokens() -> List[String]:
    """The tokens of `HardwareEventState`'s values, at the numbers of the values."""
    return ["unspecified", "event", "asserted", "deasserted"]


def _token_of(table: List[String], number: Int) -> String:
    """The token of the value `number`; `unspecified` for one the table does not know."""
    if number < 0 or number >= len(table):
        return String(UNSPECIFIED)
    return table[number].copy()


def _number_of(table: List[String], token: String) -> Int:
    """The number of the value whose token is `token`, read without regard to the case of its letters (the Rust upper-cases the
    token and reads the name of a value); 0, `unspecified`, for a token the table does not know."""
    var lower = token.lower()
    for i in range(len(table)):
        if table[i] == lower:
            return i
    return 0


def component_token(value: Int) -> String:
    """The token of the component `value`; `unspecified` for a value this release does not know."""
    return _token_of(component_tokens(), value)


def severity_token(value: Int) -> String:
    """The token of the severity `value`; `unspecified` for a value this release does not know."""
    return _token_of(severity_tokens(), value)


def state_token(value: Int) -> String:
    """The token of the state `value`; `unspecified` for a value this release does not know."""
    return _token_of(state_tokens(), value)


struct Record(Copyable, Equatable, Movable, Writable):
    """One record of a host's hardware event log, as every store keeps it (docs/design/host-health-alerts.md, section 2.1). A
    file holds it as one JSON line; a field a later release adds is ignored by this one, and a field this one adds and an earlier
    line lacks reads as its default."""

    var host_id: String
    """The host."""
    var event_id: String
    """The source and its own id: the record's key, with the host."""
    var machine_serial: String
    """The machine's hardware serial, from the host's inventory record; empty for none."""
    var time_unix: UInt64
    """When the source says it happened."""
    var observed_unix: UInt64
    """When the coordinator first had it."""
    var boot_id: String
    """The boot it was read in; empty for none."""
    var of_previous_boot: Bool
    """Whether the source says it happened before that boot."""
    var component: String
    """The part of the machine, a token (`memory`)."""
    var subject: String
    """Which one (`DIMM D1`)."""
    var severity: String
    """How bad, a token (`critical`)."""
    var state: String
    """Whether it happened, or a condition began or ended, a token (`asserted`)."""
    var source: String
    """The source (`sel`)."""
    var code: String
    """The normalized fault (`memory_uncorrectable`)."""
    var message: String
    """One line a person reads."""
    var raw: String
    """The source's own line."""
    var about: String
    """The `event_id` of the record it is about; empty for none."""
    var by: String
    """For an operator's note, the operator; empty otherwise."""

    def __init__(out self):
        """A record of nothing: every text empty and every number 0 (the Rust's `Default`)."""
        self.host_id = String()
        self.event_id = String()
        self.machine_serial = String()
        self.time_unix = 0
        self.observed_unix = 0
        self.boot_id = String()
        self.of_previous_boot = False
        self.component = String()
        self.subject = String()
        self.severity = String()
        self.state = String()
        self.source = String()
        self.code = String()
        self.message = String()
        self.raw = String()
        self.about = String()
        self.by = String()

    @staticmethod
    def of(
        host: HostId, serial: String, boot_id: String, observed_unix: UInt64, event: HardwareEvent
    ) -> Record:
        """The record of `event`, as `host`, whose machine's serial is `serial`, read in the boot `boot_id`, first had at
        `observed_unix`."""
        var out = Record()
        out.host_id = host.as_str()
        out.event_id = event.event_id.copy()
        out.machine_serial = serial.copy()
        out.time_unix = event.time_unix
        out.observed_unix = observed_unix
        out.boot_id = boot_id.copy()
        out.of_previous_boot = event.of_previous_boot
        out.component = component_token(Int(event.component.value))
        out.subject = event.subject.copy()
        out.severity = severity_token(Int(event.severity.value))
        out.state = state_token(Int(event.state.value))
        out.source = event.source.copy()
        out.code = event.code.copy()
        out.message = event.message.copy()
        out.raw = event.raw.copy()
        out.about = event.about.copy()
        return out^

    def to_proto(self) -> HardwareRecord:
        """The record as `Hardware.Log` answers it: a token this release does not know is unspecified."""
        var event = HardwareEvent(
            self.event_id.copy(),
            self.time_unix,
            self.of_previous_boot,
            HardwareComponent(_number_of(component_tokens(), self.component)),
            self.subject.copy(),
            HardwareSeverity(_number_of(severity_tokens(), self.severity)),
            HardwareEventState(_number_of(state_tokens(), self.state)),
            self.source.copy(),
            self.code.copy(),
            self.message.copy(),
            self.raw.copy(),
            self.about.copy(),
        )
        return HardwareRecord(
            self.host_id.copy(),
            self.machine_serial.copy(),
            self.observed_unix,
            self.boot_id.copy(),
            self.by.copy(),
            Optional[HardwareEvent](event^),
        )

    def place(self) -> Place:
        """Where the record stands in the log's order."""
        return Place(self.time_unix, self.host_id, self.event_id)

    def to_json(self) -> String:
        """The record as one JSON line, compact, its fields in the order of the struct, as `serde_json::to_string` writes it."""
        var w = ObjectWriter(False)
        w.put_string("host_id", self.host_id)
        w.put_string("event_id", self.event_id)
        w.put_string("machine_serial", self.machine_serial)
        w.put_u64("time_unix", self.time_unix)
        w.put_u64("observed_unix", self.observed_unix)
        w.put_string("boot_id", self.boot_id)
        w.put_bool("of_previous_boot", self.of_previous_boot)
        w.put_string("component", self.component)
        w.put_string("subject", self.subject)
        w.put_string("severity", self.severity)
        w.put_string("state", self.state)
        w.put_string("source", self.source)
        w.put_string("code", self.code)
        w.put_string("message", self.message)
        w.put_string("raw", self.raw)
        w.put_string("about", self.about)
        w.put_string("by", self.by)
        return write_text(w^.build())

    @staticmethod
    def from_json(text: String) raises JsonError -> Record:
        """The record a line of JSON holds: `host_id`, `event_id`, `time_unix`, `observed_unix`, `component`, `severity`, `state`,
        `source`, `code` and `message` are required, the rest read as their defaults when absent, and a member this release does
        not know is ignored."""
        var fields = String(
            "host_id event_id machine_serial? time_unix observed_unix boot_id? of_previous_boot? component subject? severity"
            " state source code message raw? about? by?"
        )
        var obj = struct_object(parse_document(text), "struct Record", fields, True)
        var out = Record()
        out.host_id = req_string(obj, "host_id", True)
        out.event_id = req_string(obj, "event_id", True)
        out.machine_serial = string_or(obj, "machine_serial", String(), True)
        out.time_unix = req_u64(obj, "time_unix", True)
        out.observed_unix = req_u64(obj, "observed_unix", True)
        out.boot_id = string_or(obj, "boot_id", String(), True)
        out.of_previous_boot = bool_or(obj, "of_previous_boot", False, True)
        out.component = req_string(obj, "component", True)
        out.subject = string_or(obj, "subject", String(), True)
        out.severity = req_string(obj, "severity", True)
        out.state = req_string(obj, "state", True)
        out.source = req_string(obj, "source", True)
        out.code = req_string(obj, "code", True)
        out.message = req_string(obj, "message", True)
        out.raw = string_or(obj, "raw", String(), True)
        out.about = string_or(obj, "about", String(), True)
        out.by = string_or(obj, "by", String(), True)
        return out^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.event_id == other.event_id
            and self.machine_serial == other.machine_serial
            and self.time_unix == other.time_unix
            and self.observed_unix == other.observed_unix
            and self.boot_id == other.boot_id
            and self.of_previous_boot == other.of_previous_boot
            and self.component == other.component
            and self.subject == other.subject
            and self.severity == other.severity
            and self.state == other.state
            and self.source == other.source
            and self.code == other.code
            and self.message == other.message
            and self.raw == other.raw
            and self.about == other.about
            and self.by == other.by
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Record ", self.to_json())


struct Place(Copyable, Equatable, Movable, Writable):
    """Where a record stands in the log's order: the log lists the greatest first."""

    var time_unix: UInt64
    """When the source says it happened."""
    var host_id: String
    """The host."""
    var event_id: String
    """The record's id."""

    def __init__(out self, time_unix: UInt64, host_id: String, event_id: String):
        self.time_unix = time_unix
        self.host_id = host_id.copy()
        self.event_id = event_id.copy()

    def token(self) -> String:
        """The page token that names this place."""
        return String(self.time_unix) + "." + self.host_id + "." + self.event_id

    def before(self, other: Self) -> Bool:
        """Whether this place is less than `other`: by the time, then by the bytes of the host id, then of the `event_id` (the
        Rust's derived `Ord`)."""
        if self.time_unix != other.time_unix:
            return self.time_unix < other.time_unix
        if self.host_id != other.host_id:
            return key_less(self.host_id, other.host_id)
        return key_less(self.event_id, other.event_id)

    @staticmethod
    def parse(token: String) -> Optional[Place]:
        """The place `token` names, if it is a token this coordinator gives: decimal digits, a host id and an `event_id` of 1 to 64
        bytes, joined by `.`."""
        var bytes = token.as_bytes()
        var first = -1
        var second = -1
        for i in range(len(bytes)):
            if Int(bytes[i]) == 46:
                if first < 0:
                    first = i
                else:
                    second = i
                    break
        if second < 0:
            return Optional[Place]()
        var time = _digits(bytes, 0, first)
        if not time:
            return Optional[Place]()
        var host = String(token[byte=first + 1 : second])
        try:
            host = HostId.parse(host).as_str()
        except _:
            return Optional[Place]()
        var event_id = String(token[byte = second + 1 :])
        var size = event_id.byte_length()
        if size < 1 or size > MAX_EVENT_ID:
            return Optional[Place]()
        return Optional[Place](Place(time.value(), host, event_id))

    def __eq__(self, other: Self) -> Bool:
        return self.time_unix == other.time_unix and self.host_id == other.host_id and self.event_id == other.event_id

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Place { ", self.token(), " }")


def _digits(bytes: Span[UInt8, _], start: Int, end: Int) -> Optional[UInt64]:
    """The number the decimal digits of `bytes[start:end]` spell: none for no digit, a byte that is no digit, or a number past a
    `u64`."""
    if end <= start:
        return Optional[UInt64]()
    var limit = UInt64(18446744073709551615)
    var n = UInt64(0)
    for i in range(start, end):
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            return Optional[UInt64]()
        var d = UInt64(b - 48)
        if n > (limit - d) // 10:
            return Optional[UInt64]()
        n = n * 10 + d
    return Optional[UInt64](n)


struct Query(Copyable, Equatable, Movable, Writable):
    """What a page of the log asks for: the records that match every filter set, newest first, after a place, at most `limit`."""

    var host_id: Optional[String]
    """Only this host's records."""
    var serial: Optional[String]
    """Only the records of the machine with this serial."""
    var since_unix: UInt64
    """Only the records the source says happened at or after this time."""
    var component: Optional[String]
    """Only the records of this component, a token."""
    var severities: List[String]
    """Only the records of these severities, tokens; every record when empty."""
    var after: Optional[Place]
    """Only the records after this place in the log's order (older, or equal in time and lower in host id and `event_id`)."""
    var limit: Int
    """The most records."""

    def __init__(out self):
        """The query of nothing: every record, a limit of 0."""
        self.host_id = Optional[String]()
        self.serial = Optional[String]()
        self.since_unix = 0
        self.component = Optional[String]()
        self.severities = List[String]()
        self.after = Optional[Place]()
        self.limit = 0

    @staticmethod
    def of_limit(limit: Int) -> Query:
        """The query of every record, at most `limit` of them."""
        var out = Query()
        out.limit = limit
        return out^

    def matches(self, record: Record) -> Bool:
        """Whether `record` matches every filter of the query, its place included."""
        if self.host_id and self.host_id.value() != record.host_id:
            return False
        if self.serial and self.serial.value() != record.machine_serial:
            return False
        if record.time_unix < self.since_unix:
            return False
        if self.component and self.component.value() != record.component:
            return False
        if len(self.severities) > 0:
            var listed = False
            for i in range(len(self.severities)):
                if self.severities[i] == record.severity:
                    listed = True
            if not listed:
                return False
        if self.after and not record.place().before(self.after.value()):
            return False
        return True

    def page_of(self, records: List[Record]) -> List[Record]:
        """The page of `records` the query asks for, newest first."""
        var found = List[Int]()
        for i in range(len(records)):
            if self.matches(records[i]):
                found.append(i)
        var order = _newest_first(records, found^)
        var page = List[Record]()
        for i in range(len(order)):
            if len(page) >= self.limit:
                break
            page.append(records[order[i]].copy())
        return page^

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host_id == other.host_id
            and self.serial == other.serial
            and self.since_unix == other.since_unix
            and self.component == other.component
            and self.severities == other.severities
            and self.after == other.after
            and self.limit == other.limit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Query { limit: ", self.limit, ", since_unix: ", self.since_unix)
        if self.host_id:
            writer.write(", host_id: ", self.host_id.value())
        if self.serial:
            writer.write(", serial: ", self.serial.value())
        if self.component:
            writer.write(", component: ", self.component.value())
        if self.after:
            writer.write(", after: ", self.after.value().token())
        writer.write(" }")


def _newer(a: Record, b: Record) -> Bool:
    """Whether `a` comes before `b` in the log's order, newest first: its place is greater."""
    return b.place().before(a.place())


def _newest_first(records: List[Record], var found: List[Int]) -> List[Int]:
    """The places `found` of `records` in the log's order, newest first, by a merge sort (a record's place is its key: no two
    are equal)."""
    var width = 1
    var n = len(found)
    while width < n:
        var merged = List[Int]()
        var at = 0
        while at < n:
            var mid = min(at + width, n)
            var end = min(at + 2 * width, n)
            var l = at
            var r = mid
            while l < mid and r < end:
                if _newer(records[found[r]], records[found[l]]):
                    merged.append(found[r])
                    r += 1
                else:
                    merged.append(found[l])
                    l += 1
            while l < mid:
                merged.append(found[l])
                l += 1
            while r < end:
                merged.append(found[r])
                r += 1
            at = end
        found = merged^
        width *= 2
    return found^
