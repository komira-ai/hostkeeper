# =============================================================================
# test_linux_adapters.mojo -- the Linux adapters' unit control: `systemctl` through the launcher `linux_adapters` is given, each
# command one child process of a `RunnerLauncher`, here over the fake command runner, so that every argument vector, its deadline
# and how each end is read are seen without a service manager.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/linux_adapters.rs, all five tests:
# the_linux_unit_control_runs_systemctl_for_each_call, a_systemctl_that_fails_is_an_error_naming_the_command,
# a_stop_of_a_unit_that_is_not_loaded_succeeds_and_a_start_of_one_fails,
# the_runner_launcher_passes_the_words_as_they_are and the_host_systemctl_waits_past_systemds_default_timeouts.
#
# Not ported: none. Deviations from the Rust, all of the shape of the language: a deadline is milliseconds (`deadline_ms()`, the
# 7 s of the Rust `DEADLINE` is 7000), `Adapters.linux` is `linux_adapters` over a `HostPlatform`, and the `own_job` field
# (`adapters.own_job.is_none()`, the launchd job of a Mac) does not exist in this build (the Mac is step H29), so that assertion
# has nothing to look at. An argument vector is compared as its words joined by a space (no word of these tests holds one, but
# the one of `the_runner_launcher_passes_the_words_as_they_are`, which is compared word by word).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake_io import FakeCommandRunner
from hostkeeper_observe.ports import CommandOutput
from hostkeeper_placed.unit_control import CommandLauncher, LaunchError, UnitControl, UnitControlError

from hostkeeper_daemon.adapters import (
    LinuxAdapters,
    RunnerLauncher,
    SYSTEMCTL_DEADLINE_MS,
    host_systemctl,
    linux_adapters,
)
from hostkeeper_daemon.platform import HostPlatform, PlatformKind

comptime DEADLINE_MS: UInt64 = 7000
"""How long each command of the adapters under test may run."""


# An end of a command with exit code `code` (none: a signal) and nothing printed.
def _exit(code: Optional[Int32]) -> CommandOutput:
    return CommandOutput(code, List[UInt8](), False)


# The Linux adapters over `runner`, each command bounded by `DEADLINE_MS`.
def _linux(runner: FakeCommandRunner) -> LinuxAdapters[RunnerLauncher[FakeCommandRunner]]:
    return linux_adapters(HostPlatform.linux(), RunnerLauncher[FakeCommandRunner](runner.copy(), DEADLINE_MS))


# Every command `runner` was asked to run, its words joined by a space, and whether each had the deadline `DEADLINE_MS`.
def _command_lines(runner: FakeCommandRunner, deadline_ms: UInt64) raises -> List[String]:
    var out = List[String]()
    var calls = runner.calls()
    for i in range(len(calls)):
        assert_equal(Int(calls[i].deadline_ms), Int(deadline_ms), "the deadline of command " + String(i))
        out.append(String(" ").join(calls[i].argv))
    return out^


def _assert_commands(runner: FakeCommandRunner, wanted: List[String]) raises:
    var seen = _command_lines(runner, DEADLINE_MS)
    assert_equal(len(seen), len(wanted))
    for i in range(len(wanted)):
        assert_equal(seen[i], wanted[i])


def _reload[U: UnitControl](units: U) -> Optional[UnitControlError]:
    try:
        units.daemon_reload()
    except e:
        return Optional[UnitControlError](e^)
    return None


def _stop[U: UnitControl](units: U, unit: String) -> Optional[UnitControlError]:
    try:
        units.stop_unit(unit)
    except e:
        return Optional[UnitControlError](e^)
    return None


def _start[U: UnitControl](units: U, unit: String) -> Optional[UnitControlError]:
    try:
        units.start_unit(unit)
    except e:
        return Optional[UnitControlError](e^)
    return None


# `got` is the failure of `action` for `why`.
def _failed(got: Optional[UnitControlError], action: String, why: String) raises:
    assert_true(Bool(got), "the call failed: " + action)
    assert_equal(got.value(), UnitControlError(action, why))


def _run[L: CommandLauncher](launcher: L, argv: List[String]) -> Optional[LaunchError]:
    try:
        launcher.run(argv)
    except e:
        return Optional[LaunchError](e^)
    return None


def _words(a: String, b: String = "", c: String = "") -> List[String]:
    var out = List[String]()
    out.append(a)
    if b != "":
        out.append(b)
    if c != "":
        out.append(c)
    return out^


# Proves a Linux set's unit control is `systemctl`: `daemon_reload`, `stop_unit`, `start_unit` and `is_active` each run the one
# `systemctl` command that does it, the unit after `--`, within the launcher's deadline; and the set is the Linux kind, with its
# units under `/etc/systemd/system` and the daemon's own unit `hostkeeper.service`. Catches a Linux set whose unit control is not
# `systemctl` (the unwired one refused every call, so a hooked update stopped before `cutover` and a rollback could not start the
# old version).
def test_the_linux_unit_control_runs_systemctl_for_each_call() raises:
    var runner = FakeCommandRunner()
    for _ in range(4):
        runner.then(_exit(Optional[Int32](Int32(0))))
    var adapters = _linux(runner)
    assert_true(adapters.kind == PlatformKind.LINUX)
    assert_equal(adapters.unit_dir, "/etc/systemd/system")
    assert_equal(adapters.own_unit, "hostkeeper.service")
    ref units = adapters.units

    assert_false(Bool(_reload(units)))
    assert_false(Bool(_stop(units, "web-a.service")))
    assert_false(Bool(_start(units, "web-b.service")))
    assert_true(units.is_active("web-b.service"))
    var wanted = List[String]()
    wanted.append("systemctl daemon-reload")
    wanted.append("systemctl stop -- web-a.service")
    wanted.append("systemctl start -- web-b.service")
    wanted.append("systemctl is-active --quiet -- web-b.service")
    _assert_commands(runner, wanted)


