# =============================================================================
# not_yet.mojo -- what a `Releases.WaitConverged` answer that did not end converged says the fleet still waits on (`NotYet`).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/not_yet.rs: each host of the pairs the wait reads that is not settled on the version, and why
# each pair's update plan orders no further host. It is read from the status at the moment of the answer, the same read `Releases.Status`
# makes, and only for the pairs the wait reads: the service of the rollout file, the one group the call names, or, with none named, every
# group that lists the package and has a desired version of it.
#
# A host the convergence does not count is not listed: a pair an operator holds, a host the desired version's release picks no entry for
# (`no_target`, `no_build_for_host`, `installer_dropped`), and a host cordoned for repair, which the convergence names instead
# (`in_repair`). Any other host is listed, in the first of these states that holds: EXCLUDED (an operator excluded it and it is not on the
# version), SILENT (not live), UPDATING (an update of the service runs on it), SETTLING (on the version, and its promotion is pending or
# its plan has it baking), FAILED (its last update to the version failed), BEHIND (anything else, with the gate's reason or where it
# stands for the service). At most `MAX_HOSTS` are listed, by the pairs' group order and then node id; the rest are counted.
#
# Differences from the Rust: `not_yet` takes the `Api` and reads its own status (`Coordinator::not_yet` over `status_now`); the status is built
# as `Releases.Status` builds it. A host group that cannot be reached for the call (`Unreached`) lists no pair.
# =============================================================================

from hostkeeper_proto.agent import Health as ProtoHealth
from hostkeeper_proto.agent import Outcome as ProtoOutcome
from hostkeeper_proto.agent import ServiceBeat as ProtoServiceBeat
from hostkeeper_proto.agent import UpdateResult as ProtoUpdateResult
from hostkeeper_proto.operator import GateReason, HoldMark, HostService, Membership as ProtoMembership
from hostkeeper_proto.operator import ServiceHost
from hostkeeper_proto.rollouts import PlanHostState
from hostkeeper_proto.waits import NotYet, WaitingHost, WaitingPlan, WaitingState

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.host_groups import GroupName
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_oidc import Clock, KeySource, SpentJtis

from hostkeeper_coordinator_fleet.core_read import scope_of
from hostkeeper_coordinator_fleet.group_converge import Scope

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.report_status import status_now, hosts
from hostkeeper_coordinator_api.status_types import ServiceStatus

comptime MAX_HOSTS: Int = 64
"""The most hosts one answer lists."""


@fieldwise_init
struct Read(Copyable, Movable):
    """What the listing of one host reads besides the host's row."""

    var version: String
    """The version waited for."""
    var silent_secs: Optional[UInt64]
    """How long the host has been silent, when the service heard it."""
    var baking: Bool
    """Its plan has it baking."""
    var unix_now: UInt64
    """The store's clock."""


struct _Pair(Copyable, Movable):
    """One pair a wait reads: its group (none without host groups) and its status."""

    var group: Optional[GroupName]
    var one: ServiceStatus

    def __init__(out self, var group: Optional[GroupName], var one: ServiceStatus):
        self.group = group^
        self.one = one^


def cap(var hosts: List[WaitingHost]) -> Tuple[List[WaitingHost], UInt32]:
    """The first `MAX_HOSTS` of `hosts`, and how many are left out past them."""
    var left_out = len(hosts) - MAX_HOSTS
    if left_out <= 0:
        return (hosts^, UInt32(0))
    var kept = List[WaitingHost]()
    for i in range(MAX_HOSTS):
        kept.append(hosts[i].copy())
    if left_out > 4294967295:
        return (kept^, UInt32(4294967295))
    return (kept^, UInt32(left_out))


def token(name: String, prefix: String) -> String:
    """`name` of a proto enum value, less its `prefix`, in lower case: `GATE_REASON_NO_SLOT` is `no_slot`."""
    if name.startswith(prefix):
        return String(name[byte = prefix.byte_length() :]).lower()
    return name.lower()


