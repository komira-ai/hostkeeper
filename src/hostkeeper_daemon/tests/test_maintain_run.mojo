# =============================================================================
# test_maintain_run.mojo -- a host's turn of a maintenance run through `Daemon.order`: the steps it launches and in what order, how
# each is reported while it runs, how the hook's steps and each service's `drain` and `resume` are launched (unit, bound, params),
# and the run record the turn ends with, all on the rig's scripted launcher.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/maintain_run.rs, all 8 of its tests:
#   * test_a_turn_launches_its_steps_in_order_and_ends_done: the hook's `prepare`, each draining service's `drain` by name, the
#     `cutover`, `verify`, then each `resume` in reverse; a finished turn, the record done, the run state done with the kind applied.
#     Catches a turn that launches its steps in another order, puts services back in the order they were drained, or ends with a
#     record that is not done.
#   * test_each_step_is_reported_while_it_runs: the run state read from the record on disk inside each launch is staging for
#     `prepare`, draining for each `drain`, applying for `cutover`, checking for `verify`, putting back for each `resume`. Catches a
#     turn whose record does not say, while a step runs, which step it is.
#   * test_a_package_naming_no_drain_is_not_touched: a package that names neither step is launched nothing, has no params file and
#     is not among the record's services. Catches a package that names neither `drain` nor `resume` being drained or put back.
#   * test_macos_is_applied_before_xcode_with_the_params_of_one_kind_each: the order names `XCODE, MACOS`; the `cutover` launches'
#     params name `MACOS` alone, then `XCODE` alone, while `prepare`'s and `verify`'s name both. Catches a run that applies Xcode
#     first or gives one `cutover` both kinds.
#   * test_the_steps_are_launched_as_the_hook_and_the_services_hooks: program, `maintenance-hook` argument, unit and bound of each
#     step, and the drain's params file naming the service and the run and no deadline. Catches a hook step launched as the wrong
#     program, unit or bound.
#   * test_a_drain_deadline_bounds_the_drain_and_is_told_in_unix_seconds: a deadline of 300 at the unix second 1000000 bounds the
#     drain by 300 seconds and tells the hook 1000300; the `resume` keeps its own bound. Catches a deadline that is not the drain's
#     bound or not told in unix seconds.
#   * test_a_drain_deadline_of_zero_bounds_the_drain_by_one_second: a deadline of 0 is a bound of one second and the deadline at the
#     clock's second. Catches a deadline of 0 that gives the drain no bound or a zero bound.
#   * test_the_units_of_a_turn_carry_the_orders_try: an order of try 3 names every unit with `-3` and the record holds try 3.
#     Catches units that ignore the order's try.
#
# Deviations from the Rust, none of them a weaker assertion:
#   * the Rust reads a drain's params with `hostkeeper_hook::Params::parse`; here the text of the params file is read through
#     `params_value` and `params_integer` (the file is the TOML the updater writes, `"updater.service" = "alpha"`).
#   * the Rust compares the kinds of a params file as the sorted names of its JSON array; `kinds_in_params` lists the proto names
#     the text holds, sorted.
#   * the Rust unix clock `FakeClock::new(1_000_000, 5)` is `UnixSource.manual(1_000_000)`: the drain's deadline is told from its
#     first reading, which both give as 1000000.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.names import ServiceName
from hostkeeper_proto.agent_maintenance import MaintenanceKind, MaintenanceStep
from hostkeeper_steps.clock import BootId
from hostkeeper_steps.launcher import Bound
from hostkeeper_steps.maintenance_record import (
    MAINTENANCE_SCHEMA,
    Kind as RecordKind,
    KindProgress,
    MaintenanceRecord,
    RunStep,
)
from hostkeeper_steps.maintenance_step import RESUME_BOUND_SECS

