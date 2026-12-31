# =============================================================================
# host_group_put.mojo -- `HostGroups.Put`.
# =============================================================================
#
# The port of `host_groups_put`, `put_reason` and the helpers of crates/hostkeeper-coordinator/src/operator_host_groups.rs, and of
# `Policy::changed_keys` of host_groups.rs.
#
# `Put` creates a group or replaces one whole. A replacement keeps the group's desired version of each package it still lists and
# the marks of those packages; it drops both for a package it no longer lists, but the minimum version of that package, which only
# `Services.SetMinVersion` changes. The group's generation is raised by one (1 for a new group). A package taken out of the list is
# uninstalled from the group's hosts that listed it at their last heartbeat: one uninstall intent for each, in the reverse of the
# old list's order (group_uninstall.mojo). A package put back cancels the intents of the group's hosts for it.
#
# The audit entry of a `Put` is `host_group_put` about the group, and its reason names what changed, then the operator's reason:
# `new group` for a group that did not exist, `packages` followed by `+<package>` for each added and `-<package>` for each taken
# out, `reordered` when the packages that stayed changed their order, `policy` followed by the keys that changed, in the policy's
# order, or `no change`; the parts are joined by `; ` and followed by `: ` and the operator's reason. Each intent a `Put` cancels
# is an `uninstall_cancelled` entry after it.
# =============================================================================

from log import ArgStr, Field, warn

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.hostgroups import HostGroupsRefusal, PutHostGroupRequest, PutHostGroupResponse

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupDesired, GroupName, HostGroup, check_packages
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.policy import Policy, PolicyError

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.group_uninstall import Wanted, cancel_uninstalls, listed_by, order_uninstalls
from hostkeeper_coordinator_fleet.seams import Seams

from hostkeeper_coordinator_groups.coordinator import Coordinator
from hostkeeper_coordinator_groups.host_group_proto import policy_of
from hostkeeper_coordinator_groups.operator_host_groups import (
    HostGroupsRefused,
    entry_about,
    hosts_in,
    list_refusal,
    operator_of,
    ops_failure,
)
from hostkeeper_coordinator_groups.seams import EnrolledHosts


def _same_canary(a: Policy, b: Policy) -> Bool:
    if Bool(a.canary) != Bool(b.canary):
        return False
    return not a.canary or a.canary.value() == b.canary.value()


def _same_live(a: Optional[UInt32], b: Optional[UInt32]) -> Bool:
    if Bool(a) != Bool(b):
        return False
    return not a or a.value() == b.value()


def changed_keys(policy: Policy, other: Policy) -> List[String]:
    """The keys whose value differs between `policy` and `other`, in the order of the policy."""
    var out = List[String]()
    if policy.stages != other.stages:
        out.append("stages")
    if not _same_canary(policy, other):
        out.append("canary")
    if policy.bake_beats != other.bake_beats:
        out.append("bake_beats")
    if policy.rollback != other.rollback:
        out.append("rollback")
    if policy.rollback_after_failed != other.rollback_after_failed:
        out.append("rollback_after_failed")
    if policy.failed_hosts != other.failed_hosts:
        out.append("failed_hosts")
    if policy.defer_backoff != other.defer_backoff:
        out.append("defer_backoff")
    if policy.max_updating != other.max_updating:
        out.append("max_updating")
    if policy.min_up != other.min_up:
        out.append("min_up")
    if not _same_live(policy.live_rollouts, other.live_rollouts):
        out.append("live_rollouts")
    if policy.maintenance != other.maintenance:
        out.append("maintenance")
    if policy.self_heal_paused != other.self_heal_paused:
        out.append("self_heal_paused")
    return out^


def _has(packages: List[String], package: String) -> Bool:
    for i in range(len(packages)):
        if packages[i] == package:
            return True
    return False


def put_reason(old: Optional[HostGroup], new: HostGroup, why: String) -> String:
    """What a `Put` changed, as its audit entry says it, then `why`."""
    var before = List[String]()
    if old:
        before = old.value().packages.copy()
    var parts = List[String]()
    if not old:
        parts.append("new group")
    var moved = List[String]()
    for i in range(len(new.packages)):
        if not _has(before, new.packages[i]):
            moved.append("+" + new.packages[i])
    for i in range(len(before)):
        if not _has(new.packages, before[i]):
            moved.append("-" + before[i])
    if len(moved) > 0:
        parts.append("packages " + String(" ").join(moved))
    var stayed_before = List[String]()
    for i in range(len(before)):
        if _has(new.packages, before[i]):
            stayed_before.append(before[i])
    var stayed_after = List[String]()
    for i in range(len(new.packages)):
        if _has(before, new.packages[i]):
            stayed_after.append(new.packages[i])
    if stayed_before != stayed_after:
        parts.append("reordered")
    var base = Policy()
    if old:
        base = old.value().policy.copy()
    var keys = changed_keys(new.policy, base)
    if len(keys) > 0:
        parts.append("policy " + String(" ").join(keys))
    if len(parts) == 0:
        parts.append("no change")
    return String("; ").join(parts) + ": " + why