def _behind(view: HostService) -> String:
    """Why a live host that is not on the version and not failed is not ordered: the gate's reason, or, when the gate says none and the host
    is not counted as present, where it stands."""
    var gate = view.gate_reason.value
    var none = gate == GateReason.GATE_REASON_UNSPECIFIED or gate == GateReason.GATE_REASON_NONE
    var where = view.membership.value
    if none and (
        where == ProtoMembership.MEMBERSHIP_ABSENT
        or where == ProtoMembership.MEMBERSHIP_MISSING
        or where == ProtoMembership.MEMBERSHIP_UNMANAGED
    ):
        return token(view.membership.json_name(), "MEMBERSHIP_")
    return token(view.gate_reason.json_name(), "GATE_REASON_")


def _failed_to(
    version: String, view: HostService, beat: Optional[ProtoServiceBeat]
) -> Optional[ProtoUpdateResult]:
    """The last update of the host to `version`, when it failed."""
    var last = view.last_update.copy()
    if not last and beat:
        last = beat.value().last_update.copy()
    if last and last.value().target == version and last.value().outcome.value == ProtoOutcome.OUTCOME_FAILED:
        return last^
    return Optional[ProtoUpdateResult]()


def _uncounted(gate: Int) -> Bool:
    """Whether the convergence leaves the host whose gate says `gate` out of every count: a pair an operator holds, or a host the release
    picks no entry for."""
    return (
        gate == GateReason.GATE_REASON_HELD
        or gate == GateReason.GATE_REASON_NO_TARGET
        or gate == GateReason.GATE_REASON_NO_BUILD_FOR_HOST
        or gate == GateReason.GATE_REASON_INSTALLER_DROPPED
    )


def _blank_view() -> HostService:
    """The view of a host the service gave none (`HostService::default()`)."""
    return HostService(
        String(),
        False,
        False,
        GateReason(GateReason.GATE_REASON_UNSPECIFIED),
        ProtoMembership(ProtoMembership.MEMBERSHIP_UNSPECIFIED),
        List[HoldMark](),
        Optional[String](),
        ProtoHealth(ProtoHealth.HEALTH_UNSPECIFIED),
        None,
        None,
        None,
        None,
    )


def waiting_host(var host: ServiceHost, rd: Read) -> Optional[WaitingHost]:
    """`host` as a wait for `rd.version` lists it, or none when it is settled on the version or not counted."""
    var view = _blank_view()
    if host.view:
        view = host.view.take()
    if _uncounted(view.gate_reason.value):
        return Optional[WaitingHost]()
    var on_version = Bool(view.installed_version) and view.installed_version.value() == rd.version
    var waiting = WaitingHost(
        host.node_id.copy(),
        host.role.copy(),
        WaitingState(WaitingState.WAITING_STATE_UNSPECIFIED),
        view.installed_version.copy(),
        Optional[String](),
        Optional[String](),
        0,
        String(),
        Optional[UInt64](),
    )
    var state = WaitingState.WAITING_STATE_BEHIND
    var reason = String()
    var since = Optional[UInt64]()
    if host.excluded_reason:
        if on_version:
            return Optional[WaitingHost]()
        state = WaitingState.WAITING_STATE_EXCLUDED
        reason = host.excluded_reason.value().copy()
    elif not host.live:
        state = WaitingState.WAITING_STATE_SILENT
        if rd.silent_secs:
            var secs = rd.silent_secs.value()
            since = Optional[UInt64](rd.unix_now - secs if rd.unix_now > secs else UInt64(0))
    elif host.beat and host.beat.value().updating:
        ref beat = host.beat.value()
        state = WaitingState.WAITING_STATE_UPDATING
        waiting.updating_to = beat.updating.copy()
        if beat.step:
            waiting.step = Optional[String](beat.step.value().name.copy())
            waiting.step_attempt = beat.step.value().attempt
    elif on_version:
        if host.beat and host.beat.value().promotion_pending:
            reason = String("promotion_pending")
        elif rd.baking:
            reason = String("baking")
        else:
            return Optional[WaitingHost]()
        state = WaitingState.WAITING_STATE_SETTLING
    else:
        var failed = _failed_to(rd.version, view, host.beat.copy())
        if failed:
            state = WaitingState.WAITING_STATE_FAILED
            reason = failed.value().reason.copy()
            since = failed.value().started_unix.copy()
        else:
            reason = _behind(view)
    waiting.state = WaitingState(state)
    waiting.reason = reason^
    waiting.since_unix = since^
    return Optional[WaitingHost](waiting^)


