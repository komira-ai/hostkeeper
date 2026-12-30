# =============================================================================
# test_maintenance_launch.mojo -- the launch of one step of a maintenance turn (`hostkeeper_daemon.maintenance_launch`): the
# params the hook reads, the step a binary that cannot be found fails, and the services a turn plans.
# =============================================================================
#
# New in the Mojo port (the Rust reaches these seams only through `Daemon::order`); each test below proves one of them:
#   * test_the_params_of_the_hook_are_the_proto_json_of_the_order: `to_json` of a run of `LINUX, REBOOT` with a drain deadline of
#     600, a return of 900 seconds and a major macOS update is, byte for byte, the text of the fixture the Rust side wrote
#     (`fixtures/maintenance/hook/maintain_params.json`). Catches a params file the Rust hook would read otherwise. The fixture is
#     the Rust-written text: until the Rust test that writes it exists, this proves Mojo against that file as committed.
#   * test_write_params_keeps_the_json_of_the_order_beside_the_record: `write_params` leaves exactly `to_json` in the run's params
#     file. Catches params written in another form than the hook reads.
#   * test_the_cutover_params_name_the_one_kind_applied: `cutover_params` writes a file naming the kind given alone (`REBOOT`, not
#     `LINUX`) and gives its path. Catches a cutover that is given every kind.
#   * test_the_cutover_params_refuse_parameters_that_did_not_read: the words of the run's params error are raised. Catches a
#     cutover launched over params that were never read.
#   * test_a_step_launched_by_a_binary_that_cannot_be_found_fails_with_its_words: with an empty path of this binary the stage fails
#     with `EXE_UNREADABLE` and nothing is launched. Catches a hook step launched from a path that is not there.
#   * test_a_drain_over_params_that_did_not_read_fails_with_their_words: a drain of `alpha` over params that failed to read is
#     `Failed` naming the words and launches nothing. Catches a service step launched without the run's parameters.
#   * test_the_services_a_turn_plans_are_those_naming_both_steps_in_name_order: `gamma`, `alpha`, `beta` drain, `delta` names neither
#     and `eps` is not installed: the plan is `alpha, beta, gamma`. Catches a plan out of name order or with a service that names
#     neither step.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import (
    LinuxScope,
    MaintainAction,
    MaintenanceKind,
    Maintain,
    MacosPath,
    XcodeEntry,
)
from hostkeeper_steps._sys import join, mkdir_p, read_text
from hostkeeper_steps.maintenance_machine import Launch, Outcome
from hostkeeper_steps.maintenance_record import Kind as RecordKind

from hostkeeper_daemon_maintenance.drive import RunParams
from hostkeeper_daemon_maintenance.hook_params import MaintainParams
from hostkeeper_daemon_maintenance.runs import PARAMS_FILE
from hostkeeper_daemon.maintenance_launch import (
    CUTOVER_PARAMS_FILE,
    EXE_UNREADABLE,
    cutover_params,
    planned_services,
    run,
    to_json,
    write_params,
)
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_launcher import NoHook
from hostkeeper_daemon.testing_launcher_maintain import launched
from hostkeeper_daemon.testing_maintain import (
    draining,
    fresh,
    kinds_of,
    plain,
    strings,
)
from hostkeeper_daemon.testing_rig import PlainRig


def _fixture_order() -> Maintain:
    """The run of the fixture: `LINUX, REBOOT`, every Linux package, a drain deadline of 600, a return of 900 seconds, a major
    macOS update."""
    return Maintain(
        String("run-7"),
        MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN),
        kinds_of(MaintenanceKind.MAINTENANCE_KIND_LINUX, MaintenanceKind.MAINTENANCE_KIND_REBOOT),
        LinuxScope(LinuxScope.LINUX_SCOPE_ALL),
        Optional[UInt64](600),
        MacosPath(0),
        List[XcodeEntry](),
        List[String](),
        String(),
        UInt64(900),
        True,
    )