from hostkeeper_daemon_maintenance.run_state import run_state
from hostkeeper_daemon_maintenance.unix_source import UnixSource
from hostkeeper_daemon.program import host_exe
from hostkeeper_daemon.testing_assert import name, succeeded
from hostkeeper_daemon.testing_launcher import NoHook, params_value
from hostkeeper_daemon.testing_launcher_maintain import (
    during_additive_record_step,
    kinds_in_params,
    launched,
    params_integer,
    params_of,
)
from hostkeeper_daemon.testing_maintain import (
    ORDER,
    RUN,
    assert_record,
    draining,
    kinds_of,
    linux_kinds,
    maintain,
    order_of,
    plain,
    record,
    strings,
    terms,
    there,
)
from hostkeeper_daemon.testing_rig import PlainRig


comptime DRAIN_DEADLINE_KEY = "updater.drain_deadline_unix"
comptime RUN_ID_KEY = "updater.run_id"
comptime SERVICE_KEY = "updater.service"


def _secs(n: UInt64) -> Bound:
    """A bound of `n` seconds."""
    return Bound(False, n)


# Proves a turn over `alpha` and `beta` (draining) and `gamma` (not) launches `prepare`, `alpha drain`, `beta drain`, `cutover`,
# `verify`, `beta resume`, `alpha resume`, answers a finished turn (not resent), leaves a record that is done with nothing
# drained, the kind applied and no step running, and a run state of done with the kind applied. Catches a turn that launches its
# steps in another order, puts services back in the order they were drained, or ends with a record that is not done.
def test_a_turn_launches_its_steps_in_order_and_ends_done() raises:
    var rig = PlainRig.new("maintain-run-order", NoHook())
    draining(rig, "alpha", "1.0.0")
    draining(rig, "beta", "1.0.0")
    plain(rig, "gamma", "1.0.0")
    var daemon = rig.daemon()
    var reply = daemon.order(maintain(linux_kinds()))
    assert_equal(reply, succeeded())
    assert_equal(
        launched(rig.launcher),
        strings(
            "hostkeeper prepare",
            "alpha drain",
            "beta drain",
            "hostkeeper cutover",
            "hostkeeper verify",
            "beta resume",
            "alpha resume",
        ),
    )
    var applied = List[KindProgress]()
    applied.append(KindProgress(RecordKind.linux(), True, Optional[BootId]()))
    var names = List[ServiceName]()
    names.append(name("alpha"))
    names.append(name("beta"))
    var expected = MaintenanceRecord(
        MAINTENANCE_SCHEMA,
        String(RUN),
        String(ORDER),
        1,
        applied^,
        names^,
        List[ServiceName](),
        RunStep.done(),
        False,
        Optional[String](),
        Optional[String](),
        Optional[String](),
    )
    assert_record(rig, expected)
    var state = run_state(record(rig).value())
    assert_equal(state.run_id, String(RUN))
    assert_equal(state.order_id, String(ORDER))
    assert_equal(state.step.value, MaintenanceStep.MAINTENANCE_STEP_DONE)
    assert_equal(len(state.applied), 1)
    assert_equal(state.applied[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(state.halted_reason, "")
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the run state read from the record on disk inside each launch is staging for `prepare`, draining for each `drain`,
# applying for `cutover`, checking for `verify` and putting back for each `resume`. Catches a turn whose record does not say, while
# a step runs, which step it is.
def test_each_step_is_reported_while_it_runs() raises:
    var rig = PlainRig.new("maintain-run-reported", NoHook())
    draining(rig, "alpha", "1.0.0")
    draining(rig, "beta", "1.0.0")
    var seen = during_additive_record_step(rig.launcher, rig.state)
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    var steps = List[String]()
    for number in [
        MaintenanceStep.MAINTENANCE_STEP_STAGING,
        MaintenanceStep.MAINTENANCE_STEP_DRAINING,
        MaintenanceStep.MAINTENANCE_STEP_DRAINING,
        MaintenanceStep.MAINTENANCE_STEP_APPLYING,
        MaintenanceStep.MAINTENANCE_STEP_CHECKING,
        MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK,
        MaintenanceStep.MAINTENANCE_STEP_PUTTING_BACK,
    ]:
        steps.append(String(number))
    assert_equal(seen.lines(), steps)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a package that names neither `drain` nor `resume` is launched nothing, has no params file, and is not among the record's
# services. Catches a package that names neither step being drained or put back.
def test_a_package_naming_no_drain_is_not_touched() raises:
    var rig = PlainRig.new("maintain-run-plain", NoHook())
    draining(rig, "alpha", "1.0.0")
    plain(rig, "gamma", "1.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "alpha drain", "hostkeeper cutover", "hostkeeper verify", "alpha resume"),
    )
    var ran = rig.launcher.additive_ran()
    for i in range(len(ran)):
        assert_false("gamma" in ran[i].unit, "no unit of gamma: " + ran[i].unit)
    var held = record(rig).value().copy()
    assert_equal(len(held.services), 1)
    assert_equal(held.services[0], name("alpha"))
    var dir = rig.maintenance_dir()
    assert_true(there(dir + "/alpha.params"))
    assert_false(there(dir + "/gamma.params"))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a run of macOS and Xcode named `XCODE, MACOS` launches `prepare`, two `cutover`s and `verify`; the params of the first
# `cutover` name `MACOS` alone, the second `XCODE` alone, and those of `prepare` and `verify` both; the record ends with both kinds
# applied in that order. Catches a run that applies Xcode first or gives one `cutover` both kinds.
def test_macos_is_applied_before_xcode_with_the_params_of_one_kind_each() raises:
    var rig = PlainRig.new("maintain-run-kinds", NoHook())
    var daemon = rig.daemon()
    var order = maintain(
        kinds_of(MaintenanceKind.MAINTENANCE_KIND_XCODE, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    )
    assert_equal(daemon.order(order), succeeded())
    assert_equal(
        launched(rig.launcher),
        strings("hostkeeper prepare", "hostkeeper cutover", "hostkeeper cutover", "hostkeeper verify"),
    )
    var both = strings("MAINTENANCE_KIND_MACOS", "MAINTENANCE_KIND_XCODE")
    assert_equal(kinds_in_params(params_of(rig.launcher, 0)), both)
    assert_equal(kinds_in_params(params_of(rig.launcher, 1)), strings("MAINTENANCE_KIND_MACOS"))
    assert_equal(kinds_in_params(params_of(rig.launcher, 2)), strings("MAINTENANCE_KIND_XCODE"))
    assert_equal(kinds_in_params(params_of(rig.launcher, 3)), both)
    var held = record(rig).value().copy()
    assert_equal(len(held.kinds), 2)
    assert_true(held.kinds[0].kind == RecordKind.macos())
    assert_true(held.kinds[0].applied)
    assert_true(held.kinds[1].kind == RecordKind.xcode())
    assert_true(held.kinds[1].applied)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves the hook's steps are this binary with `maintenance-hook` before the step, units `updater-hostkeeper-<step>-1`, no bound;
# a `drain` without a deadline is unbounded and a `resume` has the resume bound; their units are `updater-alpha-<step>-1`, and the
# drain's params file names the service and the run and no deadline. Catches a hook step launched as the wrong program, unit or
# bound.
def test_the_steps_are_launched_as_the_hook_and_the_services_hooks() raises:
    var rig = PlainRig.new("maintain-run-launch", NoHook())
    draining(rig, "alpha", "1.0.0")
    var daemon = rig.daemon()
    assert_equal(daemon.order(maintain(linux_kinds())), succeeded())
    var ran = rig.launcher.additive_ran()
    assert_equal(len(ran), 5)
    var exe = host_exe()
    assert_true(exe.byte_length() > 0, "this binary's path")
    var at = [0, 2, 3]
    var steps = strings("prepare", "cutover", "verify")
    for i in range(3):
        assert_equal(ran[at[i]].service, "hostkeeper")
        assert_equal(ran[at[i]].step, steps[i])
        assert_equal(ran[at[i]].unit, "updater-hostkeeper-" + steps[i] + "-1")
        assert_equal(ran[at[i]].executable, exe)
        assert_equal(ran[at[i]].hook_args, strings("maintenance-hook"))
        assert_equal(ran[at[i]].bound, Bound.unbounded())
    assert_equal(ran[1].service, "alpha")
    assert_equal(ran[1].step, "drain")
    assert_equal(ran[1].unit, "updater-alpha-drain-1")
    assert_equal(ran[1].bound, Bound.unbounded())
    assert_equal(ran[4].service, "alpha")
    assert_equal(ran[4].step, "resume")
    assert_equal(ran[4].unit, "updater-alpha-resume-1")
    assert_equal(ran[4].bound, _secs(RESUME_BOUND_SECS))
    var service = params_value(ran[1].params, SERVICE_KEY)
    assert_true(Bool(service), "the drain's params name the service")
    assert_equal(service.value(), "alpha")
    var run = params_value(ran[1].params, RUN_ID_KEY)
    assert_true(Bool(run), "the drain's params name the run")
    assert_equal(run.value(), String(RUN))
    assert_false(Bool(params_integer(ran[1].params, DRAIN_DEADLINE_KEY)))
    assert_false("drain_deadline_unix" in ran[1].params)
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a deadline of 300 with the unix clock at 1000000 bounds the drain by 300 seconds and puts the deadline 1000300 in its
# params; the `resume` keeps its own bound. Catches a drain deadline that is not the drain's bound or not told to the hook in unix
# seconds.
def test_a_drain_deadline_bounds_the_drain_and_is_told_in_unix_seconds() raises:
    var rig = PlainRig.new("maintain-run-deadline", NoHook())
    draining(rig, "alpha", "1.0.0")
    var daemon = rig.daemon().with_unix_clock(UnixSource.manual(1_000_000))
    var order = order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](300)))
    assert_equal(daemon.order(order), succeeded())
    var ran = rig.launcher.additive_ran()
    assert_equal(ran[1].step, "drain")
    assert_equal(ran[1].bound, _secs(300))
    var deadline = params_integer(ran[1].params, DRAIN_DEADLINE_KEY)
    assert_true(Bool(deadline), "the drain's params hold a deadline")
    assert_equal(deadline.value(), UInt64(1_000_300))
    assert_equal(ran[4].step, "resume")
    assert_equal(ran[4].bound, _secs(RESUME_BOUND_SECS))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves a deadline of 0 bounds the drain by one second and puts the deadline at the clock's second in its params. Catches a
