# =============================================================================
# group_assign.mojo -- the calls of `Services` that read or write by host group once the coordinator holds one.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_assign.rs (docs/design/hostgroups.md, sections 4 and 7.2):
#
# - `SetMinVersion` of a role scope sets the minimum version of the package in the group of that name: `unknown_host_group` when no
#   group has the name, `not_in_host_group` when the group does not list the package, `below_min_version` when it is above the
#   group's desired version. It writes the group's minimum (`GroupMarks.min_version`), audits `set_min_version` naming the group
#   and does not raise the group's generation. A host scope is as it was, except that its ceiling is the desired version of the
#   host's group.
# - `List` answers each package the rollout file defines, a group lists or an operator registered (`Services.Put`), with the
#   groups that list it (`host_groups`), the hosts of those groups, the minimum version of each group as a role scope named by
#   the group, and its desired version when every group that has one agrees. The roles and assignments, which place nothing, are
#   empty.
#
# `Assign` and `Unassign` are refused `placed_by_host_group` in assign.mojo, before anything is read.
#
# Also here, `packages_with_repositories` of service_repository.rs, which the list reads (the rest of that file is service_repository.mojo's) and `repository_of_state`, `OpsState.repository_of` of ops_marks.
# =============================================================================

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.groups_marks import GroupMarks
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.ordered import OrderedMap

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.group_scope import GroupState, package_def as scoped_def, repository_of
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import (
    AssignedHost,
    Assignment as ProtoAssignment,
    HoldMark as ProtoHold,
    MinVersion as ProtoMinVersion,
    ServiceEntry,
    ServicesRefusal,
    SetMinVersionResponse,
)
from hostkeeper_wire import HostId, Version
from hostkeeper_wire.wire import Health

from hostkeeper_coordinator_fleet.assignment import Scope
from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import entry_proto
from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import decide_group, decide_name, state_of
from hostkeeper_coordinator_groups.group_reach import lists
from hostkeeper_coordinator_groups.operator_holds import OperatorRefused, hold_proto, ops_refusal

comptime _S = ServicesRefusal


def repository_of_state(file: Services, state: OpsState, package: String) -> String:
    """The repository `package` comes from: the one set for it in the ops state, else the one the rollout file defines it with,
    else the default (`OpsState::repository_of`)."""
    var held = GroupState()
    for i in range(len(state.services)):
        var repository = state.services.value_at(i).repository
        if repository:
            held.repositories.put(state.services.key_at(i), repository.value())
    return repository_of(held, file, package)


def packages_with_repositories[B: Backend](c: Coordinator[B], state: OpsState) -> List[String]:
    """Every package whose repository can be other than the default: those the rollout file defines, those a host group lists and
    those with a repository set, in name order."""
    var found = List[String]()
    var names = c.core.services.names()
    for i in range(len(names)):
        found.append(names[i].copy())
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    for i in range(len(groups)):
        var listed = groups.value_at(i).packages.copy()
        for j in range(len(listed)):
            found.append(listed[j].copy())
    for i in range(len(state.services)):
        if state.services.value_at(i).repository:
            found.append(state.services.key_at(i))
    # In name order, each once.
    for i in range(1, len(found)):
        var held = found[i].copy()
        var j = i
        while j > 0 and found[j - 1] > held:
            found[j] = found[j - 1].copy()
            j -= 1
        found[j] = held^
    var out = List[String]()
    for i in range(len(found)):
        if i == 0 or found[i] != found[i - 1]:
            out.append(found[i].copy())
    return out^


