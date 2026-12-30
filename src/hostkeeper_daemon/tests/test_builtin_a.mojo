# =============================================================================
# test_builtin_a.mojo -- the built-in steps of a repository version with no hook command: what each step does to the run units,
# what the clock and the observer decide, and the exits a failure or a deferral gives, and the wait for a run set to be live.
# =============================================================================
#
# The port of the first twenty-five tests of crates/hostkeeper-daemon/src/builtin_tests.rs, whose 872 lines are split in two (the
# last eight, the settle of a force, are in test_builtin_b.mojo): prepare_cleanup_and_uninstall_do_nothing,
# cutover_restarts_every_run_unit_and_waits_for_the_set_to_be_live, an_unbounded_cutover_waits_until_the_unit_is_active,
# a_unit_not_active_within_the_bound_fails_the_cutover, the_last_wait_is_the_rest_of_the_bound,
# a_standby_that_never_becomes_active_does_not_fail_the_wait, every_unit_is_named_when_none_is_active_in_time,
# nothing_to_start_is_done_at_once, an_unanswered_question_counts_as_inactive, a_unit_that_does_not_stop_fails_the_cutover,
# a_unit_that_does_not_start_fails_the_cutover, rollback_restarts_the_units_of_the_previous_release,
# a_rollback_whose_unit_stays_down_fails, the_rollback_of_a_first_install_does_nothing,
# a_rollback_with_no_previous_version_reads_the_targets_directory, a_version_without_target_json_runs_the_noop_exit_for_every_step,
# an_unreadable_target_json_fails_with_manifest_invalid, a_service_or_version_that_is_no_name_fails_with_manifest_invalid,
# an_entry_that_needs_a_newer_daemon_fails_with_manifest_invalid, verify_passes_when_the_unit_is_active_and_healthy,
# verify_passes_with_one_active_unit_and_a_standby, verify_defers_naming_every_unit_when_none_is_active,
# verify_defers_when_the_health_url_does_not_answer_2xx, verify_without_a_health_url_or_an_observation_passes_on_the_units and
# a_unit_whose_state_cannot_be_asked_defers_verify. Every test of the Rust file is ported, in test_builtin_a.mojo or
# test_builtin_b.mojo; none is left out.
#
# Changes from the Rust: the rig, the entries and the doubles (`Mute`, `Scripted`) are testing_builtin's; a call of the service
# manager is a text (`stop web.service`, `ask web.service`) and a list of them is compared joined; the last line of an exit is
# compared as the compact JSON text `exit_line` writes (keys in byte order) where the Rust parses it. No test asserts a time:
# the clock is the one that moves only by what it is slept on, and the tests read its seconds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_config import ServiceName
from hostkeeper_proto.release import Target
from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps.clock import StepClock
from hostkeeper_hook import Step
from hostkeeper_observe.ports import ActiveState
from hostkeeper_steps._sys import chmod, join, unlink_if_there, write_private
from hostkeeper_steps.launcher import Bound

from hostkeeper_daemon.builtin import BuiltinPorts, VERIFY_RETRY_SECS, verify
from hostkeeper_daemon.builtin_wait import POLL_SECS, start_and_wait
from hostkeeper_daemon.target import TARGET_FILE
from hostkeeper_daemon.testing_builtin import (
    BuiltinRig,
    Mute,
    MutePorts,
    URL,
    code,
    entry,
    is_noop,
    last_line,
    own,
    prefix,
    secs,
    text,
    units,
)
from hostkeeper_daemon.testing_clock import TestClock


def _waited[
    U: UnitControl, C: StepClock
](units: U, clock: C, run: List[String], bound_secs: UInt64, bound_name: String) -> Optional[String]:
    """`start_and_wait`'s error text; none when the wait succeeded."""
    try:
        start_and_wait(units, clock, run, bound_secs, bound_name)
        return None
    except why:
        return Optional[String](why)


def _failed_with(waited: Optional[String], why: String) raises:
    """The wait failed with exactly the text `why`."""
    assert_true(Bool(waited), msg="the wait failed")
    assert_equal(waited.value(), why)


