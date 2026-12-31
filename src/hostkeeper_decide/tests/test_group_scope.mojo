# =============================================================================
# test_group_scope.mojo -- the services a host group's hosts are decided over: group_scope.mojo.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/group_scope.rs has no unit test of its own in that crate (its pure
# functions are held through the farm tests of the decision by group). These tests hold each function by its
# behaviour, as the Rust code does it on main: `higher` (the higher of two minimum versions), `repository_of` (the one
# set, else the rollout file's, else the default), `def_of` (a package of the group, its priority counted from the end
# of the list, made from the group's policy, the rollout file's definition and the group's own minimum version),
# `package_def` (a package at its first place, none for one not listed), `leaving_def` (a package the group lists no
# longer: no role, the priority of minus its generation) and `group_services` (the listed packages then the leaving
# ones, a later definition of a name replacing an earlier).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Version

from hostkeeper_decide.consts import DEFAULT_REPOSITORY, MAX_COUNT
from hostkeeper_decide.group_scope import (
    GroupPolicy,
    GroupState,
    HostGroup,
    Leaving,
    def_of,
    group_services,
    higher,
    leaving_def,
    package_def,
    repository_of,
)
from hostkeeper_decide.plan import Advance, Plan, Share, StageDef
from hostkeeper_decide.services import ServiceDef, Services
from hostkeeper_decide.settings import (
    Canary,
    DeferBackoff,
    FailedHosts,
    FailThreshold,
    GroupName,
    Rollback,
    VersionScheme,
)

comptime I32_MAX: Int = 2147483647


def _group() raises -> GroupName:
    return GroupName.parse("rack-a")


def _packages(text: String) -> List[String]:
    """The packages named in `text`, separated by one space, in order."""
    var out = List[String]()
    for part in text.split(" "):
        out.append(String(part))
    return out^


def _policy() raises -> GroupPolicy:
    """A policy that names every key the definitions read, at a value that is not the default."""
    var policy = GroupPolicy()
    var stages = List[StageDef]()
    stages.append(StageDef(Share.percent(50), Advance.MANUAL))
    stages.append(StageDef(Share.percent(100), Advance.AUTO))
    policy.plan = Plan.of_defs(stages^)
    policy.canary = Optional[Canary](Canary(2))
    policy.bake_beats = 3
    policy.rollback = Rollback.AUTOMATIC
    policy.rollback_after_failed = FailThreshold(40, 3)
    policy.failed_hosts = FailedHosts.STOP
    policy.defer_backoff = DeferBackoff(10, 3, 100)
    policy.max_updating = 7
    policy.live_rollouts = Optional[Int](2)
    policy.self_heal_paused = True
    return policy^


def _listed(var packages: List[String]) raises -> HostGroup:
    """A group that lists `packages` and has the policy of `_policy`."""
    return HostGroup(packages^, _policy())


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _file_with(name: String, min_version: String, repository: String) raises -> Services:
    """A rollout file of one service `name` that runs on `daemon`, with the minimum version `min_version` (none when
    empty) and the repository `repository` (the default when empty)."""
    var roles = List[String]()
    roles.append("daemon")
    var def_ = ServiceDef(name, roles^)
    if min_version != "":
        def_.min_version = Optional[Version](_version(min_version))
    if repository != "":
        def_.repository = repository.copy()
    var defs = List[ServiceDef]()
    defs.append(def_^)
    return Services.from_defs(defs)


def _min_text(def_: ServiceDef) -> String:
    """The minimum version of `def_` as text, `none` for none."""
    if def_.min_version:
        return def_.min_version.value().as_str()
    return String("none")


def _count_of(live_rollouts: Optional[Int]) -> Int:
    """The live-rollouts limit as a number, -1 for none."""
    if live_rollouts:
        return live_rollouts.value()
    return -1


def _higher(a: String, b: String) raises -> String:
    """`higher` of the versions `a` and `b` (empty for none), as text, `none` for none."""
    var left = Optional[Version]()
    if a != "":
        left = Optional[Version](_version(a))
    var right = Optional[Version]()
    if b != "":
        right = Optional[Version](_version(b))
    var out = higher(left, right)
    if out:
        return out.value().as_str()
    return String("none")


