# =============================================================================
# test_scripted_systemctl.mojo -- the observer's cases on a scripted `systemctl`: an `Observer` over a `SystemdManager` over
# the real `ProcessRunner`, whose program is a shell script the test writes into its scratch directory in place of
# `systemctl`. New in the Mojo port (the Rust tests reach the systemd adapter only through a recorded answer, in restarts.rs,
# and the real runner only through adapters.rs): this file runs the whole path from `observe` to a child process.
# =============================================================================
#
# How it works: `_ScriptRunner` is a `CommandRunner` that swaps the first word of the argv (`systemctl`) for the absolute path
# of the script and calls the real `ProcessRunner`. The script takes the unit from the last word, counts its calls in
# `<unit>.calls`, records its arguments in `<unit>.args`, and then answers from the files the test wrote: `<unit>.<n>` for
# its n-th call when there is one, else `<unit>.steady`; with `<unit>.broken` present it exits 1; with a FIFO `<unit>.hang`
# present it blocks reading it, which nobody writes, until the runner's deadline kills it. Nothing here depends on time: the
# hang case passes because the script never ends, whatever the deadline.
#
# Ported: none (new). Tests: live, stopped, not-found, transitioning, a unit that changes between the two reads, a failing
# systemctl (exit 1) and a systemctl that never ends.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config._text import same_optional

from hostkeeper_steps._sys import chmod, join, lstat, mkfifo, read_text, write_atomic
from hostkeeper_steps.fakes import scratch

from hostkeeper_observe.command import MAX_STDOUT, ProcessRunner
from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake import FakeExpectedExe, FakeHealthClient, FakeProcessProbe
from hostkeeper_observe.limits import digest_of
from hostkeeper_observe.observe import (
    Current,
    HealthView,
    Observation,
    ObserveOptions,
    RunUnitRestarts,
    ServiceInput,
    ServiceState,
    UnobservedReason,
    VersionView,
)
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import CommandOutput, CommandRunner, Deadline, ExeStat, UnitRestarts
from hostkeeper_observe.systemd import SHOW_PROPERTIES, SystemdManager

comptime A = "tierstore@9301.service"
"""The first instance of the run set."""
comptime B = "tierstore@9302.service"
"""The second instance of the run set."""
comptime URL_A = "http://127.0.0.1:9301/healthz"
"""The health URL of the first instance."""
comptime PID: UInt32 = 101
"""The main process of the serving instance."""


struct _ScriptRunner(CommandRunner, Copyable, Movable):
    """The real runner, run on the script in place of the program the argv names."""

    var script: String
    """The absolute path of the script."""
    var inner: ProcessRunner
    """The real runner."""

    def __init__(out self, script: String):
        self.script = script
        self.inner = ProcessRunner(MAX_STDOUT)

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        """Runs the script with the argv's other words, its first word swapped for the script's path."""
        var swapped = List[String]()
        swapped.append(self.script)
        for i in range(1, len(argv)):
            swapped.append(argv[i])
        return self.inner.run(swapped, deadline_ms)


comptime _Obs = Observer[SystemdManager[_ScriptRunner], FakeProcessProbe, FakeHealthClient, FakeExpectedExe]
"""The observer over the scripted systemctl and the fakes of the other ports."""


def _put(dir: String, name: String, text: String) raises:
    """Writes the file `name` of the test's scratch directory."""
    write_atomic(dir, name, text.as_bytes())


def _script_text(dir: String) -> String:
    """The script that stands for `systemctl`, answering from the files in `dir`."""
    return (
        "#!/bin/sh\n"
        + "dir='"
        + dir
        + "'\n"
        + "for unit; do :; done\n"
        + 'n=0\nif [ -f "$dir/$unit.calls" ]; then n=$(cat "$dir/$unit.calls"); fi\n'
        + 'n=$((n + 1))\necho "$n" > "$dir/$unit.calls"\n'
        + 'for a; do echo "$a"; done > "$dir/$unit.args"\n'
        + 'if [ -p "$dir/$unit.hang" ]; then read line < "$dir/$unit.hang"; fi\n'
        + 'if [ -f "$dir/$unit.broken" ]; then echo "systemctl exploded" >&2; exit 1; fi\n'
        + 'if [ -f "$dir/$unit.$n" ]; then cat "$dir/$unit.$n"; else cat "$dir/$unit.steady"; fi\n'
    )


def _shown(load: String, active: String, sub: String, pid: String, restarts: String) -> String:
    """What `systemctl show` prints for a unit: its load, activity, sub state and main pid, and the restart properties
    `restarts` (empty for a unit that has none)."""
    return (
        "LoadState="
        + load
        + "\nActiveState="
        + active
        + "\nSubState="
        + sub
        + "\nMainPID="
        + pid
        + "\n"
        + restarts
    )


