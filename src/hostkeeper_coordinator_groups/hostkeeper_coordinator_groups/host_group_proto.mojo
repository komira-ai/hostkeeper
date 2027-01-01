# =============================================================================
# host_group_proto.mojo -- a host group's body and policy between `hostkeeper.operator.v1` and the stored form.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/host_group_proto.rs. Reading a body takes the policy's keys as the request names
# them and fills in each key it leaves out with its default; writing one names every key, so a caller reads the policy that
# applies and not only the keys it set. No key is checked here (`Policy.check` checks them).
#
# Differences from the Rust: the proto enums are structs over a number, so "a number the proto does not define" is a number
# that is none of the constants of the struct.
# =============================================================================

from hostkeeper_proto.hostgroups import (
    Canary,
    DeferBackoff as ProtoBackoff,
    FailThreshold as ProtoThreshold,
    FailedHosts as ProtoFailedHosts,
    HostGroup as ProtoHostGroup,
    LinuxScope as ProtoLinuxScope,
    MaintenancePolicy,
    PolicyStage as ProtoStage,
    RollbackMode as ProtoRollbackMode,
    RolloutPolicy,
)
from hostkeeper_proto.rollouts import StageAdvance

from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.policy import (
    Advance,
    DEFAULT_MAX_UPDATING,
    DeferBackoff,
    FailThreshold,
    FailedHosts,
    Policy,
    PolicyCanary,
    PolicyError,
    PolicyStage,
    Rollback,
)
from hostkeeper_coordinator_store.policy_maintenance import BadXcodeDefault, LinuxScope, Maintenance, XcodeDefault


def policy_of(policy: Optional[RolloutPolicy]) raises PolicyError -> Policy:
    """The policy `policy` says: each key it leaves out takes its default, and no key is checked (`Policy.check` checks
    them). Raises `PolicyError` for a stage's `advance`, the `rollback` mode or the `failed_hosts` mode that is a number the
    proto does not define, and of `maintenance` for its `linux_scope` that is one, or an `xcode_default` that is neither
    `latest` nor a version."""
    if not policy:
        return Policy()
    ref given = policy.value()
    var out = Policy()
    for i in range(len(given.stages)):
        out.stages.append(PolicyStage(given.stages[i].percent, _advance_of(given.stages[i].advance.value)))
    if given.canary:
        out.canary = Optional[PolicyCanary](PolicyCanary(given.canary.value().count))
    out.bake_beats = given.bake_beats
    out.rollback = _rollback_of(given.rollback.value)
    var threshold = FailThreshold()
    if given.rollback_after_failed:
        ref said = given.rollback_after_failed.value()
        if said.percent:
            threshold.percent = said.percent.value()
        if said.min_hosts:
            threshold.min_hosts = said.min_hosts.value()
    out.rollback_after_failed = threshold^
    out.failed_hosts = _failed_hosts_of(given.failed_hosts.value)
    var backoff = DeferBackoff()
    if given.defer_backoff:
        ref spaced = given.defer_backoff.value()
        if spaced.initial_secs:
            backoff.initial_secs = spaced.initial_secs.value()
        if spaced.factor:
            backoff.factor = spaced.factor.value()
        if spaced.max_secs:
            backoff.max_secs = spaced.max_secs.value()
    out.defer_backoff = backoff^
    out.max_updating = given.max_updating.or_else(DEFAULT_MAX_UPDATING)
    out.min_up = given.min_up
    out.live_rollouts = given.live_rollouts.copy()
    out.maintenance = _maintenance_of(given.maintenance)
    out.self_heal_paused = given.self_heal_paused
    return out^


def _maintenance_of(table: Optional[MaintenancePolicy]) raises PolicyError -> Maintenance:
    """The maintenance table `table` says: each key it leaves out takes its default; no range is checked
    (`Maintenance.check` checks them)."""
    var out = Maintenance()
    if not table:
        return out^
    ref said = table.value()
    var scope = said.linux_scope.value
    if scope == ProtoLinuxScope.LINUX_SCOPE_UNSPECIFIED or scope == ProtoLinuxScope.LINUX_SCOPE_SECURITY:
        out.linux_scope = LinuxScope.SECURITY
    elif scope == ProtoLinuxScope.LINUX_SCOPE_ALL:
        out.linux_scope = LinuxScope.ALL
    else:
        raise PolicyError(String("maintenance"), String("linux_scope ", scope, " is not a Linux scope"))
    out.xcode_keep = said.xcode_keep
    if said.xcode_default:
        try:
            out.xcode_default = XcodeDefault.parse(said.xcode_default.value())
        except bad:
            raise PolicyError(String("maintenance"), String(bad))
    out.macos_major = said.macos_major
    out.batch = said.batch.or_else(out.batch)
    out.min_serving = said.min_serving.or_else(out.min_serving)
    out.drain_deadline_secs = said.drain_deadline_secs
    out.return_secs = said.return_secs
    return out^


