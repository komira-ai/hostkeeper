# =============================================================================
# group_force.mojo -- `Releases.Force` once the coordinator holds a host group.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_force.rs (docs/design/hostgroups.md, section 4): a force sets a group's
# desired version of a package, so it is a deployment to that group, with the force, its halt generation and its marks kept
# for the group. The request names a group in `host_group`, which must list the package (`not_in_host_group`), or names none.
# Its targets then mean:
#
# - `fleet` is the whole group (still confirmed by naming the package twice); with no group named, each group that lists the
#   package;
# - `role` names a group, which must list the package, and must be the group named when one is (`unknown_target` otherwise);
#   with no group named it is the one force of that group;
# - `hosts` are each in a group the call reaches (`unknown_target` for a host the coordinator has not heard from, or one in
#   another group, or in none); with no group named, one force for each distinct group of the hosts.
#
# A force that reaches more than one group is one change: every group's desired version, the force's marks and one `force`
# audit entry for each group (naming it), with the entries `unmark_bad`, `mark_bad` and `clear_halt` that group's force makes
# after its own. A refusal for any group changes nothing for any: the minimum version of the group, and the hosts the force
# names, are decided for every group before the change is made. The answer holds the entries of every group, the held and
# skipped hosts of every group, and the sum of the hosts ordered. Forced past the plan of its group, the force stands in the
# group's marks until another version is set in the group (`end`) or another force replaces it.
#
# Differences from the Rust: the groups the call reaches, with the definition of the package in each and the services of the
# group (`reach`, `package_def` and `group_services`, which read the groups of the desired state), are the groups package's:
# `force_in_groups` asks them of a `GroupReach`, in the order the Rust asks them, so a refusal of the reach comes where it
# does in the Rust; the caller holds the fleet's lock for the call; times are seconds.
# =============================================================================

from log import ArgStr, ArgU64, Field, warn

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ForceRequest, ForceResponse, ReleasesRefusal, SkippedHost
from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Desired
from hostkeeper_coordinator_store.desired_edit import Staged
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.force import ForceTargets
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import OpsStore
from hostkeeper_coordinator_store.registry import Digest, IndexRecord
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteError

from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.services import ServiceDef, Services

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, entry_proto, valid_reason
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.force_apply import Forcing
from hostkeeper_coordinator_fleet.force_call import SELF_SERVICE, operator_of
from hostkeeper_coordinator_fleet.force_plan import ForcePlan, UnknownTarget, plan
from hostkeeper_coordinator_fleet.force_release import KeptVersions, recorded
from hostkeeper_coordinator_fleet.force_targets import (
    ForceRefused,
    refusal_of_ops,
    refusal_of_write,
    refused,
    targets_of,
)
from hostkeeper_coordinator_fleet.picks_release import pick_release_of


struct Reached(Copyable, Movable):
    """A group a call reaches: its name, the definition of the package in it, and the services of the group (its packages as
    the group runs them)."""

    var name: GroupName
    var def_: ServiceDef
    var services: Services

    def __init__(out self, var name: GroupName, var def_: ServiceDef, var services: Services):
        self.name = name^
        self.def_ = def_^
        self.services = services^


trait GroupReach:
    """What a call about a package reads of the host groups: the groups packages' half of a force."""

    def package_def(self, package: String) -> Optional[ServiceDef]:
        """The definition of `package` as the operator's calls read it: the rollout file's, or one with every setting at its
        default for a package a host group lists that the file does not define; none for a package neither names."""
        ...

    def reach(self, package: String, host_group: String) raises ForceRefused -> List[Reached]:
        """The groups the call about `package` that names `host_group` (empty: none) reaches, in name order, each with the
        package's definition in it. Raises the refusal for a name that is no group or a group that does not list the
        package (`not_in_host_group`, `invalid_request`)."""
        ...


struct Split(Copyable, Movable):
    """A group of those reached and the targets a force makes there."""

    var at: Int
    """Its place in the groups reached."""
    var targets: ForceTargets

    def __init__(out self, at: Int, var targets: ForceTargets):
        self.at = at
        self.targets = targets^


def _group(reached: List[Reached], name: String) -> Optional[Int]:
    for i in range(len(reached)):
        if reached[i].name.as_str() == name:
            return Optional[Int](i)
    return Optional[Int]()


def split(reached: List[Reached], fleet: Fleet, targets: ForceTargets) raises ForceRefused -> List[Split]:
    """The groups of `reached` that the force `targets` reaches, each with the targets it makes there, in name order. Raises
    `unknown_target`: a `role` that is no group of `reached`, or a host the fleet has not heard from that is in none of
    them."""
    var out = List[Split]()
    if targets.kind == ForceTargets.FLEET:
        for i in range(len(reached)):
            out.append(Split(i, ForceTargets.fleet()))
        return out^
    if targets.kind == ForceTargets.ROLE:
        var at = _group(reached, targets.role)
        if not at:
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET)
        out.append(Split(at.value(), targets.copy()))
        return out^
    var named = List[List[String]]()
    for _ in range(len(reached)):
        named.append(List[String]())
    for i in range(len(targets.hosts)):
        var at = Optional[Int]()
        try:
            var node = fleet.node(HostId.parse(targets.hosts[i]))
            if node:
                at = _group(reached, node.value().role)
        except _:
            pass
        if not at:
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET)
        named[at.value()].append(targets.hosts[i].copy())
    for i in range(len(reached)):
        if len(named[i]) > 0:
            out.append(Split(i, ForceTargets.of_hosts(named[i].copy())))
    return out^


