# =============================================================================
# test_switch_ended.mojo -- the retry around the daemon's switch (`place.retried_with`): a failed switch is tried again, and a
# switch that ended its step (an installer's verdict) is returned at once.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/switch_ended.rs: an_ended_switch_is_returned_at_once_without_a_retry and
# a_failed_switch_is_still_retried_until_it_passes_or_the_last_try. Both are ported; none is left out.
#
# Deviations from the Rust, all of the shape of the language: the inner switch is the test's own `SwitchPort` (`_Script`, a mode
# and a call counter shared by its copies) where Rust passes a closure over the call number; the retry is `retried_with` (the
# retry loop over any switch and any clock, of which the daemon's `RetriedSwitch[P]` is the one over its own switch and
# clock: HARNESS_REQUESTS.md); the clock is hostkeeper_steps' `FakeClock`, which advances by the seconds it is asked to sleep, so
# `slept` is read from it as the Rust test reads the daemon's `FakeClock`; the log is a `Notes` taken by `AlertSink.into`.
# One addition the Rust test does not make: the first line of the retried switch is also compared whole (its text is the one of
# API_verbs section 13).
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_hook import Params
from hostkeeper_steps._sys import chmod, join, write_atomic
from hostkeeper_steps.artifact import Staged
from hostkeeper_steps.fakes import FakeClock, Notes
from hostkeeper_steps.launcher import StepExit
from hostkeeper_steps.order import Bounds, UpdateOrder
from hostkeeper_steps.switch import SwitchError, SwitchPort, Toward

from hostkeeper_daemon.alerts import AlertSink
from hostkeeper_daemon.place import retried_with
from hostkeeper_daemon_health.testing_scratch import Scratch


def _rep(text: String, times: Int) -> String:
    """`text` written `times` times."""
    var out = String()
    for _ in range(times):
        out += text
    return out^


def _order(dir: String) raises -> UpdateOrder:
    """The update of `web` to `2.0.0` whose release is the tree `dir` holding one file, `hook`, sealed."""
    chmod(dir, 0o755)
    var hook = "#!hook\n"
    write_atomic(dir, "hook", hook.as_bytes())
    chmod(join(dir, "hook"), 0o644)
    return UpdateOrder(
        "web",
        "2.0.0",
        Optional[String](),
        _rep("ab", 32),
        Staged.seal(dir),
        Optional[Staged](),
        "hook",
        List[String](),
        None,
        Bounds(1, 1, 1, 1, 1, 1, 1, 0, 1),
        Params(),
        None,
        None,
        False,
    )


struct _Calls(Movable):
    """How many times the scripted switch was called, behind a lock."""

    var lock: SpinMutex
    var calls: UInt32

    def __init__(out self):
        self.lock = SpinMutex()
        self.calls = 0


struct _Script(SwitchPort, Copyable, Movable):
    """The inner switch of a run: `ENDED` ends the step with `exit` at every call, `FAIL_ONCE` fails its first call (`busy`) and
    then succeeds, `ALWAYS_FAIL` fails call `n` with `no n`. Its copies share the call counter."""

    comptime ENDED: Int = 0
    comptime FAIL_ONCE: Int = 1
    comptime ALWAYS_FAIL: Int = 2

    var mode: Int
    var exit: StepExit
    var _cell: ArcPointer[_Calls]

    def __init__(out self, mode: Int, exit: StepExit):
        self.mode = mode
        self.exit = exit.copy()
        self._cell = ArcPointer[_Calls](_Calls())

    def calls(self) -> UInt32:
        """How many times the switch was called."""
        self._cell[].lock.lock()
        var n = self._cell[].calls
        self._cell[].lock.unlock()
        return n

    def call(self, toward: Toward, order: UpdateOrder) raises SwitchError:
        self._cell[].lock.lock()
        self._cell[].calls += 1
        var call = self._cell[].calls
        self._cell[].lock.unlock()
        if self.mode == Self.ENDED:
            raise SwitchError.ended(self.exit.copy())
        if self.mode == Self.FAIL_ONCE:
            if call == 1:
                raise SwitchError.failed("busy")
            return
        raise SwitchError.failed("no " + String(call))


@fieldwise_init
struct _Ran(Movable):
    """What one run of `retried_with` over a scripted switch gave: its answer, the calls, the seconds slept and the logged lines."""

    var got: Optional[SwitchError]
    var calls: UInt32
    var slept: UInt64
    var lines: List[String]


def _run(name: String, script: _Script) raises -> _Ran:
    """The retry of `script` called once toward the target for the order of `web`, on a clock that moves only by what it sleeps."""
    var scratch = Scratch.new(name)
    var order = _order(scratch.path)
    var clock = FakeClock()
    var began = clock.mono_secs()
    var log = Notes()
    var switch = retried_with(script.copy(), clock.copy(), AlertSink.into(log.copy()))
    var got = Optional[SwitchError]()
    try:
        switch.call(Toward.TARGET, order)
    except e:
        got = Optional[SwitchError](e^)
    var slept = clock.mono_secs() - began
    return _Ran(got^, script.calls(), slept, log.lines())


# Proves an installer's verdict is not a transient failure: the switch is called once, nothing is logged or waited for, and the
# `Ended` comes back as it was. Catches an ended switch retried, logged as a failure or slept on.
def test_an_ended_switch_is_returned_at_once_without_a_retry() raises:
    var exit = StepExit(Optional[Int](1), Optional[String]('{"reason":"dpkg_error"}'), List[String]())
    var ran = _run("switch-ended-at-once", _Script(_Script.ENDED, exit))
    assert_true(Bool(ran.got))
    assert_true(ran.got.value() == SwitchError.ended(exit))
    assert_equal(ran.calls, 1)
    assert_equal(ran.slept, 0)
    assert_equal(len(ran.lines), 0, String(len(ran.lines)) + " lines logged")


# Proves a failure is still retried: one failure then success is two calls, one logged line and one wait of two seconds; a switch
# that always fails is tried to the last attempt (five calls, four logged lines) and its last failure is returned. Catches a retry
# dropped by the change that returns an ended switch at once, a retry that never ends, and a last failure that is not the last.
def test_a_failed_switch_is_still_retried_until_it_passes_or_the_last_try() raises:
    var none = StepExit(Optional[Int](), Optional[String](), List[String]())
    var once = _run("switch-ended-once", _Script(_Script.FAIL_ONCE, none))
    assert_false(Bool(once.got))
    assert_equal(once.calls, 2)
    assert_equal(once.slept, 2)
    assert_equal(len(once.lines), 1)
    assert_true("alert=switch_retried" in once.lines[0], once.lines[0])
    assert_true(once.lines[0].endswith(": busy"), once.lines[0])
    assert_equal(
        once.lines[0],
        "hostkeeper daemon: level=warn alert=switch_retried service=web: the switch Target failed (try 1 of 5), tried again in 2s:"
        " busy",
    )

    var always = _run("switch-ended-always", _Script(_Script.ALWAYS_FAIL, none))
    assert_true(Bool(always.got))
    assert_true(always.got.value() == SwitchError.failed("no 5"))
    assert_equal(always.calls, 5)
    assert_equal(len(always.lines), 4)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
