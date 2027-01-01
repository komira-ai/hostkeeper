# =============================================================================
# enrolled_seams.mojo -- the seams a heartbeat is decided over when the coordinator has an enrollment.
# =============================================================================
#
# The port of `turn_of` and `keep_noted` of crates/hostkeeper-coordinator/src/service_enrollment.rs. `GroupSeams` of
# hostkeeper_coordinator_groups answers what a coordinator in group mode decides over, and leaves the enrollment's part (the
# heartbeat's marks and the duplicate hold) to this wrapper, which holds the same `Enrolling` as the `hosts` of the `GroupSeams` it
# wraps: the turn of a heartbeat notes it with the enrollment, reports the machine live when the transport said which, and holds a
# duplicate host; what a heartbeat noted is kept with the enrollment once the decision is over. Every other seam is the
# `GroupSeams`'.
#
# Over `NoEnrolling` the marks are no-ops and no host is a duplicate, so the turn is `ORDER` and `keep_noted` keeps nothing.
# =============================================================================

from hostkeeper_decide.cluster import ClusterEntry
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import GroupName
from hostkeeper_enrollment.rows import RunningReport, ServiceReport
from hostkeeper_wire.names import HostId

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, Noted, Seams, Turn
from hostkeeper_coordinator_groups.group_seams import GroupSeams

from hostkeeper_coordinator_api.enrolling import Enrolling


struct EnrolledSeams[E: Enrolling](Seams, Movable):
    """The seams of a heartbeat over the enrollment `E`: the group seams, with the enrollment's turn and marks."""

    var inner: GroupSeams[Self.E]

    def __init__(out self, var inner: GroupSeams[Self.E]):
        self.inner = inner^

    def enrolled(self) -> Bool:
        return self.inner.hosts.has_enrollment()

    def turn_of(mut self, host: HostId, machine_id: Optional[String]) -> Turn:
        self.inner.hosts.note_heartbeat(host)
        if machine_id:
            self.inner.hosts.report_live(host, machine_id.value())
        if self.inner.hosts.is_duplicate(host):
            return Turn(Turn.HOLD)
        return Turn(Turn.ORDER)

    def keep_noted(mut self, host: HostId, var noted: Noted):
        if noted.serving:
            self.inner.hosts.note_serving(host)
        if noted.running:
            ref running = noted.running.value()
            var services = List[ServiceReport]()
            for i in range(len(running.services)):
                ref one = running.services[i]
                services.append(
                    ServiceReport(one.service.copy(), one.version.copy(), one.installer.copy(), one.updating.copy())
                )
            self.inner.hosts.note_running(
                host, RunningReport(running.agent_name.copy(), running.agent_version.copy(), services^)
            )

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
        self.inner.settle_maintenance(state, host)

    def maintenance_next(mut self, mut state: FleetState, host: HostId, orders: Bool, now: Int) -> MaintainNext:
        return self.inner.maintenance_next(state, host, orders, now)