# Proves a failed `systemctl` is an error naming the command and why: an exit that is not 0, an end by a signal, a command that did
# not finish by its deadline, and one that could not start; and `is-active` reads every such end as not active. Catches a failed
# `systemctl` read as done.
def test_a_systemctl_that_fails_is_an_error_naming_the_command() raises:
    var runner = FakeCommandRunner()
    runner.then(_exit(Optional[Int32](Int32(1))))
    runner.then(_exit(Optional[Int32]()))
    runner.then_error(RunError.timed_out("systemctl"))
    runner.then_error(RunError.failed("systemctl", "No such file or directory (os error 2)"))
    runner.then(_exit(Optional[Int32](Int32(3))))
    runner.then(_exit(Optional[Int32]()))
    var units = _linux(runner).units.copy()

    _failed(_reload(units), "systemctl daemon-reload", "exit status 1")
    _failed(_stop(units, "web-a.service"), "systemctl stop -- web-a.service", "ended by a signal")
    _failed(
        _start(units, "web-b.service"),
        "systemctl start -- web-b.service",
        "systemctl did not finish within its deadline and was killed",
    )
    _failed(
        _start(units, "web-b.service"),
        "systemctl start -- web-b.service",
        "cannot run systemctl: No such file or directory (os error 2)",
    )
    # `systemctl is-active` exits 3 for an inactive unit.
    assert_false(units.is_active("web-b.service"))
    assert_false(units.is_active("web-b.service"))
    assert_equal(len(runner.calls()), 6)


# Proves the launcher keeps an exit code typed: exit 5 is `LaunchError.exit(5)`, an end by a signal is `LaunchError.failed`; and
# through the Linux unit control, a `systemctl stop` that exits 5 (the unit is not loaded: a first install's package never
# installed) is a stop that succeeded, while a `systemctl start` that exits 5 is still an error. Catches the rollback of a first
# install ending `link_failed` because its run unit does not exist yet.
def test_a_stop_of_a_unit_that_is_not_loaded_succeeds_and_a_start_of_one_fails() raises:
    var runner = FakeCommandRunner()
    runner.then(_exit(Optional[Int32](Int32(5))))
    runner.then(_exit(Optional[Int32]()))
    var launcher = RunnerLauncher[FakeCommandRunner](runner.copy(), DEADLINE_MS)
    var first = _run(launcher, _words("systemctl"))
    assert_true(Bool(first))
    assert_equal(first.value(), LaunchError.exit(5))
    var second = _run(launcher, _words("systemctl"))
    assert_true(Bool(second))
    assert_equal(second.value(), LaunchError.failed("ended by a signal"))

    var again = FakeCommandRunner()
    again.then(_exit(Optional[Int32](Int32(5))))
    again.then(_exit(Optional[Int32](Int32(5))))
    var units = _linux(again).units.copy()
    assert_false(Bool(_stop(units, "js-agent-crun.service")))
    _failed(_start(units, "js-agent-crun.service"), "systemctl start -- js-agent-crun.service", "exit status 5")
    var wanted = List[String]()
    wanted.append("systemctl stop -- js-agent-crun.service")
    wanted.append("systemctl start -- js-agent-crun.service")
    _assert_commands(again, wanted)


# Proves a runner launcher passes on the words it was given, as they are, and that an empty argument vector is no command: the
# words reach the runner unchanged (a word with a space, an empty word), and the runner's refusal of nothing to run is the error.
# Catches a launcher that passes on other words than it was given, or an empty argument vector as a command.
def test_the_runner_launcher_passes_the_words_as_they_are() raises:
    var runner = FakeCommandRunner()
    runner.then(_exit(Optional[Int32](Int32(0))))
    var launcher = RunnerLauncher[FakeCommandRunner](runner.copy(), DEADLINE_MS)
    assert_equal(Int(launcher.deadline_ms()), Int(DEADLINE_MS))
    var words = List[String]()
    words.append("prog")
    words.append("a b")
    words.append("")
    assert_false(Bool(_run(launcher, words)))
    var empty = _run(launcher, List[String]())
    assert_true(Bool(empty))
    assert_equal(empty.value(), LaunchError.failed("there is no program to run"))
    var calls = runner.calls()
    assert_equal(len(calls), 2)
    assert_equal(len(calls[0].argv), 3)
    assert_equal(calls[0].argv[0], "prog")
    assert_equal(calls[0].argv[1], "a b")
    assert_equal(calls[0].argv[2], "")
    assert_equal(Int(calls[0].deadline_ms), Int(DEADLINE_MS))
    assert_equal(len(calls[1].argv), 0)
    assert_equal(Int(calls[1].deadline_ms), Int(DEADLINE_MS))


# Proves the host's `systemctl` launcher waits `SYSTEMCTL_DEADLINE_MS`, longer than two of systemd's default start and stop
# timeouts (90 s each). Catches a host launcher bounded tighter than those, which would report a stop or start that was still
# going as failed.
def test_the_host_systemctl_waits_past_systemds_default_timeouts() raises:
    assert_equal(Int(host_systemctl().deadline_ms()), Int(SYSTEMCTL_DEADLINE_MS))
    assert_true(SYSTEMCTL_DEADLINE_MS > UInt64(2 * 90 * 1000))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
