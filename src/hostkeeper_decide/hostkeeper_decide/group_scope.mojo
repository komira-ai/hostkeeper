# =============================================================================
# group_scope.mojo -- the decision by host group: the services a group's hosts are decided over.
# =============================================================================
#
# The port of the pure functions of crates/hostkeeper-coordinator/src/group_scope.rs: `higher`, `def_of`,
# `package_def`, `leaving_def` and `group_services`. In group mode a host runs the packages of its group and nothing the
# rollout file's roles, selectors or an operator's assignments say places a host. The services of a group are one
# `ServiceDef` per package of the group, in the order of the group's list, made from the group's policy (stages, canary,
# bake, rollback, backoff), the rollout file's own definition of the package when it has one (its version scheme and the
# floor of its minimum version), the repository set for it, and the group's own minimum version; its roles are the
# group's name alone, its priority is its place counted from the end of the list (the earlier in the list, the higher),
# and its scope names the group. A package the group lists no longer, which a host has an uninstall intent of the
# generation `generation` for, has a definition that runs on no role and is offered after every package the group lists,
# the intent of the lowest generation first.
#
# What the Rust functions read of the ops state and of a host group is plain data here: `HostGroup` (the group's list of
# packages and its policy, with the plan the policy makes already built: a policy whose stages cannot be read has the
# default plan, as `Policy::plan().unwrap_or_default()`), and `GroupState` (the group's minimum version of each package
# and the repository set for each package). The `Basis`, the enrollment lookups and the cluster's entries of the
# coordinator (`membership_of`, `desired_in`, `desired_for`, `cluster_entries`, `basis_of`) are the glue of a later
# step. `GroupScope`, `GroupName` and `ServiceDef`'s `group` are `settings.mojo`'s and `services.mojo`'s.
# =============================================================================

from hostkeeper_wire import Version

from hostkeeper_decide.consts import DEFAULT_REPOSITORY, MAX_COUNT
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.plan import Plan
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import (
    Canary,
    DeferBackoff,
    FailedHosts,
    FailThreshold,
    GroupName,
    GroupScope,
    Rollback,
)


struct GroupPolicy(Copyable, Movable):
    """The rollout policy of every package of a group that a definition made for it reads: what `Policy` of
    host_groups.rs holds of it, the plan already built from the stages and the canary."""

    var plan: Plan
    """The update plan the policy's stages and canary make, the canary's stage first."""
    var canary: Optional[Canary]
    """The canary, which goes before the first stage."""
    var bake_beats: Int
    """Healthy beats before a stage is done."""
    var rollback: Rollback
    """Whether the coordinator rolls back by itself."""
    var rollback_after_failed: FailThreshold
    """How many failed hosts make an automatic rollback."""
    var failed_hosts: FailedHosts
    """What a host that failed does to the rest of its stage."""
    var defer_backoff: DeferBackoff
    """How long a deferred host is left alone."""
    var max_updating: Int
    """The most hosts of the group updating one package at once."""
    var live_rollouts: Optional[Int]
    """How many of the group's packages may roll at once; none: the coordinator's `--live-rollouts`."""
    var self_heal_paused: Bool
    """Whether self-healing is paused for the group's hosts."""

    def __init__(out self):
        """The policy of a group that names none: the default plan, no canary, no bake, a manual rollback, the default
        threshold and backoff, hosts that continue past a failed one, the most hosts updating at once
        (`MAX_COUNT`) and no live-rollouts limit."""
        self.plan = Plan()
        self.canary = Optional[Canary]()
        self.bake_beats = 0
        self.rollback = Rollback.MANUAL
        self.rollback_after_failed = FailThreshold.default()
        self.failed_hosts = FailedHosts.CONTINUE
        self.defer_backoff = DeferBackoff.default()
        self.max_updating = MAX_COUNT
        self.live_rollouts = Optional[Int]()
        self.self_heal_paused = False


struct HostGroup(Copyable, Movable):
    """What the definitions of a group's packages read of the group: its packages in the order of its list, and its
    policy."""

    var packages: List[String]
    """The packages, in the order of the group's list: the earlier, the higher its priority."""
    var policy: GroupPolicy
    """The rollout policy of every package."""

    def __init__(out self, var packages: List[String], var policy: GroupPolicy):
        self.packages = packages^
        self.policy = policy^


struct GroupState(Copyable, Movable):
    """What the definitions of a group's packages read of the ops state, for one group."""

    var min_versions: SMap[Version]
    """Per package, the group's minimum version of it (`group_marks(group, package).min_version`)."""
    var repositories: SMap[String]
    """Per package, the repository `Services.SetRepository` set for it; a package with none has the rollout file's, else
    the default (`repository_of`)."""

    def __init__(out self):
        """A group with no minimum version and no repository set."""
        self.min_versions = SMap[Version]()
        self.repositories = SMap[String]()


