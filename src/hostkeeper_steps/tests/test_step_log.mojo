# =============================================================================
# test_step_log.mojo -- what a launcher hands its log after each run of a step: how the program ended and what was kept of its
# output, and the ports that take it.
# =============================================================================
#
# New in the Mojo port: the Rust crate tests `Captured` and the log only through the launchers (`systemd*.rs`, which are not
# ported in this step, and the OpenRC launcher's tests, test_launcher.mojo of hostkeeper_openrc, whose rig keeps a log). Held
# here: the equality of two captures, the text of a capture, a port that logs nothing (`NoLog`, a launcher with no log: Rust's
# `Option<StepLog>` that is `None`; this binary runs itself as a child to see that it writes nothing), and a log handle given to a caller that holds it as a launcher does.
# =============================================================================

from std.memory import ArcPointer
from std.sys import argv, exit
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from supervisor import ChildSpec, run_with_timeout
from sync import SpinMutex

from hostkeeper_steps._sys import readlink

from hostkeeper_steps.capture import Ring
from hostkeeper_steps.step_log import Captured, NoLog, StepLog


def _ring_of(text: String) -> Ring:
    """A ring that holds `text`."""
    var ring = Ring()
    ring.push(text.as_bytes())
    return ring^


def _captured(code: Optional[Int], text_out: String, text_err: String) -> Captured:
    """A capture of a program that ended with `code` after writing `out` and `err`."""
    return Captured(code.copy(), _ring_of(text_out), _ring_of(text_err))


struct _TapState(Movable):
    var lock: SpinMutex
    var units: List[String]
    var captures: List[Captured]

    def __init__(out self):
        self.lock = SpinMutex()
        self.units = List[String]()
        self.captures = List[Captured]()


struct _Tap(StepLog, Copyable, Movable):
    """A log that keeps what it is given: its copies share one list."""

    var _state: ArcPointer[_TapState]

    def __init__(out self):
        self._state = ArcPointer[_TapState](_TapState())

    def log(self, unit: String, captured: Captured):
        self._state[].lock.lock()
        self._state[].units.append(unit.copy())
        self._state[].captures.append(captured.copy())
        self._state[].lock.unlock()

    def count(self) -> Int:
        self._state[].lock.lock()
        var n = len(self._state[].units)
        self._state[].lock.unlock()
        return n

    def unit(self, at: Int) -> String:
        self._state[].lock.lock()
        var unit = self._state[].units[at].copy()
        self._state[].lock.unlock()
        return unit^

    def captured(self, at: Int) -> Captured:
        self._state[].lock.lock()
        var captured = self._state[].captures[at].copy()
        self._state[].lock.unlock()
        return captured^


struct _Caller[L: StepLog](Copyable, Movable):
    """What a launcher does with its log: it holds one and gives it the unit and what the run captured."""

    var log: Self.L

    def __init__(out self, var log: Self.L):
        self.log = log^

    def after_run(self, unit: String, code: Optional[Int], text_out: String, text_err: String):
        self.log.log(unit, _captured(code, text_out, text_err))


# Proves two captures are equal when their exit code and both streams are, and differ in any of the three: a code against no
# code, one byte of the output, one byte of the error. Catches an equality that leaves a field out, which would make a test
# that compares a launcher's log with an expected capture pass on a wrong one.
def test_two_captures_are_equal_when_the_code_and_both_streams_are() raises:
    var base = _captured(Optional[Int](0), "out\n", "err\n")
    assert_true(base == _captured(Optional[Int](0), "out\n", "err\n"))
    assert_false(base != _captured(Optional[Int](0), "out\n", "err\n"))
    assert_true(base != _captured(Optional[Int](), "out\n", "err\n"))
    assert_true(base != _captured(Optional[Int](1), "out\n", "err\n"))
    assert_true(base != _captured(Optional[Int](0), "out!\n", "err\n"))
    assert_true(base != _captured(Optional[Int](0), "out\n", "err!\n"))
    assert_true(_captured(Optional[Int](), "", "") == _captured(Optional[Int](), "", ""))


