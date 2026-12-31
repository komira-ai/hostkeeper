# =============================================================================
# operator_host_groups.mojo -- `HostGroups` of `hostkeeper.operator.v1`: List, Get and Remove.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/operator_host_groups.rs, as plain functions over the messages as the other
# operator calls are: `host_groups_list`, `host_groups_get` and `host_groups_remove` here, `host_groups_put` in
# host_group_put.mojo, `Move` in host_move.mojo. The groups themselves are the store's (`HostGroup` of host_groups.mojo).
#
# Every call takes the operator token only: a valid CI token is `forbidden`, and no token or any other `unauthorized`, before the
# request is looked at. `List` and `Get` change nothing. `Put`, `Remove` and `Move` take a reason and answer the audit entry they
# wrote; the change and its entry are one commit (`open_change_staged` and `land_staged` of the operations store), so a change whose
# audit line cannot be appended is refused `audit_unavailable` and not made, and one whose commit fails `store_failed`. They run
# under the fleet's lock, so no heartbeat is decided between a change and the marks it makes.
#
# A group is in a host's reach through the host's record in the enrollment store: a host is in the group its record names. A
# coordinator without enrollment holds no host, so every count is 0.
#
# Differences from the Rust:
# - a call is a free function over the `Coordinator`; the enrollment is a parameter (`EnrolledHosts`) and so is the fleet's
#   `Seams`, which the fleet's lock refreshes the decision's marks through;
# - a refusal is raised as a `HostGroupsRefused` holding the number of the `HostGroupsRefusal`;
# - the convergence of `Get` is the fleet's `pair_convergence` mapped by convergence_proto.mojo.
# =============================================================================

from log import ArgStr, Field, error

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.hostgroups import (
    GetHostGroupRequest,
    GetHostGroupResponse,
    GroupPackage,
    HostGroup as ProtoHostGroup,
    HostGroupState,
    HostGroupsRefusal,
    ListHostGroupsRequest,
    ListHostGroupsResponse,
    RemoveHostGroupRequest,
    RemoveHostGroupResponse,
)
from hostkeeper_proto.operator import Convergence as ProtoConvergence
from hostkeeper_wire import HostId

from hostkeeper_coordinator_store.audit import AuditBy, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup, ListError
from hostkeeper_coordinator_store.inventory import InventoryRecord
from hostkeeper_coordinator_store.ops_state import OpsState

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.group_scope import Leaving

from hostkeeper_coordinator_fleet.bridge import desired_of, marks_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason
from hostkeeper_coordinator_fleet.desired_groups import group_desired
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.group_converge import pair_convergence
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.convergence_proto import convergence_proto
from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.group_decide import services_of
from hostkeeper_coordinator_groups.host_group_proto import body_proto
from hostkeeper_coordinator_groups.seams import EnrolledHosts, EnrolledHost

comptime MAX_PAGE: Int = 256
"""The most groups or hosts one page of `List` or `Get` holds."""


struct HostGroupsRefused(Copyable, Movable, Writable):
    """Why a `HostGroups` call refused: the number of the `HostGroupsRefusal` it answers."""

    var number: Int

    def __init__(out self, number: Int):
        self.number = number

    def refusal(self) -> HostGroupsRefusal:
        return HostGroupsRefusal(self.number)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("host groups refusal ", self.number)


def refused(number: Int) -> HostGroupsRefused:
    """The refusal `number` of `HostGroupsRefusal`."""
    return HostGroupsRefused(number)


def page_size(limit: UInt32) -> Int:
    """How many items a request for `limit` gets: `limit`, at most `MAX_PAGE`; 0 is the most."""
    var n = Int(limit)
    if n > MAX_PAGE:
        n = MAX_PAGE
    if n == 0:
        return MAX_PAGE
    return n


