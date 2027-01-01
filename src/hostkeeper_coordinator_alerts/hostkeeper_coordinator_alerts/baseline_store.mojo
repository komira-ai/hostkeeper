# =============================================================================
# baseline_store.mojo -- where the hosts' capacity baselines are kept, and the calls over them: the installed memory an inventory
# gives a host, the rebaseline an operator makes, and the judging of a heartbeat's health.
# =============================================================================
#
# Ports the rest of crates/hostkeeper-coordinator/src/baseline.rs (docs/design/host-health-alerts.md, section 4.3): the
# `BaselineStore` trait, `MemoryBaselines`, `RebaselineError`, and the `impl Coordinator` of `set_installed_memory`,
# `rebaseline_capacity` and `judge_health`, with the private `is_mac` and `in_maintenance_turn`.
#
# A heartbeat's health is judged by `judge_health`: the baseline is read, the pure judge (`baseline_judge.judge`) answers the
# baseline it becomes and the records the report owes the host's log (`capacity_short`, `unexpected_reboot`), the records are
# written, and the baseline is put when it changed. Records go first: a baseline put after them whose write failed is judged again by
# the next heartbeat, and a record written again by its id is left as it is.
#
# The baselines are kept in the database's table `host_baselines` (`PgBaselines`, pg_baselines.mojo) or, for a coordinator with no
# database, in memory (`MemoryBaselines`), behind `BaselineStore`. `BaselinesOver` gives the groups' `Baselines` seam (which the
# inventory's calls ask the installed memory of, and set it through) over any `BaselineStore`.
#
# Differences from the Rust:
# - The calls are free functions over the fleet's `Core`, the enrollment (`EnrolledHosts`), the hardware log (`HardwareLog`) and the
#   baselines (`BaselineStore`) they read, where the Rust's are methods of a `Coordinator` that holds them.
# - The Rust's `health.changing` lock (one baseline is read, changed and put by one thread at a time) has no counterpart: the
#   coordinator runs no thread here. Two coordinators over one database still overwrite each other, here as in the Rust.
# - A failure is a `BaselineFailure` holding the Rust's text (the store's words, or the log's).
# - The file store (`FileBaselines`, baseline_files.rs) is not ported (Decision D5).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_proto.host_health import HostHealth, SourceStatus
from hostkeeper_wire import HostId, Platform

from hostkeeper_coordinator_fleet.bridge import step_in_turn
from hostkeeper_coordinator_fleet.core import Core

from hostkeeper_coordinator_groups.seams import BaselineError, Baselines, EnrolledHosts, Memory

from hostkeeper_coordinator_alerts.baseline import Capacity, HostBaseline, Open
from hostkeeper_coordinator_alerts.baseline_judge import Judged, ended_record, judge
from hostkeeper_coordinator_alerts.hardware_log import HardwareLog
from hostkeeper_coordinator_alerts.hardware_record import Record
from hostkeeper_coordinator_alerts.log_records import write_own_records

comptime SMBIOS: StaticString = "smbios"
"""The name of the SMBIOS source in a host's health."""


struct BaselineFailure(Copyable, Equatable, Movable, Writable):
    """Why the baselines could not be read or written, or a judging of a health failed: the store's own words, or the log's."""

    var why: String

    def __init__(out self, why: String):
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.why)


trait BaselineStore(Deinitable):
    """Where a coordinator keeps the hosts' baselines."""

    def get(self, host: String) raises BaselineFailure -> Optional[HostBaseline]:
        """The baseline of `host`; none when the store holds none. Raises why the store could not be read."""
        ...

    def all(self) raises BaselineFailure -> OrderedMap[HostBaseline]:
        """Every host's baseline, by host id (compared byte by byte). Raises why the store could not be read."""
        ...

    def put(self, host: String, baseline: HostBaseline) raises BaselineFailure:
        """Keeps `baseline` as the baseline of `host`, in place of the one held. Raises why the store could not be written: the
        one held is then as it was."""
        ...


struct _Held(Movable):
    """What a `MemoryBaselines` and its copies hold."""

    var hosts: OrderedMap[HostBaseline]

    def __init__(out self):
        self.hosts = OrderedMap[HostBaseline]()


struct MemoryBaselines(BaselineStore, Copyable, Movable):
    """The baselines in memory: a coordinator with no database, and every test. Its copies are one store."""

    var _held: ArcPointer[_Held]

    def __init__(out self):
        self._held = ArcPointer[_Held](_Held())

    def get(self, host: String) raises BaselineFailure -> Optional[HostBaseline]:
        return self._held[].hosts.get(host)

    def all(self) raises BaselineFailure -> OrderedMap[HostBaseline]:
        return self._held[].hosts.copy()

    def put(self, host: String, baseline: HostBaseline) raises BaselineFailure:
        _ = self._held[].hosts.insert(host, baseline.copy())


struct RebaselineError(Copyable, Equatable, Movable, Writable):
    """Why a rebaseline was refused."""

    comptime NO_BASELINE: UInt8 = 0
    """The coordinator holds no baseline of the host, or its last report is empty: there is nothing to baseline it to."""
    comptime STORE: UInt8 = 1
    """The store or the log could not be read or written; `why` says why."""

    var kind: UInt8
    var why: String

    def __init__(out self, kind: UInt8, why: String = String()):
        self.kind = kind
        self.why = why.copy()

    @staticmethod
    def no_baseline() -> Self:
        """There is nothing to baseline the host to."""
        return Self(Self.NO_BASELINE)

    @staticmethod
    def store(why: String) -> Self:
        """The store or the log failed for `why`."""
        return Self(Self.STORE, why)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_BASELINE:
            writer.write("the host has no baseline to rebaseline to")
        else:
            writer.write(self.why)


