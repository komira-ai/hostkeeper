# =============================================================================
# hosts.mojo -- `Hosts.Retire`, and the clock-skew limit the host calls answer by.
# =============================================================================
#
# The port of `with_clock_skew` and `retire_host` (with `retire_audited` and the audit actions) of crates/hostkeeper-coordinator/
# src/hosts.rs. `Hosts.List` and `Hosts.Get` (`list_hosts`, `get_host`, `show_groups`) are step H11's: they read the report of
# every service of the fleet, which is built there.
#
# `retire_host` revokes an enrolled host (design 5.7 step 7 and 6.1): its deny row is written (`deny_host` of the enrollment
# store), so its heartbeats and its `Renew` are refused at once; its own entries in the operator's service assignments are
# dropped (`forget_host`), with the `host_retire` audit entry in the same write of the ops file; and its update slot is freed now
# when no update or order of it is in flight (`release_if_final`), else when the host reports the update's record final. It
# sends the host no `uninstall`. The fleet's lock is held from the deny row to the slot, so two calls at once audit one
# retirement, and no assignment is written between the deny row and the drop. The first retirement is audited. A repeat of a host
# already denied writes and audits nothing more, unless the audit log shows the retirement unfinished (`retire_audited`: the
# first call's ops write failed after its deny row), which it finishes then.
#
# Differences from the Rust: the enrollment store is the `EnrolledHosts` seam. A retired host's other reports (the operator keys,
# the SSH and serial console reports, the prerequisites, the health reports) are kept by stores the `Coordinator` does not hold
# yet (steps H11 and H12), so this forgets what the fleet's core holds of it (what it was running) and tells the enrollment
# store; the actions `enroll_approve` and `enroll_replace` are named here for the audit log's read, the enrollment of step H10
# owns them.
# =============================================================================

from log import ArgStr, Field, error, info

from hostkeeper_coordinator_store.audit import Actor, AuditEntry, Filter, Logged, Query
from hostkeeper_coordinator_store.assignment import ServiceAssignments
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import HostsRefusal, RetireRequest, RetireResponse
from hostkeeper_wire import HostId

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, hosts_refusal_of, optional_reason
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, operator_for
from hostkeeper_coordinator_groups.seams import EnrolledHosts

comptime _H = HostsRefusal

comptime ACTION_RETIRE: StaticString = "host_retire"
"""The audit action of a retirement."""

comptime ACTION_APPROVE: StaticString = "enroll_approve"
"""The audit action of an approval of a request."""

comptime ACTION_REPLACE: StaticString = "enroll_replace"
"""The audit action of an approval that takes a host id back."""

comptime MAX_HOSTS_PAGE: Int = 256
"""The most hosts one `Hosts.List` answers: a `limit` of 0, or above it, is this."""


def with_clock_skew[B: Backend](var c: Coordinator[B], after_secs: Int) -> Coordinator[B]:
    """The same coordinator counting a host's heartbeat as skewed when the time it says is further than `after_secs` from the
    coordinator's wall clock, either way (`--clock-skew-secs`), instead of the default. `Hosts.List` and `Hosts.Get` answer each
    host's count."""
    var core = c.core^
    c.core = core^.with_skew_after(after_secs)
    return c^


def retire_audited[B: Backend](c: Coordinator[B], node: String) raises OperatorRefused -> Bool:
    """Whether the audit log holds the retirement of `node`: the newest of its entries that approve or retire it is a
    `host_retire`. An approval that takes the host id back (`replace`) is newer, so a later retirement of it is owed its own
    entry. Once the audit file's retention has deleted the entry, a repeat audits the retirement again.

    Refuses `store_failed` when the audit log cannot be read (logged)."""
    var actions = List[String]()
    actions.append(String(ACTION_RETIRE))
    actions.append(String(ACTION_APPROVE))
    actions.append(String(ACTION_REPLACE))
    var filter = Filter(Optional[Actor](), Optional[String](), actions^, Optional[String](), Optional[String](node.copy()), Optional[String]())
    var newest = List[Logged]()
    try:
        newest = c.core.ops.audit_page(Query(0, 1, True, filter^))
    except why:
        raise OperatorRefused(hosts_refusal_of(why).value)
    return len(newest) > 0 and newest[0].entry.action == String(ACTION_RETIRE)