struct Leaving(Copyable, Movable):
    """A package the group lists no longer and the generation of the uninstall intent a host has for it."""

    var package: String
    """The package."""
    var generation: UInt64
    """The generation of the host's uninstall intent."""

    def __init__(out self, package: String, generation: UInt64):
        self.package = package.copy()
        self.generation = generation


comptime _INT32_MAX: Int = 2147483647


def higher(a: Optional[Version], b: Optional[Version]) -> Optional[Version]:
    """The higher of two minimum versions, either of which may be absent."""
    if Bool(a) and Bool(b):
        if a.value().at_least(b.value()):
            return a.copy()
        return b.copy()
    if a:
        return a.copy()
    return b.copy()


def repository_of(state: GroupState, file: Services, package: String) -> String:
    """The repository `package` comes from: the one set for it, else the one the rollout file `file` defines it with,
    else the default (`OpsState::repository_of`)."""
    var set = state.repositories.get(package)
    if set:
        return set.value()
    var base = file.get(package)
    if base:
        return base.value().repository.copy()
    return String(DEFAULT_REPOSITORY)


def _scope_of(group: GroupName, listed: HostGroup) -> GroupScope:
    """The scope a definition of `group` carries: what the group's policy says that no key of the definition does."""
    return GroupScope(
        group.copy(),
        listed.policy.live_rollouts.copy(),
        listed.policy.max_updating,
        listed.policy.failed_hosts,
        listed.policy.self_heal_paused,
    )


def def_of(
    group: GroupName, listed: HostGroup, file: Services, state: GroupState, package: String, place: Int
) -> ServiceDef:
    """The definition of `package` in `group`, listed at `place` in the group's list: the earlier in the list, the
    higher its priority (the length of the list less `place`, at most `Int32.MAX`)."""
    var base = file.get(package)
    var roles = List[String]()
    roles.append(group.as_str())
    var def_ = ServiceDef(package, roles^)
    ref policy = listed.policy
    var base_min = Optional[Version]()
    if base:
        def_.version_scheme = base.value().version_scheme
        base_min = base.value().min_version.copy()
    var left = len(listed.packages) - place
    if left > _INT32_MAX:
        left = _INT32_MAX
    def_.priority = left
    def_.bake_beats = policy.bake_beats
    def_.canary = policy.canary.copy()
    def_.plan = policy.plan.copy()
    def_.rollback = policy.rollback
    def_.rollback_after_failed = policy.rollback_after_failed.copy()
    def_.min_version = higher(base_min, state.min_versions.get(package))
    def_.defer_backoff = policy.defer_backoff.copy()
    def_.repository = repository_of(state, file, package)
    def_.scope = Optional[GroupScope](_scope_of(group, listed))
    return def_^


def package_def(
    group: GroupName, listed: HostGroup, file: Services, state: GroupState, package: String
) -> Optional[ServiceDef]:
    """The definition of `package` in `group`, as `listed` holds it: none when `listed` does not list the package."""
    for place in range(len(listed.packages)):
        if listed.packages[place] == package:
            return Optional[ServiceDef](def_of(group, listed, file, state, package, place))
    return Optional[ServiceDef]()


def leaving_def(
    group: GroupName, listed: HostGroup, file: Services, state: GroupState, package: String, generation: UInt64
) -> ServiceDef:
    """The definition of `package`, which the group lists no longer and a host has the uninstall intent of the
    generation `generation` for: it runs on no role, so no host is assigned it, and is offered after every package
    the group lists, the intent of the lowest generation first (its priority is minus the generation, the generation
    counted as at most `Int32.MAX`)."""
    var base = file.get(package)
    var def_ = ServiceDef(package, List[String]())
    if base:
        def_.version_scheme = base.value().version_scheme
    var held = _INT32_MAX
    if generation < UInt64(_INT32_MAX):
        held = Int(generation)
    def_.priority = -held
    def_.repository = repository_of(state, file, package)
    def_.scope = Optional[GroupScope](_scope_of(group, listed))
    return def_^


def group_services(
    group: GroupName, listed: HostGroup, file: Services, state: GroupState, leaving: List[Leaving]
) -> Services:
    """The services of the group `group`, as `listed` holds it, over the rollout file `file` and the state `state`: its
    packages in the order of its list, then the packages in `leaving` the group does not list, each with the generation
    of its uninstall intent."""
    var defs = List[ServiceDef]()
    for place in range(len(listed.packages)):
        defs.append(def_of(group, listed, file, state, listed.packages[place], place))
    for i in range(len(leaving)):
        var listed_still = False
        for place in range(len(listed.packages)):
            if listed.packages[place] == leaving[i].package:
                listed_still = True
        if not listed_still:
            defs.append(leaving_def(group, listed, file, state, leaving[i].package, leaving[i].generation))
    return Services.from_defs(defs)
