# =============================================================================
# bridge.mojo -- the records of the store as the fleet's decision reads them.
# =============================================================================
#
# The port of `marks_of` and `bad_version` of crates/hostkeeper-coordinator/src/holds.rs, `HaltScope::of` and
# `HaltScope::of_marks` of halt.rs, and the two small functions of maintenance_runs.rs the marks need (`Step::in_turn`,
# `Run::cordons_for_repair`). In the Rust crate the operations state and the fleet's model are one set of types; here the
# decision (hostkeeper_decide) was ported before the store (hostkeeper_coordinator_store), so each has its own
# `ServiceAssignments`, `Rollout`, `HoldMark`, `Halt` and `Desired`, and this module converts: `marks_of` turns an `OpsState`
# into the `Marks` the fleet keeps, `halt_scope_of` a standing halt and the reports kept while it stood into the scope the
# decision reads, and `desired_of` the store's desired state of a service into the decision's.
#
# Differences from the Rust: the conversions (above), and `desired_of`, which the Rust has no use for. `desired_of`
# carries the version, the two limits, the package digest and the digest of the release index; the index's per-platform
# package digests are the store's alone, and no decision reads them. `group_of` and `group_of_services` name the host group
# of a definition and of services as the store's `GroupName` (the decision and the store each have one).
# =============================================================================

from hostkeeper_wire import HostId, Version

from hostkeeper_coordinator_store.assignment import Entry as StoreEntry
from hostkeeper_coordinator_store.assignment import ServiceAssignments as StoreAssignments
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.halts import Halt, HaltAck, HaltOrigin
from hostkeeper_coordinator_store.holds import HoldMark as StoreHoldMark
from hostkeeper_coordinator_store.holds import HoldScope as StoreHoldScope
from hostkeeper_coordinator_store.host_groups import GroupName as StoreGroupName
from hostkeeper_coordinator_store.maintenance_runs import Kind, Run, Step
from hostkeeper_coordinator_store.ops_state import OpsState, ServiceOps
from hostkeeper_coordinator_store.rollouts import Rollout as StoreRollout

from hostkeeper_decide.assignment import Entry, ServiceAssignments
from hostkeeper_decide.desired import Desired
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.marks import HaltReport, HaltScope, HoldMark, HoldScope, Marks, halt_key
from hostkeeper_decide.ordered import SMap, SSet, pair_key
from hostkeeper_decide.rollouts import Pause, Rollout
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.desired import RoleLimits
from hostkeeper_wire import PackageDigest


def step_in_turn(step: Step) -> Bool:
    """Whether a host at `step` is in its turn: started and not ended. Such a host finishes its turn whatever becomes of
    its run, and a halted or silent host stays so until an operator acts (`Step::in_turn`)."""
    return (
        step == Step.STAGING
        or step == Step.DRAINING
        or step == Step.APPLYING
        or step == Step.REBOOTING
        or step == Step.CHECKING
        or step == Step.PUTTING_BACK
        or step == Step.HALTED
        or step == Step.NOT_BACK
    )


def run_is_repair(run: Run) -> Bool:
    """Whether `run` is a repair run: the coordinator's cordon of one host for repair, of the one kind `repair`
    (`Run::is_repair`)."""
    return len(run.kinds) == 1 and run.kinds[0] == Kind.REPAIR


def run_cordons_for_repair(run: Run, host_id: String) -> Bool:
    """Whether `run` is a repair run that cordons `host_id` for repair, from the order of its turn on: the turn has started
    and not ended. A turn that still waits cordons nothing (`Run::cordons_for_repair`)."""
    if not run_is_repair(run) or Bool(run.cancelled_unix):
        return False
    for i in range(len(run.hosts)):
        if run.hosts[i].host_id == host_id and step_in_turn(run.hosts[i].step):
            return True
    return False


def halt_scope_of(halt: Optional[Halt], seen: List[HaltAck]) -> Optional[HaltScope]:
    """The scope of the standing halt `halt`, with the reports `seen` kept while it stood; none when no halt stands
    (`HaltScope::of`)."""
    if not halt:
        return Optional[HaltScope]()
    var reports = List[HaltReport]()
    reports.append(HaltReport(halt.value().node_id.copy(), halt.value().target.copy()))
    for i in range(len(seen)):
        reports.append(HaltReport(seen[i].node_id.copy(), seen[i].target.copy()))
    return Optional[HaltScope](HaltScope.of(halt.value().origin == HaltOrigin.OPERATOR, reports))


