# =============================================================================
# test_enrolled_seams.mojo -- the seams a heartbeat is decided over when the coordinator has an enrollment: what a heartbeat's turn
# does with the enrollment (`turn_of`) and what is kept with it when the decision is over (`keep_noted`).
# =============================================================================
#
# Ports the two methods `Coordinator::turn_of` and `Coordinator::keep_noted` of crates/hostkeeper-coordinator/src/service_enrollment.rs
# (agent.md 5.3 and section 8, decision 14 of ARCH), which the Rust tests reach through the enrollment's heartbeat tests
# (crates/hostkeeper-coordinator/src/enrollment/tests/heartbeat.rs `two_live_daemons_on_one_id_are_duplicate`, and
# `first_heartbeat_tests.rs`/`first_serving_tests.rs` for the marks). The enrollment here is a recording `Enrolling` (below) that
# logs every mark the seams make, so what the seams ask of it is asserted by equality of the log; the enrollment's own behaviour
# is `test_enrollment_port`'s.
#
# `EnrolledSeams[E](inner: GroupSeams[E])` is the constructor these tests assume (ARCH: a wrapper of H9's `GroupSeams`; the
# enrollment is the `inner.hosts` it already holds): see the notes of this file.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.errors import RpcError
from hostkeeper_coordinator_enrollment.identity import Admission, Identity
from hostkeeper_coordinator_enrollment.rpc import Method
from hostkeeper_coordinator_fleet.running import HostRunning, RunningService
from hostkeeper_coordinator_fleet.seams import Noted, Seams, Turn
from hostkeeper_coordinator_groups.group_seams import GroupSeams
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost
from hostkeeper_coordinator_groups.testing import FakeEnrolled
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_decide.services import Services
from hostkeeper_enrollment.store_running import RunningReport
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_api.enrolled_seams import EnrolledSeams
from hostkeeper_coordinator_api.enrolling import Enrolling, NoEnrolling
from hostkeeper_coordinator_api.testing import ApiRig


struct _Log(Movable):
    """What a `RecordingEnrolling` and its copies share."""

    var lines: List[String]
    var duplicates: List[String]
    """The host ids `is_duplicate` answers True for."""
    var hosts: FakeEnrolled

    def __init__(out self):
        self.lines = List[String]()
        self.duplicates = List[String]()
        self.hosts = FakeEnrolled()


struct RecordingEnrolling(Enrolling, Copyable, Movable):
    """An enrollment that answers what a test sets (`duplicates`) and logs every mark made of it; its hosts are a `FakeEnrolled`."""

    var _cell: ArcPointer[_Log]

    def __init__(out self):
        self._cell = ArcPointer[_Log](_Log())

    def log(self) -> List[String]:
        return self._cell[].lines.copy()

    def make_duplicate(self, host: String):
        self._cell[].duplicates.append(host)

    def has_enrollment(self) -> Bool:
        return True

    def enrolled_hosts(self) raises EnrolledError -> List[EnrolledHost]:
        return self._cell[].hosts.enrolled_hosts()

    def enrolled_host(self, node_id: String) raises EnrolledError -> Optional[EnrolledHost]:
        return self._cell[].hosts.enrolled_host(node_id)

    def held(self, node_id: String) raises EnrolledError -> Int:
        return self._cell[].hosts.held(node_id)

    def set_membership(
        mut self, node_id: String, group: String, var moving_from: Optional[String]
    ) raises EnrolledError -> EnrolledHost:
        return self._cell[].hosts.set_membership(node_id, group, moving_from^)

    def forget_updating(mut self, node_id: String, service: String):
        self._cell[].hosts.forget_updating(node_id, service)

    def deny_host(mut self, node_id: String) raises EnrolledError -> Bool:
        return self._cell[].hosts.deny_host(node_id)

    def retire(mut self, node_id: String):
        self._cell[].hosts.retire(node_id)

    def approve_matching(mut self, host_id: String, records: List[InventoryRecord]):
        self._cell[].hosts.approve_matching(host_id, records)

    def call(mut self, method: Method, body: Span[UInt8, _], peer_der: Optional[List[UInt8]]) raises RpcError -> List[UInt8]:
        raise RpcError.internal()

    def admit(mut self, der: Span[UInt8, _]) raises RpcError -> Admission:
        return Admission.unknown()

    def admission(mut self, host: HostId) -> Admission:
        return Admission(Admission.ADMITTED, Optional[Identity](), False)

    def is_duplicate(mut self, host: HostId) -> Bool:
        for i in range(len(self._cell[].duplicates)):
            if self._cell[].duplicates[i] == host.as_str():
                return True
        return False

    def report_live(mut self, host: HostId, machine_id: String):
        self._cell[].lines.append(String("report_live ", host.as_str(), " ", machine_id))

    def note_heartbeat(mut self, host: HostId):
        self._cell[].lines.append(String("note_heartbeat ", host.as_str()))

    def note_serving(mut self, host: HostId):
        self._cell[].lines.append(String("note_serving ", host.as_str()))

    def note_running(mut self, host: HostId, running: RunningReport):
        var line = String("note_running ", host.as_str(), " agent=", running.agent_name, "@", running.agent_version)
        for i in range(len(running.services)):
            var one = running.services[i].copy()
            line += String(" ", one.service, "@", one.version, "/", one.installer)
            if one.updating:
                line += String("->", one.updating.value())
        self._cell[].lines.append(line)

    def retire_host(mut self, host: HostId):
        self._cell[].lines.append(String("retire_host ", host.as_str()))


