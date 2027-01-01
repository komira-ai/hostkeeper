# =============================================================================
# testing_groups.mojo -- builders the host-group force tests share.
# =============================================================================
#
# Test support for group_force.mojo: two host groups, `farm` and `barn`, that list the package `tierstore`, the hosts of each,
# the stores that hold them and a `GroupReach` that answers for them as the groups package will. Nothing here is a Rust file's.
# =============================================================================

from hostkeeper_proto.operator import ReleasesRefusal
from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import ops_on_fake
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import FailedHosts, GroupName as DecideGroup, GroupScope
from hostkeeper_decide.testing import beat, desired, id, native, version

from hostkeeper_coordinator_fleet.consts import FORCED_FEATURE
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn
from hostkeeper_coordinator_fleet.testing import Rig, rig_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.force_targets import ForceRefused, refused
from hostkeeper_coordinator_fleet.group_force import GroupReach, Reached
from hostkeeper_coordinator_fleet.testing_forces import ForceStores, NOW, announce, stored

comptime PACKAGE: StaticString = "tierstore"
"""The package both groups list."""


def _strings(first: String, second: String) -> List[String]:
    var out = List[String]()
    out.append(first)
    out.append(second)
    return out^


def group_def(group: String, min: Optional[Version] = Optional[Version]()) -> ServiceDef:
    """The definition of `tierstore` made for `group`: it runs on the one role that is the group's name, from the version
    `min` on when one is given."""
    var roles = List[String]()
    roles.append(group)
    var made = ServiceDef(String(PACKAGE), roles^)
    made.min_version = min.copy()
    made.scope = Optional[GroupScope](GroupScope(DecideGroup(_checked=group), Optional[Int](), 1, FailedHosts.STOP, False))
    return made^


def reached_of(group: String, min: Optional[Version] = Optional[Version]()) -> Reached:
    """The group `group` as a call reaches it: its name, its definition of the package and the services of the group."""
    var def_ = group_def(group, min)
    var made = Services()
    made.put(def_.copy())
    return Reached(GroupName(_checked=group), def_^, made^)


struct FakeReach(GroupReach, Copyable, Movable):
    """The groups a call reaches, as the groups package would answer: `farm` and `barn` in name order."""

    var listed: List[String]
    """The groups that list the package."""
    var min: Optional[Version]
    """The least version the package runs at in each group, if any."""

    def __init__(out self, var listed: List[String], var min: Optional[Version] = Optional[Version]()):
        self.listed = listed^
        self.min = min^

    def package_def(self, package: String) -> Optional[ServiceDef]:
        if package != String(PACKAGE) or len(self.listed) == 0:
            return Optional[ServiceDef]()
        return Optional[ServiceDef](group_def(self.listed[0], self.min))

    def reach(self, package: String, host_group: String) raises ForceRefused -> List[Reached]:
        var out = List[Reached]()
        for i in range(len(self.listed)):
            if len(host_group.as_bytes()) > 0 and host_group != self.listed[i]:
                continue
            out.append(reached_of(self.listed[i], self.min))
        if len(out) == 0:
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
        return out^


def both_groups(min: Optional[Version] = Optional[Version]()) -> FakeReach:
    """The groups `barn` and `farm`, both listing the package, which runs from the version `min` on when one is given."""
    return FakeReach(_strings("barn", "farm"), min.copy())


def group_stores(fake: Fake) raises -> ForceStores[Fake]:
    """The stores over `fake` where the groups `barn` and `farm` hold `tierstore` desired at 2.4.0 (generation 2, replacing
    2.3.0) and CI registered 2.4.0 and 2.5.0 of it, with the digests `digest(4)` and `digest(5)`."""
    var store = DesiredStore[Fake].open(fake.copy())
    var groups = OrderedMap[HostGroup]()
    var names = _strings("barn", "farm")
    for i in range(len(names)):
        var wanted = OrderedMap[GroupDesired]()
        _ = wanted.insert(
            String(PACKAGE),
            GroupDesired(version("2.4.0"), 2, Optional[String]("run-7"), Optional[Version](version("2.3.0"))),
        )
        _ = groups.insert(names[i], HostGroup(_strings(String(PACKAGE), "hostkeeper"), Policy(), 3, "alice", 1800000000, wanted^))
    var staged = store.stage_open()
    staged.after.host_groups.groups = groups^
    _ = store.commit_staged(staged^)
    _ = store.record(String(PACKAGE), stored("2.4.0", 4), KeepAll())
    _ = store.record(String(PACKAGE), stored("2.5.0", 5), KeepAll())
    var ops = ops_on_fake(fake, OpsState())
    return ForceStores[Fake](ops^, store^)


def group_state(hosts: List[Tuple[String, String]], wanted: String) raises -> FleetState:
    """A fleet state that heard each host (name, group) of `hosts` run `tierstore` at 2.4.0 in the role of its group, and picks
    a release of it at `wanted`; every daemon announces `forced-v1`."""
    var state = FleetState(0, QUIET_START)
    for i in range(len(hosts)):
        state.record_named_in(String(PACKAGE), id(hosts[i][0]), hosts[i][1], beat("2.4.0"), NOW)
    var wants = SMap[Desired]()
    wants.put(String(PACKAGE), desired(wanted, 0, 0))
    state.fleet = native(state.fleet, wants)
    for i in range(len(hosts)):
        announce(state, hosts[i][0], String(FORCED_FEATURE))
        var node = state.fleet.node(id(hosts[i][0])).value().copy()
        node.role = hosts[i][1]
        state.fleet.note_node(id(hosts[i][0]), node^)
    return state^


struct GroupSeams(Seams, Copyable, Movable):
    """The seams of a coordinator that places hosts by host groups: every host is in the one group `group` (in none when it is empty),
    whose definition of the package is `group_def`; `empty` is what the enrollment says of whether a group has no host (none: it cannot say)."""

    var group: String
    var empty: Optional[Bool]

    def __init__(out self, var group: String, var empty: Optional[Bool] = Optional[Bool]()):
        self.group = group^
        self.empty = empty^

    def enrolled(self) -> Bool:
        return False

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        return Turn(Turn.ORDER)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        pass

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        if not in_group_mode:
            return Basis.of_file(file^)
        if len(self.group.as_bytes()) == 0:
            return Basis(Services(), True, Optional[DecideGroup](), False)
        var made = Services()
        made.put(group_def(self.group))
        return Basis(made^, True, Optional[DecideGroup](DecideGroup(_checked=self.group)), False)

    def cluster_entries(self) -> List[ClusterEntry]:
        return List[ClusterEntry]()

    def group_def(self, group: DecideGroup, package: String) -> Optional[ServiceDef]:
        if package != String(PACKAGE):
            return Optional[ServiceDef]()
        return Optional[ServiceDef](group_def(group.as_str()))

    def group_empty(self, group: DecideGroup) -> Optional[Bool]:
        return self.empty.copy()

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


def group_rig() raises -> Rig:
    """A rig over a fake whose host groups `barn` and `farm` both list `tierstore`, desired at 2.4.0 in each, its clock at 2000;
    it runs no service of a rollout file."""
    var fake = Fake()
    _ = group_stores(fake)
    return rig_of(Services(), Optional[String](), fake^)