def halt_scope_of_marks(marks: ServiceOps) -> Optional[HaltScope]:
    """The scope of the standing halt in `marks` (`HaltScope::of_marks`)."""
    return halt_scope_of(marks.halt, marks.halt_seen)


def _host_set(ids: List[String]) -> SSet:
    """The ids of `ids` that are host ids, as a set."""
    var out = SSet()
    for i in range(len(ids)):
        try:
            _ = HostId.parse(ids[i])
            _ = out.add(ids[i])
        except:
            pass
    return out^


def _entry_of(entry: StoreEntry) -> Entry:
    if entry == StoreEntry.INCLUDE:
        return Entry.INCLUDE
    return Entry.EXCLUDE


def assignments_of(held: StoreAssignments) -> ServiceAssignments:
    """The operator's assignments of one service as the fleet reads them."""
    var out = ServiceAssignments()
    for i in range(len(held.roles)):
        out.roles.put(held.roles.key_at(i), _entry_of(held.roles.value_at(i)))
    for i in range(len(held.hosts)):
        out.hosts.put(held.hosts.key_at(i), _entry_of(held.hosts.value_at(i)))
    for i in range(len(held.role_min_versions)):
        out.role_min_versions.put(held.role_min_versions.key_at(i), held.role_min_versions.value_at(i))
    for i in range(len(held.host_min_versions)):
        out.host_min_versions.put(held.host_min_versions.key_at(i), held.host_min_versions.value_at(i))
    for i in range(len(held.uninstall)):
        out.uninstall.put(held.uninstall.key_at(i), held.uninstall.value_at(i))
    out.uninstall_generation = held.uninstall_generation
    return out^


def rollout_of(held: StoreRollout) -> Rollout:
    """Where an update plan stands, as the fleet reads it."""
    var out = Rollout()
    out.version = held.version.copy()
    out.entered = Int(held.entered)
    for i in range(len(held.done)):
        _ = out.done.add(held.done.key_at(i))
    if held.paused:
        out.paused = Optional[Pause](Pause(held.paused.value().by.copy(), held.paused.value().reason.copy()))
    return out^


def _hold_of(held: StoreHoldMark) -> HoldMark:
    var scope = HoldScope.fleet()
    if held.scope.kind == StoreHoldScope.HOST:
        scope = HoldScope.host(held.scope.target)
    elif held.scope.kind == StoreHoldScope.ROLE:
        scope = HoldScope.role(held.scope.target)
    var out = HoldMark(held.service, scope^)
    out.reason = held.reason.copy()
    out.by = held.by.copy()
    out.at_unix = held.at_unix
    return out^