def test_higher_is_the_greater_of_two_minimum_versions() raises:
    # Proves: higher gives the greater of two versions whichever side it is on (2.0 over 1.0 and 1.0 under 2.0), ordered
    # by number (10.0 over 9.0), either one when they are equal, and the one that is there when the other is none; none
    # when both are. Catches a pick of the left one always, a text comparison of versions, and a lone value dropped.
    assert_equal(_higher("2.0", "1.0"), "2.0")
    assert_equal(_higher("1.0", "2.0"), "2.0")
    assert_equal(_higher("9.0", "10.0"), "10.0")
    assert_equal(_higher("10.0", "9.0"), "10.0")
    assert_equal(_higher("1.5", "1.5"), "1.5")
    assert_equal(_higher("1.0", ""), "1.0")
    assert_equal(_higher("", "1.0"), "1.0")
    assert_equal(_higher("", ""), "none")


def test_repository_of_is_the_one_set_else_the_rollout_files_else_the_default() raises:
    # Proves: a repository set for the package wins over the rollout file's definition of it; with none set the file's
    # definition gives its repository; a package neither sets nor the file defines is in the default repository.
    # Catches a rollout file that wins over what an operator set, and a package with no definition that has no
    # repository.
    var file = _file_with("web", "", "from-file")
    var state = GroupState()
    state.repositories.put("web", "set-by-operator")
    assert_equal(repository_of(state, file, "web"), "set-by-operator")
    assert_equal(repository_of(GroupState(), file, "web"), "from-file")
    assert_equal(repository_of(GroupState(), file, "other"), String(DEFAULT_REPOSITORY))
    assert_equal(repository_of(state, Services(), "web"), "set-by-operator")
    assert_equal(repository_of(GroupState(), Services(), "web"), String(DEFAULT_REPOSITORY))


def test_def_of_makes_the_definition_of_a_package_from_the_group_and_its_policy() raises:
    # Proves: the definition of the package at place 1 of three is named for it, runs on the role of the group's name
    # alone, has no selector, takes every key of the policy (plan, canary, bake beats, rollback and its threshold,
    # defer backoff), and carries the group's scope: the group, the live-rollouts limit, max_updating, the failed-hosts
    # rule and the self-heal pause of the policy; with no minimum version, the default repository and the semver
    # scheme. Catches a key of the policy that the definition does not take, and a scope of another group.
    var group = _group()
    var listed = _listed(_packages("a b c"))
    var made = def_of(group, listed, Services(), GroupState(), "b", 1)
    assert_equal(made.name, "b")
    assert_equal(len(made.roles), 1)
    assert_true(made.roles.contains("rack-a"))
    assert_false(Bool(made.selector))
    assert_equal(made.bake_beats, 3)
    assert_true(Bool(made.canary))
    assert_equal(made.canary.value().count, 2)
    assert_true(made.plan == listed.policy.plan)
    assert_true(made.rollback == Rollback.AUTOMATIC)
    assert_true(made.rollback_after_failed == FailThreshold(40, 3))
    assert_true(made.defer_backoff == DeferBackoff(10, 3, 100))
    assert_equal(_min_text(made), "none")
    assert_equal(made.repository, String(DEFAULT_REPOSITORY))
    assert_true(made.version_scheme == VersionScheme.SEMVER)
    assert_true(Bool(made.scope))
    assert_true(made.scope.value().group == group)
    assert_equal(_count_of(made.scope.value().live_rollouts), 2)
    assert_equal(made.scope.value().max_updating, 7)
    assert_true(made.scope.value().failed_hosts == FailedHosts.STOP)
    assert_true(made.scope.value().self_heal_paused)
    assert_true(Bool(made.group()))
    assert_true(made.group().value() == group)