# Proves prepare, cleanup and uninstall do nothing: exit 0, no last line, no call to the service manager, with a bound or without
# one. Catches a no-op step that touches a unit.
def test_prepare_cleanup_and_uninstall_do_nothing() raises:
    var rig = BuiltinRig.new("builtin-nothing")
    var order = rig.order(Optional[Target](entry(units("web.service"), None)), entry(units("web.service"), None))
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CLEANUP)
    steps.append(Step.UNINSTALL)
    for i in range(len(steps)):
        assert_true(is_noop(rig.step(steps[i], order, secs(60))), msg=String(steps[i].name()))
    assert_true(is_noop(rig.step(Step.PREPARE, order, Bound.unbounded())))
    assert_equal(len(rig.calls()), 0)
    rig.keep()


# Proves cutover stops and starts each run unit, in the order of `run`, and returns once the run set is live: one unit active,
# here `a`, which answers inactive twice while the standby `b` never becomes active. Catches a cutover that only starts, which
# leaves the old process running.
def test_cutover_restarts_every_run_unit_and_waits_for_the_set_to_be_live() raises:
    var rig = BuiltinRig.new("builtin-cutover")
    var order = rig.order(Optional[Target](), entry(units("a.service", "b.service"), None))
    rig.rig.units.active_after("a.service", 2)
    rig.rig.units.active_after("b.service", 1000)
    assert_true(is_noop(rig.step(Step.CUTOVER, order, secs(60))))
    assert_equal(
        text(prefix(rig.calls(), 4)),
        "stop a.service | stop b.service | start a.service | start b.service",
    )
    assert_equal(rig.asks_of("a.service"), 3)  # a answers inactive twice, then active
    assert_equal(rig.rig.clock.mono_secs(), 1000 + 2 * POLL_SECS)
    rig.keep()


# Proves a cutover with no bound waits as long as the unit needs.
def test_an_unbounded_cutover_waits_until_the_unit_is_active() raises:
    var rig = BuiltinRig.new("builtin-unbounded")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    rig.rig.units.active_after("web.service", 40)
    assert_true(is_noop(rig.step(Step.CUTOVER, order, Bound.unbounded())))
    assert_equal(rig.rig.clock.mono_secs(), 1000 + 40 * POLL_SECS)
    rig.keep()


# Proves a unit that is not active within the bound fails the cutover with exit 1, class `release`, reason `unit_inactive`,
# naming the unit and the bound, with the wait ending at the bound on the clock and no retry hint.
def test_a_unit_not_active_within_the_bound_fails_the_cutover() raises:
    var rig = BuiltinRig.new("builtin-late")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    rig.rig.units.active_after("web.service", 1000)
    var exit = rig.step(Step.CUTOVER, order, secs(7))
    assert_equal(code(exit), 1)
    assert_equal(
        last_line(exit),
        '{"class":"release","detail":"not active within the cutover bound (7): web.service","reason":"unit_inactive"}',
    )
    assert_equal(rig.rig.clock.mono_secs(), UInt64(1007))
    rig.keep()


# Proves a bound that is not a multiple of the poll still ends exactly at the bound: the last sleep is the rest of it.
def test_the_last_wait_is_the_rest_of_the_bound() raises:
    var rig = BuiltinRig.new("builtin-rest")
    var clock = TestClock.new()
    var first = _waited(rig.rig.units, clock, units("web.service"), POLL_SECS + 1, "the test bound")
    assert_true(not first, msg="a unit that starts active ends the wait")
    rig.rig.units.active_after("slow.service", 100)
    var second = _waited(rig.rig.units, clock, units("slow.service"), POLL_SECS * 2 + 1, "the test bound")
    _failed_with(second, "not active within the test bound (" + String(POLL_SECS * 2 + 1) + "): slow.service")
    assert_equal(clock.mono_secs(), 1000 + POLL_SECS * 2 + 1)
    rig.keep()


# Proves a run set with one unit that never becomes active (a standby, as one of tierstore's two instances) is live once the
# other is active: the wait succeeds at once, on the first poll.
def test_a_standby_that_never_becomes_active_does_not_fail_the_wait() raises:
    var rig = BuiltinRig.new("builtin-standby")
    rig.rig.units.active_after("b.service", 1000)
    var result = _waited(rig.rig.units, rig.rig.clock, units("a.service", "b.service"), 3, "the cutover bound")
    assert_true(not result, msg="the set is live with one unit active")
    assert_equal(rig.rig.clock.mono_secs(), UInt64(1000))
    rig.keep()


