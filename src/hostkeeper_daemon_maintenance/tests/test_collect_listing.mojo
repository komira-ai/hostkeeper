# =============================================================================
# test_collect_listing.mojo -- `listing`, `LockWait`, `SleepWaiter`: a program's output taken when it exited as accepted, and run
# again while the package manager's lock is held.
# =============================================================================
#
# The port of the three listing tests of crates/hostkeeper-daemon/src/maintenance_collect_tests.rs
# (a_listing_gives_the_output_of_an_accepted_exit, a_listing_that_did_not_end_as_accepted_says_why, a_listing_cut_at_the_output_bound_fails;
# same scripts, same expected texts), and the lock wait of that file (lines 255-331), whose Rust tests are read through the package
# managers' tests, here on their own with a lock check each test defines. The waits are recorded numbers (`RecordedWaits`): no test
# sleeps, and none asserts how long anything took.
#
# Deviations from the Rust: the program and the deadline are arguments of `listing` (the Rust launchctl holds them); the lock check
# is a trait with a static method used as a type parameter, `LockHeld`; the scripted tool is `FakeToolRunner`, which answers in order.
#
# Tests:
#   * test_a_listing_gives_the_output_of_an_accepted_exit -- two accepted codes each come back as they were, with the program, the
#     arguments and the deadline reaching the tool. Catches a code replaced by the first accepted one.
#   * test_a_listing_that_did_not_end_as_accepted_says_why -- the five reasons of the Rust, never the arguments. Catches a reason that
#     names the arguments (an account name could be in them) or reads a signal as an exit code.
#   * test_a_listing_cut_at_the_output_bound_fails -- 65535 bytes pass, 65536 are refused with the cut text. Catches a bound off by one.
#   * test_a_lock_wait_holds_the_lock_text_as_standard_output_a_newline_and_standard_error -- the text the check sees is exactly
#     `out\nerr`. Catches a check that sees one stream or the two joined without the newline.
#   * test_a_held_lock_is_waited_for_every_two_seconds_and_the_listing_goes_on -- held twice then free: waits [2, 2], the output of the
#     free run. Catches a lock that fails the look at the first try.
#   * test_the_last_wait_is_shortened_so_the_bound_is_never_passed -- bound 5, held for ever: waits [2, 2, 1], four runs, and
#     `held for 5s of 5s` with the exit failure of the last run. Catches a wait that overshoots the bound.
#   * test_a_lock_wait_with_bound_zero_waits_never_and_names_0s_of_0s -- one run, no wait, `held for 0s of 0s`. Catches a first wait
#     before any try.
#   * test_a_held_run_ended_by_a_signal_says_so -- the check says held for a run with no exit code; the failure at the bound says it was
#     ended by a signal. Catches a signal that is not asked of the lock check.
#   * test_a_spawn_failure_is_returned_at_once_and_never_waited_for -- a tool that cannot run, or times out, fails the listing at once
#     with no wait. Catches a failed run treated as a held lock.
#   * test_a_run_that_is_not_held_but_not_accepted_fails_without_waiting -- an exit code outside the accepted ones with the lock free
#     fails with the exit failure and waits for nothing. Catches a wait for a failure that is not the lock.
#   * test_a_free_lock_with_output_at_the_bound_is_refused_as_cut -- a free run whose output reached the bound is refused as a listing.
#     Catches the output bound skipped when the lock check is in use.
#   * test_the_sleep_waiter_waits_zero_seconds -- `SleepWaiter` and the host's lock wait of 0 seconds run a free listing and wait for
#     nothing. Catches a waiter that is not a `LockWaiter` or that blocks on 0.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_maintenance.collect_listing import (
    LockHeld,
    LockWait,
    SleepWaiter,
    host_lock_wait,
    listing,
)
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, args, exited, success
from hostkeeper_daemon_maintenance.tool_runner import (
    OUTPUT_MAX,
    FakeToolRunner,
    ToolCall,
    ToolFailure,
    ToolOutput,
)