# Proves a capture writes its code the way Rust's `Debug` writes an `Option` and says how many bytes each stream kept.
# Catches a code written bare, and a capture that prints the bytes of a stream (a megabyte of output in a failure message).
def test_a_capture_says_its_code_and_the_size_of_each_stream() raises:
    assert_equal(
        String(_captured(Optional[Int](0), "abc", "")), "Captured { code: Some(0), stdout: 3 bytes, stderr: 0 bytes }"
    )
    assert_equal(
        String(_captured(Optional[Int](), "", "oops\n")), "Captured { code: None, stdout: 0 bytes, stderr: 5 bytes }"
    )
    assert_equal(
        String(_captured(Optional[Int](75), "x", "y")), "Captured { code: Some(75), stdout: 1 bytes, stderr: 1 bytes }"
    )


# Proves a capture keeps the rings it was given: the bytes, the cut flag of a ring that dropped its front, and its code.
# Catches a capture that copies a ring without its mark, so that a log of cut output reads as whole.
def test_a_capture_keeps_its_rings_as_they_were() raises:
    var small = Ring(4)
    small.push("abcdefg".as_bytes())
    var captured = Captured(Optional[Int](3), small^, _ring_of("e"))
    assert_true(captured.stdout.cut())
    assert_equal(captured.stdout.capacity(), 4)
    assert_equal(len(captured.stdout.bytes()), 4)
    assert_false(captured.stderr.cut())
    assert_equal(captured.code.value(), 3)
    var copy = captured.copy()
    assert_true(copy == captured)
    assert_true(copy.stdout.cut())


comptime _NO_LOG_CHILD = "--no-log-child"
"""The argument that makes this test binary, run as a child, give `NoLog` three captures and end, so that its parent sees
what the log wrote."""


def _no_log_child():
    """What the child run of this binary does: hands `NoLog` captures through a caller and directly, as a launcher would."""
    var caller = _Caller(NoLog())
    caller.after_run("unit-a", Optional[Int](0), "out", "err")
    caller.after_run("unit-b", Optional[Int](), "", "")
    var shared = NoLog()
    shared.log("unit-c", _captured(Optional[Int](1), "x", "y"))


# Proves a launcher with no log (`NoLog`) takes a capture and does nothing with it: this binary, run again as a child that
# hands `NoLog` three captures through a caller and directly, writes nothing to its standard output or standard error and
# exits 0. Catches a no-log port that prints, or fails on, what it is given.
def test_no_log_logs_nothing() raises:
    var spec = ChildSpec(readlink("/proc/self/exe"))
    spec.with_arg(_NO_LOG_CHILD)
    var done = run_with_timeout(spec^, 60_000, 4096)
    assert_false(done.timed_out)
    assert_equal(done.exit.exit_code, Int32(0))
    assert_equal(done.stdout, "")
    assert_equal(done.stderr, "")


# Proves a log handle given to a caller sees every run, in order, with the unit and the capture of each, and that the test's
# own copy of the handle sees them too (the rig of the OpenRC tests keeps one copy and the launcher holds the other). Catches
# a log that is copied by value into the caller, so that the test reads an empty list, and one that drops the unit.
def test_a_log_handle_is_called_by_a_caller_that_holds_it_and_the_test_reads_it() raises:
    var tap = _Tap()
    var caller = _Caller(tap.copy())
    assert_equal(tap.count(), 0)
    caller.after_run("unit-a", Optional[Int](0), "first\n", "")
    caller.after_run("unit-b", Optional[Int](), "", "oops\n")
    assert_equal(tap.count(), 2)
    assert_equal(tap.unit(0), "unit-a")
    assert_equal(tap.unit(1), "unit-b")
    assert_true(tap.captured(0) == _captured(Optional[Int](0), "first\n", ""))
    assert_true(tap.captured(1) == _captured(Optional[Int](), "", "oops\n"))
    assert_false(tap.captured(0) == tap.captured(1))


def main() raises:
    var args = argv()
    if len(args) == 2 and String(args[1]) == _NO_LOG_CHILD:
        _no_log_child()
        exit(0)
    TestSuite.discover_tests[__functions_in_module()]().run()
