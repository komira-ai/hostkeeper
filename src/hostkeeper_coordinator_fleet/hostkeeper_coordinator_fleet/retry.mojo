# =============================================================================
# retry.mojo -- `Hosts.Retry`: an operator lets a host be ordered again a version it failed.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/retry.rs. A host whose last report of a service is a failure of the desired
# version is not ordered that version again (the gate's `failed_here`): not at its next heartbeat, not after an operator
# clears the halt the failure raised, and not after the host is excluded and included again. Ordering it again is the
# operator's decision, so it is this call (but for a failure the host can clear by itself, in a host group, which the
# coordinator sets aside by itself once the group's `defer_backoff` has passed: `FleetState.retry_by_itself`): it sets the
# failed report aside, and the host is ordered the service's desired version at its next heartbeat, as the update plan and
# the gate's other rules let it, at the try after the failed one.
#
# The call is audited `retry` (the operator, the host, the service) before the report is set aside, so a call refused
# `store_failed` or `audit_unavailable` sets nothing aside. Asking again while the report is set aside answers it again and
# writes nothing. Like the orders, what is set aside is kept in memory only: after a restart of the coordinator the
# operator asks again.
#
# Differences from the Rust:
# - the call takes the parts of the coordinator it reads (the ops store, the fleet state, the package the request names,
#   which the coordinator resolves from the rollout file and the host groups) and answers a `RetryAnswer` of the report and
#   the entry, where the Rust takes `&self` and the protobuf request and answers the protobuf response (the conversion of
#   the report to the wire message is the gRPC step's);
# - a refusal is raised as `HostsRefused`, which holds the number of its `HostsRefusal`.
# =============================================================================

from log import ArgStr, ArgU64, Field, info

from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire import HostId, UpdateResult

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import OpsStore, Write

from hostkeeper_coordinator_fleet.caller import Caller, Denied, hosts_refusal_of
from hostkeeper_coordinator_fleet.fleet_state import FleetState

comptime ACTION: StaticString = "retry"
"""The audit action of an accepted `Hosts.Retry`."""


struct HostsRefused(Copyable, Equatable, Movable, Writable):
    """A refusal of `Hosts`: the value of its `HostsRefusal`."""

    var value: Int

    def __init__(out self, value: Int):
        self.value = value

    def __eq__(self, other: Self) -> Bool:
        return self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return self.value != other.value

    def write_to(self, mut writer: Some[Writer]):
        writer.write("HostsRefusal(", self.value, ")")

    def refusal(self) -> HostsRefusal:
        """The refusal as the proto enum."""
        return HostsRefusal(self.value)


struct RetryAnswer(Copyable, Movable):
    """What `Hosts.Retry` answers: the report set aside, and the audit entry of the call (none when the report was set
    aside already)."""

    var set_aside: UpdateResult
    var entry: Optional[AuditEntry]

    def __init__(out self, var set_aside: UpdateResult, var entry: Optional[AuditEntry]):
        self.set_aside = set_aside^
        self.entry = entry^


def retry[
    B: Backend
](
    ops: OpsStore[B],
    mut state: FleetState,
    caller: Caller,
    node_id: String,
    package: Optional[String],
) raises HostsRefused -> RetryAnswer:
    """`Hosts.Retry`: sets aside the host's failed report of the service, after its `retry` audit line is written, and
    answers the report. A second call while the report is set aside answers it again and writes nothing. `package` is the
    name of the package the request names, if the rollout file defines it or a host group lists it.

    Raises `unauthorized`, `forbidden`, `invalid_request` (the node id), `unknown_service` (`package` is none),
    `unknown_host` (not heard from since the coordinator started), `nothing_to_retry` (the host's last report of the
    service is not a failure, or it has none, or it is a failure of the version the host runs), `store_failed` and
    `audit_unavailable` (the audit line was not written). A refused call sets nothing aside and writes nothing."""
    var by = Optional[AuditEntry]()
    try:
        var operator = caller.operator()
        by = Optional[AuditEntry](AuditEntry.of(operator, String(ACTION)))
    except denied:
        raise HostsRefused(denied.kind)
    var id: HostId
    try:
        id = HostId.parse(node_id)
    except:
        raise HostsRefused(HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    if not package:
        raise HostsRefused(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    var name = package.value().copy()
    if not state.fleet.node(id):
        raise HostsRefused(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    var found = state.retryable(name, id)
    if not found:
        raise HostsRefused(HostsRefusal.HOSTS_REFUSAL_NOTHING_TO_RETRY)
    var retryable = found.take()
    if retryable.already:
        return RetryAnswer(retryable.report.copy(), Optional[AuditEntry]())
    var audit = by.take()
    audit.service = Optional[String](name.copy())
    audit.node_id = Optional[String](id.as_str())
    var done: AuditEntry
    try:
        var open = ops.open_change(Write.BEFORE_MEMORY)
        done = ops.land(open^, audit^)
    except why:
        raise HostsRefused(hosts_refusal_of(why).value)
    state.set_aside(name, id)
    var order_try = retryable.report.order_try
    info["a failed report was set aside: the host is ordered again", "hostkeeper_coordinator_fleet.retry"](
        Field("service", ArgStr(name.copy())),
        Field("node_id", ArgStr(id.as_str())),
        Field("target", ArgStr(retryable.report.target.as_str())),
        Field("order_try", ArgU64(order_try.or_else(0))),
    )
    return RetryAnswer(retryable.report.copy(), Optional[AuditEntry](done^))