def _in_repair(one: ServiceStatus, node_id: String) -> Bool:
    for i in range(len(one.convergence.in_repair)):
        if one.convergence.in_repair[i] == node_id:
            return True
    return False


def _read_pairs(service: String, version: String, pairs: List[_Pair], ops: OpsState, unix_now: UInt64) -> NotYet:
    """What a wait for `version` of `service` still waits on in `pairs`, answered when the store's clock reads `unix_now`."""
    var found = List[WaitingHost]()
    var plans = List[WaitingPlan]()
    for p in range(len(pairs)):
        ref one = pairs[p].one
        var baking = List[String]()
        if one.plan:
            ref stages = one.plan.value().stages
            for i in range(len(stages)):
                for j in range(len(stages[i].members)):
                    if stages[i].members[j].state.value == PlanHostState.PLAN_HOST_STATE_BAKING:
                        baking.append(stages[i].members[j].node_id.copy())
        var shown = hosts(service, one, ops)
        for i in range(len(shown)):
            var node_id = shown[i].node_id.copy()
            if _in_repair(one, node_id):
                continue
            var silent = Optional[UInt64]()
            for j in range(len(one.hosts)):
                if one.hosts[j].host.node_id == node_id:
                    silent = Optional[UInt64](one.hosts[j].host.silent_secs)
                    break
            var is_baking = False
            for j in range(len(baking)):
                if baking[j] == node_id:
                    is_baking = True
            var listed = waiting_host(shown[i].copy(), Read(version.copy(), silent^, is_baking, unix_now))
            if listed:
                found.append(listed.take())
        if one.plan:
            var group = String()
            if pairs[p].group:
                group = pairs[p].group.value().as_str()
            ref plan = one.plan.value()
            plans.append(WaitingPlan(group^, plan.waiting.copy(), plan.waiting_on.copy(), plan.pause_reason.copy()))
    var capped = cap(found^)
    return NotYet(capped[0].copy(), capped[1], plans^, unix_now)


def not_yet[
    B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](mut api: Api[B, E, K, S, C], service: String, host_group: String, version: String) -> NotYet:
    """What a wait for `version` of `service` in `host_group` (empty: every group that lists it) still waits on, now."""
    var built = status_now(api)
    var unix_now = api.coordinator.core.ops.unix_now()
    var pairs = List[_Pair]()
    var scope = Optional[Scope]()
    try:
        scope = Optional[Scope](scope_of(api.coordinator.core, host_group, service))
    except:
        pass
    if scope:
        if scope.value().kind == Scope.SERVICE:
            var one = built.per_service.get(service)
            if one:
                pairs.append(_Pair(Optional[GroupName](), one.take()))
        elif built.groups:
            ref grouped = built.groups.value()
            for i in range(len(grouped)):
                if grouped[i].package != service:
                    continue
                if scope.value().kind == Scope.ONE and grouped[i].group.as_str() != scope.value().group:
                    continue
                if scope.value().kind == Scope.ALL and not grouped[i].status.desired:
                    continue
                pairs.append(_Pair(Optional[GroupName](grouped[i].group.copy()), grouped[i].status.copy()))
    return _read_pairs(service, version, pairs, built.ops, unix_now)