def list_refusal(why: ListError) -> Int:
    """The refusal a list of packages makes: an empty list does not list `hostkeeper`."""
    if why.kind == ListError.COUNT:
        if why.count == 0:
            return HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED
        return HostGroupsRefusal.HOST_GROUPS_REFUSAL_TOO_MANY_PACKAGES
    if why.kind == ListError.HOSTKEEPER_NOT_LISTED:
        return HostGroupsRefusal.HOST_GROUPS_REFUSAL_HOSTKEEPER_NOT_LISTED
    return HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_PACKAGE


def ops_failure(why: OpsError) -> HostGroupsRefused:
    """The refusal for a change that was not written: `audit_unavailable` when its audit line could not be appended,
    `store_failed` for any other failure (`From<OpsError>`); logged."""
    error["an operator's change could not be written: nothing changed", "hostkeeper_coordinator_groups.operator_host_groups"](
        Field("why", ArgStr(String(why)))
    )
    if why.kind == OpsError.AUDIT_UNAVAILABLE:
        return HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_AUDIT_UNAVAILABLE)
    return HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)


def operator_of(caller: Caller) raises HostGroupsRefused -> Operator:
    """The operator `caller` is: `forbidden` for a CI token, `unauthorized` for none."""
    try:
        return caller.operator()
    except denied:
        raise HostGroupsRefused(refusal_of[HostGroupsRefusal](denied).value)


def entry_about[A: AuditBy](by: A, action: String, name: GroupName, var reason: String) -> AuditEntry:
    """An audit entry by `by` for `action` about the group `name`, with `reason`."""
    var entry = AuditEntry.of(by, action)
    entry.host_group = Optional[String](name.as_str())
    entry.reason = Optional[String](reason^)
    return entry^


def memberships[E: EnrolledHosts](enrolled: E) raises HostGroupsRefused -> List[EnrolledHost]:
    """Every enrolled host with the group its record names, by node id; none without enrollment."""
    var hosts: List[EnrolledHost]
    try:
        hosts = enrolled.enrolled_hosts()
    except why:
        error["cannot read the enrolled hosts", "hostkeeper_coordinator_groups.operator_host_groups"](
            Field("why", ArgStr(String(why)))
        )
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_STORE_FAILED)
    return _by_node_id(hosts^)


def _by_node_id(var hosts: List[EnrolledHost]) -> List[EnrolledHost]:
    """`hosts` in node id order (insertion sort: a fleet's groups are small)."""
    var out = List[EnrolledHost]()
    for i in range(len(hosts)):
        var at = len(out)
        while at > 0 and out[at - 1].node_id > hosts[i].node_id:
            at -= 1
        out.insert(at, hosts[i].copy())
    return out^


def hosts_in[E: EnrolledHosts](enrolled: E, name: GroupName) raises HostGroupsRefused -> List[HostId]:
    """The enrolled hosts in the group `name` (those moving into it among them), by node id."""
    var out = List[HostId]()
    var all = memberships(enrolled)
    for i in range(len(all)):
        if all[i].host_group == name.as_str():
            try:
                out.append(HostId.parse(all[i].node_id))
            except _:
                pass
    return out^


def _state_of(
    name: GroupName,
    group: HostGroup,
    hosts: UInt32,
    detail: Optional[OpsState],
    converged_of: List[String],
    converged: List[ProtoConvergence],
) -> HostGroupState:
    """`group` as `List` and `Get` say it: `hosts` hosts, and, with `detail`, each package's minimum version, from the ops state,
    and convergence, by package (`converged_of` names the package of each of `converged`), which `Get` answers and `List` does
    not."""
    var packages = List[GroupPackage]()
    for i in range(len(group.packages)):
        var package = group.packages[i]
        var desired_version = Optional[String]()
        var wanted = group.desired.get(package)
        if wanted:
            desired_version = Optional[String](wanted.value().version.as_str())
        var min_version = Optional[String]()
        var convergence = Optional[ProtoConvergence]()
        if detail:
            var floor = detail.value().group_marks(name, package).min_version.copy()
            if floor:
                min_version = Optional[String](floor.value().as_str())
            for j in range(len(converged_of)):
                if converged_of[j] == package:
                    convergence = Optional[ProtoConvergence](converged[j].copy())
        packages.append(GroupPackage(package.copy(), desired_version^, min_version^, convergence^))
    return HostGroupState(Optional[ProtoHostGroup](body_proto(name, group)), group.generation, hosts, packages^)


