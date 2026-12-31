# =============================================================================
# assign.mojo -- the operator's assignment calls of `Services`: `Assign`, `Unassign`, `SetMinVersion` and `List`.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/assign.rs, as plain functions over the messages of `hostkeeper.operator.v1`.
# A transport authenticates the bearer and hands the call here, as for the calls of operator_holds.mojo.
#
# Every call takes the operator token only: a valid CI token is `forbidden` and no token, or any other, `unauthorized`, before the
# request is looked at. A refusal is one value of `ServicesRefusal` and changes nothing: `invalid_request` (a node id, a role or
# a version that breaks its rule, both or neither of a node id and a role, a change past `MAX_ENTRIES`), `unknown_service` (not
# in the rollout file), `unknown_host` (neither heard from since the coordinator started nor named in the ops file),
# `unknown_role` (no service of the rollout file runs on it, no host heard from has it, no assignment names it), `not_assigned`
# (an `Unassign` of a scope the service is not assigned to), `below_min_version` (a `SetMinVersion` above the desired version)
# and `store_failed`. Every change is one entry of the audit ring and file, under the name of the operator's token, and is
# written to the ops file before it is in force.
#
# `assign_host` is the one way a service is assigned to one host: `Assign` of a host takes it, and so do the services an
# operator's enrollment approval names (step H10). No call but `Unassign` with `uninstall` orders an uninstall.
#
# Once the coordinator holds a host group, `Assign` and `Unassign` are refused `placed_by_host_group`, a minimum version of a role
# scope is the group's, and `List` answers by group (group_assign.mojo).
#
# Differences from the Rust: each call is a function over the `Coordinator`, taking the fleet's `Seams` the fleet's lock refreshes
# its marks with; a refusal is raised as `OperatorRefused` with the number of the `ServicesRefusal` value; the change is made on
# an open change of the ops store, abandoned when a step refuses.
# =============================================================================

from hostkeeper_coordinator_store.assignment import Entry, ServiceAssignments
from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.fleet import Fleet, NodeEntry
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import ServiceDef
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import (
    AssignedHost,
    AssignRequest,
    AssignResponse,
    Assignment as ProtoAssignment,
    ListServicesRequest,
    HoldMark as ProtoHold,
    ListServicesResponse,
    MinVersion as ProtoMinVersion,
    ServiceEntry,
    ServicesRefusal,
    SetMinVersionRequest,
    SetMinVersionResponse,
    UnassignRequest,
    UnassignResponse,
)
from hostkeeper_wire import HostId, Version
from hostkeeper_wire.names import RoleName
from hostkeeper_wire.wire import Health

from hostkeeper_coordinator_fleet.assignment import (
    MAX_ENTRIES,
    Change,
    Known,
    NotAssigned,
    Scope,
    apply,
    roles_of,
    set_min_version as set_min_version_of,
)
from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, entry_proto
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_assign import (
    assigned_hosts,
    desired_for_scope,
    entries_in_groups,
    repository_of_state,
    set_group_min_version,
)
from hostkeeper_coordinator_groups.group_reach import package_def
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, hold_proto, operator_for, ops_refusal

comptime _S = ServicesRefusal


def scope_of(node_id: String, role: String) raises OperatorRefused -> Scope:
    """The scope of an `Assign` or an `Unassign`: exactly one of a node id and a role, each by its rule."""
    var has_node = node_id != ""
    var has_role = role != ""
    if has_node and not has_role:
        try:
            return Scope.host(HostId.parse(node_id).as_str())
        except _:
            raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    if has_role and not has_node:
        try:
            return Scope.role(RoleName.parse(role).as_str())
        except _:
            raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)


def min_scope_of(scope: ProtoMinVersion) raises OperatorRefused -> Scope:
    """The scope of a `SetMinVersion`: its host, or its role; refused `invalid_request` when it names neither."""
    if scope._oneof0_case == 2:
        return scope_of(scope.host.value(), String())
    if scope._oneof0_case == 1:
        return scope_of(String(), scope.role.value())
    raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)