struct _HeldOn75(LockHeld):
    """The lock is held when the program exited 75."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return Bool(code) and code.value() == 75


struct _HeldOnText(LockHeld):
    """The lock is held when the text names it."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return "Could not get lock" in text


struct _HeldOnSignal(LockHeld):
    """The lock is held when the program ended with no exit code."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return not code


struct _HeldOnExactText(LockHeld):
    """The lock is held only for the text `out`, a newline and `err`."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return text == "out\nerr"


struct _Never(LockHeld):
    """The lock is never held."""

    @staticmethod
    def held(code: Optional[Int], text: String) -> Bool:
        return False


def _codes(*codes: Int) -> List[Int]:
    var out = List[Int]()
    for i in range(len(codes)):
        out.append(codes[i])
    return out^


def _list_text(tool: FakeToolRunner, what: String, call: List[String], codes: List[Int]) raises String -> String:
    var got = listing(tool, what, "/usr/bin/tool", call, codes, 30)
    return String(got[0]) + ":" + got[1]


def _failure(tool: FakeToolRunner, what: String, call: List[String], codes: List[Int]) -> String:
    try:
        _ = listing(tool, what, "/usr/bin/tool", call, codes, 30)
    except reason:
        return reason.copy()
    return String("<listed>")


# Proves a listing gives the exit code and the standard output of a program that exited with a code it accepts, of several accepted
# codes each as it was, and that the program, the arguments and the deadline reach the tool. Catches a code replaced by the first
# accepted one.
def test_a_listing_gives_the_output_of_an_accepted_exit() raises:
    var tool = FakeToolRunner()
    tool.then(success("a\n"))
    tool.then(exited(100, "b\n", ""))
    var call = args("check-update")
    assert_equal(_list_text(tool, "dnf check-update", call, _codes(0, 100)), "0:a\n")
    assert_equal(_list_text(tool, "dnf check-update", call, _codes(0, 100)), "100:b\n")
    var calls = tool.calls()
    assert_equal(len(calls), 2)
    assert_true(calls[0] == ToolCall("/usr/bin/tool", call.copy(), 30))


# Proves a listing that ended with a code it does not accept fails with the step, the code and the first line of the standard error,
# never the arguments; a program ended by a signal, and one that could not run or did not finish by its deadline, fail by their own
# words. Catches a reason that names the arguments, or reads a signal as an exit code.
def test_a_listing_that_did_not_end_as_accepted_says_why() raises:
    var tool = FakeToolRunner()
    var call = args("--secret", "list")
    tool.then(ToolOutput.exit(100, "E: first line\nE: second line\n"))
    tool.then(ToolOutput.exit(2, ""))
    tool.then(ToolOutput.signaled())
    tool.then_failure(ToolFailure.spawn("no such file"))
    tool.then_failure(ToolFailure.timed_out())
    var want: List[String] = [
        "apt-get upgrade failed with exit code 100: E: first line",
        "apt-get upgrade failed with exit code 2",
        "apt-get upgrade was ended by a signal",
        "apt-get upgrade could not be run: no such file",
        "apt-get upgrade did not finish within its deadline",
    ]
    for i in range(len(want)):
        assert_equal(_failure(tool, "apt-get upgrade", call, _codes(0)), want[i])


# Proves a listing whose standard output reached the bound, which may have been cut, fails, and one a byte under it does not. Catches
# a bound off by one.
def test_a_listing_cut_at_the_output_bound_fails() raises:
    var tool = FakeToolRunner()
    tool.then(success(String("x") * (OUTPUT_MAX - 1)))
    tool.then(success(String("x") * OUTPUT_MAX))
    var call = args("list")
    var first = listing(tool, "apk version", "/sbin/apk", call, _codes(0), 30)
    assert_equal(first[1].byte_length(), OUTPUT_MAX - 1)
    assert_equal(_failure(tool, "apk version", call, _codes(0)), "apk version wrote 65536 bytes or more, which may have been cut")


