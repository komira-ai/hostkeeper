# =============================================================================
# test_farm_support.mojo -- the worlds and the reads the force, halt and group tests of this package are written over.
# =============================================================================
#
# Behaviour of the support modules testing_farm and testing_group_farm that the tests which use them reach only on their one
# path: a force the coordinator accepts and one it refuses, an order that is none, the desired version of a farm that has none and
# a report of a failed update that comes after the commit. Not a port of a Rust test file.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, Phase

from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_groups.testing_farm import (
    ci_farm,
    desired_of_web,
    force_at,
    force_request,
    is_forced,
    refusal_of_force,
    two_hosts,
)
from hostkeeper_coordinator_groups.testing_group_farm import failed_beat


# Proves: a force of a version the coordinator registered is accepted and answers no refusal, a force of one it did not register is
# refused with the proto's number for it and the refusal is the one a test that asks for an accepted force is told.
# Catches: a helper that says a refused force was made, or one that says an accepted force was refused.
def test_a_force_is_accepted_or_refused_as_the_coordinator_says() raises:
    var world = two_hosts()
    assert_equal(refusal_of_force(world, force_request(String("web"), "1.0")), -1)
    var missing = refusal_of_force(world, force_request(String("web"), "9.9"))
    assert_true(missing > 0)

    var told = String()
    try:
        _ = force_at(world, force_request(String("web"), "9.9"))
    except why:
        told = String(why)
    assert_equal(told, String("the force was refused: ", missing))


# Proves: no order is no force, and a farm that has set nothing has no desired version of `web`.
# Catches: an order that is read as a force when the host was sent none, or a desired version read where none was set.
def test_no_order_is_no_force_and_a_farm_that_set_nothing_wants_nothing() raises:
    assert_false(is_forced(Optional[Order](), "2.0", 1, 0, 1))
    assert_false(Bool(desired_of_web(ci_farm())))


# Proves: the report of an update that failed after its commit says it failed of the class `release`, and one that failed in
# another phase says no class.
# Catches: a failure after the commit taken for one that left the host as it was.
def test_a_failed_update_after_its_commit_is_a_failure_of_the_release() raises:
    var after = failed_beat("web", "1.0", "2.0", Phase.AFTER_COMMIT)
    assert_true(after.last_update.value().class_.value() == Class.RELEASE)
    var halted = failed_beat("web", "1.0", "2.0", Phase.HALT)
    assert_false(Bool(halted.last_update.value().class_))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
