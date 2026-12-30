# =============================================================================
# test_systemd_launcher_runs.mojo -- the systemd step launcher over a scripted spawner: the command line each kind of run gives
# `systemd-run`, how the end of the run is read (the exit code, the last line, the end of standard error, the cut of a tool's
# streams), what a stop of the unit does to the run it ends, and every refusal of the launcher itself.
# =============================================================================
#
# The port of the behaviour of `SystemdLauncher` of crates/hostkeeper-steps/src/systemd.rs (lines 330-540). The Rust tests of the
# launcher over a fake spawner, crates/hostkeeper-steps/tests/systemd.rs, systemd_additive.rs and systemd_stop.rs, are ported
# in test_systemd_launcher_steps.mojo, test_systemd_launcher_additive.mojo and test_systemd_launcher_stop.mojo; this file holds
# the further cases written for the Mojo port, for the code the package's coverage gate measures. (The Rust privileged tests,
# crates/hostkeeper-privileged/tests/transient_unit.rs, run the launcher against systemd as root.) The command lines themselves
# are the business of systemd_command, whose tests are elsewhere.
#
# Not ported: the runs against a real systemd (they need root).
# Deviations from the Rust: the spawner is a double of this file that answers what a test scripted, in order, and can mark a
# stop of the unit while the run is under way (`Stops.insert`, what `stop` does first); the Rust `Mutex<BTreeSet<String>>` is
# the launcher's `Stops` handle.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hook import Step
from hostkeeper_steps._sys import IoError, chmod, write_atomic
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    Invocation,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolEnv,
    ToolExit,
    ToolNetwork,
)
from hostkeeper_steps.step_log import Captured, NoLog, StepLog

from hostkeeper_daemon.systemd_command import Program, Spawner
from hostkeeper_daemon.systemd_launcher import Stops, SystemdLauncher, ended, spawned, stopped
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime UNIT = "updater-web-cutover-7"
"""The unit of the runs the tests make."""
comptime PARAMS = "/var/lib/updater/state/web/params.toml"
"""The params file every call names."""


# What the double was asked to run.
struct _World(Movable):
    var lines: List[String]
    """Each spawn as `<Program> <arguments joined by a space>`."""
    var replies: List[Captured]
    """What the next spawns answer, first first; a spawn with nothing left answers an end with code 0 and no output."""
    var failure: Optional[IoError]
    """When set, every spawn fails with it."""
    var stops: Optional[Stops]
    """The stops of the launcher under test."""
    var stop_during: String
    """When not empty, a run of `systemd-run` marks this unit as stopped while it runs."""

    def __init__(out self):
        self.lines = List[String]()
        self.replies = List[Captured]()
        self.failure = Optional[IoError]()
        self.stops = Optional[Stops]()
        self.stop_during = String()


struct _Fake(Spawner, Copyable, Movable):
    """The spawner of the tests: a handle on one `_World`."""

    var world: ArcPointer[_World]

    def __init__(out self, world: ArcPointer[_World]):
        self.world = world.copy()

    def spawn(self, program: Program, args: List[String]) raises IoError -> Captured:
        self.world[].lines.append(String(program) + " " + String(" ").join(args))
        if self.world[].failure:
            raise self.world[].failure.value().copy()
        if program == Program.SYSTEMD_RUN and self.world[].stop_during.byte_length() > 0:
            self.world[].stops.value().insert(self.world[].stop_during)
        if len(self.world[].replies) == 0:
            return Captured(Optional[Int](0), Ring(), Ring())
        return self.world[].replies.pop(0)


struct _Log(StepLog, Copyable, Movable):
    """A log that keeps what it is given, as `<unit> | <captured>`."""

    var seen: ArcPointer[List[String]]

    def __init__(out self):
        self.seen = ArcPointer[List[String]](List[String]())

    def log(self, unit: String, captured: Captured):
        self.seen[].append(unit + " | " + String(captured))