# Proves the text the lock check sees is the standard output, a newline and the standard error, exactly. Catches a check that sees
# one stream, or two joined without the newline.
def test_a_lock_wait_holds_the_lock_text_as_standard_output_a_newline_and_standard_error() raises:
    var tool = FakeToolRunner()
    tool.then(exited(1, "out", "err"))
    tool.then(success("done"))
    var bounded = BoundedWaits(10)
    var got = bounded.lock.listing[FakeToolRunner, _HeldOnExactText](tool, "apt-get update", "/usr/bin/tool", args("x"), _codes(0), 30)
    assert_equal(got[0], 0)
    assert_equal(got[1], "done")
    assert_equal(len(bounded.waits.waits()), 1)
    assert_equal(len(tool.calls()), 2)


# Proves a lock held twice and then free is waited for 2 seconds each time and the listing goes on with the free run's output. Catches
# a lock that fails the look at the first try.
def test_a_held_lock_is_waited_for_every_two_seconds_and_the_listing_goes_on() raises:
    var tool = FakeToolRunner()
    tool.then(exited(75, "", "E: Could not get lock"))
    tool.then(exited(75, "", "E: Could not get lock"))
    tool.then(success("the packages\n"))
    var bounded = BoundedWaits(10)
    var got = bounded.lock.listing[FakeToolRunner, _HeldOn75](tool, "apt-get update", "/usr/bin/apt-get", args("update"), _codes(0), 600)
    assert_equal(got[0], 0)
    assert_equal(got[1], "the packages\n")
    var waits = bounded.waits.waits()
    assert_equal(len(waits), 2)
    assert_equal(waits[0], 2)
    assert_equal(waits[1], 2)
    var calls = tool.calls()
    assert_equal(len(calls), 3)
    assert_true(calls[2] == ToolCall("/usr/bin/apt-get", args("update"), 600))


# Proves the last wait is shortened to what is left of the bound, so the bound is never passed: bound 5 and a lock held for ever waits
# [2, 2, 1], runs the program four times, and fails with `held for 5s of 5s` and the exit failure of the last run. Catches a wait that
# overshoots the bound.
def test_the_last_wait_is_shortened_so_the_bound_is_never_passed() raises:
    var tool = FakeToolRunner()
    tool.always(exited(75, "", "E: Could not get lock\nsecond"))
    var bounded = BoundedWaits(5)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOn75](tool, "apt-get update", "/usr/bin/tool", args("u"), _codes(0), 30)
    except e:
        reason = e.copy()
    assert_equal(
        reason,
        "the package manager's lock was held for 5s of 5s: apt-get update failed with exit code 75: E: Could not get lock",
    )
    var waits = bounded.waits.waits()
    assert_equal(len(waits), 3)
    assert_equal(waits[0], 2)
    assert_equal(waits[1], 2)
    assert_equal(waits[2], 1)
    assert_equal(len(tool.calls()), 4)


# Proves a bound of 0 runs the program once, waits for nothing and names `0s of 0s`. Catches a first wait before any try.
def test_a_lock_wait_with_bound_zero_waits_never_and_names_0s_of_0s() raises:
    var tool = FakeToolRunner()
    tool.always(exited(75, "", "E: Could not get lock"))
    var bounded = BoundedWaits(0)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOn75](tool, "apt-get update", "/usr/bin/tool", args("u"), _codes(0), 30)
    except e:
        reason = e.copy()
    assert_equal(
        reason, "the package manager's lock was held for 0s of 0s: apt-get update failed with exit code 75: E: Could not get lock"
    )
    assert_equal(len(bounded.waits.waits()), 0)
    assert_equal(len(tool.calls()), 1)