def _advance_of(number: Int) raises PolicyError -> Advance:
    if number == StageAdvance.STAGE_ADVANCE_UNSPECIFIED or number == StageAdvance.STAGE_ADVANCE_AUTO:
        return Advance.AUTO
    if number == StageAdvance.STAGE_ADVANCE_MANUAL:
        return Advance.MANUAL
    raise PolicyError(String("stages"), String("advance ", number, " is not a way to enter a stage"))


def _rollback_of(number: Int) raises PolicyError -> Rollback:
    if number == ProtoRollbackMode.ROLLBACK_MODE_UNSPECIFIED or number == ProtoRollbackMode.ROLLBACK_MODE_MANUAL:
        return Rollback.MANUAL
    if number == ProtoRollbackMode.ROLLBACK_MODE_AUTOMATIC:
        return Rollback.AUTOMATIC
    raise PolicyError(String("rollback"), String(number, " is not a rollback mode"))


def _failed_hosts_of(number: Int) raises PolicyError -> FailedHosts:
    if number == ProtoFailedHosts.FAILED_HOSTS_UNSPECIFIED or number == ProtoFailedHosts.FAILED_HOSTS_CONTINUE:
        return FailedHosts.CONTINUE
    if number == ProtoFailedHosts.FAILED_HOSTS_STOP:
        return FailedHosts.STOP
    raise PolicyError(String("failed_hosts"), String(number, " is not a failed-hosts mode"))


def maintenance_proto(table: Maintenance) -> MaintenancePolicy:
    """`table` as the proto says it, every key named: `return_secs` of 0 stays 0, as its default is the platform's."""
    var scope = ProtoLinuxScope.LINUX_SCOPE_SECURITY
    if table.linux_scope == LinuxScope.ALL:
        scope = ProtoLinuxScope.LINUX_SCOPE_ALL
    return MaintenancePolicy(
        table.xcode_keep,
        Optional[String](table.xcode_default.as_text()),
        table.macos_major,
        ProtoLinuxScope(scope),
        Optional[UInt32](table.batch),
        Optional[UInt32](table.min_serving),
        table.drain_deadline_secs,
        table.return_secs,
    )


def policy_proto(policy: Policy) -> RolloutPolicy:
    """`policy` as the proto says it, every key named."""
    var stages = List[ProtoStage]()
    for i in range(len(policy.stages)):
        var advance = StageAdvance.STAGE_ADVANCE_AUTO
        if policy.stages[i].advance == Advance.MANUAL:
            advance = StageAdvance.STAGE_ADVANCE_MANUAL
        stages.append(ProtoStage(policy.stages[i].percent, StageAdvance(advance)))
    var canary = Optional[Canary]()
    if policy.canary:
        canary = Optional[Canary](Canary(policy.canary.value().count))
    var rollback = ProtoRollbackMode.ROLLBACK_MODE_MANUAL
    if policy.rollback == Rollback.AUTOMATIC:
        rollback = ProtoRollbackMode.ROLLBACK_MODE_AUTOMATIC
    var failed_hosts = ProtoFailedHosts.FAILED_HOSTS_CONTINUE
    if policy.failed_hosts == FailedHosts.STOP:
        failed_hosts = ProtoFailedHosts.FAILED_HOSTS_STOP
    var max_updating = Optional[UInt32]()
    if policy.max_updating != DEFAULT_MAX_UPDATING:
        max_updating = Optional[UInt32](policy.max_updating)
    return RolloutPolicy(
        stages^,
        canary^,
        policy.bake_beats,
        ProtoRollbackMode(rollback),
        Optional[ProtoThreshold](
            ProtoThreshold(
                Optional[UInt32](policy.rollback_after_failed.percent),
                Optional[UInt32](policy.rollback_after_failed.min_hosts),
            )
        ),
        Optional[ProtoBackoff](
            ProtoBackoff(
                Optional[UInt64](policy.defer_backoff.initial_secs),
                Optional[UInt32](policy.defer_backoff.factor),
                Optional[UInt64](policy.defer_backoff.max_secs),
            )
        ),
        max_updating^,
        policy.min_up,
        policy.live_rollouts.copy(),
        Optional[MaintenancePolicy](maintenance_proto(policy.maintenance)),
        ProtoFailedHosts(failed_hosts),
        policy.self_heal_paused,
    )


def body_proto(name: GroupName, group: HostGroup) -> ProtoHostGroup:
    """The group `name` as the proto says its body."""
    return ProtoHostGroup(name.as_str(), group.packages.copy(), Optional[RolloutPolicy](policy_proto(group.policy)))
