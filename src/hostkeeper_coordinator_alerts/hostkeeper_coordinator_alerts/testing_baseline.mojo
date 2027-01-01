# =============================================================================
# testing_baseline.mojo -- what the tests of the capacity baselines are written with, and the contract every store of them keeps.
# =============================================================================
#
# The helpers of crates/hostkeeper-coordinator/src/baseline_tests.rs, baseline_judge_tests.rs and baseline_store_tests.rs
# (`capacity`, `health`, `two_open`, `Broken`, `Unwritable`, `baseline`, the contract: `Subject` and `conformance`). No production
# module imports this one; the tests of the in-memory store and of the database's (`pg_baselines.mojo`) both run `conformance`.
#
# Differences from the Rust: a `Subject` hands out its store as an associated type (`Store`) where the Rust hands out an
# `Arc<dyn BaselineStore>`; `conformance` asserts with `std.testing` where the Rust's asserts.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.maintenance_runs import Run, RunHost, Step
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat as decide_beat, id, native, role
from hostkeeper_wire import Platform

from hostkeeper_coordinator_fleet.seams import NoSeams

from hostkeeper_coordinator_groups.testing import GroupsRig

from hostkeeper_proto.host_health import (
    Baseline,
    BaselineDisk,
    BaselineNic,
    FilesystemUse,
    HardwareEvent,
    HostHealth,
    MemoryDevice,
    SourceState,
    SourceStatus,
)

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Open, Slot
from hostkeeper_coordinator_alerts.baseline_store import BaselineFailure, BaselineStore, MemoryBaselines
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog, LogFailure
from hostkeeper_coordinator_alerts.hardware_record import Query, Record

comptime NOW: UInt64 = 1_800_000_000
"""The time the coordinators of the baseline tests start at."""

comptime BEFORE: UInt64 = 268_320_876
"""The incident's `MemTotal` before the fault, KiB."""

comptime AFTER: UInt64 = 251_543_660
"""The incident's `MemTotal` after the fault, KiB."""

comptime INSTALLED: UInt64 = 274_877_906_944
"""The installed memory of the incident host: 16 modules of 16 GiB (256 GiB), bytes."""

comptime UNREADABLE: StaticString = "the baselines cannot be read"
"""What a store that cannot be read says."""

comptime UNWRITABLE: StaticString = "the baselines cannot be written"
"""What a store that cannot be written says."""

comptime LOG_UNWRITABLE: StaticString = "the log cannot be written"
"""What a log that cannot be written says."""


def gib(n: UInt64) -> UInt64:
    """`n` GiB in bytes."""
    return n << 30


def capacity(mem_kib: UInt64) -> Capacity:
    """The capacity of a host of `mem_kib` of memory and 64 CPUs."""
    var out = Capacity()
    out.mem_total_kib = mem_kib
    out.cpus_present = 64
    return out^


def health(boot: String, mem_kib: UInt64) -> HostHealth:
    """A health of the boot `boot` whose daemon found a clean shutdown before it, reporting `mem_kib`."""
    var said = Baseline(mem_kib, List[MemoryDevice](), 64, 64, String(), List[BaselineDisk](), List[BaselineNic]())
    return HostHealth(
        List[HardwareEvent](),
        Optional[Baseline](said^),
        boot.copy(),
        NOW - 100,
        True,
        List[SourceState](),
        List[FilesystemUse](),
    )


def two_open() -> HostBaseline:
    """A baseline whose last report is the incident's, in the boot `b1`, with two assertions open."""
    var out = HostBaseline()
    out.high = capacity(BEFORE)
    out.last = capacity(AFTER)
    out.boot_id = "b1"
    out.boot_first_unix = NOW - 1_000
    out.open.append(Open("memory", "memory", "baseline:first"))
    out.open.append(Open("nvme1n1", "disk", "baseline:second"))
    return out^


struct _Switches(Movable):
    var reads: Bool
    var writes: Bool

    def __init__(out self):
        self.reads = False
        self.writes = False


struct Broken(BaselineStore, Copyable, Movable):
    """A store that fails the reads or the writes it is told to, over a memory store. Its copies are one store."""

    var held: MemoryBaselines
    var switches: ArcPointer[_Switches]

    def __init__(out self, reads: Bool = False, writes: Bool = False):
        self.held = MemoryBaselines()
        self.switches = ArcPointer[_Switches](_Switches())
        self.switches[].reads = reads
        self.switches[].writes = writes

    def get(self, host: String) raises BaselineFailure -> Optional[HostBaseline]:
        if self.switches[].reads:
            raise BaselineFailure(String(UNREADABLE))
        return self.held.get(host)

    def all(self) raises BaselineFailure -> OrderedMap[HostBaseline]:
        if self.switches[].reads:
            raise BaselineFailure(String(UNREADABLE))
        return self.held.all()

    def put(self, host: String, baseline: HostBaseline) raises BaselineFailure:
        if self.switches[].writes:
            raise BaselineFailure(String(UNWRITABLE))
        self.held.put(host, baseline)


struct Unwritable(HardwareLog, Copyable, Movable):
    """A hardware log that cannot be written and lists nothing."""

    def __init__(out self):
        pass

    def write(self, records: List[Record]) raises LogFailure:
        raise LogFailure(String(LOG_UNWRITABLE))

    def page(self, query: Query) raises LogFailure -> List[Record]:
        return List[Record]()