# Proves a run ended by a signal is given to the lock check (which here says held) and, at the bound, the failure says it was ended by
# a signal. Catches a signal that is never asked of the lock check.
def test_a_held_run_ended_by_a_signal_says_so() raises:
    var tool = FakeToolRunner()
    tool.always(ToolOutput.signaled())
    var bounded = BoundedWaits(2)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOnSignal](tool, "dnf check-update", "/usr/bin/dnf", args("c"), _codes(0), 30)
    except e:
        reason = e.copy()
    assert_equal(
        reason, "the package manager's lock was held for 2s of 2s: dnf check-update was ended by a signal"
    )
    assert_equal(len(bounded.waits.waits()), 1)
    assert_equal(len(tool.calls()), 2)


# Proves a tool that cannot run, and one that does not finish by its deadline, fail the listing at once with the words of the run and
# no wait. Catches a failed run treated as a held lock.
def test_a_spawn_failure_is_returned_at_once_and_never_waited_for() raises:
    var spawn = FakeToolRunner()
    spawn.always_failure(ToolFailure.spawn("gone"))
    var bounded = BoundedWaits(10)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOn75](spawn, "apk update", "/sbin/apk", args("update"), _codes(0), 30)
    except e:
        reason = e.copy()
    assert_equal(reason, "apk update could not be run: gone")
    var late = FakeToolRunner()
    late.always_failure(ToolFailure.timed_out())
    var other = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOn75](late, "apk update", "/sbin/apk", args("update"), _codes(0), 30)
    except e:
        other = e.copy()
    assert_equal(other, "apk update did not finish within its deadline")
    assert_equal(len(bounded.waits.waits()), 0)
    assert_equal(len(spawn.calls()), 1)
    assert_equal(len(late.calls()), 1)


# Proves an exit code that is not accepted, with the lock free, fails with the exit failure and waits for nothing. Catches a wait for
# a failure that is not the lock.
def test_a_run_that_is_not_held_but_not_accepted_fails_without_waiting() raises:
    var tool = FakeToolRunner()
    tool.always(exited(3, "", "E: broken\nmore"))
    var bounded = BoundedWaits(10)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _Never](tool, "dnf check-update", "/usr/bin/dnf", args("c"), _codes(0, 100), 30)
    except e:
        reason = e.copy()
    assert_equal(reason, "dnf check-update failed with exit code 3: E: broken")
    assert_equal(len(bounded.waits.waits()), 0)
    assert_equal(len(tool.calls()), 1)


# Proves a free run whose output reached the bound is refused as cut, as a plain listing is. Catches the output bound skipped when the
# lock check is in use.
def test_a_free_lock_with_output_at_the_bound_is_refused_as_cut() raises:
    var tool = FakeToolRunner()
    tool.always(success(String("x") * OUTPUT_MAX))
    var bounded = BoundedWaits(10)
    var reason = String()
    try:
        _ = bounded.lock.listing[FakeToolRunner, _HeldOnText](tool, "apk version", "/sbin/apk", args("v"), _codes(0), 30)
    except e:
        reason = e.copy()
    assert_equal(reason, "apk version wrote 65536 bytes or more, which may have been cut")
    assert_equal(len(bounded.waits.waits()), 0)


# Proves the sleep waiter, made two ways, waits 0 seconds without blocking, and the host's lock wait of 0 seconds runs a free
# listing and gives its bound. Catches a waiter that is not a `LockWaiter`, or one that blocks on 0.
def test_the_sleep_waiter_waits_zero_seconds() raises:
    SleepWaiter().wait(0)
    SleepWaiter.host().wait(0)
    var lock = host_lock_wait(0)
    assert_equal(lock.bound_secs, 0)
    var tool = FakeToolRunner()
    tool.then(success("x\n"))
    var got = lock.listing[FakeToolRunner, _HeldOnText](tool, "apt-get update", "/usr/bin/tool", args("u"), _codes(0), 30)
    assert_equal(got[1], "x\n")
    var made = LockWait[SleepWaiter].new(SleepWaiter(), 7)
    assert_equal(made.bound_secs, 7)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
