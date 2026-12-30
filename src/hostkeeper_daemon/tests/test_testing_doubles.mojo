# =============================================================================
# test_testing_doubles.mojo -- the test doubles themselves, where the tests of the daemon do not reach every path of them: the
# clock, the scripted launcher's stops, the signals and the parties a wait names, and the lock-wait signal.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/testing.rs, all eight tests:
# the_fake_clock_moves_only_when_told, a_stop_the_script_does_not_fail_works,
# a_signal_sent_before_its_party_ended_is_taken, a_wait_whose_party_ends_without_the_signal_fails_naming_what_ended,
# the_end_of_an_earlier_waits_party_does_not_end_a_later_wait, an_ending_is_over_once_and_tells_a_later_wait_at_once,
# a_clock_party_is_over_after_its_sleeps_and_not_before and a_caller_that_waits_for_a_lock_is_signalled_by_service.
#
# Not ported: one assertion of the last test, `format!("{locks:?}").contains("on_wait: WaitHook")` (the Debug text of the locks
# names their hook): Mojo has no derived Debug text of a struct, and `ServiceLocks` has no text of its own.
#
# Deviations from the Rust, all of the shape of the language (they are in testing_clock, testing_threads and testing_signal):
#   * The fake clock is `TestClock` (it wraps `hostkeeper_steps.fakes.FakeClock`), whose boot id starts as `boot-a` where the Rust
#     starts as `boot-1`; the boot id that cannot be read is `BootIdError.empty("the fake clock")`.
#   * A thread of a test is `spawn_job` of a `Job` (a body with a `run` and the text of its result `describe`): a thread that
#     returns `42` is `the silent thread returned 42`, and a thread that raises `on purpose` is `the failing thread raised on
#     purpose` where the Rust says `panicked`; its result is read with `result()`, which raises what the job raised.
#   * A wait that fails raises `Missed`, which `_missed` returns; a wait that does not is called straight.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps.clock import BootIdError

from hostkeeper_daemon.locks import ServiceLocks
from hostkeeper_daemon.signal import Missed, Notice, Party, Signal
from hostkeeper_daemon.testing_assert import name
from hostkeeper_daemon.testing_clock import TestClock
from hostkeeper_daemon.testing_launcher import NoHook, ScriptedLauncher
from hostkeeper_daemon.testing_signal import Ending, lock_waits
from hostkeeper_daemon.testing_threads import Job, spawn_job


# A thread that returns the number it was given.
struct _Value(Job, Movable):
    var value: Int

    def __init__(out self, value: Int):
        self.value = value

    def run(mut self) raises:
        pass

    def describe(self) -> String:
        return String(self.value)


# A thread that raises `on purpose`.
struct _Fails(Job, Movable):
    def __init__(out self):
        pass

    def run(mut self) raises:
        raise Error("on purpose")

    def describe(self) -> String:
        return String("unreachable")


# A thread that sends 7 on `notice`, then ends.
struct _Send(Job, Movable):
    var notice: Notice[Int]

    def __init__(out self, notice: Notice[Int]):
        self.notice = notice.copy()

    def run(mut self) raises:
        self.notice.send(7)

    def describe(self) -> String:
        return String("()")


# A thread that waits for the lock of `web` to be let go of.
struct _Waiter(Job, Movable):
    var locks: ServiceLocks

    def __init__(out self, locks: ServiceLocks):
        self.locks = locks.copy()

    def run(mut self) raises:
        self.locks.wait_let_go(name("web"))

    def describe(self) -> String:
        return String("()")


# The `Missed` a wait of `signal` for `by` ends with, none when it takes a signal.
def _missed[T: Copyable & Deinitable, B: Party](signal: Signal[T], by: B) -> Optional[Missed]:
    try:
        _ = signal.wait(by)
    except e:
        return Optional[Missed](e^)
    return None


# Proves a fake clock that moves only when told: a sleep moves it, a frozen one only by `advance`, a new boot id is reported, and a
# lost one cannot be read until one is set again. Catches a fake clock that moves on its own, or does not move when slept on.
def test_the_fake_clock_moves_only_when_told() raises:
    var clock = TestClock.new()
    var start = clock.mono_secs()
    clock.sleep_secs(5)
    assert_equal(Int(clock.mono_secs()), Int(start) + 5)
    var frozen = TestClock.frozen()
    frozen.sleep_secs(5)
    assert_equal(Int(frozen.mono_secs()), Int(start))
    frozen.advance(2)
    assert_equal(Int(frozen.mono_secs()), Int(start) + 2)
    assert_equal(clock.boot_id().as_str(), "boot-a")
    clock.set_boot_id("boot-2")
    assert_equal(clock.boot_id().as_str(), "boot-2")
    clock.lose_boot_id()
    var lost = False
    try:
        _ = clock.boot_id()
    except e:
        lost = True
        assert_equal(e, BootIdError.empty("the fake clock"))
    assert_true(lost, "a lost boot id cannot be read")
    clock.set_boot_id("boot-3")
    assert_equal(clock.boot_id().as_str(), "boot-3")