def marks_of(state: OpsState) -> Marks:
    """What the fleet keeps of the ops state for its decisions: the holds, the hosts each standing force orders, the
    assignments, the labels, the exclusions, where each update plan stands, the services halted (and whom each halt holds)
    or with versions marked bad, which a plan reads of the other services, the hosts in their turn of a maintenance run,
    over every run, and the hosts a repair run cordons (from the order of the repair turn on)."""
    var marks = Marks()
    for r in range(len(state.maintenance_runs)):
        var run = state.maintenance_runs[r].copy()
        for h in range(len(run.hosts)):
            var host_id = run.hosts[h].host_id.copy()
            try:
                _ = HostId.parse(host_id)
            except:
                continue
            var cordoned = run_cordons_for_repair(run, host_id)
            if cordoned:
                _ = marks.cordoned_for_repair.add(host_id)
            if step_in_turn(run.hosts[h].step) or cordoned:
                _ = marks.in_maintenance.add(host_id)
    for i in range(len(state.services)):
        var name = state.services.key_at(i)
        var held = state.services.value_at(i)
        if held.force:
            marks.forced.put(name, _host_set(held.force.value().hosts.copy()))
        var scope = halt_scope_of_marks(held)
        if scope:
            marks.halt_scopes.put(halt_key(Optional[String](), name), scope.take())
    for g in range(len(state.host_groups.groups)):
        var group = state.host_groups.groups.key_at(g)
        var packages = state.host_groups.groups.value_at(g)
        for p in range(len(packages)):
            var package = packages.key_at(p)
            var held = packages.value_at(p)
            if not held.rollout.is_empty():
                var rollouts = SMap[Rollout]()
                var known = marks.group_rollouts.get(group)
                if known:
                    rollouts = known.take()
                rollouts.put(package, rollout_of(held.rollout))
                marks.group_rollouts.put(group, rollouts^)
            var scope = halt_scope_of(held.halt, held.halt_seen)
            if scope:
                var halted = SSet()
                var known = marks.group_halted.get(group)
                if known:
                    halted = known.take()
                _ = halted.add(package)
                marks.group_halted.put(group, halted^)
                marks.halt_scopes.put(halt_key(Optional[String](group), package), scope.take())
            if held.force:
                var forced = SMap[SSet]()
                var known = marks.group_forced.get(group)
                if known:
                    forced = known.take()
                forced.put(package, _host_set(held.force.value().hosts.copy()))
                marks.group_forced.put(group, forced^)
    for i in range(len(state.holds)):
        marks.holds.append(_hold_of(state.holds[i]))
    for i in range(len(state.assignments)):
        marks.assignments.put(state.assignments.key_at(i), assignments_of(state.assignments.value_at(i)))
    for i in range(len(state.hosts)):
        var labels = SMap[String]()
        var host = state.hosts.value_at(i)
        var held = host.labels.copy()
        for j in range(len(held)):
            labels.put(held.key_at(j), held.value_at(j))
        marks.labels.put(state.hosts.key_at(i), labels^)
    for i in range(len(state.excluded)):
        _ = marks.excluded.add(pair_key(state.excluded[i].service, state.excluded[i].node_id))
    for i in range(len(state.rollouts)):
        marks.rollouts.put(state.rollouts.key_at(i), rollout_of(state.rollouts.value_at(i)))
    for i in range(len(state.services)):
        var name = state.services.key_at(i)
        var held = state.services.value_at(i)
        if held.halt:
            _ = marks.halted.add(name)
        if len(held.bad) > 0:
            marks.bad.put(name, held.bad.copy())
        var acked = SSet()
        for j in range(len(held.halt_acked)):
            _ = acked.add(pair_key(held.halt_acked[j].node_id, held.halt_acked[j].target.as_str()))
        for j in range(len(held.failure_acked)):
            _ = acked.add(pair_key(held.failure_acked[j].node_id, held.failure_acked[j].report.target.as_str()))
        if len(acked) > 0:
            marks.acked.put(name, acked^)
    return marks^


def bad_version(fleet: Fleet, state: OpsState, service: String, id: HostId) -> Optional[Version]:
    """The version of `service` the host `id` runs, when an operator holds the pair and the version is marked bad."""
    var held = fleet.get_in(service, id)
    if not held:
        return Optional[Version]()
    var version = held.value().beat.version.copy()
    var marks = state.services.get(service)
    var bad = False
    if marks:
        for i in range(len(marks.value().bad)):
            if marks.value().bad[i] == version:
                bad = True
    if bad and fleet.is_held(service, id):
        return Optional[Version](version^)
    return Optional[Version]()


def on_bad_version(fleet: Fleet, state: OpsState, service: String, id: HostId) -> Bool:
    """Whether the host `id`, held for `service`, runs a version of it that is marked bad."""
    return Bool(bad_version(fleet, state, service, id))


def _limits_of(held: StoreDesired, max_updating: Bool) -> RoleLimits:
    var limits = RoleLimits()
    var source = held.min_up.copy()
    if max_updating:
        source = held.max_updating.copy()
    var roles = source.roles()
    for i in range(len(roles)):
        limits.set(roles[i], Int(source.get(roles[i]).value()))
    return limits^


def desired_of(held: StoreDesired) -> Desired:
    """The desired state of a service as the decision reads it: the version, the two limits, the digest of the package it
    was set with and the digest of the release index it was set with."""
    var out = Desired(held.version.copy(), _limits_of(held, True), _limits_of(held, False))
    if held.release_digest:
        var digest = PackageDigest.parse(held.release_digest.value().as_str())
        if digest:
            out.release_digest = Optional[PackageDigest](digest.take())
    if held.release_index:
        out.release_index = Optional[String](held.release_index.value().digest.as_str())
    return out^


def group_of(def_: ServiceDef) -> Optional[StoreGroupName]:
    """The host group `def_` was made for, as the store names it; none for a service of a rollout file
    (`ServiceDef::group`)."""
    if not def_.scope:
        return Optional[StoreGroupName]()
    return Optional[StoreGroupName](StoreGroupName(_checked=def_.scope.value().group.as_str()))


def group_of_services(services: Services) -> Optional[StoreGroupName]:
    """The host group `services` were made for, as the store names it; none for the services of a rollout file
    (`Services::group`)."""
    var group = services.group()
    if not group:
        return Optional[StoreGroupName]()
    return Optional[StoreGroupName](StoreGroupName(_checked=group.value().as_str()))
