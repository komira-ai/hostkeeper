# =============================================================================
# test_fakes.mojo -- the fakes of the runner's tests: the clock that moves when
# told to, the launcher that plays a script, and the scratch directories.
# =============================================================================
#
# New in the Mojo port: the Rust fakes (crates/hostkeeper-steps/tests/support/mod.rs)
# are test support there and have no tests of their own; the runner's tests stand
# on them, so each behaviour a test of the runner reads is held here.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step

from hostkeeper_steps._sys import join, list_names, write_atomic
from hostkeeper_steps.clock import BootIdError, Stamp
from hostkeeper_steps.fakes import (
    DEFER,
    ENV_FAIL,
    FAIL,
    FakeClock,
    FakeLauncher,
    HALT,
    IRREVERSIBLE_OK,
    OK,
    PENDING,
    Event,
    Reply,
    scratch,
)
from hostkeeper_steps.launcher import AdditiveCall, Bound, Invocation, StepCall, StepExit, ToolCall, ToolNetwork, ToolEnv


def _replies(a: Reply) -> List[Reply]:
    var out = List[Reply]()
    out.append(a.copy())
    return out^


def _replies2(a: Reply, b: Reply) -> List[Reply]:
    var out = List[Reply]()
    out.append(a.copy())
    out.append(b.copy())
    return out^


def _call(step: Step, params: String, unit: String) raises -> StepCall:
    return StepCall(
        "svc",
        Invocation(step, Optional[String]("/rel/new"), Optional[String](params)),
        List[String](),
        "/rel/new/hook",
        unit,
        Bound.seconds(300),
    )


def _code(ended: StepExit) -> Int:
    return ended.code.value()


# Proves the fake clock starts at 1000 seconds of boot `boot-a`, moves only when told
# to, shares its time with its copies, a sleep records its seconds and moves the clock
# by them, and a reboot with an empty id makes the boot id unreadable (the empty error
# of `the fake clock`). Catches a fake that moves by itself or whose copies do not
# share a time.
def test_the_fake_clock_moves_only_when_told_to() raises:
    var clock = FakeClock()
    var copy = clock.copy()
    assert_equal(clock.mono_secs(), UInt64(1000))
    assert_equal(clock.boot_id().as_str(), "boot-a")
    assert_equal(clock.mono_secs(), UInt64(1000))
    copy.advance(5)
    assert_equal(clock.mono_secs(), UInt64(1005))
    assert_equal(len(clock.slept()), 0)
    copy.sleep_secs(7)
    assert_equal(clock.mono_secs(), UInt64(1012))
    assert_equal(clock.slept()[0], UInt64(7))
    clock.reboot("boot-b")
    assert_equal(copy.boot_id().as_str(), "boot-b")
    clock.reboot("")
    var message = String()
    try:
        _ = copy.boot_id()
    except e:
        message = String(e)
        assert_equal(e.kind, BootIdError.EMPTY)
    assert_equal(message, "the boot id read from the fake clock is empty")
    assert_false(Bool(Stamp.now(clock).boot_id))


# Proves a scratch directory is new and empty each time: what an earlier run left in
# it is gone. Catches a scratch that keeps a previous run's files.
def test_a_scratch_directory_is_new_and_empty() raises:
    var dir = scratch(test_tmpdir(), "fakes_scratch")
    write_atomic(dir, "left", "x".as_bytes())
    assert_equal(len(list_names(dir)), 1)
    var again = scratch(test_tmpdir(), "fakes_scratch")
    assert_equal(again, dir)
    assert_equal(len(list_names(again)), 0)