struct _Made(Copyable, Movable):
    """What a force makes in one group: the group, the targets there and whom it orders."""

    var at: Int
    var targets: ForceTargets
    var planned: ForcePlan

    def __init__(out self, at: Int, var targets: ForceTargets, var planned: ForcePlan):
        self.at = at
        self.targets = targets^
        self.planned = planned^


def force_in_groups[
    B: Backend, G: GroupReach
](
    caller: Caller,
    ops: OpsStore[B],
    desired: DesiredStore[B],
    groups: G,
    mut state: FleetState,
    request: ForceRequest,
    now: Int,
) raises ForceRefused -> ForceResponse:
    """`Releases.Force` for a coordinator that holds a host group (the module header says how). Raises the refusals of
    `force`, and `not_in_host_group`, `invalid_request` for a `host_group` that is no group name and `unknown_target` as the
    header says; `generation_conflict` and `store_failed` for a write that was not made. A refused force changes nothing."""
    var by = operator_of(caller)
    if request.service == String(SELF_SERVICE):
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_SELF_SERVICE)
    var found = groups.package_def(request.service)
    if not found:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    var base = found.take()
    var version: Version
    try:
        version = Version.parse(request.version)
    except _:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    if not base.version_scheme.parses(version):
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    var reason = valid_reason(request.reason)
    if not reason:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    var targets = targets_of(base.name, request)
    # A version set with targets is forced as its release, as for a service of the rollout file.
    var set_with = desired.release(base.name, version.as_str())
    var registered = desired.digests(base.name).get(version)
    var release = registered.copy()
    if not release and set_with:
        release = recorded(set_with.value())
    if not release:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_NO_DIGEST)
    if set_with:
        state.fleet.picks.keep_one(base.name, version, pick_release_of(set_with.value()))
    var reached = groups.reach(base.name, request.host_group)
    var made = List[_Made]()
    var split_up = split(reached, state.fleet, targets)
    for i in range(len(split_up)):
        ref one = reached[split_up[i].at]
        if one.def_.min_version and not version.at_least(one.def_.min_version.value()):
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_BELOW_MIN_VERSION)
        var planned: ForcePlan
        try:
            planned = plan(
                one.def_, one.services, version, split_up[i].targets, request.include_held, state.fleet, now
            )
        except UnknownTarget:
            raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET)
        made.append(_Made(split_up[i].at, split_up[i].targets.copy(), planned^))
    # The versions the registry keeps at its cap whatever their age: those a group recorded as good, and those marked bad.
    var kept = List[Version]()
    var current = ops.state()
    for g in range(len(current.host_groups.groups)):
        var packages = current.host_groups.groups.value_at(g)
        var marks = packages.get(base.name)
        if marks and marks.value().last_good:
            kept.append(marks.value().last_good.value().copy())
    var bad = current.marks_in(Optional[GroupName](), base.name).bad.copy()
    for i in range(len(bad)):
        kept.append(bad[i].copy())
    var wanted = Desired(version.copy(), RoleLimits(), RoleLimits(), Optional[Digest](), Optional[IndexRecord]())
    wanted.set_release(registered^)
    var names = List[GroupName]()
    for i in range(len(made)):
        names.append(reached[made[i].at].name.copy())
    var staged: Staged[B]
    try:
        staged = desired.stage_group_set(names, base.name, wanted, Optional[Kept](), KeptVersions(kept^), WriteAsk())
    except why:
        raise refusal_of_write(why)
    var entries: List[AuditEntry]
    try:
        var open = ops.open_change_staged(staged^)
        var landing = List[AuditEntry]()
        for i in range(len(made)):
            var forcing = Forcing(
                Optional[GroupName](reached[made[i].at].name.copy()),
                base.name.copy(),
                version.copy(),
                release.value().copy(),
                by.copy(),
                reason.value().copy(),
                made[i].targets.copy(),
                request.include_held,
                made[i].planned.copy(),
            )
            landing.extend(forcing.apply(open.state))
        entries = ops.land_staged(open^, landing^)
    except why:
        raise refusal_of_ops(why)
    state.fleet.set_marks(marks_of(ops.state()))
    var ordered = 0
    for i in range(len(made)):
        ordered += len(made[i].planned.ordered)
    warn["a force was ordered: it passes the update plan and the bake", "hostkeeper_coordinator_fleet.group_force"](
        Field("service", ArgStr(base.name.copy())),
        Field("version", ArgStr(version.as_str())),
        Field("by", ArgStr(by.name())),
        Field("groups", ArgU64(UInt64(len(made)))),
        Field("ordered", ArgU64(UInt64(ordered))),
    )
    var response = ForceResponse(List[ProtoEntry](), List[String](), UInt32(ordered), List[SkippedHost]())
    for i in range(len(entries)):
        response.entries.append(entry_proto(entries[i]))
    for i in range(len(made)):
        response.held.extend(made[i].planned.held.copy())
        for j in range(len(made[i].planned.skipped)):
            response.skipped.append(
                SkippedHost(made[i].planned.skipped[j].node_id.copy(), made[i].planned.skipped[j].reason.copy())
            )
    return response^