def desired_for_scope[B: Backend](c: Coordinator[B], scope: Scope, package: String) -> Optional[Desired]:
    """The desired state that bounds a minimum version set for `scope`: the package's, or, for a host of a coordinator that holds
    a group, the host's group's. The fleet's lock is held by the caller."""
    if scope.kind == Scope.HOST and c.core.in_group_mode():
        var id: HostId
        try:
            id = HostId.parse(scope.name)
        except _:
            return Optional[Desired]()
        var state = c.core.take_state()
        var node = state.fleet.node(id)
        c.core.put_state(state^)
        if not node:
            return Optional[Desired]()
        try:
            return group_desired(c.core.desired, GroupName.parse(node.value().role), package)
        except _:
            return Optional[Desired]()
    return c.core.desired.get(package)


def _group_locked[B: Backend, A: AuditBy](
    c: Coordinator[B], by: A, package: String, role: String, version: Optional[Version]
) raises OperatorRefused -> SetMinVersionResponse:
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var group: GroupName
    try:
        group = GroupName.parse(role)
    except _:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    var listed = groups.get(group.as_str())
    if not listed:
        raise OperatorRefused(_S.SERVICES_REFUSAL_UNKNOWN_HOST_GROUP)
    if not lists(listed.value(), package):
        raise OperatorRefused(_S.SERVICES_REFUSAL_NOT_IN_HOST_GROUP)
    if version:
        var desired = group_desired(c.core.desired, group, package)
        if desired and not desired.value().version.at_least(version.value()):
            raise OperatorRefused(_S.SERVICES_REFUSAL_BELOW_MIN_VERSION)
    var said = String("none")
    if version:
        said = String(version.value())
    var audit = AuditEntry.of(by, String("set_min_version"))
    audit.service = Optional[String](package.copy())
    audit.host_group = Optional[String](group.as_str())
    audit.reason = Optional[String]("host group " + group.as_str() + ": " + said)
    var done = Optional[AuditEntry]()
    var failure = Optional[OpsError]()
    try:
        var open = c.core.ops.open_change(Write.BEFORE_MEMORY)
        var packages = open.state.host_groups.groups.get(group.as_str()).or_else(OrderedMap[GroupMarks]())
        var marks = packages.get(package).or_else(GroupMarks())
        marks.min_version = version.copy()
        _ = packages.insert(package, marks^)
        _ = open.state.host_groups.groups.insert(group.as_str(), packages^)
        done = Optional[AuditEntry](c.core.ops.land(open^, audit^))
    except e:
        failure = Optional[OpsError](e^)
    if failure:
        raise ops_refusal(failure.take(), _S.SERVICES_REFUSAL_STORE_FAILED, _S.SERVICES_REFUSAL_AUDIT_UNAVAILABLE)
    var state = c.core.take_state()
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    c.core.put_state(state^)
    return SetMinVersionResponse(Optional[ProtoEntry](entry_proto(done.take())))