struct _Retired(Movable):
    """What a retirement under the fleet's lock answers."""

    var entry: Optional[AuditEntry]
    var in_flight: Bool

    def __init__(out self, var entry: Optional[AuditEntry], in_flight: Bool):
        self.entry = entry^
        self.in_flight = in_flight


def _retire_locked[B: Backend, E: EnrolledHosts](
    c: Coordinator[B], mut enrolled: E, by: Operator, id: HostId, why: Optional[String]
) raises OperatorRefused -> _Retired:
    var node = id.as_str()
    var first: Bool
    try:
        first = enrolled.deny_host(node)
    except denied:
        if denied.unknown:
            raise OperatorRefused(_H.HOSTS_REFUSAL_UNKNOWN_HOST)
        error["the deny row of a host could not be written", "hostkeeper_coordinator_groups.hosts"](
            Field("why", ArgStr(String(denied)))
        )
        raise OperatorRefused(_H.HOSTS_REFUSAL_STORE_FAILED)
    var entry = Optional[AuditEntry]()
    if first or not retire_audited(c, node):
        var audit = AuditEntry.of(by, String(ACTION_RETIRE))
        audit.node_id = Optional[String](node.copy())
        audit.reason = why.copy()
        var done = Optional[AuditEntry]()
        var failure = Optional[OpsError]()
        try:
            var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
            var kept = OrderedMap[ServiceAssignments]()
            for i in range(len(open.state.assignments)):
                var entries = open.state.assignments.value_at(i)
                entries.forget_host(node)
                if not entries.is_empty():
                    _ = kept.insert(open.state.assignments.key_at(i), entries^)
            open.state.assignments = kept^
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
        except e:
            failure = Optional[OpsError](e^)
        if failure:
            raise OperatorRefused(hosts_refusal_of(failure.take()).value)
        var state = c.core.take_state()
        state.fleet.set_marks(marks_of(c.core.ops.state()))
        c.core.put_state(state^)
        entry = done^
    var state = c.core.take_state()
    var released = state.release_if_final(id, c.core.now())
    c.core.put_state(state^)
    return _Retired(entry^, not released)


def retire_host[B: Backend, S: Seams, E: EnrolledHosts](
    c: Coordinator[B], mut seams: S, mut enrolled: E, caller: Caller, request: RetireRequest
) raises OperatorRefused -> RetireResponse:
    """`Hosts.Retire`: revokes the enrolled host `node_id`, as the module says. Answers whether an update is still in flight on
    the host, holding its slot.

    Refusals: `unauthorized`, `forbidden`, `invalid_request` (the node id or the reason), `unknown_host` (no host enrolled with
    the id; also without enrollment), `store_failed` (the deny row, or the ops file), `audit_unavailable`. The deny row stands
    once written: a failure after it leaves the host refused, and asking again finishes the retirement."""
    var by = operator_for(caller)
    var id: HostId
    try:
        id = HostId.parse(request.node_id)
    except _:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    var why = optional_reason(request.reason)
    if not why.valid:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    if not enrolled.has_enrollment():
        raise OperatorRefused(_H.HOSTS_REFUSAL_UNKNOWN_HOST)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var retired = Optional[_Retired]()
    try:
        retired = Optional[_Retired](_retire_locked(c, enrolled, by, id, why.reason))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    var done = retired.take()
    if not done.in_flight:
        c.core.running.forget(id)
        info["a retired host held no update: slot freed", "hostkeeper_coordinator_groups.hosts"](
            Field("host_id", ArgStr(id.as_str()))
        )
        enrolled.retire(id.as_str())
    var shown = Optional[ProtoEntry]()
    if done.entry:
        shown = Optional[ProtoEntry](entry_proto(done.entry.value()))
    return RetireResponse(shown^, done.in_flight)