def _serving() -> String:
    """A unit that serves as pid 101, restarted twice."""
    return _shown("loaded", "active", "running", "101", "NRestarts=2\nResult=success\nExecMainCode=0\nExecMainStatus=0\n")


def _standby() -> String:
    """A unit that is inactive by design and was never restarted."""
    return _shown("loaded", "inactive", "dead", "0", "NRestarts=0\nResult=success\nExecMainCode=0\nExecMainStatus=0\n")


struct _Bench(Movable):
    """A scratch directory with the script in it, the fakes of the other ports, and an observer over the scripted
    `systemctl`."""

    var dir: String
    """The scratch directory."""
    var script: String
    """The path of the script."""
    var process: FakeProcessProbe
    var health: FakeHealthClient
    var expected: FakeExpectedExe
    var observer: _Obs

    def __init__(out self, name: String, deadline_ms: UInt64) raises:
        var dir = scratch(test_tmpdir(), name)
        _put(dir, "systemctl", _script_text(dir))
        var script = join(dir, "systemctl")
        chmod(script, 0o755)
        var process = FakeProcessProbe()
        process.set(PID, UInt64(5000), ExeStat(UInt64(50000000), Int64(1000), Int64(5)), digest_of(UInt8(7)))
        var expected = FakeExpectedExe()
        expected.seal("tierstore", "1.5.0", digest_of(UInt8(7)))
        var health = FakeHealthClient()
        health.answer(URL_A, UInt16(200))
        var manager = SystemdManager(_ScriptRunner(script), deadline_ms)
        self.observer = _Obs(manager^, process.copy(), health.copy(), expected.copy(), ObserveOptions())
        self.dir = dir^
        self.script = script^
        self.process = process^
        self.health = health^
        self.expected = expected^

    def answer(self, unit: String, text: String) raises:
        """The unit's steady answer."""
        _put(self.dir, unit + ".steady", text)

    def answer_call(self, unit: String, n: Int, text: String) raises:
        """The unit's answer to its n-th call."""
        _put(self.dir, unit + "." + String(n), text)

    def calls(self, unit: String) raises -> String:
        """How many times the script was run for `unit`, as its text."""
        return read_text(join(self.dir, unit + ".calls"))

    def observe(self) -> ServiceState:
        """Observes tierstore recorded at 1.5.0 and gives its state."""
        return self.observe_all().state.copy()

    def observe_all(self) -> Observation:
        """Observes tierstore recorded at 1.5.0."""
        var run = List[String]()
        run.append(A)
        run.append(B)
        var svc = ServiceInput(
            "tierstore",
            Optional[Current](Current(run^, Optional[String]("http://127.0.0.1:{port}/healthz"))),
            Optional[String]("1.5.0"),
        )
        return self.observer.observe(svc, Deadline(UInt64(2000), UInt64(3000)))


def _unobserved(reason: UnobservedReason, detail: String) -> ServiceState:
    """A discarded round."""
    return ServiceState.unobserved(reason, detail)


def _manager_says(unit: String, why: String) -> String:
    """The detail of a round discarded because the manager could not tell the state of `unit`."""
    return "the service manager cannot tell the state of " + unit + ": " + why


# Proves the whole path, from `observe` through the systemd adapter and the real runner to a child process: a serving unit
# and an inactive standby give a live service with its version confirmed, its URL healthy and the restarts of both units; the
# unit set is read twice, so the script ran twice for each unit; and the child was run as `systemctl show`'s argument list
# says, the properties and `--` before the unit.
#
# Catches: a runner that does not run the program, an argument list that differs from the one systemd is asked with, or a
# round that reads the unit set once.
def test_a_scripted_systemctl_gives_a_live_service() raises:
    var bench = _Bench("scripted_systemctl_live", UInt64(5000))
    bench.answer(A, _serving())
    bench.answer(B, _standby())
    var seen = bench.observe_all()
    assert_true(seen.state == ServiceState.live(), String(seen))
    assert_true(seen.version == VersionView.recorded("1.5.0", True), String(seen))
    assert_true(seen.health == HealthView.healthy(), String(seen))
    assert_false(Bool(seen.reason_token()))
    assert_equal(len(seen.restarts), 2)
    assert_equal(seen.restarts[0].unit, A)
    assert_true(seen.restarts[0].restarts == UnitRestarts(UInt32(2), "success", None))
    assert_equal(seen.restarts[1].unit, B)
    assert_true(seen.restarts[1].restarts == UnitRestarts(UInt32(0), "success", None))
    assert_equal(bench.calls(A), "2\n")
    assert_equal(bench.calls(B), "2\n")
    var args = read_text(join(bench.dir, A + ".args"))
    assert_equal(args, "show\n" + SHOW_PROPERTIES + "\n--\n" + A + "\n")