# Proves the params text of the hook is, byte for byte, the Rust-written fixture. Catches a params file the Rust hook would read
# otherwise.
def test_the_params_of_the_hook_are_the_proto_json_of_the_order() raises:
    var fixture = read_text("fixtures/maintenance/hook/maintain_params.json")
    assert_equal(to_json(_fixture_order()), fixture.strip())


# Proves `write_params` leaves exactly `to_json` of the order in the run's params file of the directory. Catches params written in
# another form than the hook reads.
def test_write_params_keeps_the_json_of_the_order_beside_the_record() raises:
    var rig = PlainRig.new("launch-write-params", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    write_params(dir, _fixture_order())
    assert_equal(read_text(join(dir, String(PARAMS_FILE))), to_json(_fixture_order()))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the params file of a `cutover` of `reboot` names that kind alone and not `linux`, and its path is the cutover file of the
# directory. Catches a cutover that is given every kind.
def test_the_cutover_params_name_the_one_kind_applied() raises:
    var rig = PlainRig.new("launch-cutover-params", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    var params = RunParams.of(MaintainParams.new(_fixture_order()))
    var path = cutover_params(dir, params, RecordKind.reboot())
    assert_equal(path, join(dir, String(CUTOVER_PARAMS_FILE)))
    var text = read_text(path)
    assert_true('"MAINTENANCE_KIND_REBOOT"' in text, text)
    assert_false("MAINTENANCE_KIND_LINUX" in text, text)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves params that did not read are refused with their own words by `cutover_params`. Catches a cutover launched over params that
# were never read.
def test_the_cutover_params_refuse_parameters_that_did_not_read() raises:
    var rig = PlainRig.new("launch-cutover-unread", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    var raised = String()
    try:
        _ = cutover_params(dir, RunParams.failed(String("the run's parameters: not json")), RecordKind.linux())
    except why:
        raised = why
    assert_equal(raised, "the run's parameters: not json")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves that with an empty path of this binary the stage fails with the words `EXE_UNREADABLE` and nothing is launched. Catches a
# hook step launched from a path that is not there.
def test_a_step_launched_by_a_binary_that_cannot_be_found_fails_with_its_words() raises:
    var rig = PlainRig.new("launch-no-exe", NoHook())
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    var daemon = rig.daemon()
    var params = RunParams.of(MaintainParams.new(_fixture_order()))
    var outcome = run(daemon.ctx, String(), dir, fresh(), Launch.stage(), params)
    assert_equal(outcome, Outcome.failed(String(EXE_UNREADABLE)))
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a drain of `alpha` over params that did not read is `Failed` with their words in its detail and launches nothing. Catches
# a service step launched without the run's parameters.
def test_a_drain_over_params_that_did_not_read_fails_with_their_words() raises:
    var rig = PlainRig.new("launch-drain-unread", NoHook())
    draining(rig, "alpha", "1.0.0")
    var dir = rig.maintenance_dir()
    mkdir_p(dir)
    var daemon = rig.daemon()
    var outcome = run(
        daemon.ctx,
        String("/unused/hostkeeper"),
        dir,
        fresh(),
        Launch.drain(name("alpha")),
        RunParams.failed(String("the run's parameters: not json")),
    )
    assert_equal(outcome.kind, Outcome.FAILED)
    assert_true("the run's parameters: not json" in outcome.detail, outcome.detail)
    assert_equal(len(launched(rig.launcher)), 0)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the plan of a turn is the installed services whose release names both a `drain` and a `resume`, in name order: `gamma`,
# `alpha` and `beta` drain, `delta` names neither and `eps` is not installed. Catches a plan out of name order or with a service
# that names neither step.
def test_the_services_a_turn_plans_are_those_naming_both_steps_in_name_order() raises:
    var rig = PlainRig.new("launch-plan", NoHook())
    draining(rig, "gamma", "1.0.0")
    draining(rig, "alpha", "1.0.0")
    draining(rig, "beta", "1.0.0")
    plain(rig, "delta", "1.0.0")
    var daemon = rig.daemon()
    var planned = planned_services(daemon.ctx)
    assert_equal(len(planned), 3)
    assert_equal(planned[0], name("alpha"))
    assert_equal(planned[1], name("beta"))
    assert_equal(planned[2], name("gamma"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