def host_groups_list[
    B: Backend, E: EnrolledHosts
](c: Coordinator[B], enrolled: E, caller: Caller, request: ListHostGroupsRequest) raises HostGroupsRefused -> ListHostGroupsResponse:
    """`HostGroups.List`: the groups by name after the page token's, each with its packages, policy, generation, host count and
    each package's desired version. At most `limit` (capped at `MAX_PAGE`; 0 is the cap); the token of the next page is the last
    name of this one, and empty on the last page. Changes nothing. Raises `unauthorized`, `forbidden`, `invalid_request` (a page
    token that is no group name) and `store_failed` (the enrolled hosts cannot be read)."""
    _ = operator_of(caller)
    var after = Optional[String]()
    if len(request.page_token.as_bytes()) > 0:
        try:
            after = Optional[String](GroupName.parse(request.page_token).as_str())
        except _:
            raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var limit = page_size(request.limit)
    var counted = memberships(enrolled)
    var groups = c.core.desired.held_copy().host_groups.groups.copy()
    var states = List[HostGroupState]()
    var more = False
    var last = String()
    for i in range(len(groups)):
        var key = groups.key_at(i)
        if after and not (key > after.value()):
            continue
        if len(states) == limit:
            more = True
            break
        var hosts: UInt32 = 0
        for j in range(len(counted)):
            if counted[j].host_group == key:
                hosts += 1
        states.append(
            _state_of(GroupName(_checked=key), groups.value_at(i), hosts, Optional[OpsState](), List[String](), List[ProtoConvergence]())
        )
        last = key
    var next_page_token = String()
    if more:
        next_page_token = last
    return ListHostGroupsResponse(states^, next_page_token^)


def _desired[B: Backend](c: Coordinator[B], name: GroupName, package: String) -> Optional[Desired]:
    """The decision's desired state of `package` in the group `name`."""
    var held = group_desired(c.core.desired, name, package)
    if not held:
        return Optional[Desired]()
    return Optional[Desired](desired_of(held.value()))


def host_groups_get[
    B: Backend, S: Seams, E: EnrolledHosts
](
    c: Coordinator[B], mut seams: S, enrolled: E, caller: Caller, request: GetHostGroupRequest
) raises HostGroupsRefused -> GetHostGroupResponse:
    """`HostGroups.Get`: one group as `List` says it, with each package's minimum version and convergence, and a page of its hosts
    by node id, those moving into it among them: at most `limit` (capped at `MAX_PAGE`; 0 is the cap) after the page token's,
    which is the last node id of the page before. The convergence of a package is that of the package in the group, as
    `Releases.Converge` answers it for the group, without its write record. Changes nothing. Raises `unauthorized`, `forbidden`,
    `invalid_request` (the name, or a page token that is no node id), `unknown_host_group` and `store_failed`."""
    _ = operator_of(caller)
    var name: GroupName
    try:
        name = GroupName.parse(request.host_group)
    except _:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var after = Optional[HostId]()
    if len(request.page_token.as_bytes()) > 0:
        try:
            after = Optional[HostId](HostId.parse(request.page_token))
        except _:
            raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var limit = page_size(request.limit)
    var found = c.core.desired.held_copy().host_groups.groups.get(name.as_str())
    if not found:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    var group = found.take()
    var hosts = hosts_in(enrolled, name)
    var page = List[String]()
    var more = False
    for i in range(len(hosts)):
        if after and not (hosts[i].as_str() > after.value().as_str()):
            continue
        if len(page) == limit:
            more = True
            break
        page.append(hosts[i].as_str())
    var next_page_token = String()
    if more:
        next_page_token = page[len(page) - 1]
    var count = UInt32(len(hosts))
    var now = c.core.now()
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var ops = c.core.ops.state()
    var file = c.core.services.copy()
    var services = services_of(name, group, file, ops, List[Leaving]())
    var names = List[String]()
    var converged = List[ProtoConvergence]()
    var defs = services.defs()
    for i in range(len(defs)):
        var desired = _desired(c, name, defs[i].name)
        var found_hosts = pair_convergence(
            defs[i], desired, state.fleet, ops, now, c.core.commit, Optional[Bool](len(hosts) == 0)
        )
        names.append(defs[i].name.copy())
        converged.append(convergence_proto(found_hosts))
    c.core.put_state(state^)
    c.core.unlock_fleet()
    var shown = _state_of(name, group, count, Optional[OpsState](ops^), names, converged)
    return GetHostGroupResponse(Optional[HostGroupState](shown^), page^, next_page_token^)