def test_def_of_of_a_group_that_names_no_policy_takes_the_defaults() raises:
    # Proves: a group with the default policy makes a definition with the default plan, no canary, no bake, a manual
    # rollback, the default threshold and backoff, no live-rollouts limit, the largest max_updating, hosts that continue
    # past a failed one and no self-heal pause. Catches a default that differs from the Rust policy's default.
    var listed = HostGroup(_packages("a"), GroupPolicy())
    var made = def_of(_group(), listed, Services(), GroupState(), "a", 0)
    assert_true(made.plan == Plan())
    assert_false(Bool(made.canary))
    assert_equal(made.bake_beats, 0)
    assert_true(made.rollback == Rollback.MANUAL)
    assert_true(made.rollback_after_failed == FailThreshold.default())
    assert_true(made.defer_backoff == DeferBackoff.default())
    assert_equal(_count_of(made.scope.value().live_rollouts), -1)
    assert_equal(made.scope.value().max_updating, MAX_COUNT)
    assert_true(made.scope.value().failed_hosts == FailedHosts.CONTINUE)
    assert_false(made.scope.value().self_heal_paused)


def test_def_of_priority_falls_with_the_place_in_the_list() raises:
    # Proves: the priority of a package is the length of the group's list less its place, so the first of four has 4 and
    # the last has 1: the earlier in the list, the higher, and no package has a priority of 0 or less. Catches a
    # priority counted from the front, and one off by one.
    var listed = _listed(_packages("a b c d"))
    var group = _group()
    var want = 4
    var names = listed.packages.copy()
    for place in range(len(names)):
        var made = def_of(group, listed, Services(), GroupState(), names[place], place)
        assert_equal(made.priority, want - place, names[place])
    assert_equal(def_of(group, listed, Services(), GroupState(), "d", 3).priority, 1)


def test_def_of_takes_the_higher_minimum_version_of_the_file_and_the_group() raises:
    # Proves: the minimum version of the definition is the higher of the rollout file's definition of the package and
    # the group's own: the group's 2.0 over the file's 1.5, the file's 1.5 over the group's 1.0, each alone when the
    # other is none, none when both are. A package the file does not define has only the group's. Catches a floor taken
    # from one side alone, which lets a group go below the file's.
    var group = _group()
    var listed = _listed(_packages("web"))
    var file = _file_with("web", "1.5", "")
    var raised = GroupState()
    raised.min_versions.put("web", _version("2.0"))
    var lower = GroupState()
    lower.min_versions.put("web", _version("1.0"))
    assert_equal(_min_text(def_of(group, listed, file, raised, "web", 0)), "2.0")
    assert_equal(_min_text(def_of(group, listed, file, lower, "web", 0)), "1.5")
    assert_equal(_min_text(def_of(group, listed, file, GroupState(), "web", 0)), "1.5")
    assert_equal(_min_text(def_of(group, listed, Services(), raised, "web", 0)), "2.0")
    assert_equal(_min_text(def_of(group, listed, Services(), GroupState(), "web", 0)), "none")
    assert_equal(_min_text(def_of(group, listed, _file_with("web", "", ""), GroupState(), "web", 0)), "none")


def test_def_of_takes_the_repository_the_state_sets_over_the_files() raises:
    # Proves: the repository of a definition is the one set for the package, else the rollout file's, else the default.
    # Catches a definition made with the default repository for a package the file puts in another.
    var group = _group()
    var listed = _listed(_packages("web"))
    var set = GroupState()
    set.repositories.put("web", "set-by-operator")
    var file = _file_with("web", "", "from-file")
    assert_equal(def_of(group, listed, file, set, "web", 0).repository, "set-by-operator")
    assert_equal(def_of(group, listed, file, GroupState(), "web", 0).repository, "from-file")
    assert_equal(def_of(group, listed, Services(), GroupState(), "web", 0).repository, String(DEFAULT_REPOSITORY))


def test_package_def_is_the_definition_of_a_listed_package_at_its_place() raises:
    # Proves: package_def of a package the group lists is the definition def_of makes at its place (the second of three
    # has priority 2 and the group's policy), and of one it does not list, or of any package of an empty list, is none.
    # Catches a definition made for a package the group does not list, and a place counted from the wrong end.
    var group = _group()
    var listed = _listed(_packages("a b c"))
    var found = package_def(group, listed, Services(), GroupState(), "b")
    assert_true(Bool(found))
    assert_equal(found.value().name, "b")
    assert_equal(found.value().priority, 2)
    assert_equal(found.value().bake_beats, 3)
    assert_true(found.value().roles.contains("rack-a"))
    assert_false(Bool(package_def(group, listed, Services(), GroupState(), "z")))
    assert_false(Bool(package_def(group, _listed(List[String]()), Services(), GroupState(), "a")))


