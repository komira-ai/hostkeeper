# =============================================================================
# test_look_apt_lock.mojo -- the `apt` collector waiting for the lock of /var/lib/apt/lists that another apt-get holds.
# =============================================================================
#
# The port of the last three tests of crates/hostkeeper-daemon/src/maintenance_apt_tests.rs. Files read, staged by the BUCK
# `test_data` of this file: `fixtures/maintenance/apt/ubuntu_2404.txt` from //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the waits are recorded by `RecordedWaits` (nothing sleeps); the scripted `apt-get` is a
# `KeyedToolRunner`; the free function `lock_held` and the struct `AptLockHeld` (the Mojo form of the Rust function pointer) are
# both asserted.
#
# Tests:
#   test_a_held_lists_lock_is_waited_for_and_the_look_goes_on  -- two held answers, then free: the section equals the one of a
#       host with no lock, the waits asked for are exactly two of 2 seconds, four calls in order. Catches a held lock that fails
#       the look at once, or a wait of another length.
#   test_a_lists_lock_held_past_the_bound_fails_the_look_naming_the_lock  -- a lock held for 5 seconds fails with the exact
#       reason naming the wait and the lock; the waits are 2, 2 and 1 (the last cut to the bound), four updates, no simulation.
#       Catches an unbounded wait, a last pause that overshoots the bound, and a reason that loses the lock's line.
#   test_a_lock_is_held_only_by_a_failed_run_that_says_so  -- the three forms of apt's words, a signal, and the negatives (the
#       same words in a run that exited 0, another failure); `AptLockHeld.held` agrees. Catches a successful run judged held,
#       and a failure that does not say so judged held.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_maintenance.collect import Look
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_apt import APT_GET, Apt, AptLockHeld, lock_held
from hostkeeper_daemon_maintenance.testing_look import section_eq
from hostkeeper_daemon_maintenance.testing_tool import BoundedWaits, KeyedToolRunner, RecordedWaits, exited, success
from hostkeeper_daemon_maintenance.tool_runner import ToolCall
from hostkeeper_steps._sys import read_text

comptime UBUNTU_FILE = "fixtures/maintenance/apt/ubuntu_2404.txt"

# What `apt-get update` (apt 2.8) writes when another `apt-get` holds the lists' lock.
comptime LISTS_LOCKED = (
    "E: Could not get lock /var/lib/apt/lists/lock. It is held by process 2413341 (apt-get)\n"
    "E: Unable to lock directory /var/lib/apt/lists/\n"
)


def _update_args() -> List[String]:
    var out: List[String] = ["update", "-qq"]
    return out^


def _simulate_args() -> List[String]:
    var out: List[String] = ["--simulate", "-qq", "dist-upgrade"]
    return out^


def _look(scope: Int) -> Look:
    var own: List[String] = ["hostkeeper"]
    return Look(LinuxScope(scope), own^)


def _failure(apt: Apt[KeyedToolRunner, RecordedWaits]) raises -> String:
    try:
        _ = apt.collect(_look(LinuxScope.ALL))
    except e:
        return String(e)
    raise Error("the look succeeded, a failure was expected")


def _update_call() -> ToolCall:
    return ToolCall(APT_GET, _update_args(), 600)


# Proves an `apt-get update` that finds the lists' lock held is run again every 2 seconds until the lock is free, and the look
# then goes on to the simulation and reports what is due: the waits asked for are exactly two of 2 seconds, and nothing else was
# run.
#
# Catches a held lock that fails the look at once, a wait of another length, and a simulation run before the index is fresh.
def test_a_held_lists_lock_is_waited_for_and_the_look_goes_on() raises:
    var fake = KeyedToolRunner()
    fake.then(APT_GET, _update_args(), exited(100, "", LISTS_LOCKED))
    fake.then(APT_GET, _update_args(), exited(100, "", LISTS_LOCKED))
    fake.always(APT_GET, _update_args(), success(""))
    fake.always(APT_GET, _simulate_args(), success(read_text(UBUNTU_FILE)))
    var bounded = BoundedWaits(300)
    var apt = Apt(fake.copy(), bounded.lock.copy())
    var waited = apt.collect(_look(LinuxScope.SECURITY))

    var plain = KeyedToolRunner()
    plain.always(APT_GET, _update_args(), success(""))
    plain.always(APT_GET, _simulate_args(), success(read_text(UBUNTU_FILE)))
    var unlocked = Apt(plain.copy(), BoundedWaits(300).lock.copy()).collect(_look(LinuxScope.SECURITY))
    assert_true(section_eq(waited, unlocked))
    var expected_waits: List[UInt64] = [2, 2]
    assert_equal(bounded.waits.waits(), expected_waits)
    var expected = List[ToolCall]()
    expected.append(_update_call())
    expected.append(_update_call())
    expected.append(_update_call())
    expected.append(ToolCall(APT_GET, _simulate_args(), 300))
    assert_true(fake.calls() == expected, "the calls of apt-get")


# Proves a lists' lock still held once the bound is waited fails the look with a reason that names the wait and the lock, by exact
# equality; the last pause is cut so that the waits add up to the bound (2, 2 and 1 of 5 seconds), and the simulation is not run.
#
# Catches an unbounded wait, a last pause that overshoots the bound, and a reason that loses the lock's line.
def test_a_lists_lock_held_past_the_bound_fails_the_look_naming_the_lock() raises:
    var fake = KeyedToolRunner()
    fake.always(APT_GET, _update_args(), exited(100, "", LISTS_LOCKED))
    var bounded = BoundedWaits(5)
    var apt = Apt(fake.copy(), bounded.lock.copy())
    assert_equal(
        _failure(apt),
        "the package manager's lock was held for 5s of 5s: apt-get update failed with exit code 100: E: Could not get lock"
        " /var/lib/apt/lists/lock. It is held by process 2413341 (apt-get)",
    )
    var expected_waits: List[UInt64] = [2, 2, 1]
    assert_equal(bounded.waits.waits(), expected_waits)
    var calls = fake.calls()
    assert_equal(len(calls), 4)
    for i in range(4):
        assert_true(calls[i] == _update_call())


# Proves a lock is held only by a run that did not exit 0 and says so in one of apt's forms (a lock it could not get, the dpkg
# frontend lock, a lock another process holds); another failure, or those words in a run that exited 0, is not a held lock.
#
# Catches a successful run judged held, and a failure that does not say so judged held.
def test_a_lock_is_held_only_by_a_failed_run_that_says_so() raises:
    var frontend = "E: Unable to acquire the dpkg frontend lock (/var/lib/dpkg/lock-frontend)"
    var other = "E: dpkg status database is locked by another process"
    assert_true(lock_held(Optional[Int](100), LISTS_LOCKED))
    assert_true(lock_held(Optional[Int](100), frontend))
    assert_true(lock_held(Optional[Int](100), other))
    assert_true(lock_held(Optional[Int](), LISTS_LOCKED))
    assert_false(lock_held(Optional[Int](0), LISTS_LOCKED))
    assert_false(lock_held(Optional[Int](100), "E: Failed to fetch http://mirror.example/"))
    assert_true(AptLockHeld.held(Optional[Int](100), LISTS_LOCKED))
    assert_false(AptLockHeld.held(Optional[Int](0), LISTS_LOCKED))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
