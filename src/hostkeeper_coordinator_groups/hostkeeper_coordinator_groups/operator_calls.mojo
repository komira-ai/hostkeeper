# =============================================================================
# operator_calls.mojo -- the operator's calls that stop or steer a rollout: `Releases.Halt`, `Hosts.Abort`, `Hosts.Exclude` and
# `Audit.List`.
# =============================================================================
#
# Ports `Coordinator::halt`, `abort`, `exclude` (with `abandon`) and `audit_list` of crates/hostkeeper-coordinator/src/operator.rs
# and `Coordinator::halt_in_groups` of group_halt.rs (the call of a coordinator that holds a host group). Every one takes the
# operator's token only: a CI token is `forbidden` and no token `unauthorized`, before the request is looked at. A refusal is one
# value of the service's refusal enum and changes nothing; `store_failed` means the operations state could not be written. A
# `Hosts.Abort` stands when its audit line cannot be appended (the store's `escape`), and so does a `Releases.Halt` whose write
# failed (in memory, its write tried again at every heartbeat), as the Rust says.
#
# Differences from the Rust: the calls are free functions over the `Coordinator`, taking the seams the fleet's lock reads (and, for
# `exclude`, the enrollment to tell that an excluded host was not updating); a refusal is raised as `OperatorRefused` carrying the
# number of the refusal enum of the call's service. `abandon` frees the host's slot with the decision's `drop_in`, which drops the
# host's record, its order and its bake for the service, where the Rust's `abandon_in` drops the record and the order.
# =============================================================================

from log import ArgStr, Field, info

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import (
    AbortRequest,
    AbortResponse,
    AuditRefusal,
    ExcludeRequest,
    ExcludeResponse,
    HaltRequest,
    HaltResponse,
    HostsRefusal,
    ListAuditRequest,
    ListAuditResponse,
    ReleasesRefusal,
)
from hostkeeper_wire import HostId
from hostkeeper_wire.wire_report import is_service_name

from hostkeeper_coordinator_store.audit import Actor, AuditEntry, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import Exclusion

from hostkeeper_coordinator_fleet.caller import Operator, entry_proto, label, valid_reason
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.group_halt import halt_in_groups
from hostkeeper_coordinator_fleet.halt import HaltRefused, raise_by_operator
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_reach import package_def, reach, releases_refusal
from hostkeeper_coordinator_groups.operate import ExcludeRefused, exclude_change
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, audit_about, operator_for, ops_refusal
from hostkeeper_coordinator_groups.seams import EnrolledHosts

comptime MAX_AUDIT_PAGE: Int = 256
"""The most entries one `Audit.List` answers: a `limit` of 0, or above it, is this."""

comptime _R = ReleasesRefusal
comptime _H = HostsRefusal
comptime _A = AuditRefusal


def _halt_refusal(why: HaltRefused) -> OperatorRefused:
    """The refusal of a halt that was not raised."""
    if why.already:
        return OperatorRefused(_R.RELEASES_REFUSAL_ALREADY_HALTED)
    return ops_refusal(why.store.value(), _R.RELEASES_REFUSAL_STORE_FAILED, _R.RELEASES_REFUSAL_AUDIT_UNAVAILABLE)