def audited[A: AuditBy](by: A, action: String, def_: ServiceDef, scope: Scope, more: String) -> AuditEntry:
    """An audit entry by `by` for `action` about `def_` in `scope`, its reason the scope and `more`."""
    var entry = AuditEntry.of(by, action)
    entry.service = Optional[String](def_.name.copy())
    entry.reason = Optional[String](scope.describe() + more)
    if scope.kind == Scope.HOST:
        entry.node_id = Optional[String](scope.name.copy())
    return entry^


def labels_of(state: OpsState, node_id: String) -> Optional[SMap[String]]:
    """The labels an operator gave the host `node_id`, when the ops state holds any entry of it."""
    var ops = state.hosts.get(node_id)
    if not ops:
        return Optional[SMap[String]]()
    var made = SMap[String]()
    var held = ops.value().labels.copy()
    for j in range(len(held)):
        made.put(held.key_at(j), held.value_at(j))
    return Optional[SMap[String]](made^)


def known_hosts(nodes: List[NodeEntry], state: OpsState, service: String) -> List[Known]:
    """The hosts the fleet has heard from, as a change of the assignment of `service` reads them."""
    var out = List[Known]()
    for i in range(len(nodes)):
        out.append(
            Known(
                nodes[i].id.as_str(),
                nodes[i].node.role,
                labels_of(state, nodes[i].id.as_str()),
                nodes[i].node.announced.contains(service),
            )
        )
    return out^


def settled(mut state: OpsState) -> Bool:
    """Drops the assignments that hold nothing, and answers whether what is left is within `MAX_ENTRIES`."""
    var rest = OrderedMap[ServiceAssignments]()
    var total = 0
    for i in range(len(state.assignments)):
        var entries = state.assignments.value_at(i)
        if not entries.is_empty():
            total += entries.entry_count()
            _ = rest.insert(state.assignments.key_at(i), entries^)
    state.assignments = rest^
    return total <= MAX_ENTRIES


struct Step(Copyable, Movable):
    """One change of an assignment: the service, the change, and its audit entry."""

    var def_: ServiceDef
    var change: Change
    var audit: AuditEntry

    def __init__(out self, var def_: ServiceDef, var change: Change, var audit: AuditEntry):
        self.def_ = def_^
        self.change = change^
        self.audit = audit^


struct Extra(Copyable, Movable):
    """A host a change reads though the fleet has not heard from it: its node id and its role."""

    var node_id: String
    var role: String

    def __init__(out self, node_id: String, role: String):
        self.node_id = node_id.copy()
        self.role = role.copy()


struct Stopped(Copyable, Movable):
    """A service a change took off a host."""

    var service: String
    var host: String

    def __init__(out self, service: String, host: String):
        self.service = service.copy()
        self.host = host.copy()


def fleet_nodes[B: Backend](c: Coordinator[B]) -> List[NodeEntry]:
    """Every host the fleet has heard from, with its node, in id order; the fleet's lock is held by the caller."""
    var state = c.core.take_state()
    var nodes = state.fleet.nodes()
    c.core.put_state(state^)
    return nodes^


