# =============================================================================
# testing_systemd.mojo -- a scripted spawner and the rig around it, for the tests of the systemd step launcher that port the Rust
# tests of crates/hostkeeper-steps/tests (systemd.rs, systemd_additive.rs, systemd_stop.rs).
# =============================================================================
#
# The port of the `Recorder` and `Spawns` doubles of those Rust test files: a spawner that records each program and its arguments
# and answers from a script, in order.
#
# Deviations from the Rust:
#   * One double serves the three files. A spawn with nothing scripted left answers an end with code 0 and `default_out` as its
#     standard output (the Rust `Recorder` panics; the Rust stop tests' `Spawns` always answers so).
#   * A reply may be an error (`Rust: Err(io::Error::other(..))`): `reply_error`.
#   * The Rust stop tests hold a `systemd-run` on a `Condvar` until a second thread runs `stop`. The double marks a stop while
#     the run is under way instead: when `stop_during` is set, a run of `systemd-run` inserts that unit into the launcher's
#     `Stops` (what `stop` does first) before it answers, and the unit is kept in `stopped`. No thread is needed, and the run
#     reads the mark as it does when a stop arrives in the middle of it. The `systemctl` of that stop is not run.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_hook import Step
from hostkeeper_steps._sys import IoError, chmod, write_atomic
from hostkeeper_steps._text import utf8_lossy
from hostkeeper_steps.capture import Ring
from hostkeeper_steps.launcher import (
    AdditiveCall,
    Bound,
    Invocation,
    LaunchError,
    StepCall,
    StepLauncher,
)
from hostkeeper_steps.step_log import Captured, NoLog, StepLog

from hostkeeper_daemon.systemd_command import Program, Spawner
from hostkeeper_daemon.systemd_launcher import Stops, SystemdLauncher
from hostkeeper_daemon_health.testing_scratch import Scratch


struct Reply(Movable):
    """One scripted answer: an end, or the error of a program that could not be run."""

    var captured: Captured
    """The end, when `error` is not set."""
    var error: Optional[IoError]
    """When set, the spawn fails with it."""

    def __init__(out self, var captured: Captured, var error: Optional[IoError]):
        self.captured = captured^
        self.error = error^


struct World(Movable):
    """What the double was asked to run, and what it answers next."""

    var lines: List[String]
    """Each spawn as `<Program> <arguments joined by a space>`."""
    var replies: List[Reply]
    """What the next spawns answer, first first."""
    var default_out: String
    """The standard output of the end a spawn answers when nothing is scripted (code 0, no standard error)."""
    var stops: Optional[Stops]
    """The stops of the launcher under test."""
    var stop_during: String
    """When not empty, a run of `systemd-run` marks this unit as stopped while it runs."""
    var stopped: List[String]
    """The units `stop_during` marked, in order."""

    def __init__(out self):
        self.lines = List[String]()
        self.replies = List[Reply]()
        self.default_out = String()
        self.stops = Optional[Stops]()
        self.stop_during = String()
        self.stopped = List[String]()


struct Fake(Spawner, Copyable, Movable):
    """The spawner of the tests: a handle on one `World`."""

    var world: ArcPointer[World]

    def __init__(out self, world: ArcPointer[World]):
        self.world = world.copy()

    def spawn(self, program: Program, args: List[String]) raises IoError -> Captured:
        self.world[].lines.append(String(program) + " " + String(" ").join(args))
        if program == Program.SYSTEMD_RUN and self.world[].stop_during.byte_length() > 0:
            self.world[].stops.value().insert(self.world[].stop_during)
            self.world[].stopped.append(self.world[].stop_during)
        if len(self.world[].replies) == 0:
            var out = Ring()
            out.push(self.world[].default_out.as_bytes())
            return Captured(Optional[Int](0), out^, Ring())
        var reply = self.world[].replies.pop(0)
        if reply.error:
            raise reply.error.value().copy()
        return reply.captured.copy()