def host_groups_remove[
    B: Backend, S: Seams, E: EnrolledHosts
](
    c: Coordinator[B], mut seams: S, enrolled: E, caller: Caller, request: RemoveHostGroupRequest
) raises HostGroupsRefused -> RemoveHostGroupResponse:
    """`HostGroups.Remove`: removes the group, its desired versions and its marks. No enrolled host may be in it or moving into
    it (an approval puts its host in its group as it is written, so an approved request whose host has not yet polled counts), no
    inventory record may name it, by its group or its role. Checked under the fleet's lock, which `Enrollment.Approve`,
    `Enrollment.AddRecord` and an approval by a record hold while they check and write the group they name, so none lands in a
    group being removed. Audited as `host_group_remove`. Raises `unauthorized`, `forbidden`, `invalid_request` (the name or the
    reason), `unknown_host_group`, `not_empty`, `store_failed` and `audit_unavailable`."""
    var by = operator_of(caller)
    var name: GroupName
    try:
        name = GroupName.parse(request.host_group)
    except _:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    var why = valid_reason(request.reason)
    if not why:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var done = List[AuditEntry]()
    var failure = Optional[HostGroupsRefused]()
    try:
        done = _remove_locked(c, enrolled, by, name, why.take(), state)
    except e:
        failure = Optional[HostGroupsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return RemoveHostGroupResponse(Optional[ProtoEntry](entry_proto(done[0])))


def _record_group(record: InventoryRecord) -> String:
    """The host group the record names: its `host_group`, or else its role, read as a group's name (a record added before groups
    names one only so); empty when it names neither."""
    if len(record.host_group.as_bytes()) == 0:
        return record.role.copy()
    return record.host_group.copy()


def _remove_locked[
    B: Backend, E: EnrolledHosts
](
    c: Coordinator[B], enrolled: E, by: Operator, name: GroupName, why: String, mut state: FleetState
) raises HostGroupsRefused -> List[AuditEntry]:
    var occupied = False
    var held = memberships(enrolled)
    for i in range(len(held)):
        if held[i].host_group == name.as_str():
            occupied = True
    var named = False
    var inventory = c.core.ops.state().inventory.copy()
    for i in range(len(inventory)):
        if _record_group(inventory[i]) == name.as_str():
            named = True
    var staged = c.core.desired.stage_open()
    if not staged.after.host_groups.groups.contains(name.as_str()):
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_UNKNOWN_HOST_GROUP)
    if occupied or named:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_NOT_EMPTY)
    _ = staged.after.host_groups.groups.remove(name.as_str())
    var audit = entry_about(by, String("host_group_remove"), name, why)
    var done: List[AuditEntry]
    try:
        var open = c.core.ops.open_change_staged(staged^)
        open.state.drop_group(name)
        var entries = List[AuditEntry]()
        entries.append(audit^)
        done = c.core.ops.land_staged(open^, entries^)
    except failed:
        raise ops_failure(failed)
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return done^