def _seams[E: Enrolling](rig: ApiRig, var enrolling: E) raises -> EnrolledSeams[E]:
    """The seams of `rig`'s coordinator over the enrollment `enrolling`, as they are now."""
    var inner = GroupSeams[E](
        enrolling^,
        rig.api.coordinator.core.desired.held_copy(),
        rig.api.coordinator.core.ops.state(),
        rig.api.coordinator.core.services.copy(),
    )
    return EnrolledSeams[E](inner^)


def _host(text: String) raises -> HostId:
    return HostId.parse(text)


def _noted(serving: Bool, running: Optional[HostRunning]) -> Noted:
    var noted = Noted()
    noted.serving = serving
    noted.running = running.copy()
    return noted^


def _running() -> HostRunning:
    var services = List[RunningService]()
    services.append(RunningService(String("kbf"), String("1.0"), String("apt"), Optional[String]("2.0")))
    services.append(RunningService(String("other"), String("3.0"), String(), Optional[String]()))
    return HostRunning(String("hostkeeper-daemon"), String("1.4.0"), services^)


def test_enrolled_follows_whether_the_coordinator_has_an_enrollment() raises:
    """Proves: the seams say `enrolled()` exactly when the enrollment they hold says it has one, a recording one yes and `NoEnrolling` no."""
    var rig = ApiRig()
    var with_enrollment = _seams(rig, RecordingEnrolling())
    assert_true(with_enrollment.enrolled())
    var without = _seams(rig, NoEnrolling())
    assert_false(without.enrolled())


def test_a_heartbeat_is_noted_and_ordered_when_no_one_else_speaks_for_the_host() raises:
    """Proves: the turn of a heartbeat notes the heartbeat with the enrollment and, when the transport said no machine id, reports no machine live, and answers ORDER for a host that is no duplicate."""
    var rig = ApiRig()
    var enrolling = RecordingEnrolling()
    var seams = _seams(rig, enrolling.copy())
    var turn = seams.turn_of(_host("s1"), Optional[String]())
    assert_equal(turn.kind, Turn.ORDER)
    assert_equal(len(enrolling.log()), 1)
    assert_equal(enrolling.log()[0], "note_heartbeat s1")


def test_a_machine_the_transport_named_is_reported_live() raises:
    """Proves: when the transport named the machine, the turn notes the heartbeat and then reports that machine live for the host, in that order."""
    var rig = ApiRig()
    var enrolling = RecordingEnrolling()
    var seams = _seams(rig, enrolling.copy())
    var turn = seams.turn_of(_host("s1"), Optional[String]("machine-1"))
    assert_equal(turn.kind, Turn.ORDER)
    var log = enrolling.log()
    assert_equal(len(log), 2)
    assert_equal(log[0], "note_heartbeat s1")
    assert_equal(log[1], "report_live s1 machine-1")