# Proves a unit that is inactive and one that failed, as `systemctl show` says them, give a stopped service that still
# carries the restarts of the unit that failed.
#
# Catches: a `failed` read as live or as an error, or a stopped service whose counts are lost.
def test_a_scripted_systemctl_gives_a_stopped_service() raises:
    var bench = _Bench("scripted_systemctl_stopped", UInt64(5000))
    bench.answer(A, _standby())
    bench.answer(
        B,
        _shown("loaded", "failed", "failed", "0", "NRestarts=3\nResult=exit-code\nExecMainCode=1\nExecMainStatus=1\n"),
    )
    var seen = bench.observe_all()
    assert_true(seen.state == ServiceState.stopped(), String(seen))
    assert_true(same_optional(seen.reason_token(), Optional[String]("stopped")))
    assert_equal(len(seen.restarts), 2)
    assert_true(seen.restarts[1].restarts == UnitRestarts(UInt32(3), "exit-code", Optional[Int32](Int32(1))))


# Proves units the manager does not know (`LoadState=not-found`, which systemd prints with ActiveState inactive) give an
# absent service with no restarts, and that no URL was asked.
#
# Catches: a unit systemd does not know read as stopped.
def test_a_scripted_systemctl_gives_an_absent_service() raises:
    var bench = _Bench("scripted_systemctl_absent", UInt64(5000))
    var missing = _shown("not-found", "inactive", "dead", "0", "NRestarts=0\nResult=success\n")
    bench.answer(A, missing)
    bench.answer(B, missing)
    var seen = bench.observe_all()
    assert_true(seen.state == ServiceState.absent(), String(seen))
    assert_equal(len(seen.restarts), 0)
    assert_equal(len(bench.health.requests()), 0)


# Proves a unit that is starting gives a transitioning service even beside an inactive one, and that nothing is probed while
# it moves.
#
# Catches: a unit in `activating` counted as stopped or as live.
def test_a_scripted_systemctl_gives_a_transitioning_service() raises:
    var bench = _Bench("scripted_systemctl_transitioning", UInt64(5000))
    bench.answer(A, _shown("loaded", "activating", "start", "0", ""))
    bench.answer(B, _standby())
    var seen = bench.observe_all()
    assert_true(seen.state == ServiceState.transitioning(), String(seen))
    assert_true(seen.health == HealthView.not_probed())
    assert_equal(len(bench.health.requests()), 0)


# Proves a unit whose main process changes between the two reads of the unit set, as the script answers its first call and
# its second differently, discards the round as `changed_during_round` naming both reads.
#
# Catches: a round believed across a restart, or the second read answered from the first.
def test_a_scripted_systemctl_that_changes_between_the_reads_is_unobserved() raises:
    var bench = _Bench("scripted_systemctl_changes", UInt64(5000))
    bench.answer(A, _serving())
    bench.answer_call(A, 2, _shown("loaded", "active", "running", "103", "NRestarts=3\nResult=success\n"))
    bench.answer(B, _standby())
    var state = bench.observe()
    assert_true(
        state
        == _unobserved(
            UnobservedReason.CHANGED_DURING_ROUND,
            "tierstore@9301.service changed while it was observed: Active pid Some(101), then Active pid Some(103)",
        ),
        String(state),
    )
    assert_equal(bench.calls(A), "2\n")


# Proves a systemctl that exits 1 is an error of the manager, never a state: the round is unobserved with the manager's
# reason and the exit code, and the second unit is not asked.
#
# Catches: a failing systemctl read as a stopped or absent service.
def test_a_scripted_systemctl_that_fails_is_unobserved() raises:
    var bench = _Bench("scripted_systemctl_fails", UInt64(5000))
    _put(bench.dir, A + ".broken", "")
    bench.answer(B, _standby())
    var state = bench.observe()
    assert_true(
        state == _unobserved(UnobservedReason.MANAGER_ERROR, _manager_says(A, "systemctl show exited with code 1")),
        String(state),
    )
    var second = lstat(join(bench.dir, B + ".calls"))
    assert_false(Bool(second), "the second unit was asked after the first failed")


# Proves a systemctl that never ends is killed at its deadline and is an error of the manager, never a state: the script
# blocks on a FIFO nobody writes, the runner's deadline ends it, and the round is unobserved with the timed-out text of the
# program that was run.
#
# Catches: a hung systemctl hanging the round, or read as a stopped or absent service.
def test_a_scripted_systemctl_that_never_ends_is_unobserved() raises:
    var bench = _Bench("scripted_systemctl_hangs", UInt64(300))
    bench.answer(A, _serving())
    bench.answer(B, _standby())
    mkfifo(join(bench.dir, A + ".hang"), 0o600)
    var state = bench.observe()
    assert_true(
        state
        == _unobserved(
            UnobservedReason.MANAGER_ERROR,
            _manager_says(A, bench.script + " did not finish within its deadline and was killed"),
        ),
        String(state),
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