# Proves a run set none of whose units is active within the bound fails naming every unit, in the order of `run`, with the wait
# ending at the bound. Catches a failure that names only some of them.
def test_every_unit_is_named_when_none_is_active_in_time() raises:
    var rig = BuiltinRig.new("builtin-named")
    rig.rig.units.active_after("a.service", 1000)
    rig.rig.units.active_after("b.service", 1000)
    var result = _waited(rig.rig.units, rig.rig.clock, units("a.service", "b.service"), 3, "the cutover bound")
    _failed_with(result, "not active within the cutover bound (3): a.service, b.service")
    assert_equal(rig.rig.clock.mono_secs(), UInt64(1003))
    rig.keep()


# Proves no run units is a wait that ends at once.
def test_nothing_to_start_is_done_at_once() raises:
    var rig = BuiltinRig.new("builtin-empty")
    var result = _waited(rig.rig.units, rig.rig.clock, List[String](), 5, "a bound")
    assert_true(not result, msg="an empty run set is live")
    assert_equal(len(rig.calls()), 0)
    assert_equal(rig.rig.clock.mono_secs(), UInt64(1000))
    rig.keep()


# Proves an `is-active` that cannot be asked counts as not active, so the wait ends at the bound with the unit named.
def test_an_unanswered_question_counts_as_inactive() raises:
    var clock = TestClock.new()
    var result = _waited(Mute(), clock, units("web.service"), 2, "the bound")
    _failed_with(result, "not active within the bound (2): web.service")


# Proves a unit that fails to stop fails the cutover with the service manager's words, and no unit is started after it.
def test_a_unit_that_does_not_stop_fails_the_cutover() raises:
    var rig = BuiltinRig.new("builtin-stop-fails")
    var order = rig.order(Optional[Target](), entry(units("a.service", "b.service"), None))
    rig.rig.units.fail_stop("b.service")
    var exit = rig.step(Step.CUTOVER, order, secs(60))
    assert_equal(code(exit), 1)
    var seen = last_line(exit)
    assert_true('"reason":"unit_inactive"' in seen, msg=seen)
    assert_true("b.service" in seen, msg=seen)
    var all = rig.calls()
    for i in range(len(all)):
        assert_true(not all[i].startswith("start "), msg=all[i])
    rig.keep()


# Proves a unit that fails to start fails the cutover with exit 1 `unit_inactive`.
def test_a_unit_that_does_not_start_fails_the_cutover() raises:
    var rig = BuiltinRig.new("builtin-start-fails")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    rig.rig.units.fail_start("web.service")
    var exit = rig.step(Step.CUTOVER, order, secs(60))
    assert_equal(code(exit), 1)
    var seen = last_line(exit)
    assert_true('"reason":"unit_inactive"' in seen, msg=seen)
    assert_true('"class":"release"' in seen, msg=seen)
    rig.keep()


# Proves rollback restarts the units of the previous release (from its sealed `target.json`), not the target's.
def test_rollback_restarts_the_units_of_the_previous_release() raises:
    var rig = BuiltinRig.new("builtin-rollback")
    var order = rig.order(
        Optional[Target](entry(units("old.service"), None)), entry(units("new.service"), None)
    )
    assert_true(is_noop(rig.step(Step.ROLLBACK, order, secs(60))))
    var calls = rig.calls()
    assert_equal(text(prefix(calls, 2)), "stop old.service | start old.service")
    for i in range(len(calls)):
        assert_true(calls[i].endswith(" old.service"), msg=calls[i])
    rig.keep()


# Proves a rollback that cannot bring the previous units back fails like a cutover.
def test_a_rollback_whose_unit_stays_down_fails() raises:
    var rig = BuiltinRig.new("builtin-rollback-fails")
    var order = rig.order(
        Optional[Target](entry(units("old.service"), None)), entry(units("new.service"), None)
    )
    rig.rig.units.fail_start("old.service")
    var exit = rig.step(Step.ROLLBACK, order, secs(60))
    assert_equal(code(exit), 1)
    assert_true('"reason":"unit_inactive"' in last_line(exit), msg=last_line(exit))
    rig.keep()