def _halt_one[
    B: Backend
](c: Coordinator[B], by: Operator, service: String, reason: String) raises OperatorRefused -> AuditEntry:
    """The halt of `service` at its desired version, under the fleet's lock (the caller's)."""
    var target = c.core.desired.get(service)
    if not target:
        raise OperatorRefused(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        done = Optional[AuditEntry](raise_by_operator(c.core.ops, service, target.value().version, by, reason))
    except why:
        failure = Optional[OperatorRefused](_halt_refusal(why))
    if failure:
        raise failure.take()
    return done.take()


def _halt_in_groups[
    B: Backend
](c: Coordinator[B], by: Operator, service: String, reason: String) raises OperatorRefused -> AuditEntry:
    """The halt of `service` in each group that lists it and holds a desired version of it, under the fleet's lock (the
    caller's): `not_in_host_group` for a package no group lists."""
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var reached = List[GroupName]()
    var failure = Optional[OperatorRefused]()
    try:
        var found = reach(groups, c.core.ops.state(), c.core.services, service, String())
        for i in range(len(found)):
            reached.append(found[i].name.copy())
    except missed:
        failure = Optional[OperatorRefused](OperatorRefused(releases_refusal(missed)))
    if failure:
        raise failure.take()
    var done = Optional[AuditEntry]()
    try:
        done = Optional[AuditEntry](halt_in_groups(c.core.ops, c.core.desired, reached, service, by, reason))
    except why:
        if why.no_target:
            failure = Optional[OperatorRefused](OperatorRefused(_R.RELEASES_REFUSAL_INVALID_REQUEST))
        else:
            failure = Optional[OperatorRefused](_halt_refusal(why.halt.value()))
    if failure:
        raise failure.take()
    return done.take()


def halt[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: HaltRequest
) raises OperatorRefused -> HaltResponse:
    """`Releases.Halt`: halts a service by hand: no host of it is ordered, whatever version is desired, until `ClearHalt` or a
    force. The halt stands at the service's desired version (in each group that lists it, at its own, in a coordinator that holds
    a host group). Refused as `unknown_service`, `invalid_request` (the reason, or a service with no desired version, which has
    nothing to halt), `already_halted`, `not_in_host_group` and `store_failed` (the halt stands in memory)."""
    var by = operator_for(caller)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_R.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_R.RELEASES_REFUSAL_INVALID_REQUEST)
    var grouped = c.core.in_group_mode()
    # Raised under the fleet's lock, as a host's halt is: never between another heartbeat's decision to order and its order.
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        if grouped:
            done = Optional[AuditEntry](_halt_in_groups(c, by, def_.value().name, why.value()))
        else:
            done = Optional[AuditEntry](_halt_one(c, by, def_.value().name, why.value()))
    except refused:
        failure = Optional[OperatorRefused](refused^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return HaltResponse(Optional[ProtoEntry](entry_proto(done.value())))


def abort[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: AbortRequest
) raises OperatorRefused -> AbortResponse:
    """`Hosts.Abort`: queues an `abort` of the service for the host's next heartbeat. It takes no slot, is sent once, and only to
    a daemon that announced `abort-v1`; asking again while one is queued queues nothing more. Refused as `invalid_request` (the
    node id or the reason), `unknown_service`, `unknown_host` (not heard from since the coordinator started). Never `store_failed`
    or `audit_unavailable`: an abort whose commit fails is queued all the same, the entry in the ring and the change pending,
    committed at the next heartbeat."""
    var by = operator_for(caller)
    var id: HostId
    try:
        id = HostId.parse(request.node_id)
    except _:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_H.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    if not state.fleet.node(id):
        c.core.put_state(state^)
        c.core.unlock_fleet()
        raise OperatorRefused(_H.HOSTS_REFUSAL_UNKNOWN_HOST)
    var audit = audit_about(by, "abort", def_.value().name, why.take())
    audit.node_id = Optional[String](id.as_str())
    var done = c.core.ops.escape(audit^)
    state.queue_abort(id, def_.value().name, "abort-" + String(done.seq))
    c.core.put_state(state^)
    c.core.unlock_fleet()
    return AbortResponse(True, Optional[ProtoEntry](entry_proto(done)))


def exclude[B: Backend, S: Seams, E: EnrolledHosts](
    c: Coordinator[B], mut seams: S, mut enrolled: E, caller: Caller, request: ExcludeRequest
) raises OperatorRefused -> ExcludeResponse:
    """`Hosts.Exclude`: takes the host out of the service. Its slot stays held until its own beats or its order's age free it;
    with `abandon`, for a host that is gone, the slot is freed now, the enrollment's record of the host forgets that it was updating
    the service (so a restart does not hold the slot again), and the entry is `exclude_abandon` with `possibly_mid_update` in its
    reason. Refused as `unknown_service`, `invalid_request` (the node id or the reason), `capacity`, `store_failed`."""
    var by = operator_for(caller)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_H.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    var id: HostId
    try:
        id = HostId.parse(request.node_id)
    except _:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise OperatorRefused(_H.HOSTS_REFUSAL_INVALID_REQUEST)
    var now = c.core.now()
    c.core.lock_fleet(seams)
    var action = String("exclude")
    var said = why.value().copy()
    if request.abandon:
        action = "exclude_abandon"
        said = why.value() + "; possibly_mid_update"
    var audit = audit_about(by, action, def_.value().name, said^)
    audit.node_id = Optional[String](id.as_str())
    var failure = Optional[OperatorRefused]()
    var done = Optional[AuditEntry]()
    try:
        done = Optional[AuditEntry](
            exclude_change(c.core.ops, Exclusion(def_.value().name.copy(), id.as_str(), why.take()), audit^)
        )
    except refused:
        if refused.capped:
            failure = Optional[OperatorRefused](OperatorRefused(_H.HOSTS_REFUSAL_CAPACITY))
        else:
            failure = Optional[OperatorRefused](
                ops_refusal(refused.store.value(), _H.HOSTS_REFUSAL_STORE_FAILED, _H.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
            )
    if failure:
        c.core.unlock_fleet()
        raise failure.take()
    var state = c.core.take_state()
    if request.abandon:
        var held = False
        var host = state.fleet.occupant(def_.value().name, id)
        if host:
            held = state.fleet.holds_slot(def_.value().name, id, host.value(), now)
        state.fleet.drop_in(def_.value().name, id)
        info["abandoned", "hostkeeper_coordinator_groups.operator_calls"](
            Field("service", ArgStr(def_.value().name)),
            Field("node_id", ArgStr(id.as_str())),
            Field("held_slot", ArgStr(String(held))),
        )
        enrolled.forget_updating(id.as_str(), def_.value().name)
    else:
        state.fleet.forget_in(def_.value().name, id)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    return ExcludeResponse(Optional[ProtoEntry](entry_proto(done.value())))


def _is_action(text: String) -> Bool:
    """Whether `text` could be an action of the audit: 1 to 64 bytes of `[a-z_]`."""
    var bytes = text.as_bytes()
    if len(bytes) < 1 or len(bytes) > 64:
        return False
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if not ((b >= 97 and b <= 122) or b == 95):
            return False
    return True


def _actor_named(token: String) -> Optional[Actor]:
    """The actor a filter of `Audit.List` names by its token."""
    if token == "operator":
        return Optional[Actor](Actor.OPERATOR)
    if token == "ci":
        return Optional[Actor](Actor.CI)
    if token == "coordinator":
        return Optional[Actor](Actor.COORDINATOR)
    return Optional[Actor]()


def _logged_proto(logged: Logged) -> ProtoEntry:
    """`logged` as `Audit.List` says it: the entry, with the time the audit file gives it."""
    var out = entry_proto(logged.entry)
    out.at_unix = logged.at_unix.copy()
    return out^


def audit_list[B: Backend](
    c: Coordinator[B], caller: Caller, request: ListAuditRequest
) raises OperatorRefused -> ListAuditResponse:
    """`Audit.List`: the entries of the audit file after `since_seq` that match every filter set, oldest first, at most `limit`
    (`MAX_AUDIT_PAGE` for 0 or more): the oldest of them, or with `newest` the newest; and the `since_seq` of the next page. Each
    has the time of its line and the name it was made under. Changes nothing. Refused as `invalid_request` (a filter that is no
    actor token, action, service name, node id or token name, or a host group name where the coordinator holds a group) and
    `store_failed` (the audit file could not be read)."""
    _ = operator_for(caller)
    var invalid = OperatorRefused(_A.AUDIT_REFUSAL_INVALID_REQUEST)
    var actor = Optional[Actor]()
    if request.actor:
        actor = _actor_named(request.actor.value())
        if not actor:
            raise invalid.copy()
    var bad = False
    if request.action and not _is_action(request.action.value()):
        bad = True
    if request.service and not is_service_name(request.service.value()):
        bad = True
    if request.node_id:
        try:
            _ = HostId.parse(request.node_id.value())
        except _:
            bad = True
    if request.by_name and not label(request.by_name.value()):
        bad = True
    var grouped = c.core.in_group_mode()
    if grouped and request.host_group:
        try:
            _ = GroupName.parse(request.host_group.value())
        except _:
            bad = True
    if bad:
        raise invalid.copy()
    if request.host_group and not grouped:
        # A coordinator that holds no host group lists no entry for a group, whatever the log keeps of the groups it held.
        return ListAuditResponse(List[ProtoEntry](), request.since_seq)
    var limit = Int(request.limit)
    if limit == 0 or limit > MAX_AUDIT_PAGE:
        limit = MAX_AUDIT_PAGE
    var actions = List[String]()
    if request.action:
        actions.append(request.action.value().copy())
    var page = List[Logged]()
    var failure = Optional[OperatorRefused]()
    try:
        page = c.core.ops.audit_page(
            Query(
                request.since_seq,
                limit,
                request.newest,
                Filter(actor, request.by_name.copy(), actions^, request.service.copy(), request.node_id.copy(), request.host_group.copy()),
            )
        )
    except why:
        failure = Optional[OperatorRefused](ops_refusal(why, _A.AUDIT_REFUSAL_STORE_FAILED, _A.AUDIT_REFUSAL_STORE_FAILED))
    if failure:
        raise failure.take()
    var entries = List[ProtoEntry]()
    var next = request.since_seq
    for i in range(len(page)):
        entries.append(_logged_proto(page[i]))
        next = page[i].entry.seq
    return ListAuditResponse(entries^, next)