# Proves a stop of a service not marked failing works, and is seen, while the stop of one marked failing fails. Catches a scripted
# launcher whose stops always fail.
def test_a_stop_the_script_does_not_fail_works() raises:
    var launcher = ScriptedLauncher[NoHook].new(NoHook())
    var seen = launcher.stops_seen()
    launcher.fail_stops("other")
    launcher.stop("updater-web-prepare-1")
    var failed = False
    try:
        launcher.stop("updater-other-prepare-1")
    except:
        failed = True
    assert_true(failed, "the stop of the failing service fails")
    var stopped = Ending()
    stopped.over("the stops were asked for")
    assert_equal(seen.wait(stopped), "updater-web-prepare-1")
    assert_equal(seen.wait(stopped), "updater-other-prepare-1")
    assert_equal(len(launcher.stops()), 2)


# Proves a wait takes a signal its party sent before it ended: a thread sends, then ends; the wait takes the signal however far the
# thread got, and the end is not mistaken for a miss. Catches a wait that drops a signal its party sent before it ended.
def test_a_signal_sent_before_its_party_ended_is_taken() raises:
    var signal = Signal[Int]()
    var sender = spawn_job(_Send(signal.notice()), "the sender")
    assert_equal(signal.wait(sender), 7)
    _ = sender.result()


# Proves a wait whose party ends without the signal fails with what the thread returned, word for word, and a thread that fails is
# named as having failed. Catches a wait that hangs, or fails without saying why, when its party ends without the signal.
def test_a_wait_whose_party_ends_without_the_signal_fails_naming_what_ended() raises:
    var signal = Signal[Int]()
    var silent = spawn_job(_Value(41 + 1), "the silent thread")
    var missed = _missed(signal, silent)
    assert_true(Bool(missed))
    assert_equal(missed.value(), Missed("the silent thread returned 42"))
    assert_equal(silent.result(), "42")

    var failing = spawn_job(_Fails(), "the failing thread")
    var failed = _missed(signal, failing)
    assert_true(Bool(failed))
    assert_equal(failed.value(), Missed("the failing thread raised on purpose"))
    var raised = False
    try:
        _ = failing.result()
    except:
        raised = True
    assert_true(raised, "the failing thread's result is its error")


# Proves the first wait's party is over once its signal is taken, and a second wait, on a party not over, takes its own signal.
# Catches a wait failed by the party of an earlier wait.
def test_the_end_of_an_earlier_waits_party_does_not_end_a_later_wait() raises:
    var signal = Signal[String]()
    var notice = signal.notice()
    notice.send("first")
    var first = Ending()
    first.over("the first party ended")
    assert_equal(signal.wait(first), "first")
    var second = Ending()
    notice.send("second")
    assert_equal(signal.wait(second), "second")


# Proves the first `over` of an ending stands, and a wait made after it fails at once with it. Catches an ending that changes what
# it says, or that tells only the waits made before it.
def test_an_ending_is_over_once_and_tells_a_later_wait_at_once() raises:
    var signal = Signal[Int]()
    var ending = Ending()
    var other = ending.copy()
    ending.over("the first end")
    other.over("a second end")
    var missed = _missed(signal, ending)
    assert_true(Bool(missed))
    assert_equal(missed.value(), Missed("the first end"))


# Proves a party of two sleeps of the clock is not over after one (a signal sent then is taken), and is over after the second, saying
# how many sleeps it saw. Catches a clock party over too soon or never.
def test_a_clock_party_is_over_after_its_sleeps_and_not_before() raises:
    var clock = TestClock.frozen()
    clock.sleep_secs(1)
    var signal = Signal[String]()
    var notice = signal.notice()
    var two = clock.sleeps(2)
    var three = clock.sleeps(3)
    clock.sleep_secs(1)
    notice.send("after one sleep")
    assert_equal(signal.wait(two), "after one sleep")
    clock.sleep_secs(1)
    var missed = _missed(signal, two)
    assert_true(Bool(missed))
    assert_equal(missed.value(), Missed("the clock was slept on 3 times"))
    clock.sleep_secs(1)
    var later = _missed(signal, three)
    assert_true(Bool(later))
    assert_equal(later.value(), Missed("the clock was slept on 4 times"))


# Proves a caller of `wait_let_go` is told to the signal by service before it waits, and a lock free at once still tells it. Catches
# a lock wait the test cannot see.
def test_a_caller_that_waits_for_a_lock_is_signalled_by_service() raises:
    var locks = ServiceLocks()
    var waits = lock_waits(locks)
    var waiter = spawn_job(_Waiter(locks), "the waiter")
    assert_equal(waits.wait(waiter), "web")
    _ = waiter.result()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
