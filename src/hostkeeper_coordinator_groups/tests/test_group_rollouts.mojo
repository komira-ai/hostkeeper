# =============================================================================
# test_group_rollouts.mojo -- `Rollouts.Pause` and `Rollouts.Resume` once the coordinator holds host groups.
# =============================================================================
#
# The port of the pause and resume tests of crates/hostkeeper-coordinator/src/group_calls_tests.rs: a pause that names no group
# pauses each group that lists the package, a paused group orders nothing while another goes on, a resume or an advance without a
# group needs exactly one group to list the package, the calls check their request first, and a resume the store cannot write
# changes nothing. test_group_advance.mojo ports the advance.
#
# Ported: a_pause_without_a_group_pauses_each_group_that_lists_the_package,
# a_paused_group_orders_nothing_and_another_group_goes_on, a_resume_without_a_group_needs_exactly_one_group_to_list_the_package,
# the_calls_of_a_plan_check_their_request_first and, as a_resume_and_a_clear_the_store_cannot_write_change_nothing, the resume and
# the clear of the halts of a_change_that_cannot_be_written_is_refused_and_changes_nothing (its minimum version is
# test_group_assign.mojo's).
#
# Not ported: nothing of these tests. Differences from the Rust: the world's `state()` compares the desired state, the operations
# state and the enrolled hosts' records, where the Rust farm's does the same over its files.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.rollouts import AdvanceRequest, PauseRequest, PauseResponse, ResumeRequest, ResumeResponse, RolloutsRefusal

from hostkeeper_coordinator_store.host_groups import GroupName

from hostkeeper_coordinator_fleet.rollouts_calls import RolloutsRefused
from hostkeeper_coordinator_fleet.testing import web_db_services

from hostkeeper_coordinator_groups.group_rollouts import rollout_advance, rollout_pause, rollout_resume
from hostkeeper_coordinator_groups.operate import OperateError
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_farm import clear_web_halt, halt_web
from hostkeeper_coordinator_groups.testing_host_groups import NONE, SELF, World, packages_of

comptime _R = RolloutsRefusal


def _on(*specs: String) -> List[Tuple[String, String]]:
    var out = List[Tuple[String, String]]()
    for spec in specs:
        var at = String(spec).find("@").or_else(-1)
        out.append((String(String(spec)[byte = 0:at]), String(String(spec)[byte = at + 1 :])))
    return out^


def _farm() raises -> World:
    """Alpha (a1, a2) and beta (b1) list `web`, and alpha lists `cfg` as well; gamma (c1) lists `db`. `web` 1.0 is desired in
    alpha and beta, and every host runs it."""
    var world = World()
    world.rig.c.core.services = web_db_services()
    _ = world.put("alpha", packages_of(SELF, "web", "cfg"))
    _ = world.put("beta", packages_of(SELF, "web"))
    _ = world.put("gamma", packages_of(SELF, "db"))
    world.host("a1", "alpha")
    world.host("a2", "alpha")
    world.host("b1", "beta")
    world.host("c1", "gamma")
    world.deploy("", "web", "1.0", 1)
    world.deploy("alpha", "cfg", "1.0", 5)
    world.deploy("gamma", "db", "1.0", 6)
    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("a2", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("b1", _on("web@1.0")), "")
    assert_equal(world.told("c1", _on("db@1.0")), "")
    return world^


def _pause(mut world: World, service: String, host_group: String, reason: String = "night") raises RolloutsRefused -> PauseResponse:
    return rollout_pause(world.rig.c, world.seams, caller(), PauseRequest(service.copy(), reason.copy(), host_group.copy()))


def _resume(mut world: World, service: String, host_group: String, reason: String = "morning") raises RolloutsRefused -> ResumeResponse:
    return rollout_resume(world.rig.c, world.seams, caller(), ResumeRequest(service.copy(), reason.copy(), host_group.copy()))


def _pause_refusal(mut world: World, service: String, host_group: String, reason: String = "night") -> Int:
    try:
        _ = _pause(world, service, host_group, reason)
    except why:
        return why.refusal.value
    return NONE


def _resume_refusal(mut world: World, service: String, host_group: String, reason: String = "morning") -> Int:
    try:
        _ = _resume(world, service, host_group, reason)
    except why:
        return why.refusal.value
    return NONE


def _advance_refusal(mut world: World, service: String, host_group: String, reason: String = "looks fine") -> Int:
    try:
        _ = rollout_advance(
            world.rig.c, world.seams, caller(), AdvanceRequest(service.copy(), reason.copy(), host_group.copy())
        )
    except why:
        return why.refusal.value
    return NONE


def _paused(world: World, name: String, package: String) -> Bool:
    var held = world.ops().rollout_in(Optional[GroupName](GroupName(_checked=name)), package)
    return Bool(held) and Bool(held.value().paused)


def _entries(world: World, skip: Int) raises -> String:
    """The actions of the entries past the first `skip`, each with its group, as `rollout_pause@alpha;`."""
    var out = String()
    var all = world.audit_after(skip)
    for i in range(len(all)):
        out += all[i].action + "@" + all[i].host_group.or_else("") + ";"
    return out^


