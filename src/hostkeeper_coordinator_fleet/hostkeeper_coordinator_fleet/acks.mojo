# =============================================================================
# acks.mojo -- the failure reports an override acknowledged.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/acks.rs (docs/design/host-updates.md, section 3.8, the shape of a halt's
# acks). A host keeps the report of its last failed update until it runs another, so when a version the coordinator had
# marked bad is lifted by hand, the hosts that failed it still say so. Counting those reports again would roll the override
# back at the next heartbeat, so the reports standing at that moment are acked, one per host with the whole report; the acks
# are in the ops file, so a restart keeps them. An ack matches one report: a report of the same host that differs in any
# part (the target, phase, class or reason) is another report and counts. A host's ack is dropped when the host reports
# something else (`stale_acks`) and when the host is next ordered the service (`release_ack`), so a failure after the
# override counts as one.
#
# Differences from the Rust:
# - `stale_acks` answers the node ids whose ack is to be dropped, where the Rust answers a `Change::DropAck` of each (the
#   `Change` of the reconcile is a later step's);
# - `audit_entry` is `reconcile::entry`, which the next step ports whole;
# - a change is the open and land pair of `OpsStore` where the Rust takes a closure.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.halts import FailureAck
from hostkeeper_coordinator_store.ops_state import ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_coordinator_fleet.consts import COORDINATOR
from hostkeeper_coordinator_fleet.fleet_state import FleetState

comptime DROP_FAILURE_ACK: StaticString = "drop_failure_ack"
"""The audit action of an ack dropped."""


def audit_entry(by: String, action: String, service: String, reason: String) -> AuditEntry:
    """The entry of `action` by `by` for `service`, with `reason` (`reconcile::entry`)."""
    var entry = AuditEntry.new(by, action)
    entry.service = Optional[String](service.copy())
    entry.reason = Optional[String](reason.copy())
    return entry^


def stale_acks(service: String, marks: ServiceOps, state: FleetState) -> List[String]:
    """The node ids of the acks in `marks` whose host, as `service` last heard it, no longer makes the report the ack is
    for; a report an operator set aside to order the host again (`Hosts.Retry`) is still the one the host makes. A host
    the coordinator has not heard from keeps its ack."""
    var stale = List[String]()
    var hosts = state.fleet.hosts_of(service)
    for i in range(len(marks.failure_acked)):
        var ack = marks.failure_acked[i].copy()
        for j in range(len(hosts)):
            if hosts[j].id.as_str() != ack.node_id:
                continue
            var made = hosts[j].host.beat.last_update.copy()
            if not made:
                made = state.set_aside_of(service, hosts[j].id)
            if not made or made.value() != ack.report:
                stale.append(ack.node_id.copy())
                break
    return stale^


def drop_ack[B: Backend](ops: OpsStore[B], service: String, node: String, why: String, write: Write) raises OpsError:
    """Drops the ack of the host `node`, in the order `write` says."""
    var audit = audit_entry(String(COORDINATOR), String(DROP_FAILURE_ACK), service, why)
    var open = ops.open_change(write)
    var marks = ServiceOps()
    var held = open.state.services.get(service)
    if held:
        marks = held.take()
    var kept = List[FailureAck]()
    for i in range(len(marks.failure_acked)):
        if marks.failure_acked[i].node_id != node:
            kept.append(marks.failure_acked[i].copy())
    marks.failure_acked = kept^
    _ = open.state.services.insert(service, marks^)
    _ = ops.land(open^, audit^)


def release_ack[B: Backend](ops: OpsStore[B], service: String, node: HostId) -> Bool:
    """The host `node` is about to be ordered `service`: drops its ack, if it has one, durably (in the file before
    memory) and answers whether the order may go out. When the write fails the ack is still in the file and in memory, the
    failure is logged, and the answer is no: an order is never given while its host's ack is on disk, so after a crash a
    failure that is byte for byte the one acked cannot come back hidden."""
    var name = node.as_str()
    var acked = False
    var marks = ops.marks(service)
    for i in range(len(marks.failure_acked)):
        if marks.failure_acked[i].node_id == name:
            acked = True
    if not acked:
        return True
    try:
        drop_ack(ops, service, name, String(name, " is to be ordered"), Write.BEFORE_MEMORY)
        return True
    except why:
        error["a failure ack was not dropped: no order", "hostkeeper_coordinator_fleet.acks"](
            Field("service", ArgStr(service.copy())),
            Field("node_id", ArgStr(name.copy())),
            Field("why", ArgStr(String(why))),
        )
        return False
