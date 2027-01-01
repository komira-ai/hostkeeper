# =============================================================================
# testing_hardware.mojo -- what the tests of the hardware event log are written with, and the contract every store of the log keeps.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/hardware_log_tests.rs and log_records_tests.rs (`record`, `mixed`, `keys`, `event`,
# `health`, `Broken`, `Faulty`, the contract: `Subject`, `contract_records`, `contract_queries` and `conformance`). No production
# module imports this one; the tests of the in-memory log and of the database's (`pg_hardware_log.mojo`) both run `conformance`.
#
# Differences from the Rust: a `Subject` hands out its log as an associated type (`Log`) where the Rust hands out an
# `Arc<dyn HardwareLog>`; `conformance` asserts with `std.testing` where the Rust's asserts.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from hostkeeper_proto.hardware import HardwareLogRequest
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    FilesystemUse,
    HostHealth,
    SourceState,
)
from hostkeeper_wire import HostId

from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, LogFailure, MemoryLog
from hostkeeper_coordinator_alerts.hardware_record import NO_LIMIT, Place, Query, Record

comptime NOW: UInt64 = 1_800_000_000
"""The time the coordinators of the hardware tests read."""


def host(name: String) raises -> HostId:
    """The host `name`."""
    return HostId.parse(name)


def record(host: String, event_id: String, time_unix: UInt64, component: String, severity: String) -> Record:
    """A record of `host` with `event_id` at `time_unix`, of `component` and `severity`, every other field set."""
    var out = Record()
    out.host_id = host.copy()
    out.event_id = event_id.copy()
    out.machine_serial = "SN-" + host
    out.time_unix = time_unix
    out.observed_unix = time_unix + 60
    out.boot_id = "b7c1"
    out.of_previous_boot = True
    out.component = component.copy()
    out.subject = "DIMM D1"
    out.severity = severity.copy()
    out.state = "event"
    out.source = "sel"
    out.code = "memory_uncorrectable"
    out.message = event_id + " on " + host
    out.raw = "01a4 | Memory | Uncorrectable ECC | Asserted"
    return out^


def mixed() -> List[Record]:
    """A mix of hosts, times, parts and severities: two records share a time, two a host."""
    var out = List[Record]()
    out.append(record("host-a", "sel:01", 100, "memory", "critical"))
    out.append(record("host-b", "smart:nvme0", 300, "disk", "warning"))
    out.append(record("host-a", "journal:7", 300, "cpu", "info"))
    out.append(record("host-c", "baseline:mem", 200, "memory", "warning"))
    out.append(record("host-a", "sel:02", 300, "memory", "critical"))
    return out^


def key(host: String, event_id: String) -> String:
    """`host/event_id`, a record's key as text."""
    return host + "/" + event_id


def keys(records: List[Record]) -> List[String]:
    """The keys of `records`, in their order."""
    var out = List[String]()
    for i in range(len(records)):
        out.append(key(records[i].host_id, records[i].event_id))
    return out^


def every[L: HardwareLog](log: L) raises LogFailure -> List[Record]:
    """The whole log, newest first."""
    return log.page(Query.of_limit(NO_LIMIT))


def request() -> HardwareLogRequest:
    """A `Hardware.Log` request with no filter and no limit."""
    return HardwareLogRequest(
        Optional[String](),
        Optional[String](),
        0,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_UNSPECIFIED),
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_UNSPECIFIED),
        0,
        String(),
    )


struct Broken(HardwareLog, Copyable, Movable):
    """A log whose every call fails."""

    def __init__(out self):
        pass

    def write(self, records: List[Record]) raises LogFailure:
        raise LogFailure("the disk is gone")

    def page(self, query: Query) raises LogFailure -> List[Record]:
        raise LogFailure("the disk is gone")


struct _Switches(Movable):
    var reads: Bool
    var writes: Bool

    def __init__(out self):
        self.reads = False
        self.writes = False


struct Faulty(HardwareLog, Copyable, Movable):
    """A log in memory whose reads and writes fail while a test says so. Its copies are one log."""

    var log: MemoryLog
    var switches: ArcPointer[_Switches]

    def __init__(out self):
        self.log = MemoryLog()
        self.switches = ArcPointer[_Switches](_Switches())

    def fail_reads(self, on: Bool):
        """Makes every read fail, or work again."""
        self.switches[].reads = on

    def fail_writes(self, on: Bool):
        """Makes every write fail, or work again."""
        self.switches[].writes = on

    def write(self, records: List[Record]) raises LogFailure:
        if self.switches[].writes:
            raise LogFailure("the log refused the write")
        self.log.write(records)

    def page(self, query: Query) raises LogFailure -> List[Record]:
        if self.switches[].reads:
            raise LogFailure("the log refused the read")
        return self.log.page(query)