def baseline(n: UInt64) -> HostBaseline:
    """A baseline of every field set, and another for each `n`."""
    var high = Capacity()
    high.mem_total_kib = 268_320_876 + n
    high.memory_devices.append(Slot("DIMM D1", gib(16)))
    high.memory_devices.append(Slot("DIMM D2", gib(16)))
    high.cpus_present = 2
    high.disks.append(Disk("nvme0n1", 1_000_204_886_016, 0xABCD + n))
    high.nics.append(Nic("eno1", 10_000))
    var last = high.copy()
    last.mem_total_kib = 251_543_660
    var out = HostBaseline()
    out.installed_memory_bytes = gib(256)
    out.memory_modules = 16
    out.confirmed = n % 2 == 0
    out.last = last^
    out.high = high^
    out.boot_id = "boot-" + String(n)
    out.boot_first_unix = 1_800_000_000 + n
    out.open.append(Open("memory", "memory", "baseline:" + String(n)))
    return out^


# ---- the contract every store of the baselines keeps -------------------------------------------------------------------


trait Subject(Movable, Deinitable):
    """A store of the baselines under `conformance`: the one live, and one started again on what the live one made durable."""

    comptime Store: BaselineStore

    def live(mut self) raises BaselineFailure -> Self.Store:
        """The store that writes."""
        ...

    def restarted(mut self) raises BaselineFailure -> Self.Store:
        """A store started again on what the live one holds."""
        ...




def conformance[S: Subject](mut subject: S) raises:
    """Asserts that `subject` keeps the contract of `BaselineStore`: an empty store holds none; a baseline is read back field for
    field, by its host (`host-a` and `host-A` are two hosts: keys are compared byte by byte), and `all` lists them in that order; a
    put replaces the baseline of its host alone; and a store started again holds what the live one did and writes beside it."""
    var store = subject.live()
    assert_true(not store.get("host-a"))
    assert_equal(len(store.all()), 0)

    var a = baseline(1)
    var upper = baseline(2)
    var empty = HostBaseline()
    store.put("host-a", a)
    store.put("host-A", upper)
    store.put("host-empty", empty)
    assert_true(store.get("host-a").value() == a)
    assert_true(store.get("host-A").value() == upper)
    assert_true(store.get("host-empty").value() == empty)
    assert_true(not store.get("host-b"))
    var held = OrderedMap[HostBaseline]()
    _ = held.insert("host-A", upper.copy())
    _ = held.insert("host-a", a.copy())
    _ = held.insert("host-empty", empty.copy())
    assert_true(store.all() == held)
    assert_equal(store.all().keys(), ["host-A", "host-a", "host-empty"])

    var changed = a.copy()
    changed.confirmed = not a.confirmed
    changed.boot_id = "boot-new"
    changed.open = List[Open]()
    store.put("host-a", changed)
    assert_true(store.get("host-a").value() == changed)
    _ = held.insert("host-a", changed.copy())
    assert_true(store.all() == held)

    assert_true(subject.restarted().all() == held)
    var third = baseline(3)
    subject.restarted().put("host-c", third)
    _ = held.insert("host-c", third.copy())
    assert_true(subject.restarted().all() == held)


struct OnMemory(Subject):
    """The in-memory store: started again, it is the same store."""

    comptime Store = MemoryBaselines

    var store: MemoryBaselines

    def __init__(out self):
        self.store = MemoryBaselines()

    def live(mut self) raises BaselineFailure -> MemoryBaselines:
        return self.store.copy()

    def restarted(mut self) raises BaselineFailure -> MemoryBaselines:
        return self.store.copy()


# ---- the coordinator ---------------------------------------------------------------------------------------------------


def rig_at_now() raises -> GroupsRig:
    """A coordinator whose Unix time reads `NOW`, over one fake backend."""
    var out = GroupsRig()
    out.unix.set(NOW)
    return out^


def hear_as(rig: GroupsRig, host: String, platform: Platform) raises:
    """The coordinator hears the host `host` as a daemon of `platform` running the legacy service: the fleet then holds its node
    with that platform."""
    var seams = NoSeams()
    rig.c.core.lock_fleet(seams)
    var state = rig.c.core.take_state()
    var said = decide_beat("1.0")
    said.platform = platform
    state.fleet.record_in(String(LEGACY), id(host), role("daemon"), said^, 1000)
    state.fleet = native(state.fleet, SMap[Desired]())
    rig.c.core.put_state(state^)
    rig.c.core.unlock_fleet()


struct Turn(Copyable, Movable):
    """A host's place in a maintenance run."""

    var host: String
    var step: Step

    def __init__(out self, host: String, step: Step):
        self.host = host.copy()
        self.step = step


def seed_run(mut rig: GroupsRig, turns: List[Turn]) raises:
    """Replaces the maintenance runs by one run `r1` that holds each of `turns`."""
    var open = rig.c.core.ops.open_change(Write.BEFORE_MEMORY)
    var run = Run("r1", "test", "alice", 1)
    for i in range(len(turns)):
        var row = RunHost(turns[i].host.copy(), turns[i].step, 0)
        row.host_group = "alpha"
        run.hosts.append(row^)
    open.state.maintenance_runs = List[Run]()
    open.state.maintenance_runs.append(run^)
    _ = rig.c.core.ops.land(open^, AuditEntry.new("test", "seed"))
