# =============================================================================
# test_builtin_wait_live.mojo -- whether the run set of a service is live: one of its units is active, an answer that is an error
# is not active, and a run set with no unit is live without asking.
# =============================================================================
#
# The port of `is_live` and `active_units` of crates/hostkeeper-daemon/src/builtin.rs. The Rust tests of the built-in steps read
# them through a force and a start that wait for a unit (ported in test_builtin_a.mojo and test_builtin_b.mojo); these tests call
# them on their own, over a service manager that records each question, so that the question not asked is asserted too.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fakes import FakeUnitControl, Log

from hostkeeper_daemon.builtin_wait import active_units, is_live


def _run() -> List[String]:
    var run = List[String]()
    run.append("web.service")
    run.append("worker.service")
    return run^


# Proves a run set with no unit is live, and that nothing was asked of the service manager for it. Catches a service with nothing
# to run (a config package) waiting for a unit that never comes.
def test_a_run_set_with_no_unit_is_live_without_asking() raises:
    var log = Log()
    var units = FakeUnitControl.new(log)
    assert_true(is_live(units, List[String]()))
    assert_equal(len(active_units(units, List[String]())), 0)
    assert_equal(len(log.events()), 0)


# Proves a run set is live when one of its units is active and not otherwise: none active is not live, the second unit alone being
# active is live, and `active_units` names the active ones in the run's order. Catches a set read as live for want of the first unit,
# or one read as not live while a unit runs.
def test_a_run_set_is_live_when_one_of_its_units_is_active() raises:
    var units = FakeUnitControl.new(Log())
    assert_false(is_live(units, _run()))
    assert_equal(len(active_units(units, _run())), 0)
    units.set_active("worker.service")
    assert_true(is_live(units, _run()))
    var active = active_units(units, _run())
    assert_equal(len(active), 1)
    assert_equal(active[0], "worker.service")
    units.set_active("web.service")
    var both = active_units(units, _run())
    assert_equal(len(both), 2)
    assert_equal(both[0], "web.service")
    assert_equal(both[1], "worker.service")


# Proves an answer that is an error is not active: a service manager that fails every call leaves the set not live, with no unit
# named active. Catches a failure of the service manager read as a live unit.
def test_an_answer_that_is_an_error_is_not_active() raises:
    var units = FakeUnitControl.failing(Log())
    assert_false(is_live(units, _run()))
    assert_equal(len(active_units(units, _run())), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
