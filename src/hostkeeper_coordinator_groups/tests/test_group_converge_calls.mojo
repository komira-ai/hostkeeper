# =============================================================================
# test_group_converge_calls.mojo -- the convergence of a package over host groups: `Releases.Converge`, `GetRelease`, the wait
# and `HostGroups.Get`.
# =============================================================================
#
# Ports of crates/hostkeeper-coordinator/src/group_converge_tests.rs that run over the whole coordinator:
# a_convergence_with_no_group_is_every_groups_that_lists_the_package, a_convergence_that_names_a_group_is_that_groups_alone,
# a_group_with_no_hosts_is_converged, a_pair_with_no_desired_version_is_left_out_of_the_verdict,
# the_write_record_is_the_groups_when_one_group_is_meant, a_release_is_read_for_a_group_that_lists_the_package,
# a_wait_ends_by_the_groups_it_reaches and get_answers_each_packages_convergence_in_the_group.
# The fleet package's test_group_converge.mojo holds several_convergences_are_one_by_the_worst_state_with_everything_kept.
#
# Not ported, for the step that serves them (H11): the end of a_convergence_with_no_group_is_every_groups_that_lists_the_package,
# which reads the convergence through CI's route `GET /v1/convergence` and compares its JSON (the route's `quiet` and `commit`
# fields: the coordinator's transport); and the_status_has_a_service_for_each_pair_of_a_group_and_a_package (`Releases.Status` is the
# status, H11). Differences from the Rust: the wait reads over a parker that says the deadline came as soon as a read does not end
# the wait, since a test has no clock to run down.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true


from hostkeeper_proto.operator import ConvergenceState, WaitOutcome
from hostkeeper_proto.release import TargetList

from hostkeeper_coordinator_fleet.converge_types import Convergence, State
from hostkeeper_coordinator_fleet.testing_releases import targets
from hostkeeper_coordinator_fleet.wait import Parked, Parker, hold_wait, wait_converged
from hostkeeper_coordinator_fleet.waits import WaitRefused

from hostkeeper_coordinator_groups.group_converge import (
    ConvergenceError,
    ReleaseError,
    convergence_in,
    release_verified_in,
    write_record_in,
)
from hostkeeper_coordinator_groups.operator_host_groups import host_groups_get
from hostkeeper_coordinator_groups.testing import caller

from hostkeeper_coordinator_groups.testing_group_farm import (
    deploy_in,
    group_of,
    host_in,
    new_farm,
    pairs,
    seed_updater_halt,
    set_in,
    tell,
)
from hostkeeper_coordinator_groups.testing_host_groups import World, get_of, packages_of


struct StopParker(Parker, Copyable, Movable):
    """A parker that says at once that the deadline came."""

    def __init__(out self):
        pass

    def park(mut self, found: State) -> Parked:
        return Parked(Parked.DEADLINE)


def _two_groups() raises -> World:
    """Two groups that list `web`, a host in each, and `web` set at 2.0 in both."""
    var world = new_farm()
    group_of(world, "alpha", "web")
    group_of(world, "beta", "web")
    host_in(world, "a1", "alpha")
    host_in(world, "b1", "beta")
    deploy_in(world, "", "web", "2.0", 1)
    return world^


def _converge(mut world: World, group: String) raises -> Convergence:
    var seams = world.group_seams()
    try:
        return convergence_in(world.rig.c, seams, group, String("web"))
    except why:
        raise Error("the convergence of ", group, " was refused: ", why.kind)


def _converge_refusal(mut world: World, group: String, service: String) raises -> Int:
    """The kind of the refusal of the convergence, or -1 when it is answered."""
    var seams = world.group_seams()
    try:
        _ = convergence_in(world.rig.c, seams, group, service)
    except why:
        return why.kind
    return -1


def _roles(convergence: Convergence) -> String:
    """The roles of `convergence` as `role:at_desired`, each followed by `;`."""
    var out = String()
    for i in range(len(convergence.roles)):
        out += String(convergence.roles[i].role, ":", convergence.roles[i].at_desired, ";")
    return out^