struct BaselinesOver[S: BaselineStore & Copyable](Baselines, Copyable, Movable):
    """The groups' `Baselines` seam over a `BaselineStore`: the installed memory of every host that has a baseline, and the set of
    it."""

    var store: Self.S

    def __init__(out self, var store: Self.S):
        self.store = store^

    def installed_memories(self) raises BaselineError -> List[Memory]:
        var held: OrderedMap[HostBaseline]
        try:
            held = self.store.all()
        except failure:
            raise BaselineError(failure.why)
        var out = List[Memory]()
        for i in range(len(held)):
            var baseline = held.value_at(i)
            out.append(Memory(held.key_at(i), baseline.installed_memory_bytes, baseline.memory_modules))
        return out^

    def set_installed_memory(mut self, host_id: String, bytes: UInt64, modules: UInt32) raises BaselineError:
        try:
            set_installed_memory(self.store, host_id, bytes, modules)
        except failure:
            raise BaselineError(failure.why)


def set_installed_memory[
    S: BaselineStore
](store: S, host_id: String, bytes: UInt64, modules: UInt32) raises BaselineFailure:
    """Sets the installed memory of `host_id` to `bytes` in `modules` (both 0 clears it), and keeps the rest of the host's
    baseline. A host the coordinator holds no baseline of and whose memory is cleared is left with none.

    Raises `BaselineFailure`: why the baseline could not be read or written."""
    var held = store.get(host_id)
    if not held and bytes == 0 and modules == 0:
        return
    var baseline = HostBaseline()
    if held:
        baseline = held.take()
    baseline.installed_memory_bytes = bytes
    baseline.memory_modules = modules
    store.put(host_id, baseline)


def rebaseline_capacity[
    B: Backend, E: EnrolledHosts, L: HardwareLog, S: BaselineStore
](core: Core[B], enrolled: E, log: L, store: S, host: HostId) raises RebaselineError -> List[String]:
    """Rebaselines `host`: its baseline becomes its last report (the high-water marks are the last report's), confirmed, and each
    `capacity_short` assertion open is ended by a `deasserted` record about it (info, source `baseline`). Returns the event ids of
    the assertions it ended, oldest first.

    Raises `RebaselineError.NO_BASELINE`: the coordinator holds no baseline of the host, or its last report is empty.
    `RebaselineError` `STORE`: the baseline could not be read or written, or the records could not be written."""
    var held: Optional[HostBaseline]
    try:
        held = store.get(host.as_str())
    except failure:
        raise RebaselineError.store(failure.why)
    if not held or held.value().last == Capacity():
        raise RebaselineError.no_baseline()
    var baseline = held.take()
    var now = core.ops.unix_now()
    var opens = baseline.open.copy()
    baseline.open = List[Open]()
    var ended = List[Record]()
    for i in range(len(opens)):
        ended.append(ended_record(opens[i], baseline.boot_id, now))
    try:
        write_own_records(core, enrolled, log, host, ended)
    except failure:
        raise RebaselineError.store(failure.why)
    baseline.high = baseline.last.copy()
    baseline.confirmed = True
    try:
        store.put(host.as_str(), baseline)
    except failure:
        raise RebaselineError.store(failure.why)
    var ids = List[String]()
    for i in range(len(opens)):
        ids.append(opens[i].event_id.copy())
    return ids^


def judge_health[
    B: Backend, E: EnrolledHosts, L: HardwareLog, S: BaselineStore
](
    core: Core[B], enrolled: E, log: L, store: S, host: HostId, health: HostHealth
) raises BaselineFailure:
    """Judges the capacity and the boot of `health`, which `host` reported: the records it owes the host's log are written, and
    then the baseline is put when it changed.

    Raises `BaselineFailure`: why the baseline could not be read or written, or the records could not be written."""
    var held = store.get(host.as_str())
    var prev = HostBaseline()
    if held:
        prev = held.take()
    var input = Judged()
    input.boot_id = health.boot_id.copy()
    input.boot_unix = health.boot_unix
    input.clean_previous_shutdown = health.clean_previous_shutdown
    if health.baseline:
        ref said = health.baseline.value()
        input.capacity = Optional[Capacity](Capacity.of(said))
        for i in range(len(said.memory_devices)):
            if said.memory_devices[i].size_bytes == 0:
                input.empty_slots.append(said.memory_devices[i].locator.copy())
    for i in range(len(health.sources)):
        if health.sources[i].source == String(SMBIOS) and health.sources[i].status == SourceStatus(
            SourceStatus.SOURCE_STATUS_OK
        ):
            input.smbios_ok = True
    input.mac = is_mac(core, host)
    input.maintenance = in_maintenance_turn(core, host)
    var judged = judge(prev, input, core.ops.unix_now())
    try:
        write_own_records(core, enrolled, log, host, judged.records)
    except failure:
        raise BaselineFailure(failure.why)
    if judged.next != prev:
        store.put(host.as_str(), judged.next)


def is_mac[B: Backend](core: Core[B], host: HostId) -> Bool:
    """Whether the last heartbeat of `host` named a Mac's platform."""
    var node = core.fleet_state().fleet.node(host)
    return Bool(node) and node.value().platform == Platform.DARWIN_ARM64


def in_maintenance_turn[B: Backend](core: Core[B], host: HostId) -> Bool:
    """Whether `host` is in a turn of a maintenance run, started and not ended."""
    var runs = core.ops.state().maintenance_runs.copy()
    for i in range(len(runs)):
        for j in range(len(runs[i].hosts)):
            if runs[i].hosts[j].host_id == host.as_str() and step_in_turn(runs[i].hosts[j].step):
                return True
    return False
