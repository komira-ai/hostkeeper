# =============================================================================
# group_seams.mojo -- the seams of a coordinator that places hosts by host groups, over the stores and the enrollment.
# =============================================================================
#
# Ports `Coordinator::membership_of`, `cluster_entries`, `basis_of`, `group_def`'s caller and `step_move` of
# crates/hostkeeper-coordinator/src/group_scope.rs and moving.rs as the fleet's `Seams` (the heartbeat's view of the parts that
# are not the fleet's). `GroupSeams` is made of a snapshot taken when it is built: the host groups the desired store holds, the
# operations state and the rollout file's services, so a heartbeat decides over one reading of them. `step_move` ends a move in
# the enrollment's record (moving.mojo).
#
# Not here (steps of the later rows): the enrollment's own turn of a heartbeat (`turn_of`, `keep_noted`), which a host with an
# enrollment store has: a heartbeat is never a duplicate's here, and notes nothing with the enrollment; the maintenance turns
# (`settle_maintenance`, `maintenance_next`): no host is ever in its turn.
# =============================================================================

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.group_scope import Leaving, package_def
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName as DecideName

from hostkeeper_coordinator_fleet.bridge import desired_of
from hostkeeper_coordinator_fleet.desired_groups import held_group_desired
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import decide_group, decide_name, services_of, state_of
from hostkeeper_coordinator_groups.moving import step_move
from hostkeeper_coordinator_groups.seams import EnrolledHosts


struct GroupSeams[E: EnrolledHosts & Copyable & Deinitable](Seams, Movable):
    """The seams of a coordinator in group mode over the enrollment `E`, as of the time it was made."""

    var hosts: Self.E
    var held: Held
    var ops: OpsState
    var file: Services

    def __init__(out self, var enrolled: Self.E, var held: Held, var ops: OpsState, var file: Services):
        self.hosts = enrolled^
        self.held = held^
        self.ops = ops^
        self.file = file^

    def enrolled(self) -> Bool:
        return False

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        return Turn(Turn.ORDER)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        pass

    def _membership(self, host: HostId) -> Optional[Tuple[GroupName, Bool]]:
        """The group the record of `host` places it in and whether it is moving into it: none for a host in no group, with no
        record, or whose record cannot be read (it is in none)."""
        try:
            var found = self.hosts.enrolled_host(host.as_str())
            if not found or found.value().host_group == "":
                return Optional[Tuple[GroupName, Bool]]()
            try:
                var name = GroupName.parse(found.value().host_group)
                return Optional[Tuple[GroupName, Bool]]((name^, Bool(found.value().moving_from)))
            except _:
                return Optional[Tuple[GroupName, Bool]]()
        except _:
            return Optional[Tuple[GroupName, Bool]]()

    def basis_of(self, host: HostId, var file: Services, in_group_mode: Bool) -> Basis:
        if not in_group_mode:
            return Basis.of_file(file^)
        var member = self._membership(host)
        if not member:
            return Basis(Services(), True, Optional[DecideName](), False)
        var name = member.value()[0].copy()
        var listed = self.held.host_groups.groups.get(name.as_str())
        if not listed:
            return Basis(Services(), True, Optional[DecideName](), False)
        var leaving = List[Leaving]()
        for i in range(len(self.ops.assignments)):
            var generation = self.ops.assignments.value_at(i).uninstall.get(host.as_str())
            if generation:
                leaving.append(Leaving(self.ops.assignments.key_at(i), generation.value()))
        var services = services_of(name, listed.value(), file, self.ops, leaving)
        return Basis(services^, True, Optional[DecideName](decide_name(name)), member.value()[1])

    def cluster_entries(self) -> List[ClusterEntry]:
        var out = List[ClusterEntry]()
        var groups = self.held.host_groups.groups.copy()
        for i in range(len(groups)):
            var name = GroupName(_checked=groups.key_at(i))
            var listed = groups.value_at(i)
            var state = state_of(self.ops, name, listed)
            var group = decide_group(listed)
            for j in range(len(listed.packages)):
                var def_ = package_def(decide_name(name), group, self.file, state, listed.packages[j])
                if not def_:
                    continue
                var want = Optional[Desired]()
                var held = held_group_desired(self.held, name, listed.packages[j])
                if held:
                    want = Optional[Desired](desired_of(held.value()))
                var entry = ClusterEntry(def_.take(), want^)
                entry.at_unix = listed.at_unix
                var seq = self.held.seqs.get(Optional[String](name.as_str()), listed.packages[j])
                if seq:
                    entry.set_seq = Optional[Int](Int(seq.value()))
                out.append(entry^)
        return out^

    def group_def(self, group: DecideName, package: String) -> Optional[ServiceDef]:
        var listed = self.held.host_groups.groups.get(group.as_str())
        if not listed:
            return Optional[ServiceDef]()
        var name = GroupName(_checked=group.as_str())
        return package_def(group, decide_group(listed.value()), self.file, state_of(self.ops, name, listed.value()), package)

    def group_empty(self, group: DecideName) -> Optional[Bool]:
        try:
            var hosts = self.hosts.enrolled_hosts()
            for i in range(len(hosts)):
                if hosts[i].host_group == group.as_str():
                    return Optional[Bool](False)
            return Optional[Bool](True)
        except _:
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
        step_move(self.hosts, state, basis, host, now, desired, facts_generation)

    def settle_maintenance(mut self, mut state: FleetState, host: HostId):
        pass

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        return MaintainNext.free()
