# =============================================================================
# maintenance_seams.mojo -- the seams of a coordinator whose heartbeat carries maintenance turns: another `Seams` and the engine.
# =============================================================================
#
# The fleet's heartbeat asks its `Seams` for two things of maintenance: `settle_maintenance` (the bake of a done turn, then the turn the
# daemon reports) and `maintenance_next` (the `maintain` the host is sent, or no package order). `MaintainSeams` is a `Seams` that wraps
# another (the groups' `GroupSeams` in use) and answers those two with the engine of service_maintain.mojo, delegating every other
# method to the one it wraps.
#
# The engine changes the ops state, which is the `Core`'s, and the heartbeat's `Seams` are not given the `Core`: `SharedCore` is the
# `Core` in a shared cell (an `ArcPointer` private to it), so that the program (and the tests) that answers heartbeats through it and the
# seams that store a turn through it are one coordinator. It answers heartbeats itself (`SharedCore.heartbeat_with_orders`), so that no
# pointer is in any signature here.
#
# Differences from the Rust: the Rust `Coordinator` owns the maintenance engine, the enrollment and the Xcode store; here the seams own
# what the engine reads beside the `Core`: the reports kept of the hosts (`kept`, which the heartbeat handler settles the report of a
# heartbeat into before it answers: `settle_report`), the enrollment (`hosts`, read for the hosts' groups) and the archives of the Xcode
# store (`store`).
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_wire import Answer, Heartbeat, HostId, Identity

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName

from hostkeeper_coordinator_store.backend import Backend

from hostkeeper_coordinator_fleet.core import Core
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.heartbeat import Answered, HeartbeatRefused, heartbeat, heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn

from hostkeeper_coordinator_groups.seams import EnrolledHosts

from hostkeeper_coordinator_maintenance.maintenance import KeptReports
from hostkeeper_coordinator_maintenance.service_maintain import ArchiveSource, maintenance_next, settle_maintenance


struct SharedCore[B: Backend](Copyable, Movable):
    """A coordinator's `Core` in a cell its users share: a copy of it is the same `Core`."""

    var _core: ArcPointer[Core[Self.B]]

    def __init__(out self, var core: Core[Self.B]):
        self._core = ArcPointer[Core[Self.B]](core^)

    def heartbeat_with_orders[
        S: Seams
    ](self, mut seams: S, who: Identity, var beat: Heartbeat, var root: TrustedRootSaid) raises HeartbeatRefused -> Answered:
        """`heartbeat_with_orders` of the fleet over this `Core`."""
        return heartbeat_with_orders(self._core[], seams, who, beat^, root^)

    def heartbeat_over_json[
        S: Seams
    ](self, mut seams: S, who: Identity, var beat: Heartbeat) raises HeartbeatRefused -> Answer:
        """`heartbeat` of the fleet over this `Core`: the JSON route, which carries no typed order."""
        return heartbeat(self._core[], seams, who, beat^)

    def swap_with(self, mut other: Core[Self.B]):
        """Exchanges the `Core` this cell holds with `other`: how a test that holds its `Core` by value lends it to the cell for the
        length of a heartbeat, and takes it back."""
        swap(self._core[], other)


struct MaintainSeams[
    G: Seams & Deinitable,
    B: Backend,
    E: EnrolledHosts & Copyable & Deinitable,
    A: ArchiveSource,
](Seams, Movable):
    """`G` with the maintenance turns: a heartbeat of a host in its turn is ordered, and ordered nothing else, by the engine."""

    var inner: Self.G
    """The seams the turns are added to; every other question is its."""
    var core: SharedCore[Self.B]
    """The coordinator's `Core`, which the engine changes the ops state of."""
    var kept: KeptReports
    """The report kept of each host (`settle_report` keeps them)."""
    var hosts: Self.E
    """The enrollment: the hosts' groups, read for a turn that waits."""
    var store: Self.A
    """The Xcode store's archives, read for a group that keeps Xcode."""

    def __init__(
        out self, var inner: Self.G, var core: SharedCore[Self.B], var kept: KeptReports, var hosts: Self.E, var store: Self.A
    ):
        self.inner = inner^
        self.core = core^
        self.kept = kept^
        self.hosts = hosts^
        self.store = store^

    def enrolled(self) -> Bool:
        return self.inner.enrolled()

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        return self.inner.turn_of(host, machine_id)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        self.inner.keep_noted(host, noted^)

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        return self.inner.basis_of(host, file^, in_group_mode)

    def cluster_entries(self) -> List[ClusterEntry]:
        return self.inner.cluster_entries()

    def group_def(self, group: GroupName, package: String) -> Optional[ServiceDef]:
        return self.inner.group_def(group, package)

    def group_empty(self, group: GroupName) -> Optional[Bool]:
        return self.inner.group_empty(group)

    def step_move(
        mut self,
        mut state: FleetState,
        basis: Basis,
        host: HostId,
        now: Int,
        desired: SMap[Desired],
        facts_generation: UInt64,
    ):
        self.inner.step_move(state, basis, host, now, desired, facts_generation)

    def settle_maintenance(mut self, mut state: FleetState, host: HostId):
        settle_maintenance(self.core._core[], self.kept, state, host)

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        return maintenance_next(self.core._core[], self.kept, self.hosts, self.store, state, host, orders, now)
