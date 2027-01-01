# =============================================================================
# hardware_log.mojo -- where the hardware event log is kept: the `HardwareLog` trait, the log in memory, and the query a `Hardware.Log`
# request makes.
# =============================================================================
#
# Ports the store side of crates/hostkeeper-coordinator/src/hardware_log.rs (docs/design/host-health-alerts.md, section 2): the
# `HardwareLog` trait, `Held` and `MemoryLog`, `HardwareLogError`, `MAX_LOG_PAGE` and `query_of`. The record, its place and the
# query are `hardware_record.mojo`; the calls over them (`Hardware.Log`, the write of a host's records) are `hardware_calls.mojo`.
#
# A record is keyed by its host and its `event_id`, and written by a conditional insert on that key (`HardwareLog.write`): a record
# a daemon sends again, or that two coordinators receive, is written once, and a record is never changed or removed. The log is kept
# in the database's table `hardware_events` (migration `0033`, `PgHardwareLog` of `pg_hardware_log.mojo`) or, for a coordinator
# with no database, in memory (`MemoryLog`).
#
# Differences from the Rust:
# - The file store (`FileLog`, crates/hostkeeper-coordinator/src/hardware_files.rs) is not ported (Decision D5: the Mojo coordinator
#   keeps its state in the database alone); `Record.to_json` and `Record.from_json` are the line form it would use.
# - `HardwareLog` is a trait of the log's methods over `self`, and a log that holds state keeps it behind an `ArcPointer`, so its
#   copies are one log (the Rust shares an `Arc<dyn HardwareLog>`). A failure is a `LogFailure` holding the Rust's text.
# - A `Mutex` of the Rust's `MemoryLog` has no counterpart: the coordinator runs no thread here (the transport is step H11's).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_store.ordered import OrderedSet

from hostkeeper_proto.hardware import HardwareLogRequest
from hostkeeper_wire import HostId

from hostkeeper_coordinator_groups.inventory_match import is_serial

from hostkeeper_coordinator_alerts.hardware_record import (
    Place,
    Query,
    Record,
    component_tokens,
    severity_tokens,
)
from hostkeeper_coordinator_alerts.health_bounds import HealthError

comptime MAX_LOG_PAGE: Int = 256
"""The most records one `Hardware.Log` answers: a `limit` of 0, or above it, is this."""


struct LogFailure(Copyable, Equatable, Movable, Writable):
    """Why a log could not be written or read: the store's own words."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait HardwareLog(Deinitable):
    """Where a coordinator keeps the hardware event log."""

    def write(self, records: List[Record]) raises LogFailure:
        """Writes each of `records` whose host and `event_id` the log does not hold yet, and leaves the one it holds as it is:
        durable when this returns, all of them or none. Raises why they could not be written: none of them is."""
        ...

    def page(self, query: Query) raises LogFailure -> List[Record]:
        """The page `query` asks for, newest first. Raises why the log could not be read."""
        ...


def _key_of(record: Record) -> String:
    """The key of a record, its host and its `event_id` (a host id holds no NUL)."""
    return record.host_id + String("\0") + record.event_id


struct Held(Copyable, Movable):
    """The records of a log, and their keys."""

    var records: List[Record]
    var keys: OrderedSet

    def __init__(out self):
        self.records = List[Record]()
        self.keys = OrderedSet()

    def new_of(self, records: List[Record]) -> List[Record]:
        """The records of `records` whose key is held neither already nor earlier in `records`."""
        var seen = OrderedSet()
        var out = List[Record]()
        for i in range(len(records)):
            var key = _key_of(records[i])
            if not self.keys.contains(key) and seen.insert(key):
                out.append(records[i].copy())
        return out^

    def hold(mut self, record: Record):
        """Holds `record`, unless its key is held already."""
        if self.keys.insert(_key_of(record)):
            self.records.append(record.copy())

    def page(self, query: Query) -> List[Record]:
        """The page `query` asks for."""
        return query.page_of(self.records)


struct MemoryLog(HardwareLog, Copyable, Movable):
    """The log in this process alone: a coordinator with no database (a test's). Its copies are one log."""

    var held: ArcPointer[Held]

    def __init__(out self):
        self.held = ArcPointer[Held](Held())

    def write(self, records: List[Record]) raises LogFailure:
        var fresh = self.held[].new_of(records)
        for i in range(len(fresh)):
            self.held[].hold(fresh[i])

    def page(self, query: Query) raises LogFailure -> List[Record]:
        return self.held[].page(query)


struct HardwareLogError(Copyable, Movable, Writable):
    """Why a host's hardware records were not written."""

    comptime REFUSED: UInt8 = 0
    """The host's health breaks a bound of `hostkeeper.agent.v1.HostHealth`: none of its records is written."""
    comptime STORE: UInt8 = 1
    """The enrollment store could not be read for the host's inventory record, or the log could not be written: none of its
    records is written, and a daemon sends them again."""

    var kind: UInt8
    var health: Optional[HealthError]
    """The bound it breaks (`REFUSED`)."""
    var why: String
    """The store's words (`STORE`)."""

    def __init__(out self, kind: UInt8, var health: Optional[HealthError], why: String):
        self.kind = kind
        self.health = health^
        self.why = why.copy()

    @staticmethod
    def refused(var health: HealthError) -> Self:
        """The host's health is refused for `health`."""
        return Self(Self.REFUSED, Optional[HealthError](health^), String())

    @staticmethod
    def store(why: String) -> Self:
        """The log or the enrollment store failed for `why`."""
        return Self(Self.STORE, Optional[HealthError](), why)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.REFUSED:
            writer.write("the host's health is refused: ", self.health.value())
        else:
            writer.write("the hardware event log could not be written: ", self.why)


def query_of(request: HardwareLogRequest) -> Optional[Query]:
    """The query of `request`; none when a filter or the page token is not one this coordinator takes."""
    var query = Query()
    if request.host_id:
        try:
            query.host_id = Optional[String](HostId.parse(request.host_id.value()).as_str())
        except _:
            return Optional[Query]()
    if request.serial:
        if not is_serial(request.serial.value()):
            return Optional[Query]()
        query.serial = Optional[String](request.serial.value().copy())
    var components = component_tokens()
    var component = Int(request.component.value)
    if component < 0 or component >= len(components):
        return Optional[Query]()
    if component > 0:
        query.component = Optional[String](components[component].copy())
    var severities = severity_tokens()
    var severity = Int(request.severity.value)
    if severity < 0 or severity >= len(severities):
        return Optional[Query]()
    if severity > 0:
        for i in range(severity, len(severities)):
            query.severities.append(severities[i].copy())
    if request.page_token != "":
        var after = Place.parse(request.page_token)
        if not after:
            return Optional[Query]()
        query.after = after^
    query.since_unix = request.since_unix
    var limit = Int(request.limit)
    if limit == 0 or limit > MAX_LOG_PAGE:
        limit = MAX_LOG_PAGE
    query.limit = limit
    return Optional[Query](query^)