def event(event_id: String) -> HardwareEvent:
    """The event `event_id` of the incident's DIMM, every field set."""
    return HardwareEvent(
        event_id.copy(),
        1_795_662_012,
        True,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_MEMORY),
        "DIMM D1",
        HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL),
        HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT),
        "sel",
        "memory_uncorrectable",
        "Uncorrectable ECC error on DIMM D1",
        "01a4 | Memory #0x53 DIMM_D1 | Uncorrectable ECC | Asserted",
        String(),
    )


def health(var events: List[HardwareEvent]) -> HostHealth:
    """A host's health in the boot `b7c1` holding `events`."""
    return HostHealth(events^, None, "b7c1", 0, False, List[SourceState](), List[FilesystemUse]())


# ---- the contract every store of the log keeps -----------------------------------------------------------------------


trait Subject(Movable, Deinitable):
    """A store of the log under `conformance`: the one live, and one started again on what the live one made durable."""

    comptime Log: HardwareLog

    def live(mut self) raises LogFailure -> Self.Log:
        """The store that writes."""
        ...

    def restarted(mut self) raises LogFailure -> Self.Log:
        """A store started again on what the live one holds."""
        ...


def contract_records() -> List[Record]:
    """The records of the contract: `mixed`, with keys that sort apart byte by byte and by a language's collation (upper case
    before lower, `-` before `_`), and a time past `i32`."""
    var out = mixed()
    out.append(record("host-a", "SEL:9", 300, "memory", "critical"))
    out.append(record("host-a", "sel_10", 300, "memory", "critical"))
    out.append(record("host-a", "sel-10", 300, "memory", "critical"))
    out.append(record("host-b", "panic:2b6f9c1e", 4_102_444_800, "board", "critical"))
    return out^


def _after(time_unix: UInt64, host: String, event_id: String) -> Optional[Place]:
    return Optional[Place](Place(time_unix, host, event_id))


def contract_queries() -> List[Query]:
    """The queries of the contract: every filter alone and together, and pages after a place."""
    var out = List[Query]()
    out.append(Query.of_limit(100))
    out.append(Query.of_limit(3))
    var by_host = Query.of_limit(100)
    by_host.host_id = Optional[String]("host-a")
    out.append(by_host^)
    var by_serial = Query.of_limit(100)
    by_serial.serial = Optional[String]("SN-host-b")
    out.append(by_serial^)
    var since = Query.of_limit(100)
    since.since_unix = 300
    out.append(since^)
    var bad_memory = Query.of_limit(100)
    bad_memory.component = Optional[String]("memory")
    bad_memory.severities = ["warning", "critical"]
    out.append(bad_memory^)
    var after_tie = Query.of_limit(100)
    after_tie.after = _after(300, "host-a", "sel:02")
    out.append(after_tie^)
    var after_dash = Query.of_limit(2)
    after_dash.after = _after(300, "host-a", "sel-10")
    out.append(after_dash^)
    var host_after = Query.of_limit(100)
    host_after.host_id = Optional[String]("host-c")
    host_after.after = _after(200, "host-c", "baseline:mem")
    out.append(host_after^)
    return out^


def conformance[S: Subject](mut subject: S) raises:
    """Asserts that `subject` keeps the contract of `HardwareLog`: an empty store lists nothing; each query of `contract_queries`
    answers exactly the records `Query.page_of` picks of `contract_records`, in its order, field for field; a record written again,
    alone or in a write with new ones, is left as first written and the new ones are written; and a store started again lists the
    same."""
    var live = subject.live()
    assert_equal(len(every(live)), 0)
    var records = contract_records()
    var first = List[Record]()
    var rest = List[Record]()
    for i in range(len(records)):
        if i < 4:
            first.append(records[i].copy())
        else:
            rest.append(records[i].copy())
    live.write(first)
    var changed = first[0].copy()
    changed.message = "a second reading"
    var again = List[Record]()
    again.append(changed^)
    for i in range(len(rest)):
        again.append(rest[i].copy())
    again.append(rest[0].copy())
    live.write(again)
    # The live store first: starting another may stop it (the database's lock moves).
    _check(live, records)
    var restarted = subject.restarted()
    _check(restarted, records)


def _check[L: HardwareLog](store: L, records: List[Record]) raises:
    """Each query of the contract gets from `store` the page the reference picks."""
    var queries = contract_queries()
    for i in range(len(queries)):
        var got = store.page(queries[i])
        var want = queries[i].page_of(records)
        assert_equal(len(got), len(want))
        for j in range(len(got)):
            assert_equal(got[j], want[j])


struct OnMemory(Subject):
    """The in-memory store: started again, it is the same store."""

    comptime Log = MemoryLog

    var log: MemoryLog

    def __init__(out self):
        self.log = MemoryLog()

    def live(mut self) raises LogFailure -> MemoryLog:
        return self.log.copy()

    def restarted(mut self) raises LogFailure -> MemoryLog:
        return self.log.copy()