def known[B: Backend](c: Coordinator[B], nodes: List[NodeEntry], state: OpsState, scope: Scope) -> Int:
    """Whether the coordinator knows `scope`, as the number of the refusal when it does not (0 when it does): a host heard from,
    or named by the labels or the assignments of the ops file; a role a service of the rollout file runs on, a host heard from
    has, or an assignment names."""
    if scope.kind == Scope.HOST:
        var named = state.hosts.contains(scope.name)
        for i in range(len(state.assignments)):
            if state.assignments.value_at(i).hosts.contains(scope.name):
                named = True
        var heard = False
        for i in range(len(nodes)):
            if nodes[i].id.as_str() == scope.name:
                heard = True
        if heard or named:
            return 0
        return _S.SERVICES_REFUSAL_UNKNOWN_HOST
    var ruled = False
    var defs = c.core.services.defs()
    for i in range(len(defs)):
        if defs[i].roles.contains(scope.name):
            ruled = True
    var heard = False
    for i in range(len(nodes)):
        if nodes[i].node.role == scope.name:
            heard = True
    var named = False
    for i in range(len(state.assignments)):
        if state.assignments.value_at(i).roles.contains(scope.name):
            named = True
    if ruled or heard or named:
        return 0
    return _S.SERVICES_REFUSAL_UNKNOWN_ROLE


def _check_known[B: Backend](c: Coordinator[B], scope: Scope) raises OperatorRefused:
    """Refuses `unknown_host` or `unknown_role` for a scope the coordinator does not know."""
    var refusal = known(c, fleet_nodes(c), c.core.ops.state(), scope)
    if refusal != 0:
        raise OperatorRefused(refusal)