def _release_refusal(world: World, group: String, service: String, version: String) -> Int:
    """The kind of the refusal of the release, or -1 when it is read."""
    try:
        _ = release_verified_in(world.rig.c, group, service, version)
    except why:
        return why.kind
    return -1


def _wait(mut world: World, group: String, at: String) raises -> Int:
    """How a wait for `at` on `web` in `group` ended."""
    var held = hold_wait(world.rig.c.core, String("web"), group)
    var parker = StopParker()
    var seams = world.group_seams()
    return wait_converged(world.rig.c.core, seams, held, at, parker).outcome.number()


# Proves: with no group named, the convergence of a package is the state of every group that lists it and has a desired version of
# it: in progress while one group's host is behind, converged once every host runs the version, the roles of the answer being the
# groups' names.
# Catches: a convergence read from the rollout file's roles, or only from the first group.
def test_a_convergence_with_no_group_is_every_groups_that_lists_the_package() raises:
    var world = _two_groups()
    _ = tell(world, "a1", pairs(("web", "2.0")))
    _ = tell(world, "b1", pairs(("web", "1.0")))

    var behind = _converge(world, "")
    assert_true(behind.state == State.IN_PROGRESS)
    assert_equal(behind.desired.value().as_str(), "2.0")
    assert_equal(_roles(behind), "alpha:1;")

    _ = tell(world, "b1", pairs(("web", "2.0")))
    var done = _converge(world, "")
    assert_true(done.state == State.CONVERGED)
    assert_equal(_roles(done), "alpha:1;beta:1;")


# Proves: a convergence that names a group is that group's alone: converged while another group that lists the package is behind,
# and naming a group that does not list the package, or one that does not exist, is `not_in_host_group`; a package nothing defines
# is `unknown_service`.
# Catches: a named group answered with the state of every group, or an unknown name read as none.
def test_a_convergence_that_names_a_group_is_that_groups_alone() raises:
    var world = _two_groups()
    group_of(world, "gamma", "db")
    _ = tell(world, "a1", pairs(("web", "2.0")))
    _ = tell(world, "b1", pairs(("web", "1.0")))

    var alpha = _converge(world, "alpha")
    assert_true(alpha.state == State.CONVERGED)
    assert_equal(_roles(alpha), "alpha:1;")
    assert_true(_converge(world, "beta").state == State.IN_PROGRESS)
    host_in(world, "a2", "alpha")
    _ = tell(world, "a2", pairs(("web", "1.0")))
    var half = _converge(world, "alpha")
    assert_true(half.state == State.IN_PROGRESS)
    assert_equal(_roles(half), "alpha:1;")

    var named = List[String]()
    named.append(String("gamma"))
    named.append(String("nowhere"))
    named.append(String("Not A Name"))
    for i in range(len(named)):
        assert_equal(_converge_refusal(world, named[i], "web"), ConvergenceError.NOT_IN_HOST_GROUP, named[i])
    assert_equal(_converge_refusal(world, "", "nobody"), ConvergenceError.UNKNOWN_SERVICE)
    var seams = world.group_seams()
    assert_false(Bool(convergence_in(world.rig.c, seams, String(), String("db")).desired))


# Proves: a group with no hosts is converged, whatever the quiet start says; a group whose enrolled host has not been heard from is
# not, and a group with a host that is behind is not.
# Catches: an empty group that holds `WaitConverged` for good, or an enrolled host nobody has heard of read as no host.
def test_a_group_with_no_hosts_is_converged() raises:
    var world = new_farm()
    group_of(world, "empty", "web")
    group_of(world, "silent", "web")
    host_in(world, "s1", "silent")
    deploy_in(world, "", "web", "2.0", 1)

    assert_true(_converge(world, "empty").state == State.CONVERGED)
    assert_true(_converge(world, "silent").state == State.IN_PROGRESS)
    assert_true(_converge(world, "").state == State.IN_PROGRESS)

    _ = tell(world, "s1", pairs(("web", "2.0")))
    assert_true(_converge(world, "silent").state == State.CONVERGED)
    assert_true(_converge(world, "").state == State.CONVERGED)


