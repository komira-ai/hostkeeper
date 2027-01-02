# =============================================================================
# testing.mojo -- the rig and the fakes the tests of the groups' rows share.
# =============================================================================
#
# The groups' counterpart of `hostkeeper_coordinator_fleet.testing`: a `Coordinator[Fake]` on the manual clock over one fake
# backend (the fleet's `Rig` made over a `Core[Fake]`, and the layout store over the same fake), the operator the calls are
# made by, the audit entries of an action, and the fakes of the seams of seams.mojo: `FakeEnrolled` (an in-memory enrollment)
# and `FakeFetch` (an answer or a failure for each read, and the addresses it was asked for). It is a public module, since a
# test file cannot import a sibling test file.
#
# The clock of the rig reads 1000 when it starts, as the Rust `Rig`'s does, and only moves forward (`at`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_store.verdict_store import VerdictFile

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.testing import LEGACY, beat, id, native, role

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.seams import NoSeams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.layout_store import LayoutStore
from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_proto.enrollment import HostHeld

from hostkeeper_coordinator_groups.seams import (
    BaselineError,
    Baselines,
    EnrolledError,
    EnrolledHost,
    EnrolledHosts,
    Fetch,
    KeptBmc,
    Memory,
    ReadError,
)

comptime UNIX: UInt64 = 1_800_000_000
"""What the wall clock reads when the coordinator's clock reads 0."""


struct GroupsRig(Movable):
    """A coordinator on the manual clock over one fake backend, and what a test drives it with."""

    var c: Coordinator[Fake]
    var fake: Fake
    var time: Time
    var unix: UnixClock

    def __init__(out self) raises:
        """A rig over a fresh fake whose clock reads 1000 and whose layout is empty."""
        self.fake = Fake()
        self.time = Time.manual(UNIX)
        self.time.advance_secs(1000)
        self.unix = UnixClock.fixed(UNIX + 1000)
        self.c = _started(self.fake, self.time, self.unix)

    def __init__(out self, var fake: Fake) raises:
        """A rig over `fake`, which may already hold state (a registry of repositories, say), whose clock reads 1000."""
        self.fake = fake^
        self.time = Time.manual(UNIX)
        self.time.advance_secs(1000)
        self.unix = UnixClock.fixed(UNIX + 1000)
        self.c = _started(self.fake, self.time, self.unix)

    def at(self, secs: Int):
        """Moves the clock to `secs` on the coordinator's time; the wall clock moves with it."""
        self.time.advance_secs(secs - self.time.elapsed_secs())
        self.unix.set(UNIX + UInt64(secs))

    def restart(mut self) raises:
        """A coordinator over what the fake holds that starts now: the layout is the one the fake committed."""
        self.c = _started(self.fake, self.time, self.unix)


def _started(fake: Fake, time: Time, unix: UnixClock) raises -> Coordinator[Fake]:
    var ops = OpsStore[Fake].over(fake.copy(), fake.ops()).with_unix(unix.copy())
    var desired = DesiredStore[Fake].over(fake.copy(), fake.desired())
    var verdicts = VerdictFile[Fake].over(fake.copy(), fake.verdicts())
    var core = Core[Fake](ops^, desired^, verdicts^, time.copy())
    return Coordinator[Fake](core^, LayoutStore[Fake].over(fake.copy(), fake.layout()))


def operator() -> Operator:
    """The operator, with the token named `operator`: a name `TokenName.parse` accepts, built without it so that the callers
    need not raise."""
    return Operator.named(TokenName(_checked=String("operator")))


def caller() -> Caller:
    """The operator as a caller."""
    return Caller.of_operator(operator())


def entries(rig: GroupsRig, action: String) raises -> List[AuditEntry]:
    """The audit entries of `action`."""
    var out = List[AuditEntry]()
    var all = rig.c.core.ops.audit_after(0)
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].copy())
    return out^


def hear(rig: GroupsRig, host: String) raises:
    """The coordinator hears the host `host` as a daemon of the legacy service at 1000 s: the fleet then holds its node."""
    var seams = NoSeams()
    rig.c.core.lock_fleet(seams)
    var state = rig.c.core.take_state()
    state.fleet.record_in(String(LEGACY), id(host), role("daemon"), beat("1.0"), 1000)
    state.fleet = native(state.fleet, SMap[Desired]())
    rig.c.core.put_state(state^)
    rig.c.core.unlock_fleet()


# ---- the fakes of the seams ---------------------------------------------------------------------