# Proves the rollback of a first install, whose package the switch removed, starts nothing.
def test_the_rollback_of_a_first_install_does_nothing() raises:
    var rig = BuiltinRig.new("builtin-first")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    assert_true(is_noop(rig.step(Step.ROLLBACK, order, secs(60))))
    assert_equal(len(rig.calls()), 0)
    rig.keep()


# Proves a rollback whose previous version is not named is read from the target's own directory (the order names a previous
# release but not its version).
def test_a_rollback_with_no_previous_version_reads_the_targets_directory() raises:
    var rig = BuiltinRig.new("builtin-nameless")
    var order = rig.order(
        Optional[Target](entry(units("old.service"), None)), entry(units("new.service"), None)
    )
    order.previous_version = Optional[String]()
    assert_true(is_noop(rig.step(Step.ROLLBACK, order, secs(60))))
    assert_equal(text(prefix(rig.calls(), 2)), "stop new.service | start new.service")
    rig.keep()


# Proves a version without `target.json` (the daemon's own service) gets the no-op exit for every step and touches no unit.
def test_a_version_without_target_json_runs_the_noop_exit_for_every_step() raises:
    var rig = BuiltinRig.new("builtin-archive")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    _ = unlink_if_there(join(order.staged.dir(), TARGET_FILE))
    order.previous_version = Optional[String]("1.0.0")
    var steps = List[Step]()
    steps.append(Step.PREPARE)
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.ROLLBACK)
    steps.append(Step.CLEANUP)
    steps.append(Step.UNINSTALL)
    for i in range(len(steps)):
        assert_true(is_noop(rig.step(steps[i], order, secs(60))), msg=String(steps[i].name()))
    assert_equal(len(rig.calls()), 0)
    rig.keep()


# Proves an unreadable `target.json` fails every step with exit 1, `manifest_invalid`, the reader's words as the detail.
def test_an_unreadable_target_json_fails_with_manifest_invalid() raises:
    var rig = BuiltinRig.new("builtin-garbage")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    var file = join(order.staged.dir(), TARGET_FILE)
    chmod(file, 0o644)
    write_private(file, String("not json").as_bytes())
    var steps = List[Step]()
    steps.append(Step.CUTOVER)
    steps.append(Step.VERIFY)
    steps.append(Step.PREPARE)
    for i in range(len(steps)):
        var exit = rig.step(steps[i], order, secs(60))
        var seen = last_line(exit)
        assert_equal(code(exit), 1, msg=String(steps[i].name()))
        assert_true('"class":"release"' in seen, msg=seen)
        assert_true('"reason":"manifest_invalid"' in seen, msg=seen)
        assert_true("target.json" in seen, msg=seen)
    rig.keep()


# Proves a service or version that is no name fails with `manifest_invalid` naming the rule.
def test_a_service_or_version_that_is_no_name_fails_with_manifest_invalid() raises:
    var rig = BuiltinRig.new("builtin-names")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    order.service = "Not A Name"
    var exit = rig.step(Step.CUTOVER, order, secs(60))
    assert_equal(code(exit), 1)
    assert_true('"reason":"manifest_invalid"' in last_line(exit), msg=last_line(exit))
    order.service = "web"
    order.target_version = "no/version"
    exit = rig.step(Step.CUTOVER, order, secs(60))
    assert_equal(code(exit), 1)
    assert_true('"reason":"manifest_invalid"' in last_line(exit), msg=last_line(exit))
    rig.keep()


# Proves an entry that needs a newer daemon fails the step with `manifest_invalid`.
def test_an_entry_that_needs_a_newer_daemon_fails_with_manifest_invalid() raises:
    var rig = BuiltinRig.new("builtin-too-old")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None, "9.0.0"))
    var exit = rig.step(Step.CUTOVER, order, secs(60))
    assert_equal(code(exit), 1)
    assert_true('"reason":"manifest_invalid"' in last_line(exit), msg=last_line(exit))
    rig.keep()