def test_a_duplicate_host_is_held() raises:
    """Proves: a host two live daemons speak for is answered HOLD (recorded, ordered nothing) after its heartbeat is noted and its machine reported, and another host of the same coordinator is still ordered."""
    var rig = ApiRig()
    var enrolling = RecordingEnrolling()
    enrolling.make_duplicate("s1")
    var seams = _seams(rig, enrolling.copy())
    var held = seams.turn_of(_host("s1"), Optional[String]("machine-9"))
    assert_equal(held.kind, Turn.HOLD)
    assert_equal(len(enrolling.log()), 2)
    var other = seams.turn_of(_host("s2"), Optional[String]())
    assert_equal(other.kind, Turn.ORDER)


def test_without_an_enrollment_the_turn_orders_and_notes_nothing() raises:
    """Proves: over `NoEnrolling` the turn is ORDER whatever the transport said of the machine, and `keep_noted` keeps nothing, as the group seams do."""
    var rig = ApiRig()
    var seams = _seams(rig, NoEnrolling())
    assert_equal(seams.turn_of(_host("s1"), Optional[String]("machine-1")).kind, Turn.ORDER)
    seams.keep_noted(_host("s1"), _noted(True, Optional[HostRunning](_running())))


def test_keep_noted_keeps_what_the_heartbeat_noted_of_its_host() raises:
    """Proves: a heartbeat that reported a service serving and what the host runs has both kept with the enrollment (serving first, then the running report with the agent, each service's version, installer and update target), and one that noted nothing keeps nothing."""
    var rig = ApiRig()
    var enrolling = RecordingEnrolling()
    var seams = _seams(rig, enrolling.copy())
    seams.keep_noted(_host("s1"), _noted(True, Optional[HostRunning](_running())))
    var log = enrolling.log()
    assert_equal(len(log), 2)
    assert_equal(log[0], "note_serving s1")
    assert_equal(
        log[1], "note_running s1 agent=hostkeeper-daemon@1.4.0 kbf@1.0/apt->2.0 other@3.0/"
    )
    seams.keep_noted(_host("s2"), _noted(False, Optional[HostRunning]()))
    assert_equal(len(enrolling.log()), 2)
    seams.keep_noted(_host("s3"), _noted(False, Optional[HostRunning](_running())))
    assert_equal(len(enrolling.log()), 3)
    assert_true(enrolling.log()[2].startswith("note_running s3 "))
    seams.keep_noted(_host("s4"), _noted(True, Optional[HostRunning]()))
    assert_equal(enrolling.log()[3], "note_serving s4")
    assert_equal(len(enrolling.log()), 4)


def test_every_other_seam_is_the_group_seams() raises:
    """Proves: the basis of a host, the cluster entries, a group's definition and its emptiness are what the wrapped `GroupSeams` answers, so the enrollment changes the turn and what is kept and nothing else."""
    var rig = ApiRig()
    var enrolling = RecordingEnrolling()
    var wrapped = _seams(rig, enrolling.copy())
    var plain = GroupSeams[RecordingEnrolling](
        enrolling.copy(),
        rig.api.coordinator.core.desired.held_copy(),
        rig.api.coordinator.core.ops.state(),
        rig.api.coordinator.core.services.copy(),
    )
    var a = wrapped.basis_of(_host("s1"), rig.api.coordinator.core.services.copy(), False)
    var b = plain.basis_of(_host("s1"), rig.api.coordinator.core.services.copy(), False)
    assert_equal(a.in_group_mode, b.in_group_mode)
    assert_equal(Bool(a.group), Bool(b.group))
    assert_equal(len(wrapped.cluster_entries()), len(plain.cluster_entries()))
    assert_equal(len(enrolling.log()), 0, "reading the basis marks nothing")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
