# =============================================================================
# host_move.mojo -- `HostGroups.Move`: an enrolled host into another group, in one call.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/host_move.rs.
#
# The host's record in the enrollment store is written first: its group is the new one from that write, and it names the group the
# host moves from (empty when it was in none), which marks the host as moving. Then the operations state is committed with the audit
# entry `host_move`: an uninstall intent for each package of the old group that the host listed at its last heartbeat and the new
# group does not list, in the reverse of the old list's order (group_uninstall.mojo), and the cancelling of the host's intents for
# the packages the new group lists. The enrollment store and the operations store are two stores: a commit of the second that fails
# writes the host's old record back, so a refused call changes nothing. When that write back fails too, the call is still refused
# with the commit's token, and the host stays in the group it was moved to, moving from the old one by its record, with no audit
# entry, no intent and no new facts generation: its next heartbeat begins the move from the record (moving.mojo). After a commit,
# every record the fleet keeps of the host is placed in the new group, whose name is the role the fleet records for a host, and
# the host's move begins afresh: a move under way is replaced, and the admission it had is dropped.
#
# A host in its turn of a maintenance run (a row of a run holds it at a step that has started and not ended, halted and not back
# included) is refused as `host_in_maintenance`, before anything is written and again on the state the change is applied to, since
# heartbeats start turns under the same lock: a host that only waits for its turn, or whose turn is done, deferred, skipped or not
# reached, is moved.
#
# The audit entry raises the host's facts generation once it is committed (facts.mojo): the facts the host is sent carry the new
# group, and the host is ordered nothing after its admission until it reports that generation.
#
# The entry names the host (`node_id`) and the new group (`host_group`); its reason is `from <old> to <new>: <reason>`, or
# `into <new>: <reason>` for a host that was in no group. An empty `host_group` in the request moves the host out of its group into
# none: it is unassigned and is ordered no package from then on, keeps what it runs, and no uninstall is ordered for the packages of
# its old group. The record is written with no `moving_from` (there is nothing to install), the audit entry names no group and its
# reason is `from <old> to no group: <reason>`; a host already in no group is refused as `same_host_group`. Each intent cancelled
# is an `uninstall_cancelled` entry after it, naming the new group.
#
# Differences from the Rust: the enrollment is the `EnrolledHosts` parameter (`set_membership` writes the record and answers the
# record it replaced); a commit that is refused on the state it is applied to is abandoned (`abandon`) before the record is
# written back.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.hostgroups import HostGroupsRefusal, MoveHostRequest, MoveHostResponse
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpenChange, Write

from hostkeeper_decide.settings import GroupName as DecideName

from hostkeeper_coordinator_fleet.bridge import marks_of, step_in_turn
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.group_uninstall import (
    Wanted,
    cancel_all_uninstalls,
    cancel_uninstalls,
    listed_by,
    order_uninstalls,
)
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import decide_name
from hostkeeper_coordinator_groups.operator_host_groups import HostGroupsRefused, ops_failure, operator_of
from hostkeeper_coordinator_groups.seams import EnrolledError, EnrolledHost, EnrolledHosts

comptime ACTION_MOVE: StaticString = "host_move"
"""The audit action of a move; it raises the facts generation of the host it names."""


def in_turn(state: OpsState, host: String) -> Bool:
    """Whether `host` is in its turn of a maintenance run: a row of a run holds it at a step that has started and not ended."""
    for i in range(len(state.maintenance_runs)):
        ref hosts = state.maintenance_runs[i].hosts
        for j in range(len(hosts)):
            if hosts[j].host_id == host and step_in_turn(hosts[j].step):
                return True
    return False


def _has(packages: List[String], package: String) -> Bool:
    for i in range(len(packages)):
        if packages[i] == package:
            return True
    return False


def _put_back[E: EnrolledHosts](mut enrolled: E, host: String, previous: EnrolledHost):
    """Writes the record a move replaced back; a write that fails leaves the host in the group it was moved to."""
    try:
        _ = enrolled.set_membership(host, previous.host_group, previous.moving_from.copy())
    except why:
        error[
            "a host's group could not be written back: it stays in the group it was moved to",
            "hostkeeper_coordinator_groups.host_move",
        ](Field("why", ArgStr(String(why))), Field("node_id", ArgStr(host.copy())))