# deadline of 0 that gives the drain no bound or a zero bound.
def test_a_drain_deadline_of_zero_bounds_the_drain_by_one_second() raises:
    var rig = PlainRig.new("maintain-run-deadline-zero", NoHook())
    draining(rig, "alpha", "1.0.0")
    var daemon = rig.daemon().with_unix_clock(UnixSource.manual(1_000_000))
    var order = order_of(String(ORDER), 1, terms(linux_kinds(), Optional[UInt64](0)))
    assert_equal(daemon.order(order), succeeded())
    var ran = rig.launcher.additive_ran()
    assert_equal(ran[1].step, "drain")
    assert_equal(ran[1].bound, _secs(1))
    var deadline = params_integer(ran[1].params, DRAIN_DEADLINE_KEY)
    assert_true(Bool(deadline), "the drain's params hold a deadline")
    assert_equal(deadline.value(), UInt64(1_000_000))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


# Proves an order of try 3 names every unit, the hook's and the services', with `-3`, and the record holds try 3. Catches units
# that ignore the order's try.
def test_the_units_of_a_turn_carry_the_orders_try() raises:
    var rig = PlainRig.new("maintain-run-try", NoHook())
    draining(rig, "alpha", "1.0.0")
    var daemon = rig.daemon()
    var order = order_of(String(ORDER), 3, terms(linux_kinds(), Optional[UInt64]()))
    assert_equal(daemon.order(order), succeeded())
    var units = List[String]()
    var ran = rig.launcher.additive_ran()
    for i in range(len(ran)):
        units.append(ran[i].unit)
    assert_equal(
        units,
        strings(
            "updater-hostkeeper-prepare-3",
            "updater-alpha-drain-3",
            "updater-hostkeeper-cutover-3",
            "updater-hostkeeper-verify-3",
            "updater-alpha-resume-3",
        ),
    )
    assert_equal(record(rig).value().order_try, UInt64(3))
    _ = rig.state  # the scratch directory goes with the last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
