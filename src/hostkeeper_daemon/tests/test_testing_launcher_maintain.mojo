# =============================================================================
# test_testing_launcher_maintain.mojo -- the harness the maintenance tests hang on the scripted launcher
# (`hostkeeper_daemon.testing_launcher_maintain` and the effects of `testing_launcher_script`): a harness that reports wrongly
# would make every maintenance test mean something else, so each effect and reader is proved here.
# =============================================================================
#
#   * test_launched_joins_service_and_step_with_a_space: the stage of a turn is `hostkeeper prepare`. Catches a reader whose form
#     the other tests do not match.
#   * test_additive_replies_are_given_in_order_and_then_exit_zero: the cutover's reply of exit 1 and its line is the reason's tail,
#     the runs before and after it exit 0. Catches replies given out of order or kept after the list.
#   * test_record_step_reads_the_run_state_at_each_run_and_minus_one_when_it_cannot: for a turn over no service the steps seen are
#     staging, applying, checking (2, 4, 6); over a directory with no record, `-1` each time. Catches a reader that reports a step
#     the record does not hold.
#   * test_params_of_gives_the_params_text_of_the_nth_step: the first step's params name the kinds of the run. Catches a reader of
#     another step's params.
#   * test_kinds_in_params_names_each_kind_once_sorted: the sorted proto names a params text holds. Catches kinds read out of order.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import MaintenanceKind
from hostkeeper_steps._sys import join

from hostkeeper_daemon.testing_assert import halted, succeeded
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import (
    during_additive_record_step,
    kinds_in_params,
    launched,
    params_of,
)
from hostkeeper_daemon.testing_maintain import HOOK, kinds_of, linux_kinds, maintain, strings
from hostkeeper_daemon.testing_rig import PlainRig


def test_launched_joins_service_and_step_with_a_space() raises:
    var rig = PlainRig.new("harness-launched", NoHook())
    assert_equal(rig.daemon().order(maintain(linux_kinds())), succeeded())
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper verify"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def test_additive_replies_are_given_in_order_and_then_exit_zero() raises:
    var rig = PlainRig.new("harness-replies", NoHook())
    rig.launcher.additive_replies(
        String(HOOK), [0, 1], [String(), String('{"class":"release","reason":"disk_full","detail":"no space"}')]
    )
    assert_equal(rig.daemon().order(maintain(linux_kinds())), halted("apply linux: exit 1, disk_full: no space"))
    assert_equal(launched(rig.launcher), strings("hostkeeper prepare", "hostkeeper cutover"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def test_record_step_reads_the_run_state_at_each_run_and_minus_one_when_it_cannot() raises:
    var rig = PlainRig.new("harness-record-step", NoHook())
    var seen = during_additive_record_step(rig.launcher, rig.state)
    assert_equal(rig.daemon().order(maintain(linux_kinds())), succeeded())
    assert_equal(seen.lines(), strings("2", "4", "6"))

    var other = PlainRig.new("harness-record-step-none", NoHook())
    var nothing = during_additive_record_step(other.launcher, join(other.state, "elsewhere"))
    assert_equal(other.daemon().order(maintain(linux_kinds())), succeeded())
    assert_equal(nothing.lines(), strings("-1", "-1", "-1"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = other.state  # the scratch directory goes with the last use: keep it until here
    _ = rig.state  # the scratch directory goes with the last use: keep it until here
    _ = other.state  # the scratch directory goes with the last use: keep it until here


def test_params_of_gives_the_params_text_of_the_nth_step() raises:
    var rig = PlainRig.new("harness-params-of", NoHook())
    var order = maintain(kinds_of(MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_REBOOT))
    assert_equal(rig.daemon().order(order), succeeded())
    assert_true('"MAINTENANCE_KIND_LINUX"' in params_of(rig.launcher, 0))
    assert_true('"MAINTENANCE_KIND_REBOOT"' in params_of(rig.launcher, 0))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def test_kinds_in_params_names_each_kind_once_sorted() raises:
    var text = String('{"kinds":["MAINTENANCE_KIND_REBOOT","MAINTENANCE_KIND_LINUX"]}')
    assert_equal(kinds_in_params(text), strings("MAINTENANCE_KIND_LINUX", "MAINTENANCE_KIND_REBOOT"))
    assert_equal(len(kinds_in_params(String("{}"))), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