# Proves the constants of the Rust support reply as they do: success exits 0, FAIL
# exits 1, DEFER exits 75 asking for 100 seconds, HALT exits 76, the irreversible and
# the pending successes and the environment failure each write their line. Catches a
# reply that differs from the Rust constant.
def test_the_replies_are_the_rust_constants() raises:
    var launcher = FakeLauncher()
    var dir = scratch(test_tmpdir(), "fakes_replies")
    write_atomic(dir, "params.toml", "[params]\n".as_bytes())
    var params = join(dir, "params.toml")
    var all = List[Reply]()
    all.append(OK())
    all.append(FAIL())
    all.append(DEFER())
    all.append(HALT())
    all.append(IRREVERSIBLE_OK())
    all.append(PENDING())
    all.append(ENV_FAIL())
    launcher.say(Step.CUTOVER, all^)
    var codes: List[Int] = [0, 1, 75, 76, 0, 0, 1]
    var lines: List[String] = [
        "",
        "",
        '{"retry_after_secs":100}',
        "",
        '{"reversible":false}',
        '{"promotion_pending":true}',
        '{"class":"environment","reason":"remote_down"}',
    ]
    for i in range(7):
        var ended = launcher.run(_call(Step.CUTOVER, params, "updater-svc-cutover-1"))
        assert_equal(_code(ended), codes[i])
        if lines[i].byte_length() == 0:
            assert_false(Bool(ended.last_line))
        else:
            assert_equal(ended.last_line.value(), lines[i])
        assert_equal(len(ended.stderr_tail), 0)


# Proves the fake launcher plays its script per step in order and then succeeds, a
# killed hook has no code, a hook that wrote has its standard error, and a hook that
# does not start or whose updater is lost is the launch error of that name. Catches a
# script that is not in order, shared between steps, or never ends in success.
def test_the_fake_launcher_plays_its_script() raises:
    var launcher = FakeLauncher()
    var dir = scratch(test_tmpdir(), "fakes_script")
    write_atomic(dir, "params.toml", "[params]\n".as_bytes())
    var params = join(dir, "params.toml")
    launcher.say(Step.VERIFY, _replies2(FAIL(), DEFER()))
    launcher.say(Step.ROLLBACK, _replies(Reply.killed()))
    var wrote_lines: List[String] = ["one", "two"]
    launcher.say(Step.CLEANUP, _replies(Reply.wrote(1, Optional[String]("last"), wrote_lines.copy())))
    launcher.say(Step.PREPARE, _replies2(Reply.no_start(), Reply.lost()))

    var verify = "updater-svc-verify-1"
    assert_equal(_code(launcher.run(_call(Step.VERIFY, params, verify))), 1)
    assert_equal(_code(launcher.run(_call(Step.CUTOVER, params, "updater-svc-cutover-1"))), 0)
    assert_equal(_code(launcher.run(_call(Step.VERIFY, params, verify))), 75)
    assert_equal(_code(launcher.run(_call(Step.VERIFY, params, verify))), 0)

    assert_false(Bool(launcher.run(_call(Step.ROLLBACK, params, "updater-svc-rollback-1")).code))
    assert_equal(_code(launcher.run(_call(Step.ROLLBACK, params, "updater-svc-rollback-1"))), 0)

    var wrote = launcher.run(_call(Step.CLEANUP, params, "updater-svc-cleanup-1"))
    assert_equal(_code(wrote), 1)
    assert_equal(wrote.last_line.value(), "last")
    assert_equal(len(wrote.stderr_tail), 2)
    assert_equal(wrote.stderr_tail[1], "two")

    var no_start = String()
    try:
        _ = launcher.run(_call(Step.PREPARE, params, "updater-svc-prepare-1"))
    except e:
        no_start = String(e)
    assert_equal(no_start, "the hook did not start: no such file")
    var lost = String()
    try:
        _ = launcher.run(_call(Step.PREPARE, params, "updater-svc-prepare-1"))
    except e:
        lost = String(e)
    assert_equal(lost, "the launcher failed: the updater died")

    var steps = launcher.steps()
    assert_equal(len(steps), 9)
    assert_true(steps[0] == Step.VERIFY)
    assert_true(steps[1] == Step.CUTOVER)
    assert_true(steps[8] == Step.PREPARE)
    assert_equal(len(launcher.runs()), 9)
    assert_equal(len(launcher.stops()), 0)


