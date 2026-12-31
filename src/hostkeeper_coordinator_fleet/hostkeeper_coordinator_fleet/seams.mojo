# =============================================================================
# seams.mojo -- what a heartbeat asks of the parts of the coordinator that are not the fleet's: enrollment, the host groups'
# placement, the move into a group and the maintenance turns.
# =============================================================================
#
# The port of the types the heartbeat path of crates/hostkeeper-coordinator/src/service.rs shares with the calls it makes of
# those parts: `Turn` and `Noted` (service_enrollment.rs), `Basis` (group_scope.rs) and the outcome of `maintenance_next`
# (service_maintain.rs). The Rust `Coordinator` owns the enrollment, the maintenance and the move engine and calls them in
# place; the Mojo core is built before them, so the heartbeat takes them as a `Seams` it is given: `NoSeams` is a coordinator
# with none of them (no enrollment, a host that is never moving, no maintenance turn), which is what the coordinator is
# without `--enrollment-dir`, and what the tests of the heartbeat run on. A later step's `Seams` over the real enrollment
# store, the groups and the maintenance engine is what `serve` is built with.
#
# Differences from the Rust: the methods take `mut self`, so a seam may keep what it is told; `basis_of` takes whether the
# coordinator is in group mode and the rollout file's services, and answers the basis (the placement of a host by its host
# group is the seam's: `NoSeams` answers a host in no group, which has no services, when the coordinator is in group mode).
# =============================================================================

from hostkeeper_wire import HostId, Identity

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.running import HostRunning


struct Turn(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a heartbeat's turn is, once it is heard."""

    comptime ORDER = 0
    """Decide its order."""
    comptime HOLD = 1
    """Record it and order it nothing: the host is duplicate, or retiring."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct Noted(Copyable, Movable):
    """What a heartbeat noted of its host that is kept with the host's enrollment: handed to `Seams.keep_noted` once the
    heartbeat's decision is over, never while it is open."""

    var serving: Bool
    """The heartbeat reported a service serving."""
    var running: Optional[HostRunning]
    """What the host runs, to keep with its enrollment."""

    def __init__(out self):
        self.serving = False
        self.running = Optional[HostRunning]()


struct Basis(Copyable, Movable):
    """What a heartbeat of one host is decided over: the services it is decided for and, in group mode, its group."""

    var services: Services
    """The rollout file's services, or the host's group's packages (none for a host in no group)."""
    var in_group_mode: Bool
    """Whether the coordinator holds a host group."""
    var group: Optional[GroupName]
    """The host's group, when it is in one."""
    var moving: Bool
    """Whether the host's record says it is moving into its group."""

    def __init__(out self, var services: Services, in_group_mode: Bool, var group: Optional[GroupName], moving: Bool):
        self.services = services^
        self.in_group_mode = in_group_mode
        self.group = group^
        self.moving = moving

    @staticmethod
    def of_file(var services: Services) -> Self:
        """The basis of a coordinator that places by its rollout file."""
        return Self(services^, False, Optional[GroupName](), False)

    def role_of(self, who: Identity) -> String:
        """The role the fleet records for the host `who`: its certificate's, or in group mode the name of its group, empty
        for a host in none."""
        if not self.in_group_mode:
            return who.role.name()
        if self.group:
            return self.group.value().as_str()
        return String()


struct MaintainNext(Copyable, Movable):
    """What the maintenance turns say of a heartbeat's next order."""

    comptime FREE = 0
    """No turn: the packages are ordered as always."""
    comptime BUSY = 1
    """The host is in its turn: it is given no package order."""
    comptime ORDER = 2
    """The order of a turn."""

    var kind: Int
    var order: Optional[Order]

    def __init__(out self, kind: Int):
        self.kind = kind
        self.order = Optional[Order]()

    @staticmethod
    def free() -> Self:
        return Self(Self.FREE)

    @staticmethod
    def busy() -> Self:
        return Self(Self.BUSY)

    @staticmethod
    def ordering(var order: Order) -> Self:
        var out = Self(Self.ORDER)
        out.order = Optional[Order](order^)
        return out^


trait Seams(Movable):
    """The parts of the coordinator a heartbeat asks that a later step builds."""

    def enrolled(self) -> Bool:
        """Whether the coordinator has enrollment."""
        ...

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        """The turn of a heartbeat of `host` from the daemon on `machine_id`, when the transport said: with enrollment, the
        heartbeat is noted and the host reported live first, and a duplicate host is held."""
        ...

    def keep_noted(mut self, host: HostId, var noted: Noted):
        """Keeps with the enrollment of `host` what its heartbeat noted."""
        ...

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        """What a heartbeat of `host` is decided over, given the rollout file's services and whether the coordinator holds a
        host group."""
        ...

    def cluster_entries(self) -> List[ClusterEntry]:
        """Every package of every group with its desired state: what a decision reads of the other services' rollouts. None
        without groups."""
        ...

    def group_def(self, group: GroupName, package: String) -> Optional[ServiceDef]:
        """The definition of `package` in the host group `group`, made from the group's policy: none when the group does not
        list it."""
        ...

    def group_empty(self, group: GroupName) -> Optional[Bool]:
        """Whether the enrollment store holds no host in the group `group`; none when it cannot say (no enrollment, or a record
        that cannot be read)."""
        ...

    def step_move(
        mut self,
        mut state: FleetState,
        basis: Basis,
        host: HostId,
        now: Int,
        desired: SMap[Desired],
        facts_generation: UInt64,
    ):
        """Takes the next step of the host's move into its group, if it is moving: `desired` is the desired state of the
        packages of `basis`, and `facts_generation` the generation of the host's facts."""
        ...

    def settle_maintenance(mut self, mut state: FleetState, host: HostId):
        """Counts the heartbeats after the one that reports a maintenance turn done, and folds what the heartbeat says of it."""
        ...

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        """The maintenance turn's order for the host, if it is in its turn."""
        ...


struct NoSeams(Seams, Copyable, Movable):
    """A coordinator with no enrollment, no group placement, no move and no maintenance."""

    def __init__(out self):
        pass

    def enrolled(self) -> Bool:
        return False

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        return Turn(Turn.ORDER)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        pass

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        if not in_group_mode:
            return Basis.of_file(file^)
        return Basis(Services(), True, Optional[GroupName](), False)

    def cluster_entries(self) -> List[ClusterEntry]:
        return List[ClusterEntry]()

    def group_def(self, group: GroupName, package: String) -> Optional[ServiceDef]:
        return Optional[ServiceDef]()

    def group_empty(self, group: GroupName) -> Optional[Bool]:
        return Optional[Bool]()

    def step_move(
        mut self,
        mut state: FleetState,
        basis: Basis,
        host: HostId,
        now: Int,
        desired: SMap[Desired],
        facts_generation: UInt64,
    ):
        pass

    def settle_maintenance(mut self, mut state: FleetState, host: HostId):
        pass

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        return MaintainNext.free()