def test_package_def_of_a_package_listed_twice_is_at_its_first_place() raises:
    # Proves: a package listed twice has the definition of its first place: in [a, b, a] the package a has priority 3,
    # not 1. Catches a lookup of the last place.
    var listed = _listed(_packages("a b a"))
    var found = package_def(_group(), listed, Services(), GroupState(), "a")
    assert_true(Bool(found))
    assert_equal(found.value().priority, 3)


def test_leaving_def_runs_on_no_role_and_takes_nothing_of_the_policy_but_its_scope() raises:
    # Proves: the definition of a package the group lists no longer runs on no role, has no selector, no canary, no
    # bake, the default plan, a manual rollback, the default threshold and backoff and no minimum version (though the
    # file defines one and the group set one), whatever the policy says; its scope is the group's, with the policy's
    # live-rollouts limit, max_updating, failed-hosts rule and self-heal pause; its repository is the one set for it.
    # Catches a leaving package that keeps the policy's rollback or plan, one that a host is assigned, and a scope that
    # drops the policy's limits.
    var group = _group()
    var listed = _listed(_packages("a"))
    var file = _file_with("old", "1.5", "from-file")
    var state = GroupState()
    state.min_versions.put("old", _version("2.0"))
    var made = leaving_def(group, listed, file, state, "old", UInt64(4))
    assert_equal(made.name, "old")
    assert_equal(len(made.roles), 0)
    assert_false(Bool(made.selector))
    assert_equal(made.bake_beats, 0)
    assert_false(Bool(made.canary))
    assert_true(made.plan == Plan())
    assert_true(made.rollback == Rollback.MANUAL)
    assert_true(made.rollback_after_failed == FailThreshold.default())
    assert_true(made.defer_backoff == DeferBackoff.default())
    assert_equal(_min_text(made), "none")
    assert_equal(made.repository, "from-file")
    assert_true(made.version_scheme == VersionScheme.SEMVER)
    assert_true(Bool(made.scope))
    assert_true(made.scope.value().group == group)
    assert_equal(_count_of(made.scope.value().live_rollouts), 2)
    assert_equal(made.scope.value().max_updating, 7)
    assert_true(made.scope.value().failed_hosts == FailedHosts.STOP)
    assert_true(made.scope.value().self_heal_paused)


def test_leaving_def_priority_is_minus_its_generation_clamped_at_minus_i32_max() raises:
    # Proves: the priority of a leaving package is minus the generation of the host's uninstall intent (0 for 0, -1 for
    # 1, -2 for 2: the lowest generation is offered first), and a generation that does not fit 32 bits counts as
    # 2147483647, so the priority is -2147483647 for 2147483647, for 2147483648 and for the largest generation.
    # Catches a priority that wraps or goes positive for a large generation, and one counted from the wrong sign.
    var group = _group()
    var listed = _listed(_packages("a"))
    var file = Services()
    var state = GroupState()
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64(0)).priority, 0)
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64(1)).priority, -1)
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64(2)).priority, -2)
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64(I32_MAX)).priority, -I32_MAX)
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64(I32_MAX) + 1).priority, -I32_MAX)
    assert_equal(leaving_def(group, listed, file, state, "x", UInt64.max).priority, -I32_MAX)


