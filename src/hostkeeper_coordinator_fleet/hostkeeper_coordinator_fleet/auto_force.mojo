# =============================================================================
# auto_force.mojo -- the verdicts of the forces the coordinator orders by itself.
# =============================================================================
#
# The port of `Coordinator::take_order_verdicts` of crates/hostkeeper-coordinator/src/auto_force.rs (docs/design/
# host-updates.md, section 3.9). The queue of those forces, their order ids and the kinds are auto_queue.mojo's. A verdict of
# an order that says nothing of a release (a `clear_record`'s, a readiness restart's, a repair force's) is taken out of the
# heartbeat of the host before any rule reads it, and answered, each with its service, to be acknowledged as any order's. A
# verdict that is not the outcome `succeeded` (a refusal among them) is audited, once for each order, as
# `readiness_restart_failed` or `repair_force_failed`, written first, with its reason (`no_reason` when it gave none); a verdict
# that could not be audited is logged, still taken out and acknowledged, and audited again when the host reports it again.
#
# Differences from the Rust: a free function over the fleet state and the ops store; the group of the audit entry is read off the
# services of the heartbeat's basis, which the caller passes; the answer is the `ClearVerdict`s of clear_record.mojo.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import Heartbeat, HostId, Outcome

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.auto_queue import AutoQueue
from hostkeeper_coordinator_fleet.clear_record import ClearVerdict
from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.fleet_state import FleetState


def _audited_already(state: FleetState, id: HostId, service: String, ordered: Optional[String]) -> Bool:
    """Whether the verdict of the order `ordered` is the last one audited for the host and service. A verdict of an automatic
    force always names its order: a report with none is audited at every heartbeat."""
    var last = state.autos.audited_of(id, service)
    return Bool(last) and Bool(ordered) and last.value() == ordered.value()


def take_order_verdicts[
    B: Backend
](
    ops: OpsStore[B],
    mut state: FleetState,
    services: Services,
    id: HostId,
    legacy: Optional[String],
    mut beat: Heartbeat,
) -> List[ClearVerdict]:
    """Takes the verdicts of the orders an operator or the coordinator gave that say nothing of a release (a
    `clear_record`'s, a readiness restart's, a repair force's) out of `beat` of the host `id`, and answers them, each with
    its service, to be acknowledged. A force that was not done is audited, once."""
    var taken = state.clear_records.take_verdicts(id, legacy, beat)
    var verdicts = AutoQueue.take_verdicts(beat)
    for i in range(len(verdicts)):
        var service = verdicts[i].service.copy()
        var report = verdicts[i].report.copy()
        var ordered = Optional[String]()
        if report.order_id:
            ordered = Optional[String](report.order_id.value().as_str())
        if report.outcome != Outcome.SUCCEEDED and not _audited_already(state, id, service, ordered):
            var entry = AuditEntry.new(String(COORDINATOR), verdicts[i].kind.failed())
            entry.service = Optional[String](service.copy())
            entry.node_id = Optional[String](id.as_str())
            var def_ = services.get(service)
            if def_ and def_.value().group():
                entry.host_group = Optional[String](def_.value().group().value().as_str())
            if report.reason:
                entry.reason = Optional[String](report.reason.value().as_str())
            else:
                entry.reason = Optional[String](String("no_reason"))
            try:
                var open = ops.open_change(Write.BEFORE_MEMORY)
                _ = ops.land(open^, entry^)
                if ordered:
                    state.autos.note_audited(id, service, ordered.value())
            except why:
                error[
                    "a force the host did not do could not be audited; its verdict is acknowledged unaudited",
                    "hostkeeper_coordinator_fleet.auto_force",
                ](
                    Field("service", ArgStr(service.copy())),
                    Field("node_id", ArgStr(id.as_str())),
                    Field("why", ArgStr(String(why))),
                )
        taken.append(ClearVerdict(service^, report^))
    return taken^