def change[B: Backend](
    c: Coordinator[B], var steps: List[Step], extra: Optional[Extra]
) raises OperatorRefused -> List[AuditEntry]:
    """Makes `steps` in one write of the ops file, under the fleet's lock, with the hosts the fleet has heard from and the host
    `extra` (a node id and its role, for a host it has not heard from), and refreshes the fleet's marks. A host a step takes the
    service off is no longer counted by it (`forget_in`): what it said is kept only as what it occupies."""
    var nodes = fleet_nodes(c)
    var stopped = List[Stopped]()
    var refusal = 0
    var done = List[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var entries = List[AuditEntry]()
        for s in range(len(steps)):
            var hosts = known_hosts(nodes, open.state, steps[s].def_.name)
            if extra:
                var present = False
                for k in range(len(hosts)):
                    if hosts[k].node_id == extra.value().node_id:
                        present = True
                if not present:
                    hosts.append(
                        Known(extra.value().node_id, extra.value().role, labels_of(open.state, extra.value().node_id), True)
                    )
            var assigned = ServiceAssignments()
            var held = open.state.assignments.remove(steps[s].def_.name)
            if held:
                assigned = held.take()
            var off = List[String]()
            try:
                off = apply(steps[s].def_, assigned, steps[s].change, hosts)
            except _:
                refusal = _S.SERVICES_REFUSAL_NOT_ASSIGNED
                break
            for k in range(len(off)):
                stopped.append(Stopped(steps[s].def_.name, off[k]))
            _ = open.state.assignments.insert(steps[s].def_.name, assigned^)
            entries.append(steps[s].audit.copy())
        if refusal == 0 and not settled(open.state):
            refusal = _S.SERVICES_REFUSAL_INVALID_REQUEST
        if refusal != 0:
            c.core.ops.abandon(open^)
        else:
            done = c.core.ops.land_many(open^, entries^)
    except e:
        failure = Optional[OpsError](e^)
    if refusal != 0:
        raise OperatorRefused(refusal)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    var state = c.core.take_state()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    for i in range(len(nodes)):
        for j in range(len(stopped)):
            if stopped[j].host == nodes[i].id.as_str():
                state.fleet.forget_in(stopped[j].service, nodes[i].id)
    c.core.put_state(state^)
    return done^


def _assign_in[B: Backend, A: AuditBy](
    c: Coordinator[B], by: A, node_id: String, role: String, defs: List[ServiceDef]
) raises OperatorRefused -> List[AuditEntry]:
    """`assign_host` under the fleet's lock, for the host `node_id` of the role `role` (empty when the caller does not know it)
    and the services `defs`."""
    var scope = Scope.host(node_id)
    var steps = List[Step]()
    for i in range(len(defs)):
        steps.append(Step(defs[i].copy(), Change.assign(scope.copy()), audited(by, String("assign"), defs[i], scope, String())))
    return change(c, steps^, Optional[Extra](Extra(node_id, role)))


def assign_host[B: Backend, S: Seams, A: AuditBy](
    c: Coordinator[B], mut seams: S, by: A, host_id: HostId, role: Optional[RoleName], services: List[String]
) raises OperatorRefused -> List[AuditEntry]:
    """Assigns each of `services` to the host `host_id`: the one path by which a service is assigned to one host, for
    `Services.Assign` of a host, for the services an operator's enrollment approval names (`Enrollment.Approve`). `role` is the
    host's role, as an approval names it, for a host the fleet has not heard from (one it has heard from is read with the role it
    heartbeated with). Each service is one audit entry `assign` by `by`, all in one write; an uninstall the host was ordered of
    one of them is dropped. The host's own entry is written even when its role assigns it the service already, so that it keeps
    the service when the role is taken off.

    Refusals: `unknown_service` (a service not in the rollout file; nothing is assigned), `invalid_request` (past `MAX_ENTRIES`),
    `store_failed`."""
    var defs = List[ServiceDef]()
    for i in range(len(services)):
        var def_ = c.core.services.get(services[i])
        if not def_:
            raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
        defs.append(def_.take())
    var name = String()
    if role:
        name = role.value().as_str()
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var done = List[AuditEntry]()
    try:
        done = _assign_in(c, by, host_id.as_str(), name, defs)
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return done^


def _first(done: List[AuditEntry]) -> Optional[ProtoEntry]:
    """The first entry of a change as the proto says it, none for a change with none."""
    if len(done) == 0:
        return Optional[ProtoEntry]()
    return Optional[ProtoEntry](entry_proto(done[0]))


def _assign_locked[B: Backend, A: AuditBy](
    c: Coordinator[B], by: A, def_: ServiceDef, scope: Scope
) raises OperatorRefused -> AssignResponse:
    _check_known(c, scope)
    var done: List[AuditEntry]
    if scope.kind == Scope.HOST:
        var defs = List[ServiceDef]()
        defs.append(def_.copy())
        done = _assign_in(c, by, scope.name, String(), defs)
    else:
        var steps = List[Step]()
        steps.append(Step(def_.copy(), Change.assign(scope.copy()), audited(by, String("assign"), def_, scope, String())))
        done = change(c, steps^, Optional[Extra]())
    return AssignResponse(_first(done))


def assign[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: AssignRequest
) raises OperatorRefused -> AssignResponse:
    """`Services.Assign`: assigns the service to a host (`assign_host`) or to a role, those of its hosts that join later
    included. An assigned host that does not run the service is ordered to install it at its next heartbeat, unless a hold
    stands.

    Refusals: `unauthorized`, `forbidden`, `unknown_service`, `invalid_request` (the scope, or past `MAX_ENTRIES`),
    `unknown_host`, `unknown_role`, `store_failed`; `placed_by_host_group` from a coordinator that holds a host group."""
    var by = operator_for(caller)
    if c.core.in_group_mode():
        raise OperatorRefused(_S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    var def_ = c.core.services.get(request.service)
    if not def_:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    var scope = scope_of(request.node_id, request.role)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[AssignResponse]()
    try:
        answer = Optional[AssignResponse](_assign_locked(c, by, def_.value(), scope))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _unassign_locked[B: Backend, A: AuditBy](
    c: Coordinator[B], by: A, def_: ServiceDef, scope: Scope, uninstall: Bool
) raises OperatorRefused -> UnassignResponse:
    _check_known(c, scope)
    var more = String()
    if uninstall:
        more = String("; uninstall")
    var steps = List[Step]()
    steps.append(
        Step(def_.copy(), Change.take_off(scope.copy(), uninstall), audited(by, String("unassign"), def_, scope, more))
    )
    var extra = Optional[Extra]()
    if scope.kind == Scope.HOST:
        extra = Optional[Extra](Extra(scope.name, String()))
    var done = change(c, steps^, extra^)
    return UnassignResponse(_first(done))


def unassign[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: UnassignRequest
) raises OperatorRefused -> UnassignResponse:
    """`Services.Unassign`: takes the service off a host or a role. The hosts it no longer has any assignment of are never
    ordered it again. With `uninstall`, each of those that listed the service at its last heartbeat (and the host of a host scope
    the coordinator has not heard from since it started) is ordered to uninstall it, until it reports it gone; without, the
    service stays installed there, unmanaged.

    Refusals: `unauthorized`, `forbidden`, `unknown_service`, `invalid_request` (the scope, or past `MAX_ENTRIES`),
    `unknown_host`, `unknown_role`, `not_assigned`, `store_failed`; `placed_by_host_group` from a coordinator that holds a host
    group."""
    var by = operator_for(caller)
    if c.core.in_group_mode():
        raise OperatorRefused(_S.SERVICES_REFUSAL_PLACED_BY_HOST_GROUP)
    var def_ = c.core.services.get(request.service)
    if not def_:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    var scope = scope_of(request.node_id, request.role)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[UnassignResponse]()
    try:
        answer = Optional[UnassignResponse](_unassign_locked(c, by, def_.value(), scope, request.uninstall))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def _min_locked[B: Backend, A: AuditBy](
    c: Coordinator[B], by: A, def_: ServiceDef, scope: Scope, version: Optional[Version]
) raises OperatorRefused -> SetMinVersionResponse:
    _check_known(c, scope)
    var ceiling = desired_for_scope(c, scope, def_.name)
    if ceiling and version and not ceiling.value().version.at_least(version.value()):
        raise OperatorRefused(_S.SERVICES_REFUSAL_BELOW_MIN_VERSION)
    var said = String("none")
    if version:
        said = String(version.value())
    var audit = audited(by, String("set_min_version"), def_, scope, ": " + said)
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    var refusal = 0
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var entries = ServiceAssignments()
        var held = open.state.assignments.remove(def_.name)
        if held:
            entries = held.take()
        set_min_version_of(entries, scope, version)
        _ = open.state.assignments.insert(def_.name, entries^)
        if not settled(open.state):
            refusal = _S.SERVICES_REFUSAL_INVALID_REQUEST
            c.core.ops.abandon(open^)
        else:
            done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if refusal != 0:
        raise OperatorRefused(refusal)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    var state = c.core.take_state()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    c.core.put_state(state^)
    return SetMinVersionResponse(Optional[ProtoEntry](entry_proto(done.take())))


def set_min_version[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: SetMinVersionRequest
) raises OperatorRefused -> SetMinVersionResponse:
    """`Services.SetMinVersion`: sets the minimum version of the service for a role or a host, below which the rollout gate
    orders it there no update or install; an empty version removes the one an operator set. A host's own stands before its
    role's, and neither goes below the rollout file's `min_version` (`effective_min_version`).

    Refusals: `unauthorized`, `forbidden`, `unknown_service`, `invalid_request` (the scope, a version the service's scheme does
    not read, or past `MAX_ENTRIES`), `unknown_host`, `unknown_role`, `below_min_version` (above the service's desired version),
    `store_failed`; in a coordinator that holds a host group, a role scope names a group (`unknown_host_group`,
    `not_in_host_group`)."""
    var by = operator_for(caller)
    var def_ = package_def(c, request.service)
    if not def_:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_SERVICE)
    if not request.min_version:
        raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
    var min = request.min_version.value().copy()
    var scope = min_scope_of(min)
    var version = Optional[Version]()
    if min.version != "":
        var parsed = Optional[Version]()
        try:
            parsed = Optional[Version](Version.parse(min.version))
        except _:
            pass
        if not parsed or not def_.value().version_scheme.parses(parsed.value()):
            raise OperatorRefused(_S.SERVICES_REFUSAL_INVALID_REQUEST)
        version = parsed^
    if c.core.in_group_mode() and scope.kind == Scope.ROLE:
        return set_group_min_version(c, seams, by, def_.value().name, scope.name, version)
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[SetMinVersionResponse]()
    try:
        answer = Optional[SetMinVersionResponse](_min_locked(c, by, def_.value(), scope, version))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def list_services[B: Backend, S: Seams](
    c: Coordinator[B], mut seams: S, caller: Caller, request: ListServicesRequest
) raises OperatorRefused -> ListServicesResponse:
    """`Services.List`: every service the coordinator manages, in name order, with its desired version, the roles it is assigned
    to, the operator's assignments and minimum versions, the hosts heard from that it is assigned to (each with the version it
    reports installed, the minimum version that applies to it and the holds that hold the pair), the hosts ordered to uninstall
    it and its holds; and every hold that stands. Changes nothing.

    Refusals: `unauthorized`, `forbidden`."""
    _ = operator_for(caller)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var ops = c.core.ops.state()
    var services = List[ServiceEntry]()
    if c.core.in_group_mode():
        services = entries_in_groups(c, state.fleet, ops)
    else:
        var defs = c.core.services.defs()
        for i in range(len(defs)):
            services.append(entry_of(c, state.fleet, ops, defs[i]))
    c.core.put_state(state^)
    c.core.unlock_fleet()
    var holds = List[ProtoHold]()
    for i in range(len(ops.holds)):
        holds.append(hold_proto(ops.holds[i]))
    return ListServicesResponse(services^, holds^)


def entry_of[B: Backend](c: Coordinator[B], fleet: Fleet, state: OpsState, def_: ServiceDef) -> ServiceEntry:
    """What `Services.List` says of `def_`."""
    var entries = state.assignments.get(def_.name)
    var assigned = assigned_hosts(fleet, state, def_)
    var assignments = List[ProtoAssignment]()
    var min_versions = List[ProtoMinVersion]()
    var uninstalling = List[String]()
    if entries:
        ref held = entries.value()
        for i in range(len(held.roles)):
            assignments.append(
                ProtoAssignment(
                    held.roles.value_at(i) == Entry.EXCLUDE, 1, Optional[String](held.roles.key_at(i)), Optional[String]()
                )
            )
        for i in range(len(held.hosts)):
            assignments.append(
                ProtoAssignment(
                    held.hosts.value_at(i) == Entry.EXCLUDE, 2, Optional[String](), Optional[String](held.hosts.key_at(i))
                )
            )
        for i in range(len(held.role_min_versions)):
            min_versions.append(
                ProtoMinVersion(
                    String(held.role_min_versions.value_at(i)), 1, Optional[String](held.role_min_versions.key_at(i)), Optional[String]()
                )
            )
        for i in range(len(held.host_min_versions)):
            min_versions.append(
                ProtoMinVersion(
                    String(held.host_min_versions.value_at(i)), 2, Optional[String](), Optional[String](held.host_min_versions.key_at(i))
                )
            )
        uninstalling = held.uninstall.keys()
    var hosts = List[String]()
    for i in range(len(assigned)):
        hosts.append(assigned[i].node_id.copy())
    var holds = List[ProtoHold]()
    for i in range(len(state.holds)):
        if state.holds[i].service == def_.name:
            holds.append(hold_proto(state.holds[i]))
    var desired = c.core.desired.get(def_.name)
    var desired_version = Optional[String]()
    if desired:
        desired_version = Optional[String](String(desired.value().version))
    return ServiceEntry(
        def_.name.copy(),
        hosts^,
        min_versions^,
        holds^,
        desired_version^,
        roles_of(def_, entries),
        assignments^,
        assigned^,
        uninstalling^,
        repository_of_state(c.core.services, state, def_.name),
        List[String](),
    )