struct Kept(StepLog, Copyable, Movable):
    """A log that keeps what it is given: each unit, and the bytes of both streams."""

    var units: ArcPointer[List[String]]
    var stdout: ArcPointer[List[List[UInt8]]]
    var stderr: ArcPointer[List[List[UInt8]]]

    def __init__(out self):
        self.units = ArcPointer[List[String]](List[String]())
        self.stdout = ArcPointer[List[List[UInt8]]](List[List[UInt8]]())
        self.stderr = ArcPointer[List[List[UInt8]]](List[List[UInt8]]())

    def log(self, unit: String, captured: Captured):
        self.units[].append(unit.copy())
        self.stdout[].append(captured.stdout.bytes())
        self.stderr[].append(captured.stderr.bytes())


struct Rig(Movable):
    """A scratch directory, the double and the stops the launcher under test shares with it."""

    var scratch: Scratch
    var world: ArcPointer[World]
    var stops: Stops

    def __init__(out self, name: String) raises:
        self.scratch = Scratch.new(name)
        self.world = ArcPointer[World](World())
        self.stops = Stops()
        self.world[].stops = Optional[Stops](self.stops.copy())

    def launcher(self) -> SystemdLauncher[Fake, NoLog]:
        """A launcher with no log over the double and the rig's stops."""
        return SystemdLauncher[Fake, NoLog](Fake(self.world), NoLog(), self.stops)

    def logged(self, log: Kept) -> SystemdLauncher[Fake, Kept]:
        """A launcher giving `log` what each run captured."""
        return SystemdLauncher[Fake, Kept](Fake(self.world), log.copy(), self.stops)

    def reply(self, code: Optional[Int], wrote: String, err: String):
        """The next spawn answers an end with `code` that wrote `wrote` and `err`."""
        var o = Ring()
        o.push(wrote.as_bytes())
        var e = Ring()
        e.push(err.as_bytes())
        self.world[].replies.append(Reply(Captured(code.copy(), o^, e^), Optional[IoError]()))

    def reply_error(self, error: IoError):
        """The next spawn fails with `error`."""
        self.world[].replies.append(Reply(Captured(Optional[Int](0), Ring(), Ring()), Optional[IoError](error.copy())))

    def lines(self) -> List[String]:
        return self.world[].lines.copy()

    def file(self, name: String, mode: Int) raises -> String:
        """A file `name` of the scratch directory with mode `mode`; its path."""
        write_atomic(self.scratch.path, name, "#!/bin/sh\n".as_bytes())
        var path = self.scratch.join(name)
        chmod(path, mode)
        return path


def text(bytes: List[UInt8]) -> String:
    """The text of `bytes`."""
    return utf8_lossy(Span(bytes))


def line(unit: String, max_sec: String, executable: String, rest: String) -> String:
    """The line the double records for a run of `systemd-run`: its options, the unit, `RuntimeMaxSec=` at `max_sec`, the
    executable and `rest`."""
    return (
        "SystemdRun --system --quiet --wait --collect --pipe --unit="
        + unit
        + " --property=RuntimeMaxSec="
        + max_sec
        + " -- "
        + executable
        + (String(" ") + rest if rest.byte_length() > 0 else String())
    )


def joined(args: List[String]) -> String:
    """The arguments of a line joined by a space."""
    return String(" ").join(args)


def one(a: String) -> List[String]:
    var out = List[String]()
    out.append(a.copy())
    return out^


def step_call(
    executable: String,
    params: String,
    unit: String,
    step: Step,
    bound: Bound,
    hook_args: List[String] = List[String](),
) -> StepCall:
    """A run of `step` of `svc` through `executable` in `unit`; `prepare` carries a staged release, as in the Rust tests."""
    var artifact = Optional[String]()
    if step == Step.PREPARE:
        artifact = Optional[String]("/var/lib/releases/svc/abc")
    return StepCall("svc", Invocation(step, artifact^, Optional[String](params.copy())), hook_args, executable, unit, bound)


def uninstall_call(executable: String, params: String, unit: String, bound: Bound, hook_args: List[String] = List[String]()) -> AdditiveCall:
    """An `uninstall` of `svc` through `executable` in `unit`."""
    return AdditiveCall("svc", "uninstall", hook_args, params, executable, unit, bound)


def run_error[L: StepLauncher](launcher: L, call: StepCall) raises -> LaunchError:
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


def additive_error[L: StepLauncher](launcher: L, call: AdditiveCall) raises -> LaunchError:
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


def stop_error[L: StepLauncher](launcher: L, unit: String) raises -> LaunchError:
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