def set_group_min_version[B: Backend, S: Seams, A: AuditBy](
    c: Coordinator[B], mut seams: S, by: A, package: String, role: String, version: Optional[Version]
) raises OperatorRefused -> SetMinVersionResponse:
    """`Services.SetMinVersion` of the role scope `role`, a group's name, for a coordinator that holds a host group.

    Refusals: `unknown_host_group`, `not_in_host_group`, `below_min_version`, `store_failed`, `audit_unavailable`."""
    c.core.lock_fleet(seams)
    var failure = Optional[OperatorRefused]()
    var answer = Optional[SetMinVersionResponse]()
    try:
        answer = Optional[SetMinVersionResponse](_group_locked(c, by, package, role, version))
    except e:
        failure = Optional[OperatorRefused](e^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return answer.take()


def assigned_hosts(fleet: Fleet, state: OpsState, def_: ServiceDef) -> List[AssignedHost]:
    """The hosts `def_` is assigned to and counts, each with what it last reported, the minimum version that applies to it and the
    holds that hold the pair."""
    var out = List[AssignedHost]()
    var nodes = fleet.nodes()
    for i in range(len(nodes)):
        var id = nodes[i].id.copy()
        if not fleet.is_assigned(def_, id) or fleet.is_excluded(def_.name, id):
            continue
        var installed = Optional[String]()
        var reported = fleet.get_in(def_.name, id)
        if reported and reported.value().beat.health != Health.ABSENT:
            installed = Optional[String](String(reported.value().beat.version))
        var floor = Optional[String]()
        var effective = fleet.min_version(def_, id)
        if effective:
            floor = Optional[String](String(effective.value()))
        var holds = List[ProtoHold]()
        for j in range(len(state.holds)):
            if state.holds[j].service == def_.name and state.holds[j].scope.covers(id.as_str(), nodes[i].node.role):
                holds.append(hold_proto(state.holds[j]))
        out.append(AssignedHost(id.as_str(), nodes[i].node.role.copy(), installed^, floor^, holds^))
    return out^


struct _Reached(Copyable, Movable):
    """A group and the package's definition in it."""

    var name: GroupName
    var def_: ServiceDef

    def __init__(out self, var name: GroupName, var def_: ServiceDef):
        self.name = name^
        self.def_ = def_^


def entries_in_groups[B: Backend](c: Coordinator[B], fleet: Fleet, state: OpsState) -> List[ServiceEntry]:
    """Every package the rollout file defines, a group lists or has a repository set (what `Services.Put` registers), in name
    order, as `Services.List` answers them in group mode (the module says how)."""
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var packages = packages_with_repositories(c, state)
    var out = List[ServiceEntry]()
    for p in range(len(packages)):
        var package = packages[p].copy()
        var reached = List[_Reached]()
        for g in range(len(groups)):
            var name = GroupName(_checked=groups.key_at(g))
            var listed = groups.value_at(g)
            var def_ = scoped_def(
                decide_name(name), decide_group(listed), c.core.services, state_of(state, name, listed), package
            )
            if def_:
                reached.append(_Reached(name^, def_.take()))
        var assigned = List[AssignedHost]()
        for r in range(len(reached)):
            var hosts = assigned_hosts(fleet, state, reached[r].def_)
            for h in range(len(hosts)):
                assigned.append(hosts[h].copy())
        var own = state.assignments.get(package)
        var min_versions = List[ProtoMinVersion]()
        for r in range(len(reached)):
            var floor = state.group_marks(reached[r].name, package).min_version.copy()
            if floor:
                min_versions.append(
                    ProtoMinVersion(String(floor.value()), 1, Optional[String](reached[r].name.as_str()), Optional[String]())
                )
        var uninstalling = List[String]()
        if own:
            ref held = own.value()
            for i in range(len(held.host_min_versions)):
                min_versions.append(
                    ProtoMinVersion(
                        String(held.host_min_versions.value_at(i)),
                        2,
                        Optional[String](),
                        Optional[String](held.host_min_versions.key_at(i)),
                    )
                )
            uninstalling = held.uninstall.keys()
        var versions = List[String]()
        for r in range(len(reached)):
            var desired = group_desired(c.core.desired, reached[r].name, package)
            if desired:
                var text = String(desired.value().version)
                var seen = False
                for k in range(len(versions)):
                    if versions[k] == text:
                        seen = True
                if not seen:
                    versions.append(text^)
        var agreed = Optional[String]()
        if len(versions) == 1:
            agreed = Optional[String](versions[0].copy())
        var hosts = List[String]()
        for i in range(len(assigned)):
            hosts.append(assigned[i].node_id.copy())
        var holds = List[ProtoHold]()
        for i in range(len(state.holds)):
            if state.holds[i].service == package:
                holds.append(hold_proto(state.holds[i]))
        var group_names = List[String]()
        for r in range(len(reached)):
            group_names.append(reached[r].name.as_str())
        out.append(
            ServiceEntry(
                package.copy(),
                hosts^,
                min_versions^,
                holds^,
                agreed^,
                List[String](),
                List[ProtoAssignment](),
                assigned^,
                uninstalling^,
                repository_of_state(c.core.services, state, package),
                group_names^,
            )
        )
    return out^
