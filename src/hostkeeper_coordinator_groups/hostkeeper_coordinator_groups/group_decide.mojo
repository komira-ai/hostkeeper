# =============================================================================
# group_decide.mojo -- a stored host group as the decision reads it.
# =============================================================================
#
# The glue between the store's host group (`HostGroup`, `Policy` of host_groups.rs) and the decision's (`hostkeeper_decide.
# group_scope`): the Rust code reads the stored types there directly, the Mojo decision has types of its own that hold the
# plan already built. What the Rust `group_services` reads of the ops state (`OpsState::repository_of`, `group_marks`) is
# `GroupState` here.
#
# The port of the readers of crates/hostkeeper-coordinator/src/group_scope.rs that need the stored types (`def_of` and
# `group_services` of the decision's own module do the rest) and of `Policy::plan` of host_groups.rs.
# =============================================================================

from hostkeeper_decide.group_scope import GroupPolicy, GroupState, Leaving, group_services
from hostkeeper_decide.group_scope import HostGroup as DecideGroup
from hostkeeper_decide.plan import Advance as DecideAdvance
from hostkeeper_decide.plan import Plan, RawStage
from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import Canary as DecideCanary
from hostkeeper_decide.settings import DeferBackoff as DecideBackoff
from hostkeeper_decide.settings import FailThreshold as DecideThreshold
from hostkeeper_decide.settings import FailedHosts as DecideFailedHosts
from hostkeeper_decide.settings import GroupName as DecideName
from hostkeeper_decide.settings import Rollback as DecideRollback

from hostkeeper_coordinator_store.host_groups import GroupName, HostGroup
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.policy import Advance, FailedHosts, GROUP_DEFAULT_STAGES, Policy, Rollback


def decide_name(name: GroupName) -> DecideName:
    """The name of a group as the decision spells it."""
    return DecideName(_checked=name.as_str())


def plan_of(policy: Policy) -> Plan:
    """The update plan `policy` makes (`Policy::plan` of host_groups.rs): its stages, or the group's default plan when it names
    none, the canary's stage first. A policy whose stages cannot be read has the default plan."""
    var raw = List[RawStage]()
    if len(policy.stages) == 0:
        var percents = GROUP_DEFAULT_STAGES()
        for i in range(len(percents)):
            raw.append(RawStage.of_percent(Int(percents[i])))
    else:
        for i in range(len(policy.stages)):
            var advance = DecideAdvance.AUTO
            if policy.stages[i].advance == Advance.MANUAL:
                advance = DecideAdvance.MANUAL
            raw.append(RawStage.table(Int(policy.stages[i].percent), advance))
    var canary = Optional[DecideCanary]()
    if policy.canary:
        canary = Optional[DecideCanary](DecideCanary(Int(policy.canary.value().count)))
    try:
        return Plan.read(Optional[List[RawStage]](raw^), canary)
    except _:
        return Plan()


def decide_policy(policy: Policy) -> GroupPolicy:
    """The policy of a group as a definition made for it reads it."""
    var out = GroupPolicy()
    out.plan = plan_of(policy)
    if policy.canary:
        out.canary = Optional[DecideCanary](DecideCanary(Int(policy.canary.value().count)))
    out.bake_beats = Int(policy.bake_beats)
    out.rollback = DecideRollback.MANUAL
    if policy.rollback == Rollback.AUTOMATIC:
        out.rollback = DecideRollback.AUTOMATIC
    out.rollback_after_failed = DecideThreshold(
        Int(policy.rollback_after_failed.percent), Int(policy.rollback_after_failed.min_hosts)
    )
    out.failed_hosts = DecideFailedHosts.CONTINUE
    if policy.failed_hosts == FailedHosts.STOP:
        out.failed_hosts = DecideFailedHosts.STOP
    out.defer_backoff = DecideBackoff(
        Int(policy.defer_backoff.initial_secs), Int(policy.defer_backoff.factor), Int(policy.defer_backoff.max_secs)
    )
    out.max_updating = Int(policy.max_updating)
    if policy.live_rollouts:
        out.live_rollouts = Optional[Int](Int(policy.live_rollouts.value()))
    out.self_heal_paused = policy.self_heal_paused
    return out^


def decide_group(listed: HostGroup) -> DecideGroup:
    """The group `listed` as the decision reads it."""
    return DecideGroup(listed.packages.copy(), decide_policy(listed.policy))


def state_of(state: OpsState, name: GroupName, listed: HostGroup) -> GroupState:
    """What the definitions of the packages of the group `name` read of the ops state `state`: the group's minimum version of
    each package it lists, and the repository set for each package of the state's services."""
    var out = GroupState()
    for i in range(len(listed.packages)):
        var floor = state.group_marks(name, listed.packages[i]).min_version.copy()
        if floor:
            out.min_versions.put(listed.packages[i], floor.value().copy())
    for i in range(len(state.services)):
        var repository = state.services.value_at(i).repository
        if repository:
            out.repositories.put(state.services.key_at(i), repository.value())
    return out^


def services_of(name: GroupName, listed: HostGroup, file: Services, state: OpsState, leaving: List[Leaving]) -> Services:
    """The services of the group `name`, as `listed` holds it, over the rollout file `file` and the ops state `state`: its
    packages in the order of its list, then the packages in `leaving`."""
    return group_services(decide_name(name), decide_group(listed), file, state_of(state, name, listed), leaving)