# Proves: a pair with no desired version is left out of the answer: a package set in one group only is judged by that group, a
# group that lists it with no desired version answers no desired version and no convergence, and a coordinator that has a halt in
# one group answers `halted`.
# Catches: a group with nothing set holding the other groups' convergence back.
def test_a_pair_with_no_desired_version_is_left_out_of_the_verdict() raises:
    var world = new_farm()
    group_of(world, "alpha", "web")
    group_of(world, "beta", "web")
    host_in(world, "a1", "alpha")
    host_in(world, "b1", "beta")
    deploy_in(world, "alpha", "web", "2.0", 1)
    _ = tell(world, "a1", pairs(("web", "2.0")))
    _ = tell(world, "b1", pairs(("web", "1.0")))

    var all = _converge(world, "")
    assert_true(all.state == State.CONVERGED)
    assert_equal(_roles(all), "alpha:1;")
    var beta = _converge(world, "beta")
    assert_true(beta.state == State.IN_PROGRESS)
    assert_false(Bool(beta.desired))

    seed_updater_halt(world, "alpha", "web", "a1", "2.0")
    var halted = _converge(world, "")
    assert_true(halted.state == State.HALTED)
    assert_equal(halted.halt.value().node_id, "a1")


# Proves: the record of the answer is the group's own: a named group answers its generation, no group answers the record of the
# only group with a desired version and none when two have one.
# Catches: the legacy service's record shown for a group.
def test_the_write_record_is_the_groups_when_one_group_is_meant() raises:
    var world = _two_groups()

    assert_equal(Int(write_record_in(world.rig.c, "alpha", "web").value().generation), 1)
    assert_false(Bool(write_record_in(world.rig.c, "", "web")))
    group_of(world, "solo", "web")
    deploy_in(world, "solo", "web", "3.0", 2)
    deploy_in(world, "solo", "web", "4.0", 3)
    _ = world.put("alpha", packages_of("hostkeeper"), Optional[UInt64](UInt64(1)))
    _ = world.put("beta", packages_of("hostkeeper"), Optional[UInt64](UInt64(1)))
    assert_equal(Int(write_record_in(world.rig.c, "", "web").value().generation), 2)
    assert_false(Bool(write_record_in(world.rig.c, "nowhere", "web")))


# Proves: `GetRelease` reads the package's release for a group that lists the package and for no group, refuses a group that does
# not list it or does not exist as `not_in_host_group`, and answers `unknown_service` and `release_unknown` as it did.
# Catches: a release looked up per group, or a package a group does not list read through it.
def test_a_release_is_read_for_a_group_that_lists_the_package() raises:
    var world = new_farm()
    group_of(world, "alpha", "db")
    group_of(world, "beta", "web")
    _ = set_in(world, "", '{"service":"db","version":"2.0"}', Optional[Dict[String, TargetList]](targets("db")))

    var lists = List[String]()
    lists.append(String(""))
    lists.append(String("alpha"))
    for i in range(len(lists)):
        assert_equal(_release_refusal(world, lists[i], "db", "2.0"), -1, lists[i])
        assert_equal(_release_refusal(world, lists[i], "db", "3.0"), ReleaseError.UNKNOWN, lists[i])
    var others = List[String]()
    others.append(String("beta"))
    others.append(String("nowhere"))
    for i in range(len(others)):
        assert_equal(_release_refusal(world, others[i], "db", "2.0"), ReleaseError.NOT_IN_HOST_GROUP, others[i])
    assert_equal(_release_refusal(world, "", "nobody", "2.0"), ReleaseError.UNKNOWN_SERVICE)


