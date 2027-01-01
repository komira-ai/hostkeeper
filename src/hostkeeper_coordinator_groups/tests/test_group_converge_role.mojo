# =============================================================================
# test_group_converge_role.mojo -- the convergence and the release calls of a coordinator that holds no host group.
# =============================================================================
#
# Behaviour of group_converge.rs for a coordinator that places by role, which the Rust tests of the release and convergence
# calls (releases_tests.rs, converge_tests.rs) reach through the same functions and test_group_converge_calls.mojo, over groups,
# does not: the convergence is the service's own, a release is read from the store whatever group is named, and the refusals say
# what they are by their text.
#
# Not ported: nothing; the tests are the ones this package adds for the role-placed case of the calls its groups tests make.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_fleet.converge_types import State
from hostkeeper_coordinator_groups.group_converge import (
    ConvergenceError,
    ReleaseError,
    convergence_in,
    release_verified,
    release_verified_in,
)
from hostkeeper_coordinator_groups.service_set import Setter
from hostkeeper_coordinator_groups.testing import operator
from hostkeeper_coordinator_groups.testing_ci import ci_world, sets_with
from hostkeeper_coordinator_groups.testing_group_farm import native_targets, sorted_text

from hostkeeper_proto.release import TargetList

from hostkeeper_coordinator_groups.testing_host_groups import World


def _set_web(mut world: World, at: String, n: Int) raises:
    _ = sets_with(
        world,
        Setter.of_operator(operator()),
        String('{"service":"web","version":"', at, '"}'),
        Optional[Dict[String, TargetList]](native_targets("web", n)),
    )


def _release_kind(world: World, service: String, version: String) -> Int:
    """The kind of the refusal of the release, or -1 when it is read."""
    try:
        _ = release_verified(world.rig.c, service, version)
    except why:
        return why.kind
    return -1


# Proves: the convergence of a service of a coordinator that holds no group is the service's own: with no desired version it is in
# progress with none named, a set names it, and a service the coordinator does not manage is refused `UNKNOWN_SERVICE`; a group named
# where none is held is not looked for (the request that names one was refused before).
# Catches: a role-placed coordinator whose convergence reads groups it does not have.
def test_the_convergence_of_a_coordinator_that_holds_no_group_is_the_services_own() raises:
    var world = ci_world()
    var seams = world.group_seams()
    var before = convergence_in(world.rig.c, seams, String(), String("web"))
    assert_true(before.state == State.IN_PROGRESS)
    assert_false(Bool(before.desired))

    _set_web(world, "1.0", 1)
    var later = world.group_seams()
    var after = convergence_in(world.rig.c, later, String(), String("web"))
    assert_equal(after.desired.value().as_str(), "1.0")

    var refused = Optional[ConvergenceError]()
    try:
        _ = convergence_in(world.rig.c, later, String(), String("nosuch"))
    except why:
        refused = Optional[ConvergenceError](why^)
    assert_equal(refused.value().kind, ConvergenceError.UNKNOWN_SERVICE)
    assert_equal(String(refused.value()), "no such service")
    var named = convergence_in(world.rig.c, later, String("alpha"), String("web"))
    assert_equal(named.desired.value().as_str(), "1.0")
    assert_equal(String(ConvergenceError(ConvergenceError.NOT_IN_HOST_GROUP)), "the service is not in the host group")


# Proves: the release a version was set with is read for the service whatever group is named when none is held, and a version never
# set with targets is `UNKNOWN`, a service the coordinator does not manage `UNKNOWN_SERVICE`, each refusal by its own text, and
# a group named where none is held is not looked for.
# Catches: a release read for a service nobody runs, one read for a version nobody set, or a refusal said as another.
def test_the_release_of_a_coordinator_that_holds_no_group_is_the_services_own() raises:
    var world = ci_world()
    _set_web(world, "1.0", 1)

    var found = release_verified(world.rig.c, String("web"), String("1.0"))
    assert_true(found.targets.is_object())
    var named = release_verified_in(world.rig.c, String(), String("web"), String("1.0"))
    assert_true(named == found)
    assert_equal(_release_kind(world, "web", "9.0"), ReleaseError.UNKNOWN)
    assert_equal(_release_kind(world, "nosuch", "1.0"), ReleaseError.UNKNOWN_SERVICE)
    assert_equal(String(ReleaseError(ReleaseError.UNKNOWN)), "unknown")
    assert_equal(String(ReleaseError(ReleaseError.UNKNOWN_SERVICE)), "unknown_service")
    assert_equal(String(ReleaseError(ReleaseError.NOT_IN_HOST_GROUP)), "not_in_host_group")

    var named_group = release_verified_in(world.rig.c, String("alpha"), String("web"), String("1.0"))
    assert_true(named_group == found)


# Proves: the names of the hosts a test reads are put in order, whatever order they are given in.
# Catches: a test that reads a set of hosts in the order the fleet happens to hold them.
def test_sorted_text_puts_names_in_order() raises:
    var items = List[String]()
    items.append(String("c"))
    items.append(String("a"))
    items.append(String("b"))
    assert_equal(sorted_text(items^), "a, b, c")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