def host_groups_move[
    B: Backend, S: Seams, E: EnrolledHosts
](
    c: Coordinator[B], mut seams: S, mut enrolled: E, caller: Caller, request: MoveHostRequest
) raises HostGroupsRefused -> MoveHostResponse:
    """`HostGroups.Move`: puts the enrolled host in the group, or in none when the group is empty, as the module header says.
    Audited as `host_move`. Raises `unauthorized`, `forbidden`, `invalid_request` (the node id, the group's name or the reason),
    `unknown_host` (not enrolled, or denied), `unknown_host_group`, `same_host_group`, `host_in_maintenance`, `store_failed` and
    `audit_unavailable`."""
    var by = operator_of(caller)
    var host: HostId
    try:
        host = HostId.parse(request.node_id)
    except _:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var to = Optional[GroupName]()
    if len(request.host_group.as_bytes()) > 0:
        try:
            to = Optional[GroupName](GroupName.parse(request.host_group))
        except _:
            raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var made = Optional[MoveHostResponse]()
    var failure = Optional[HostGroupsRefused]()
    try:
        made = Optional[MoveHostResponse](_move_locked(c, enrolled, by, host, to, why.take(), state))
    except e:
        failure = Optional[HostGroupsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return made.take()


def _move_locked[
    B: Backend, E: EnrolledHosts
](
    c: Coordinator[B],
    mut enrolled: E,
    by: Operator,
    host: HostId,
    to: Optional[GroupName],
    why: String,
    mut state: FleetState,
) raises HostGroupsRefused -> MoveHostResponse:
    var found: Optional[EnrolledHost]
    try:
        found = enrolled.enrolled_host(host.as_str())
    except unreadable:
        error["cannot read the enrolled hosts", "hostkeeper_coordinator_groups.host_move"](
            Field("why", ArgStr(String(unreadable)))
        )
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    if not found:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST)
    var before = found.take()
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var into = Optional[HostGroup]()
    if to:
        var held = groups.get(to.value().as_str())
        if not held:
            raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
        into = held^
    var target = String()
    if to:
        target = to.value().as_str()
    if before.host_group == target:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_SAME_HOST_GROUP)
    if in_turn(c.core.ops.state(), host.as_str()):
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE)
    var from_group = groups.get(before.host_group)
    # A host put in a group is ordered the uninstall of what its old group lists and the new one does not; a host put in none is
    # ordered nothing and keeps what it runs.
    var wanted = List[Wanted]()
    if into:
        var leaving = List[String]()
        if from_group:
            var listed = from_group.value().packages.copy()
            for i in range(len(listed) - 1, -1, -1):
                if not _has(into.value().packages, listed[i]):
                    leaving.append(listed[i])
        var only = List[HostId]()
        only.append(host.copy())
        wanted = listed_by(state.fleet, leaving, only)
    var nodes = List[String]()
    nodes.append(host.as_str())
    var audit = AuditEntry.of(by, String(ACTION_MOVE))
    audit.node_id = Optional[String](host.as_str())
    if to:
        audit.host_group = Optional[String](to.value().as_str())
        if len(before.host_group.as_bytes()) == 0:
            audit.reason = Optional[String]("into " + to.value().as_str() + ": " + why)
        else:
            audit.reason = Optional[String]("from " + before.host_group + " to " + to.value().as_str() + ": " + why)
    else:
        audit.reason = Optional[String]("from " + before.host_group + " to no group: " + why)
    var moving_from = Optional[String]()
    if to:
        # A host in no group has nothing to install: it does not move.
        moving_from = Optional[String](before.host_group)
    var previous: EnrolledHost
    try:
        previous = enrolled.set_membership(host.as_str(), target, moving_from^)
    except unwritten:
        error["a host's group could not be written: nothing changed", "hostkeeper_coordinator_groups.host_move"](
            Field("why", ArgStr(String(unwritten)))
        )
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    var open: OpenChange[B]
    try:
        open = c.core.ops.open_change(Write.BEFORE_MEMORY)
    except unopened:
        _put_back(enrolled, host.as_str(), previous)
        raise ops_failure(unopened)
    # Another coordinator may have started the host's turn since the read above.
    if in_turn(open.state, host.as_str()):
        c.core.ops.abandon(open^)
        _put_back(enrolled, host.as_str(), previous)
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOST_IN_MAINTENANCE)
    var entries = List[AuditEntry]()
    entries.append(audit^)
    if to and into:
        entries.extend(cancel_uninstalls(open.state, to.value().as_str(), into.value().packages, nodes))
    else:
        # An unassigned host is ordered nothing: its pending uninstalls go too.
        entries.extend(cancel_all_uninstalls(open.state, nodes))
    order_uninstalls(open.state, wanted)
    var done: List[AuditEntry]
    try:
        done = c.core.ops.land_many(open^, entries^)
    except failed:
        _put_back(enrolled, host.as_str(), previous)
        raise ops_failure(failed)
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    state.fleet.regroup(host, target)
    if to:
        state.fleet.moves.begin(host, decide_name(to.value()))
    else:
        state.fleet.moves.drop(host)
    return MoveHostResponse(Optional[ProtoEntry](entry_proto(done[0])), before.host_group.copy())