struct EnrolledCell(Movable):
    """What a `FakeEnrolled` and its copies hold."""

    var hosts: List[EnrolledHost]
    var broken: Bool
    var write_broken: Bool
    var writes_left: Int
    """How many writes still succeed before every write fails; -1 for no limit."""
    var forgotten: List[String]
    """The `node:service` pairs `forget_updating` was told, oldest first."""
    var denied: List[String]
    """The hosts denied whose retirement is not final."""
    var retired: List[String]
    """The hosts denied whose retirement is final."""
    var unreadable: List[String]
    """The host ids whose records cannot be read."""
    var approved_for: List[String]
    """The host ids `approve_matching` was told, oldest first."""
    var records_seen: List[Int]
    """How many records each `approve_matching` was given."""

    def __init__(out self):
        self.hosts = List[EnrolledHost]()
        self.broken = False
        self.write_broken = False
        self.writes_left = -1
        self.forgotten = List[String]()
        self.denied = List[String]()
        self.retired = List[String]()
        self.unreadable = List[String]()
        self.approved_for = List[String]()
        self.records_seen = List[Int]()


struct FakeEnrolled(EnrolledHosts, Copyable, Movable):
    """An enrollment held in memory, shared by its copies (so a seam made over a copy writes what the test then reads): the
    hosts it lists, a switch that makes every read fail and a switch that makes every write fail."""

    var _cell: ArcPointer[EnrolledCell]

    def __init__(out self):
        self._cell = ArcPointer[EnrolledCell](EnrolledCell())

    def enroll(self, node_id: String, role: String, host_group: String):
        """Enrolls the host `node_id` of `role`, approved into `host_group` (empty: none)."""
        self._cell[].hosts.append(EnrolledHost(node_id, role, host_group))

    def keep_bmc(self, node_id: String, ip: String, mac: String, at_unix: UInt64):
        """The enrolled host `node_id` has the BMC `ip`, `mac` kept since `at_unix` (a host not enrolled is left alone)."""
        for i in range(len(self._cell[].hosts)):
            if self._cell[].hosts[i].node_id == node_id:
                self._cell[].hosts[i].bmc = Optional[KeptBmc](KeptBmc(ip, mac, at_unix))

    def break_reads(self):
        """From now on every read fails, as a lost store does."""
        self._cell[].broken = True

    def break_writes(self):
        """From now on every write fails; reads answer."""
        self._cell[].write_broken = True

    def break_writes_after(self, writes: Int):
        """The next `writes` writes succeed, and every write after them fails."""
        self._cell[].writes_left = writes

    def mend(self):
        """Reads and writes answer again."""
        self._cell[].broken = False
        self._cell[].write_broken = False
        self._cell[].writes_left = -1
        self._cell[].unreadable = List[String]()

    def enroll_host(self, var host: EnrolledHost):
        """Enrolls `host` as it is given, claims and times included."""
        self._cell[].hosts.append(host^)

    def break_host(self, node_id: String):
        """From now on the records of the host id `node_id` cannot be read: `held` of it fails."""
        self._cell[].unreadable.append(node_id.copy())

    def is_denied(self, node_id: String) -> Bool:
        """Whether the host `node_id` is denied, its retirement final or not."""
        return _listed(self._cell[].denied, node_id) or _listed(self._cell[].retired, node_id)

    def is_retiring(self, node_id: String) -> Bool:
        """Whether the host `node_id` is denied and its retirement is not final."""
        return _listed(self._cell[].denied, node_id)

    def approved_for(self) -> List[String]:
        """The host ids `approve_matching` was told, oldest first."""
        return self._cell[].approved_for.copy()

    def deny(self, node_id: String):
        """The host `node_id` is denied: it is no longer enrolled."""
        var kept = List[EnrolledHost]()
        for i in range(len(self._cell[].hosts)):
            if self._cell[].hosts[i].node_id != node_id:
                kept.append(self._cell[].hosts[i].copy())
        self._cell[].hosts = kept^

    def get(self, node_id: String) -> Optional[EnrolledHost]:
        """The record of the host as it stands, whatever the switches say."""
        for i in range(len(self._cell[].hosts)):
            if self._cell[].hosts[i].node_id == node_id:
                return Optional[EnrolledHost](self._cell[].hosts[i].copy())
        return Optional[EnrolledHost]()

    def has_enrollment(self) -> Bool:
        return True

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        if self._cell[].broken:
            raise EnrolledError(String("the enrollment store is lost"))
        return self._cell[].hosts.copy()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        if self._cell[].broken:
            raise EnrolledError(String("the enrollment store is lost"))
        return self.get(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        if self._cell[].broken or self._cell[].write_broken or self._cell[].writes_left == 0:
            raise EnrolledError(String("the enrollment store cannot be written"))
        if self._cell[].writes_left > 0:
            self._cell[].writes_left -= 1
        for i in range(len(self._cell[].hosts)):
            if self._cell[].hosts[i].node_id == node_id:
                var before = self._cell[].hosts[i].copy()
                self._cell[].hosts[i].host_group = group.copy()
                self._cell[].hosts[i].moving_from = moving_from^
                return before^
        raise EnrolledError(String("the host is not enrolled"))

    def forget_updating(mut self, node_id: String, service: String):
        self._cell[].forgotten.append(node_id + ":" + service)

    def held(self, node_id: String) raises EnrolledError -> Int:
        if self._cell[].broken or _listed(self._cell[].unreadable, node_id):
            raise EnrolledError(String("the enrollment store is lost"))
        if _listed(self._cell[].retired, node_id):
            return HostHeld.HOST_HELD_RETIRED
        if _listed(self._cell[].denied, node_id):
            return HostHeld.HOST_HELD_DENIED
        if self.get(node_id):
            return HostHeld.HOST_HELD_APPROVED
        return HostHeld.HOST_HELD_NONE

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        if self._cell[].broken or self._cell[].write_broken:
            raise EnrolledError(String("the deny row cannot be written"))
        if self.is_denied(node_id):
            return False
        if not self.get(node_id):
            raise EnrolledError(String("no host is enrolled with the id"), True)
        var kept = List[EnrolledHost]()
        for i in range(len(self._cell[].hosts)):
            if self._cell[].hosts[i].node_id != node_id:
                kept.append(self._cell[].hosts[i].copy())
        self._cell[].hosts = kept^
        self._cell[].denied.append(node_id.copy())
        return True

    def retire(mut self, node_id: String):
        var kept = List[String]()
        for i in range(len(self._cell[].denied)):
            if self._cell[].denied[i] != node_id:
                kept.append(self._cell[].denied[i].copy())
        self._cell[].denied = kept^
        if not _listed(self._cell[].retired, node_id):
            self._cell[].retired.append(node_id.copy())

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        self._cell[].approved_for.append(host_id.copy())
        self._cell[].records_seen.append(len(records))


def _listed(names: List[String], name: String) -> Bool:
    for i in range(len(names)):
        if names[i] == name:
            return True
    return False


struct BaselinesCell(Movable):
    """What a `FakeBaselines` and its copies hold."""

    var held: List[Memory]
    var reads_fail: Bool
    var writes_fail: Bool

    def __init__(out self):
        self.held = List[Memory]()
        self.reads_fail = False
        self.writes_fail = False


struct FakeBaselines(Baselines, Copyable, Movable):
    """The host capacity baselines held in memory, shared by their copies: the installed memory of each host, a switch that
    makes every read fail and one that makes every write fail."""

    var _cell: ArcPointer[BaselinesCell]

    def __init__(out self):
        self._cell = ArcPointer[BaselinesCell](BaselinesCell())

    def fail_reads(self, failing: Bool):
        """Every read fails (or answers again)."""
        self._cell[].reads_fail = failing

    def fail_writes(self, failing: Bool):
        """Every write fails (or is taken again)."""
        self._cell[].writes_fail = failing

    def memory_of(self, host_id: String) -> Memory:
        """What is held of the host `host_id`, whatever the switches say: 0 and 0 for a host with none."""
        for i in range(len(self._cell[].held)):
            if self._cell[].held[i].host_id == host_id:
                return self._cell[].held[i].copy()
        return Memory(host_id, 0, 0)

    def installed_memories(self) raises BaselineError -> List[Memory]:
        if self._cell[].reads_fail:
            raise BaselineError(String("the baselines cannot be read"))
        return self._cell[].held.copy()

    def set_installed_memory(mut self, host_id: String, bytes: UInt64, modules: UInt32) raises BaselineError:
        if self._cell[].reads_fail or self._cell[].writes_fail:
            raise BaselineError(String("the baselines cannot be written"))
        for i in range(len(self._cell[].held)):
            if self._cell[].held[i].host_id == host_id:
                self._cell[].held[i] = Memory(host_id, bytes, modules)
                return
        if bytes == 0 and modules == 0:
            return
        self._cell[].held.append(Memory(host_id, bytes, modules))


struct FakeFetch(Fetch, Movable):
    """A `Fetch` that answers what it was told, for each read, and keeps the addresses it was asked for."""

    var answer: List[UInt8]
    var failure: Optional[ReadError]
    var urls: List[String]

    def __init__(out self):
        self.answer = List[UInt8]()
        self.failure = Optional[ReadError]()
        self.urls = List[String]()

    def serve(mut self, text: String):
        """From now on answers `text`."""
        self.failure = Optional[ReadError]()
        self.answer = List[UInt8]()
        for b in text.as_bytes():
            self.answer.append(b)

    def serve_bytes(mut self, var bytes: List[UInt8]):
        """From now on answers `bytes`."""
        self.failure = Optional[ReadError]()
        self.answer = bytes^

    def fail(mut self, why: ReadError):
        """From now on fails with `why`."""
        self.failure = Optional[ReadError](why.copy())

    def get(mut self, url: String, max_bytes: Int) raises ReadError -> List[UInt8]:
        self.urls.append(url)
        if self.failure:
            raise self.failure.value().copy()
        return self.answer.copy()