# Proves verify passes when the run set is live (its one unit is active) and the health URL answers 2xx.
def test_verify_passes_when_the_unit_is_active_and_healthy() raises:
    var rig = BuiltinRig.new("builtin-verify-ok")
    var order = rig.order(Optional[Target](), entry(units("web.service"), String(URL)))
    rig.current("2.0.0")
    rig.rig.units.set_active("web.service")
    rig.rig.manager.set("web.service", ActiveState.ACTIVE, None)
    rig.rig.health.answer(URL, 200)
    assert_true(is_noop(rig.step(Step.VERIFY, order, secs(60))))
    assert_equal(text(rig.rig.health.requests()), String(URL))
    rig.keep()


# Proves verify passes on a run set with one active unit and one inactive standby, going on to the health check, which it asks
# once.
def test_verify_passes_with_one_active_unit_and_a_standby() raises:
    var rig = BuiltinRig.new("builtin-verify-standby")
    var order = rig.order(Optional[Target](), entry(units("a.service", "b.service"), String(URL)))
    rig.current("2.0.0")
    rig.rig.units.set_active("a.service")
    rig.rig.manager.set("a.service", ActiveState.ACTIVE, None)
    rig.rig.health.answer(URL, 200)
    assert_true(is_noop(rig.step(Step.VERIFY, order, secs(60))))
    assert_equal(text(rig.rig.health.requests()), String(URL))
    rig.keep()


# Proves verify defers (exit 75, class `environment`, reason `not_serving`, retry in 5 seconds) naming every run unit when none
# is active, and does not ask the health URL.
def test_verify_defers_naming_every_unit_when_none_is_active() raises:
    var rig = BuiltinRig.new("builtin-verify-down")
    var order = rig.order(Optional[Target](), entry(units("a.service", "b.service"), String(URL)))
    rig.current("2.0.0")
    var exit = rig.step(Step.VERIFY, order, secs(60))
    assert_equal(code(exit), 75)
    assert_equal(
        last_line(exit),
        '{"class":"environment","detail":"not active: a.service, b.service","reason":"not_serving","retry_after_secs":'
        + String(VERIFY_RETRY_SECS)
        + "}",
    )
    assert_equal(len(rig.rig.health.requests()), 0)
    rig.keep()


# Proves verify defers when the health URL answers outside 2xx, with the observer's reason.
def test_verify_defers_when_the_health_url_does_not_answer_2xx() raises:
    var rig = BuiltinRig.new("builtin-verify-unhealthy")
    var order = rig.order(Optional[Target](), entry(units("web.service"), String(URL)))
    rig.current("2.0.0")
    rig.rig.units.set_active("web.service")
    rig.rig.manager.set("web.service", ActiveState.ACTIVE, None)
    rig.rig.health.answer(URL, 503)
    var exit = rig.step(Step.VERIFY, order, secs(60))
    assert_equal(code(exit), 75)
    assert_equal(
        last_line(exit),
        '{"class":"environment","detail":"the health URL is status_non_2xx","reason":"not_serving","retry_after_secs":5}',
    )
    rig.keep()


# Proves a service with no health URL passes verify on its units alone, and one the observer has no input for (no `current`
# link) is not held back by it.
def test_verify_without_a_health_url_or_an_observation_passes_on_the_units() raises:
    var rig = BuiltinRig.new("builtin-verify-quiet")
    var order = rig.order(Optional[Target](), entry(units("web.service"), None))
    rig.rig.units.set_active("web.service")
    assert_true(is_noop(rig.step(Step.VERIFY, order, secs(60))), msg="no current link")
    rig.current("2.0.0")
    rig.rig.manager.set("web.service", ActiveState.ACTIVE, None)
    assert_true(is_noop(rig.step(Step.VERIFY, order, secs(60))))
    assert_equal(len(rig.rig.health.requests()), 0)
    rig.keep()


# Proves a unit whose state cannot be asked is not active for verify.
def test_a_unit_whose_state_cannot_be_asked_defers_verify() raises:
    var rig = BuiltinRig.new("builtin-verify-mute")
    var mute = BuiltinPorts[MutePorts](
        Mute(),
        rig.rig.clock.copy(),
        rig.rig.observer.copy(),
        rig.rig.packages_dir.copy(),
        join(rig.rig.dir.path, "bin"),
        own(),
    )
    var exit = verify(mute, ServiceName.parse("web"), units("web.service"))
    assert_equal(code(exit), 75)
    assert_true('"detail":"not active: web.service"' in last_line(exit), msg=last_line(exit))
    rig.keep()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