# Proves a run is logged with what the runner gave: the step, the unit, the
# executable, the bound, the artifact, the params file and what the params file held
# at the start of the run; the log is shared by copies and `clear` empties it. Catches
# a log that misses a field or is not shared with the copy the runner holds.
def test_the_fake_launcher_logs_each_run_with_its_params() raises:
    var launcher = FakeLauncher()
    var held = launcher.copy()
    var dir = scratch(test_tmpdir(), "fakes_log")
    write_atomic(dir, "params.toml", "[params]\nn = 1\n".as_bytes())
    var params = join(dir, "params.toml")
    _ = held.run(_call(Step.PREPARE, params, "updater-svc-prepare-1"))
    var runs = launcher.runs()
    assert_equal(len(runs), 1)
    var run = runs[0].copy()
    assert_equal(run.kind, Event.RUN)
    assert_true(run.step == Step.PREPARE)
    assert_equal(run.unit, "updater-svc-prepare-1")
    assert_equal(run.executable, "/rel/new/hook")
    assert_true(run.bound == Bound.seconds(300))
    assert_equal(run.artifact.value(), "/rel/new")
    assert_equal(run.params_file, params)
    assert_equal(run.params, "[params]\nn = 1\n")
    launcher.clear()
    assert_equal(len(held.events()), 0)


# Proves a stop is logged, the first `n` stops after `fail_stops(n)` fail with
# `systemd refused` (and are logged all the same), and later ones succeed. Catches
# a stop that is not logged or whose failures are not counted down.
def test_a_stop_is_logged_and_fails_as_many_times_as_told() raises:
    var launcher = FakeLauncher()
    launcher.fail_stops(1)
    var refused = String()
    try:
        launcher.stop("unit-a")
    except e:
        refused = String(e)
    assert_equal(refused, "the launcher failed: systemd refused")
    launcher.stop("unit-a")
    var stops = launcher.stops()
    assert_equal(len(stops), 2)
    assert_equal(stops[0], "unit-a")
    assert_equal(len(launcher.steps()), 0)
    assert_equal(launcher.events()[0].kind, Event.STOP)


# Proves the run `lose(n)` names fails with `the updater died` after it is logged, and
# the runs around it do not. Catches a lost run that is not logged or that loses
# another.
def test_the_run_that_is_lost_is_logged_and_fails() raises:
    var launcher = FakeLauncher()
    var dir = scratch(test_tmpdir(), "fakes_lose")
    write_atomic(dir, "params.toml", "".as_bytes())
    var params = join(dir, "params.toml")
    launcher.lose(2)
    _ = launcher.run(_call(Step.PREPARE, params, "updater-svc-prepare-1"))
    var lost = String()
    try:
        _ = launcher.run(_call(Step.CUTOVER, params, "updater-svc-cutover-1"))
    except e:
        lost = String(e)
    assert_equal(lost, "the launcher failed: the updater died")
    _ = launcher.run(_call(Step.VERIFY, params, "updater-svc-verify-1"))
    assert_equal(len(launcher.runs()), 3)


# Proves a run with no params file, and one whose params file is not there, are launch
# errors of the launcher (Rust panics in the fake), and that the fake runs no
# additive step and no tool. Catches a fake that runs without its params.
def test_the_fake_refuses_a_run_without_params_and_runs_nothing_else() raises:
    var launcher = FakeLauncher()
    var none = StepCall(
        "svc", Invocation(Step.PREPARE, None, None), List[String](), "/rel/hook", "updater-svc-prepare-1", Bound.seconds(60)
    )
    var message = String()
    try:
        _ = launcher.run(none)
    except e:
        message = String(e)
    assert_equal(message, "the launcher failed: the fake needs a params file")
    var dir = scratch(test_tmpdir(), "fakes_missing")
    var missing = String()
    try:
        _ = launcher.run(_call(Step.PREPARE, join(dir, "absent.toml"), "updater-svc-prepare-1"))
    except e:
        missing = String(e)
    assert_equal(missing, "the launcher failed: the params file exists: No such file or directory (os error 2)")
    assert_equal(len(launcher.events()), 0)

    var additive = String()
    try:
        _ = launcher.run_additive(
            AdditiveCall("svc", "uninstall", List[String](), "/p.toml", "/rel/hook", "updater-svc-uninstall-1", Bound.unbounded())
        )
    except e:
        additive = String(e)
    assert_equal(additive, "the hook did not start: this launcher runs no additive step, so `uninstall` of svc did not start")
    var tool = String()
    try:
        _ = launcher.run_tool(
            ToolCall("svc", "unit", "/usr/bin/tar", List[String](), 0, ToolNetwork.OFFLINE, None, None, List[ToolEnv]())
        )
    except e:
        tool = String(e)
    assert_equal(tool, "the hook did not start: this launcher runs no tool, so /usr/bin/tar for svc did not start")
    assert_equal(len(launcher.events()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