# Proves: a pause that names no group pauses the plan of the package in every group that lists it, in one change, with one audit
# entry for each naming its group, and not the plan of a group that does not list it; a second pause is `already_paused` and one
# that finds only some groups paused pauses the rest; the answer holds the first entry and the plan of its group.
# Catches: a pause that stops one group, the package alone, or every group including those that do not run it.
def test_a_pause_without_a_group_pauses_each_group_that_lists_the_package() raises:
    """A pause without a group pauses each group that lists the package."""
    var world = _farm()
    var audited = len(world.audit())

    var done = _pause(world, "web", "")

    assert_true(_paused(world, "alpha", "web") and _paused(world, "beta", "web"))
    assert_false(_paused(world, "gamma", "web") or _paused(world, "alpha", "cfg"))
    assert_equal(_entries(world, audited), "rollout_pause@alpha;rollout_pause@beta;")
    assert_equal(done.entry.value().host_group.value(), "alpha")
    assert_equal(done.plan.value().host_group, "alpha")
    assert_equal(_pause_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_ALREADY_PAUSED)

    _ = _resume(world, "web", "beta")
    audited = len(world.audit())
    _ = _pause(world, "web", "")
    assert_equal(_entries(world, audited), "rollout_pause@beta;")


# Proves: a paused plan of one group orders its hosts nothing while the plan of another group that lists the package goes on, and
# resuming the group's plan orders them again.
# Catches: a pause that holds every group's plan, or none.
def test_a_paused_group_orders_nothing_and_another_group_goes_on() raises:
    """A paused group orders nothing and another group goes on."""
    var world = _farm()
    world.deploy("", "web", "2.0", 2)
    _ = _pause(world, "web", "alpha")

    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "")
    assert_equal(world.told("b1", _on("web@1.0")), "update web")

    _ = _resume(world, "web", "alpha")
    assert_equal(world.told("a1", _on("web@1.0", "cfg@1.0")), "update web")


# Proves: a resume or an advance without a group acts on the one group that lists the package and is `ambiguous_host_group` for a
# package more than one lists; a group that does not exist, does not list the package or a package no group lists, are
# `not_in_host_group`; a name that is no group name is `invalid_request`; resuming a plan that is not paused is `not_paused`.
# Catches: a resume without a group that resumes every group, or the first.
def test_a_resume_without_a_group_needs_exactly_one_group_to_list_the_package() raises:
    """A resume without a group needs exactly one group to list the package."""
    var world = _farm()
    _ = _pause(world, "web", "")
    _ = _pause(world, "cfg", "")
    var before = world.state()

    assert_equal(_resume_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP)
    assert_equal(_advance_refusal(world, "web", ""), _R.ROLLOUTS_REFUSAL_AMBIGUOUS_HOST_GROUP)
    var named = List[String]()
    named.append(String("nothing"))
    named.append(String("gamma"))
    for i in range(len(named)):
        assert_equal(_resume_refusal(world, "web", named[i]), _R.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
        assert_equal(_advance_refusal(world, "web", named[i]), _R.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
        assert_equal(_pause_refusal(world, "web", named[i]), _R.ROLLOUTS_REFUSAL_NOT_IN_HOST_GROUP)
    assert_equal(_resume_refusal(world, "web", "Bad Name"), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_pause_refusal(world, "web", "Bad Name"), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_advance_refusal(world, "web", "Bad Name"), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_resume_refusal(world, "nothing", ""), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    assert_true(world.state().same(before))

    var done = _resume(world, "cfg", "")
    assert_equal(done.entry.value().host_group.value(), "alpha")
    assert_true(not _paused(world, "alpha", "cfg") and _paused(world, "alpha", "web"))
    assert_equal(_resume_refusal(world, "cfg", ""), _R.ROLLOUTS_REFUSAL_NOT_PAUSED)


# Proves: the calls of a plan refuse a request with a bad reason or for a package nothing defines before they act, and an advance of
# a plan that does not wait is `not_waiting`.
# Catches: a call that acts before it has checked its request.
def test_the_calls_of_a_plan_check_their_request_first() raises:
    """The calls of a plan check their request first."""
    var world = _farm()
    var before = world.state()
    assert_equal(_pause_refusal(world, "web", "", " "), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_resume_refusal(world, "web", "", " "), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_advance_refusal(world, "web", "", " "), _R.ROLLOUTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_pause_refusal(world, "nothing", ""), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_advance_refusal(world, "nothing", ""), _R.ROLLOUTS_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_advance_refusal(world, "cfg", ""), _R.ROLLOUTS_REFUSAL_NOT_WAITING)
    assert_equal(_advance_refusal(world, "db", ""), _R.ROLLOUTS_REFUSAL_NOT_WAITING)
    assert_true(world.state().same(before))


# Proves: a resume that cannot be written is refused `store_failed` and, as the clear of the halts, changes nothing, and both are
# made once the store takes writes again.
# Catches: a change made in memory that storage does not hold, which a restart would lose.
def test_a_resume_and_a_clear_the_store_cannot_write_change_nothing() raises:
    """A resume and a clear the store cannot write change nothing."""
    var world = _farm()
    _ = _pause(world, "web", "alpha")
    halt_web(world, "a bad disk")
    var before = world.state()
    world.rig.fake.fail()

    assert_equal(_resume_refusal(world, "web", "alpha"), _R.ROLLOUTS_REFUSAL_STORE_FAILED)
    var failed = False
    try:
        _ = clear_web_halt(world, "fixed")
    except why:
        failed = why.kind == OperateError.STORE
    assert_true(failed)
    world.rig.fake.heal()

    assert_true(world.state().same(before))
    _ = _resume(world, "web", "alpha")
    _ = clear_web_halt(world, "fixed")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
