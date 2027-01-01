# =============================================================================
# force_call.mojo -- `Releases.Force`: the fleet-wide fix, the coordinator's half (docs/design/hostkeeper-design.md, 5.6).
# =============================================================================
#
# The port of `Coordinator::force` of crates/hostkeeper-coordinator/src/force.rs. `Releases.Force` names a service, a
# version, a reason and the targets (the whole fleet, a role, or a list of hosts), and orders a hookless `force` at each
# targeted host's next heartbeat, past the update plan (its stages, its `max_updating` and `min_up`, a pause and the other
# services' live rollouts), the canary, the bake, a deferral, a bad mark, a halt and a host's failure of the version, so one
# call may reach every target in the same heartbeat round.
#
# It refuses, before anything changes: a caller that is no operator (`unauthorized`, `forbidden`); a request that names a host
# group (`not_in_host_group`; a coordinator that holds one forces by group, group_force.mojo); the service `hostkeeper`, which
# updates itself by its own path (`self_service`); an unknown service; a version or reason that is none or targets that are
# none (`invalid_request`); a fleet-wide force whose `confirm_service` is not the service (`confirm_mismatch`); a version
# below the service's `min_version` (`below_min_version`; the floor itself is accepted); a version CI registered no release
# for (a set with targets, a package digest or a release index: `no_digest`); a role the service does not run on, or a host
# the coordinator has not heard from since it started (`unknown_target`).
#
# Otherwise, in one commit, it sets the desired version to the target (the registry keeps the digest, and the floor was
# checked above), and, with its audit entries in this order: records the force (`force`, by the operator's token, naming the
# targets and the hosts holding a slot it passed), lifts the bad mark of the target (`unmark_bad`), marks bad each version a
# targeted host leaves on a downgrade (`mark_bad`), and clears a standing halt (`clear_halt`); and it always raises the
# service's halt generation by one (force_apply.mojo). A refused force changes nothing; one whose commit failed changes
# nothing, in storage or in memory (`store_failed`, `audit_unavailable`).
#
# Differences from the Rust: a free function over the fleet state, the two stores and the services (the caller holds the
# fleet's lock for the call and says whether the coordinator holds a host group, which sends the call to group_force.mojo
# before this one), taking the time as seconds; the plan is made over the fleet of `state`, whose picks keep the release a
# version was set with before the plan reads them.
# =============================================================================

from log import ArgStr, ArgU64, Field, warn

from hostkeeper_proto.entry import AuditEntry as ProtoEntry
from hostkeeper_proto.operator import ForceRequest, ForceResponse, ReleasesRefusal, SkippedHost
from hostkeeper_wire import Version

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired_store import DesiredStore
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_store import OpsStore

from hostkeeper_decide.services import Services

from hostkeeper_coordinator_fleet.bridge import marks_of
from hostkeeper_coordinator_fleet.caller import Caller, Operator, entry_proto, refusal_of, valid_reason
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.force_apply import Forcing
from hostkeeper_coordinator_fleet.force_plan import ForcePlan, UnknownTarget, plan
from hostkeeper_coordinator_fleet.force_release import KeptMarks, recorded
from hostkeeper_coordinator_fleet.force_targets import ForceRefused, refusal_of_ops, refused, targets_of
from hostkeeper_coordinator_fleet.picks_release import pick_release_of

comptime SELF_SERVICE: StaticString = "hostkeeper"
"""The service no force may name: hostkeeper updates itself by its own path (design 6.6)."""


def response_of(entries: List[AuditEntry], planned: ForcePlan) -> ForceResponse:
    """The answer of a force that was made: its entries, the held hosts, how many hosts it orders and the skipped ones."""
    var out = ForceResponse(
        List[ProtoEntry](), planned.held.copy(), UInt32(len(planned.ordered)), List[SkippedHost]()
    )
    for i in range(len(entries)):
        out.entries.append(entry_proto(entries[i]))
    for i in range(len(planned.skipped)):
        out.skipped.append(SkippedHost(planned.skipped[i].node_id.copy(), planned.skipped[i].reason.copy()))
    return out^


def operator_of(caller: Caller) raises ForceRefused -> Operator:
    """The operator `caller` is, or the refusal of a caller that is none."""
    try:
        return caller.operator()
    except denied:
        raise ForceRefused(refusal_of[ReleasesRefusal](denied).value)


def force[
    B: Backend
](
    caller: Caller,
    ops: OpsStore[B],
    desired: DesiredStore[B],
    services: Services,
    mut state: FleetState,
    request: ForceRequest,
    now: Int,
) raises ForceRefused -> ForceResponse:
    """`Releases.Force`: forces `request.service` to `request.version` on the targeted hosts, for the operator `caller` (the
    module header says what it refuses and what it changes). Raises the refusal as `ForceRefused`: a refused force changes
    nothing."""
    var by = operator_of(caller)
    if len(request.host_group.as_bytes()) > 0:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_NOT_IN_HOST_GROUP)
    if request.service == String(SELF_SERVICE):
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_SELF_SERVICE)
    var found = services.get(request.service)
    if not found:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_SERVICE)
    var def_ = found.take()
    var version: Version
    try:
        version = Version.parse(request.version)
    except _:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    if not def_.version_scheme.parses(version):
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    var reason = valid_reason(request.reason)
    if not reason:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_INVALID_REQUEST)
    var targets = targets_of(def_.name, request)
    if def_.min_version and not version.at_least(def_.min_version.value()):
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_BELOW_MIN_VERSION)
    # A version set with targets is forced as its release: each host is ordered the entry picked for it, and the ops file
    # records the release as one digest; the desired state names neither, as CI's set left it. A version registered by a
    # digest or an index alone is forced too, and picks every host nothing.
    var set_with = desired.release(def_.name, version.as_str())
    var registered = desired.digests(def_.name).get(version)
    var release = registered.copy()
    if not release and set_with:
        release = recorded(set_with.value())
    if not release:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_NO_DIGEST)
    if set_with:
        state.fleet.picks.keep_one(def_.name, version, pick_release_of(set_with.value()))
    var planned: ForcePlan
    try:
        planned = plan(def_, services, version, targets, request.include_held, state.fleet, now)
    except UnknownTarget:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_UNKNOWN_TARGET)
    # The desired state and the force's entries are one commit: a force whose commit fails changes nothing, in storage or in
    # memory. A registered digest comes only with a desired state CI set, so there is one; its limits are kept.
    var before = desired.get(def_.name)
    if not before:
        raise refused(ReleasesRefusal.RELEASES_REFUSAL_NO_DIGEST)
    var wanted = before.take()
    wanted.version = version.copy()
    wanted.set_release(registered^)
    var staged = desired.stage(def_.name, wanted^, KeptMarks(ops.marks(def_.name)))
    var forcing = Forcing(
        Optional[GroupName](),
        def_.name.copy(),
        version.copy(),
        release.take(),
        by.copy(),
        reason.take(),
        targets^,
        request.include_held,
        planned.copy(),
    )
    var entries: List[AuditEntry]
    try:
        var open = ops.open_change_staged(staged^)
        var made = forcing.apply(open.state)
        entries = ops.land_staged(open^, made^)
    except why:
        raise refusal_of_ops(why)
    state.fleet.set_marks(marks_of(ops.state()))
    warn["a force was ordered: it passes the update plan and the bake", "hostkeeper_coordinator_fleet.force_call"](
        Field("service", ArgStr(def_.name.copy())),
        Field("version", ArgStr(version.as_str())),
        Field("by", ArgStr(by.name())),
        Field("ordered", ArgU64(UInt64(len(planned.ordered)))),
    )
    return response_of(entries, planned)