# Proves: a wait with no group ends `no_desired` at once when no group has a desired version of the package, `converged` when
# every group is, `superseded` when a group wants another version than the caller's, `halted` when one is halted, and at its
# deadline when one is behind; a wait that names a group reads that group alone, and one for a group that does not list the
# package is refused.
# Catches: a wait on a package nothing sets that is held to its deadline, or one that ends before every group has the version.
def test_a_wait_ends_by_the_groups_it_reaches() raises:
    var world = new_farm()
    group_of(world, "alpha", "web")
    group_of(world, "beta", "web")
    host_in(world, "a1", "alpha")
    host_in(world, "b1", "beta")

    assert_equal(_wait(world, "", "2.0"), WaitOutcome.WAIT_OUTCOME_NO_DESIRED)
    assert_equal(_wait(world, "alpha", "2.0"), WaitOutcome.WAIT_OUTCOME_NO_DESIRED)

    deploy_in(world, "", "web", "2.0", 1)
    _ = tell(world, "a1", pairs(("web", "2.0")))
    _ = tell(world, "b1", pairs(("web", "1.0")))
    assert_equal(_wait(world, "", "2.0"), WaitOutcome.WAIT_OUTCOME_DEADLINE)
    assert_equal(_wait(world, "alpha", "2.0"), WaitOutcome.WAIT_OUTCOME_CONVERGED)
    assert_equal(_wait(world, "beta", "2.0"), WaitOutcome.WAIT_OUTCOME_DEADLINE)

    _ = tell(world, "b1", pairs(("web", "2.0")))
    assert_equal(_wait(world, "", "2.0"), WaitOutcome.WAIT_OUTCOME_CONVERGED)

    deploy_in(world, "beta", "web", "3.0", 2)
    var held = hold_wait(world.rig.c.core, String("web"), String())
    var parker = StopParker()
    var seams = world.group_seams()
    var superseded = wait_converged(world.rig.c.core, seams, held, "2.0", parker)
    assert_equal(superseded.outcome.number(), WaitOutcome.WAIT_OUTCOME_SUPERSEDED)
    assert_equal(superseded.convergence.desired.value().as_str(), "3.0")
    assert_equal(_wait(world, "alpha", "2.0"), WaitOutcome.WAIT_OUTCOME_CONVERGED)

    seed_updater_halt(world, "alpha", "web", "a1", "2.0")
    assert_equal(_wait(world, "alpha", "2.0"), WaitOutcome.WAIT_OUTCOME_HALTED)

    group_of(world, "gamma", "db")
    var refused = -1
    try:
        _ = hold_wait(world.rig.c.core, String("web"), String("gamma"))
    except why:
        refused = why.kind
    assert_equal(refused, WaitRefused.NOT_IN_HOST_GROUP)
    refused = -1
    try:
        _ = hold_wait(world.rig.c.core, String("nobody"), String())
    except why:
        refused = why.kind
    assert_equal(refused, WaitRefused.UNKNOWN_SERVICE)


# Proves: `HostGroups.Get` answers each package's convergence as `Converge` does for the group: the desired version and the state
# with the group's name as the role, none for a package with no desired version, and the empty group's converged.
# Catches: the empty convergence a group's package was answered before it was filled in.
def test_get_answers_each_packages_convergence_in_the_group() raises:
    var world = new_farm()
    group_of(world, "alpha", "web", "db")
    group_of(world, "empty", "web")
    host_in(world, "a1", "alpha")
    deploy_in(world, "", "web", "2.0", 1)
    _ = tell(world, "a1", pairs(("web", "2.0")))

    var alpha = host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of("alpha", 0, "")).host_group.value().packages.copy()
    var web = Optional[Int]()
    var db = Optional[Int]()
    for i in range(len(alpha)):
        if alpha[i].package == "web":
            web = Optional[Int](i)
        if alpha[i].package == "db":
            db = Optional[Int](i)
    var web_state = alpha[web.value()].convergence.value().copy()
    assert_equal(web_state.desired.value(), "2.0")
    assert_equal(web_state.state.number(), ConvergenceState.CONVERGENCE_STATE_CONVERGED)
    assert_equal(len(web_state.roles), 1)
    assert_equal(web_state.roles[0].role, "alpha")
    assert_equal(Int(web_state.roles[0].at_desired), 1)
    var db_state = alpha[db.value()].convergence.value().copy()
    assert_false(Bool(db_state.desired))
    assert_equal(db_state.state.number(), ConvergenceState.CONVERGENCE_STATE_IN_PROGRESS)
    var empty = host_groups_get(world.rig.c, world.seams, world.enrolled, caller(), get_of("empty", 0, "")).host_group.value().packages.copy()
    assert_equal(empty[1].convergence.value().state.number(), ConvergenceState.CONVERGENCE_STATE_CONVERGED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