struct _Rig(Movable):
    """A scratch directory, the double and the stops the launcher under test shares with it."""

    var scratch: Scratch
    var world: ArcPointer[_World]
    var stops: Stops

    def __init__(out self, name: String) raises:
        self.scratch = Scratch.new(name)
        self.world = ArcPointer[_World](_World())
        self.stops = Stops()
        self.world[].stops = Optional[Stops](self.stops.copy())

    def launcher(self) -> SystemdLauncher[_Fake, NoLog]:
        return SystemdLauncher[_Fake, NoLog](_Fake(self.world), NoLog(), self.stops)

    def reply(self, code: Optional[Int], wrote: String, err: String):
        """The next spawn answers an end with `code` that wrote `wrote` and `err`."""
        var o = Ring()
        o.push(wrote.as_bytes())
        var e = Ring()
        e.push(err.as_bytes())
        self.world[].replies.append(Captured(code.copy(), o^, e^))

    def reply_rings(self, code: Optional[Int], var wrote: Ring, var err: Ring):
        """The next spawn answers an end with `code` and these streams."""
        self.world[].replies.append(Captured(code.copy(), wrote^, err^))

    def lines(self) -> List[String]:
        return self.world[].lines.copy()

    def file(self, name: String, mode: Int) raises -> String:
        """A file `name` of the scratch directory with mode `mode`."""
        write_atomic(self.scratch.path, name, "#!/bin/sh\n".as_bytes())
        var path = self.scratch.join(name)
        chmod(path, mode)
        return path


def _head() -> String:
    """The start of every line of `systemd-run` the tests see, up to the bound."""
    return "SystemdRun --system --quiet --wait --collect --pipe --unit=" + String(UNIT)


def _step_call(executable: String) -> StepCall:
    """A `cutover` of `web` through `executable` in `UNIT`, bounded at 30 seconds."""
    return StepCall(
        "web",
        Invocation(Step.CUTOVER, Optional[String](), Optional[String](String(PARAMS))),
        List[String](),
        executable,
        String(UNIT),
        Bound(False, 30),
    )


def _additive_call(executable: String, bound: Bound) -> AdditiveCall:
    """An `uninstall` of `web` through `executable` and the hook argument `update-hook`, in `UNIT`."""
    var hook_args = List[String]()
    hook_args.append("update-hook")
    return AdditiveCall("web", "uninstall", hook_args, String(PARAMS), executable, String(UNIT), bound)


def _tool_call(program: String) -> ToolCall:
    """An offline tool of `web` with the argument `${Version}`, bounded at 60 seconds."""
    var args = List[String]()
    args.append("-f")
    args.append("${Version}")
    return ToolCall(
        "web",
        String(UNIT),
        program,
        args,
        60,
        ToolNetwork.OFFLINE,
        Optional[List[String]](),
        Optional[String](),
        List[ToolEnv](),
    )


def _bytes(text: String) -> List[UInt8]:
    var out = List[UInt8]()
    out.extend(text.as_bytes())
    return out^


def _tail(*lines: String) -> List[String]:
    var out = List[String]()
    for line in lines:
        out.append(line.copy())
    return out^


def _run_error[L: StepLauncher](launcher: L, call: StepCall) raises -> LaunchError:
    """The error `launcher.run(call)` gives; a run that succeeds is an error of the test."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        _ = launcher.run(call)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the run did not fail")
    return error^


def _additive_error[L: StepLauncher](launcher: L, call: AdditiveCall) raises -> LaunchError:
    """The error `launcher.run_additive(call)` gives."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        _ = launcher.run_additive(call)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the additive run did not fail")
    return error^