def host_groups_put[
    B: Backend, S: Seams, E: EnrolledHosts
](
    c: Coordinator[B], mut seams: S, enrolled: E, caller: Caller, request: PutHostGroupRequest
) raises HostGroupsRefused -> PutHostGroupResponse:
    """`HostGroups.Put`: creates the group, or replaces the one of its name whole, as the module header says. A replacement names
    the generation of the group it replaces (`if_generation`), and a new group names none. Audited as `host_group_put`. Raises
    `unauthorized`, `forbidden`, `invalid_request` (the reason, or a body that is absent), `invalid_host_group`,
    `hostkeeper_not_listed` (an empty list included), `too_many_packages`, `invalid_package` (a name that breaks its rule, or one
    listed twice), `invalid_policy` (a key out of its range; the log names the key), `generation_mismatch`, `store_failed` and
    `audit_unavailable`."""
    var by = operator_of(caller)
    var why = valid_reason(request.reason)
    if not why:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    if not request.host_group:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_REQUEST)
    ref body = request.host_group.value()
    var name: GroupName
    try:
        name = GroupName.parse(body.name)
    except _:
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_HOST_GROUP)
    try:
        check_packages(body.packages)
    except listed:
        raise HostGroupsRefused(list_refusal(listed))
    var policy: Policy
    try:
        policy = policy_of(body.policy)
        policy.check()
    except refused:
        warn["a host group's policy is refused", "hostkeeper_coordinator_groups.host_group_put"](
            Field("key", ArgStr(refused.key.copy())), Field("why", ArgStr(refused.why.copy()))
        )
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_INVALID_POLICY)
    c.core.lock_fleet(seams)
    var state = c.core.take_state()
    var made = Optional[PutHostGroupResponse]()
    var failure = Optional[HostGroupsRefused]()
    try:
        made = Optional[PutHostGroupResponse](
            _put_locked(c, enrolled, by, why.take(), name, body.packages, policy^, request.if_generation, state)
        )
    except e:
        failure = Optional[HostGroupsRefused](e^)
    c.core.put_state(state^)
    c.core.unlock_fleet()
    if failure:
        raise failure.take()
    return made.take()


def _put_locked[
    B: Backend, E: EnrolledHosts
](
    c: Coordinator[B],
    enrolled: E,
    by: Operator,
    why: String,
    name: GroupName,
    packages: List[String],
    var policy: Policy,
    if_generation: Optional[UInt64],
    mut state: FleetState,
) raises HostGroupsRefused -> PutHostGroupResponse:
    var members = hosts_in(enrolled, name)
    var now = c.core.ops.unix_now()
    var staged = c.core.desired.stage_open()
    var old = staged.after.host_groups.groups.get(name.as_str())
    var held = Optional[UInt64]()
    if old:
        held = Optional[UInt64](old.value().generation)
    if Bool(held) != Bool(if_generation) or (held and held.value() != if_generation.value()):
        raise HostGroupsRefused(HostGroupsRefusal.HOST_GROUPS_REFUSAL_GENERATION_MISMATCH)
    var generation = UInt64(1)
    if old:
        generation = old.value().generation
        if generation < UInt64.max:
            generation += 1
    var kept = OrderedMap[GroupDesired]()
    if old:
        ref was = old.value().desired
        for i in range(len(was)):
            if _has(packages, was.key_at(i)):
                _ = kept.insert(was.key_at(i), was.value_at(i))
    var next = HostGroup(packages.copy(), policy^, generation, by.by_name(), now, kept^)
    _ = staged.after.host_groups.groups.insert(name.as_str(), next.copy())
    var taken = List[String]()
    if old:
        var listed = old.value().packages.copy()
        for i in range(len(listed) - 1, -1, -1):
            if not _has(next.packages, listed[i]):
                taken.append(listed[i])
    var wanted = listed_by(state.fleet, taken, members)
    var nodes = List[String]()
    for i in range(len(members)):
        nodes.append(members[i].as_str())
    var audit = entry_about(by, String("host_group_put"), name, put_reason(old, next, why))
    var done: List[AuditEntry]
    try:
        var open = c.core.ops.open_change_staged(staged^)
        open.state.drop_group_packages(name, next.packages)
        var entries = List[AuditEntry]()
        entries.append(audit^)
        entries.extend(cancel_uninstalls(open.state, name.as_str(), next.packages, nodes))
        order_uninstalls(open.state, wanted)
        done = c.core.ops.land_staged(open^, entries^)
    except failed:
        raise ops_failure(failed)
    state.fleet.set_marks(marks_of(c.core.ops.state()))
    return PutHostGroupResponse(Optional[ProtoEntry](entry_proto(done[0])), next.generation)