def test_group_services_lists_the_packages_in_order_then_the_leaving_ones() raises:
    # Proves: the services of a group are the packages it lists, each with its place's priority (3, 2, 1) and the
    # group's role, and then the leaving packages with no role and the priority of minus their generation; offered by
    # priority, the listed packages come first in the order of the list, then the leaving ones, the lowest generation
    # first; and the services are those of the group. Catches a leaving package offered before a listed one, the
    # higher generation offered first, and a leaving package that holds a role.
    var group = _group()
    var listed = _listed(_packages("a b c"))
    var leaving = List[Leaving]()
    leaving.append(Leaving("x", UInt64(2)))
    leaving.append(Leaving("y", UInt64(1)))
    var services = group_services(group, listed, Services(), GroupState(), leaving)
    assert_equal(len(services), 5)
    var a = services.get("a").value().copy()
    var b = services.get("b").value().copy()
    var c = services.get("c").value().copy()
    var x = services.get("x").value().copy()
    var y = services.get("y").value().copy()
    assert_equal(a.priority, 3)
    assert_equal(b.priority, 2)
    assert_equal(c.priority, 1)
    assert_equal(y.priority, -1)
    assert_equal(x.priority, -2)
    assert_true(a.priority > b.priority and b.priority > c.priority)
    assert_true(c.priority > y.priority and y.priority > x.priority)
    assert_true(a.roles.contains("rack-a"))
    assert_equal(len(x.roles), 0)
    assert_equal(len(y.roles), 0)
    assert_true(Bool(services.group()))
    assert_true(services.group().value() == group)


def test_group_services_leaves_out_a_leaving_package_the_group_lists() raises:
    # Proves: a package in the leaving list that the group lists is the listed package's definition (its place's
    # priority and the group's role), not a leaving one, and adds no service. Catches a package that is both listed and
    # leaving losing its role.
    var listed = _listed(_packages("a b"))
    var leaving = List[Leaving]()
    leaving.append(Leaving("a", UInt64(9)))
    var services = group_services(_group(), listed, Services(), GroupState(), leaving)
    assert_equal(len(services), 2)
    var a = services.get("a").value().copy()
    assert_equal(a.priority, 2)
    assert_true(a.roles.contains("rack-a"))


def test_group_services_last_duplicate_wins() raises:
    # Proves: a package listed twice is one service with the definition of its last place (in [a, b, a] the package a
    # has priority 1 and b has 2), and a package leaving twice is one service with the priority of its last entry
    # (generation 3 then 1 is -1). Catches a first duplicate that wins, and a duplicate that adds a service.
    var listed = _listed(_packages("a b a"))
    var leaving = List[Leaving]()
    leaving.append(Leaving("x", UInt64(3)))
    leaving.append(Leaving("x", UInt64(1)))
    var services = group_services(_group(), listed, Services(), GroupState(), leaving)
    assert_equal(len(services), 3)
    assert_equal(services.get("a").value().priority, 1)
    assert_equal(services.get("b").value().priority, 2)
    assert_equal(services.get("x").value().priority, -1)


def test_group_services_of_an_empty_group_has_only_the_leaving_packages() raises:
    # Proves: a group that lists nothing and has nothing leaving has no service, and one that lists nothing with a
    # package leaving has that package alone, on no role. Catches a service made out of nothing.
    var empty = _listed(List[String]())
    var none = group_services(_group(), empty, Services(), GroupState(), List[Leaving]())
    assert_equal(len(none), 0)
    assert_false(Bool(none.group()))
    var leaving = List[Leaving]()
    leaving.append(Leaving("x", UInt64(1)))
    var only = group_services(_group(), empty, Services(), GroupState(), leaving)
    assert_equal(len(only), 1)
    assert_equal(len(only.get("x").value().roles), 0)


def test_group_services_takes_the_file_and_the_state_into_each_definition() raises:
    # Proves: each definition of the services is made over the rollout file and the state: the listed package takes the
    # higher of the file's floor and the group's, and the repository set; the leaving package takes the repository the
    # file gives it and no floor. Catches a services list that is made without the file or the state.
    var listed = _listed(_packages("web"))
    var file = _file_with("web", "1.5", "from-file")
    var state = GroupState()
    state.min_versions.put("web", _version("2.0"))
    state.repositories.put("old", "set-by-operator")
    var leaving = List[Leaving]()
    leaving.append(Leaving("old", UInt64(1)))
    var services = group_services(_group(), listed, file, state, leaving)
    assert_equal(_min_text(services.get("web").value()), "2.0")
    assert_equal(services.get("web").value().repository, "from-file")
    assert_equal(services.get("old").value().repository, "set-by-operator")
    assert_equal(_min_text(services.get("old").value()), "none")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