def _tool_error[L: StepLauncher](launcher: L, call: ToolCall) raises -> LaunchError:
    """The error `launcher.run_tool(call)` gives."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        _ = launcher.run_tool(call)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the tool run did not fail")
    return error^


def _stop_error[L: StepLauncher](launcher: L, unit: String) raises -> LaunchError:
    """The error `launcher.stop(unit)` gives."""
    var error = LaunchError.launcher("no error")
    var did_fail = False
    try:
        launcher.stop(unit)
    except e:
        did_fail = True
        error = e.copy()
    if not did_fail:
        raise Error("the stop did not fail")
    return error^


def _same(got: StepExit, want: StepExit) raises:
    assert_true(got == want, String(got) + " is not " + String(want))


# Proves a step run starts `systemd-run` once with the line the step has (its unit, its bound, the hook, its step and its params
# file) and reads the end as the exit code, the last line of standard output that is not blank, and the end of standard error.
# Catches a launcher that starts the wrong program, drops an argument, or reads another line or stream.
def test_a_step_runs_systemd_run_and_is_read_as_its_exit_code_last_line_and_error_tail() raises:
    var rig = _Rig("sdl-step")
    var exe = rig.file("hook", 0o755)
    rig.reply(Optional[Int](75), 'noise\n{"ok":1}\n\n', "first\nboom\n")
    var got = SystemdLauncher[_Fake, NoLog].new(_Fake(rig.world)).run(_step_call(exe))
    _same(got, StepExit(Optional[Int](75), Optional[String]('{"ok":1}'), _tail("first", "boom")))
    var lines = rig.lines()
    assert_equal(len(lines), 1)
    assert_equal(
        lines[0], _head() + " --property=RuntimeMaxSec=30 -- " + exe + " cutover --params " + String(PARAMS)
    )
    _ = rig^


# Proves a launcher given a log gives it the unit and what was captured after the run, and the launcher it came from (no log)
# still runs, as one with the same stops. Catches a launcher that never logs, logs another unit, or loses the stops in
# `with_log`.
def test_a_launcher_with_a_log_gives_it_the_unit_and_what_the_run_captured() raises:
    var rig = _Rig("sdl-log")
    var exe = rig.file("hook", 0o755)
    rig.reply(Optional[Int](0), "hi\n", "")
    var log = _Log()
    var logged = rig.launcher().with_log(log.copy())
    _same(logged.run(_step_call(exe)), StepExit(Optional[Int](0), Optional[String]("hi"), List[String]()))
    assert_equal(len(log.seen[]), 1)
    assert_equal(log.seen[][0], String(UNIT) + " | Captured { code: Some(0), stdout: 3 bytes, stderr: 0 bytes }")
    _same(rig.launcher().run(_step_call(exe)), StepExit(Optional[Int](0), Optional[String](), List[String]()))
    assert_equal(len(log.seen[]), 1)
    _ = rig^


# Proves a run that `stop` stopped while it ran has no exit code whatever `systemd-run` exited with, and keeps its last line;
# the next run of the unit, nobody stopped, has its code. Catches a step the dead-man stopped that reads as one that succeeded,
# or a stop that is remembered for the run after.
def test_a_run_that_a_stop_ended_has_no_exit_code_and_the_next_run_has_its_own() raises:
    var rig = _Rig("sdl-stopped-run")
    var exe = rig.file("hook", 0o755)
    var log = _Log()
    var launcher = rig.launcher().with_log(log.copy())
    rig.world[].stop_during = String(UNIT)
    rig.reply(Optional[Int](0), "{}\n", "")
    _same(launcher.run(_step_call(exe)), StepExit(Optional[Int](), Optional[String]("{}"), List[String]()))
    assert_true("code: Some(0)" in log.seen[][0], log.seen[][0])
    rig.world[].stop_during = String()
    rig.reply(Optional[Int](0), "{}\n", "")
    _same(launcher.run(_step_call(exe)), StepExit(Optional[Int](0), Optional[String]("{}"), List[String]()))
    assert_false(rig.stops.remove(String(UNIT)))
    _ = rig^


# Proves a stop of a unit starts `systemctl stop --system <unit>`, and a stop of an earlier run says nothing of a later run of
# the unit, whether that stop worked or failed. Catches a launcher that keeps the mark of a stop for a run that began after it.
def test_a_stop_before_a_run_says_nothing_of_the_run() raises:
    var rig = _Rig("sdl-stop-before")
    var exe = rig.file("hook", 0o755)
    var launcher = rig.launcher()
    launcher.stop(String(UNIT))
    rig.reply(Optional[Int](1), "", "no\n")
    assert_equal(_stop_error(launcher, String(UNIT)).message, "systemctl stop " + String(UNIT) + " exited with Some(1): no")
    rig.reply(Optional[Int](0), "", "")
    _same(launcher.run(_step_call(exe)), StepExit(Optional[Int](0), Optional[String](), List[String]()))
    var lines = rig.lines()
    assert_equal(len(lines), 3)
    assert_equal(lines[0], "Systemctl stop --system " + String(UNIT))
    assert_equal(lines[1], "Systemctl stop --system " + String(UNIT))
    assert_true(lines[2].startswith(_head()), lines[2])
    _ = rig^


# Proves a stop is read as done for exit 0 and for exit 5 (the unit is not loaded: nothing to stop), and any other end is the
# launcher's failure naming the unit, the code as Rust's `Debug` writes it, and the trimmed standard error: `Some(1)` and
# `None` (killed by a signal). Catches a stop of a unit that is gone that fails, or a failed stop that passes.
def test_a_stop_is_done_for_exit_0_and_5_and_is_the_launchers_failure_for_any_other_end() raises:
    var rig = _Rig("sdl-stop-ends")
    var launcher = rig.launcher()
    rig.reply(Optional[Int](0), "", "")
    launcher.stop("u0")
    rig.reply(Optional[Int](5), "", "Unit u5.service not loaded.\n")
    launcher.stop("u5")
    rig.reply(Optional[Int](1), "", "  Failed to stop u1.service: busy \n\n")
    var failed = _stop_error(launcher, "u1")
    assert_equal(failed.kind, LaunchError.LAUNCHER)
    assert_equal(failed.message, "systemctl stop u1 exited with Some(1): Failed to stop u1.service: busy")
    rig.reply(Optional[Int](), "", "")
    assert_equal(_stop_error(launcher, "u2").message, "systemctl stop u2 exited with None: ")
    _ = rig^


# Proves `stopped` answers the same on a `Captured` given to it directly, and `ended` reads the exit code unless the run was
# stopped, with the last line and the end of standard error either way. Catches the two readings of the end of a run
# disagreeing.
def test_the_reading_functions_answer_what_the_launcher_uses() raises:
    var out = Ring()
    out.push("a\nb\n".as_bytes())
    var err = Ring()
    err.push("e\n".as_bytes())
    var captured = Captured(Optional[Int](2), out^, err^)
    _same(ended(captured, "u", False), StepExit(Optional[Int](2), Optional[String]("b"), _tail("e")))
    _same(ended(captured, "u", True), StepExit(Optional[Int](), Optional[String]("b"), _tail("e")))
    var raised = False
    try:
        stopped("u", captured)
    except e:
        raised = True
        assert_equal(e.message, "systemctl stop u exited with Some(2): e")
    assert_true(raised, "a stop that exited 2 passed")


# Proves the stops handle marks a unit once however often it is marked, takes a mark away once, answers whether it was marked,
# keeps the marks of other units, and its copies are one set. Catches a set that grows with each mark, loses another unit's
# mark, or a copy that has a set of its own.
def test_the_stops_are_a_set_shared_by_its_copies() raises:
    var stops = Stops()
    var copy = stops.copy()
    assert_false(stops.remove("a"))
    stops.insert("a")
    copy.insert("a")
    copy.insert("b")
    assert_true(stops.remove("b"))
    assert_false(stops.remove("b"))
    assert_true(copy.remove("a"))
    assert_false(stops.remove("a"))


# Proves an additive step is run as `<executable> <hook_args...> <step> --params <params>` in its unit with the bound of the
# call (`infinity` for none), read as a step is read, and with no exit code when a stop ended it. Catches an additive run that
# misorders the hook's arguments, gives it a bound the call did not, or reads a stopped run as a success.
def test_an_additive_step_runs_with_the_hook_arguments_before_the_step() raises:
    var rig = _Rig("sdl-additive")
    var exe = rig.file("hook", 0o755)
    rig.reply(Optional[Int](76), "line\n", "why\n")
    _same(
        rig.launcher().run_additive(_additive_call(exe, Bound(False, 90))),
        StepExit(Optional[Int](76), Optional[String]("line"), _tail("why")),
    )
    rig.world[].stop_during = String(UNIT)
    rig.reply(Optional[Int](0), "", "")
    _same(
        rig.launcher().run_additive(_additive_call(exe, Bound.unbounded())),
        StepExit(Optional[Int](), Optional[String](), List[String]()),
    )
    var lines = rig.lines()
    assert_equal(lines[0], _head() + " --property=RuntimeMaxSec=90 -- " + exe + " update-hook uninstall --params " + String(PARAMS))
    assert_equal(
        lines[1], _head() + " --property=RuntimeMaxSec=infinity -- " + exe + " update-hook uninstall --params " + String(PARAMS)
    )
    _ = rig^


# Proves a tool is run in its unit with the line the call gives (offline, `$` doubled), and answers the exit code and the kept
# bytes of both streams, uncut; when a stop ended it, no exit code. Catches a tool run that loses a stream, passes `$` to
# systemd as it is, or reads a stopped tool as one that succeeded.
def test_a_tool_is_run_and_answers_its_code_and_the_bytes_of_both_streams() raises:
    var rig = _Rig("sdl-tool")
    var exe = rig.file("tool", 0o755)
    rig.reply(Optional[Int](3), "out", "err")
    var got = rig.launcher().run_tool(_tool_call(exe))
    assert_true(got == ToolExit(Optional[Int](3), _bytes("out"), _bytes("err"), False), String(got))
    rig.world[].stop_during = String(UNIT)
    rig.reply(Optional[Int](0), "x", "")
    var stopped_run = rig.launcher().run_tool(_tool_call(exe))
    assert_true(stopped_run == ToolExit(Optional[Int](), _bytes("x"), List[UInt8](), False), String(stopped_run))
    assert_equal(
        rig.lines()[0],
        _head() + " --property=RuntimeMaxSec=60 --property=PrivateNetwork=yes -- " + exe + " -f $${Version}",
    )
    _ = rig^


# Proves a tool's result is cut when its standard output lost bytes, when only its standard error did, and not when neither
# did, and keeps the last bytes of the ring that was cut. Catches a result that hides a cut stream, or looks at one stream only.
def test_a_tool_is_cut_when_either_of_its_streams_lost_bytes() raises:
    var rig = _Rig("sdl-tool-cut")
    var exe = rig.file("tool", 0o755)
    var big = Ring(4)
    big.push("abcdefgh".as_bytes())
    var small = Ring(4)
    small.push("ok".as_bytes())
    rig.reply_rings(Optional[Int](0), big.copy(), small.copy())
    rig.reply_rings(Optional[Int](0), small.copy(), big.copy())
    rig.reply_rings(Optional[Int](0), small.copy(), small.copy())
    var launcher = rig.launcher()
    var first = launcher.run_tool(_tool_call(exe))
    assert_true(first == ToolExit(Optional[Int](0), _bytes("efgh"), _bytes("ok"), True), String(first))
    var second = launcher.run_tool(_tool_call(exe))
    assert_true(second == ToolExit(Optional[Int](0), _bytes("ok"), _bytes("efgh"), True), String(second))
    var third = launcher.run_tool(_tool_call(exe))
    assert_true(third == ToolExit(Optional[Int](0), _bytes("ok"), _bytes("ok"), False), String(third))
    _ = rig^


# Proves a hook or tool that is not there, or is not an executable file, is a hook that cannot start (`<path>: <error>`,
# `<path> is not an executable file`), for a step, an additive step and a tool, and nothing is started. Catches a launcher that
# starts `systemd-run` for a file that cannot run.
def test_a_file_that_cannot_run_is_a_hook_that_cannot_start_and_nothing_is_spawned() raises:
    var rig = _Rig("sdl-no-start")
    var missing = rig.scratch.join("missing")
    var plain = rig.file("plain", 0o644)
    var launcher = rig.launcher()
    var gone = missing + ": " + String(IoError.os(2))
    var plain_text = plain + " is not an executable file"
    assert_true(_run_error(launcher, _step_call(missing)) == LaunchError.no_start(gone))
    assert_true(_run_error(launcher, _step_call(plain)) == LaunchError.no_start(plain_text))
    assert_true(_additive_error(launcher, _additive_call(missing, Bound(False, 5))) == LaunchError.no_start(gone))
    assert_true(_additive_error(launcher, _additive_call(plain, Bound(False, 5))) == LaunchError.no_start(plain_text))
    assert_true(_tool_error(launcher, _tool_call(missing)) == LaunchError.no_start(gone))
    assert_true(_tool_error(launcher, _tool_call(plain)) == LaunchError.no_start(plain_text))
    assert_equal(len(rig.lines()), 0)
    _ = rig^


# Proves a spawn that failed is the launcher's failure, `<Program> could not be run: <error>`, for a run, an additive step, a
# tool and a stop (which names `Systemctl`), and `spawned` writes the same. Catches a failed spawn read as a hook that failed
# or lost.
def test_a_spawn_that_failed_is_the_launchers_failure_naming_the_program() raises:
    var rig = _Rig("sdl-spawn-failed")
    var exe = rig.file("hook", 0o755)
    rig.world[].failure = Optional[IoError](IoError.os(2))
    var launcher = rig.launcher()
    var run_text = "SystemdRun could not be run: " + String(IoError.os(2))
    assert_true(_run_error(launcher, _step_call(exe)) == LaunchError.launcher(run_text))
    assert_true(_additive_error(launcher, _additive_call(exe, Bound(False, 5))) == LaunchError.launcher(run_text))
    assert_true(_tool_error(launcher, _tool_call(exe)) == LaunchError.launcher(run_text))
    assert_true(
        _stop_error(launcher, "u") == LaunchError.launcher("Systemctl could not be run: " + String(IoError.os(2)))
    )
    assert_true(spawned(Program.SYSTEMD_RUN, IoError.os(2)) == LaunchError.launcher(run_text))
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
