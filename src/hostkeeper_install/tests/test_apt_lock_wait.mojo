# =============================================================================
# test_apt_lock_wait.mojo -- the wait for the package manager's lock (packages-repositories.md
# section 4.5): a tool with no lock timeout of its own (`apt-mark`, `dpkg --purge`) that finds
# the lock held is tried again every two seconds on the installer's clock, for at most
# `lock_wait_secs`, the wait reported at its start and every thirty seconds; a lock held to the
# end is `package_manager_busy`, deferred, the host's.
# =============================================================================
#
# The port of crates/hostkeeper-install/tests/apt/lock_wait.rs (all five tests, under the same
# names). The clock is the harness's `RecPause`, which waits for nothing: the tests count the
# pauses, never time. A fault of "the lock held for every try" is `4294967295` tries.
#
# New in the Mojo port: the constants of the wait (`LOCK_POLL_SECS`, `LOCK_REPORT_SECS`) of
# `hostkeeper_install.repository_wait`, and a wait of a bound of 0, which is no wait at all.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install.fakes_apt import Answer, out
from hostkeeper_install.fakes_env import (
    LOCK_WAIT_SECS,
    PACKAGE,
    REMOVE_SECS,
    RUN3,
    SERVICE,
    V1,
    Env,
    assert_failure,
    mdm_deb,
    service,
)
from hostkeeper_install.repository_outcome import Class, Outcome, Reason
from hostkeeper_install.repository_tools import LockWait, Tool
from hostkeeper_install.repository_wait import LOCK_POLL_SECS, LOCK_REPORT_SECS

comptime FOREVER: UInt32 = 4294967295
"""Every try finds the lock held."""

comptime APT_HOLDER = (
    "apt-mark: E: Unable to acquire the dpkg frontend lock "
    "(/var/lib/dpkg/lock-frontend), is another process using it?"
)
"""What the fake's apt-mark prints when the lock is held, its last `E:` line first."""


def _twos(n: Int) -> List[UInt64]:
    """`n` pauses of two seconds."""
    var out = List[UInt64]()
    for _ in range(n):
        out.append(2)
    return out^


def _same(got: List[UInt64], want: List[UInt64]) -> Bool:
    if len(got) != len(want):
        return False
    for i in range(len(got)):
        if got[i] != want[i]:
            return False
    return True


def _reported(tool: Tool, waited_secs: UInt64, holder: String) -> LockWait:
    """A wait of `tool` reported after `waited_secs`, the harness's bound, the fake's holder."""
    return LockWait(tool, waited_secs, LOCK_WAIT_SECS, holder)


# Proves an install whose hold finds the lock held for three tries waits for it: three pauses
# of two seconds, a fourth `apt-mark hold` that gets it, and the version installed, held and
# recorded done; the wait is reported once, at its start, naming apt-mark and the holder.
# Catches an `activate` that fails at the first lock its hold finds (an unattended upgrade
# starting between the install and the hold).
def test_an_install_whose_hold_finds_the_lock_held_for_three_polls_succeeds() raises:
    var env = Env("apt-lock-hold-released")
    var planned = env.staged(mdm_deb(V1), RUN3())
    env.host.set_busy("hold", 3)
    _ = env.installer().activate(planned.order, planned.dir)
    assert_true(_same(env.pause.calls(), _twos(3)))
    assert_equal(len(env.host.calls_of("apt-mark hold")), 4)
    var installed = env.host.installed(PACKAGE).value().copy()
    assert_equal(installed.version, V1)
    assert_true(installed.held)
    assert_false(env.records.get(SERVICE).value().pending, "the record is done")
    var waits = env.pause.waits()
    assert_equal(len(waits), 1)
    assert_true(waits[0] == _reported(Tool.APT_MARK, 0, String(APT_HOLDER)))


# Proves an install whose hold never gets the lock ends `package_manager_busy`, deferred,
# environment, after a try every two seconds for all of `lock_wait_secs` (six tries, five
# pauses for ten seconds), its detail naming the wait, the bound, the tool and the holder whole;
# the record stays pending, so the next try of the order finds the install its own.
# Catches a lock held to the bound reported as a failure of the release, or a wait that never
# ends.
def test_an_install_whose_hold_never_gets_the_lock_is_deferred() raises:
    var env = Env("apt-lock-hold-held")
    var planned = env.staged(mdm_deb(V1), RUN3())
    env.host.set_busy("hold", FOREVER)
    var failure = env.activate_refusal(planned.order, planned.dir)
    assert_failure(failure, Reason.PACKAGE_MANAGER_BUSY, Class.ENVIRONMENT, Outcome.DEFERRED)
    assert_equal(
        failure.detail(),
        "the package manager's lock was held for 10s of 10s (apt-mark): " + String(APT_HOLDER),
    )
    assert_true(_same(env.pause.calls(), _twos(5)))
    assert_equal(len(env.host.calls_of("apt-mark hold")), 6)
    assert_true(env.records.get(SERVICE).value().pending)
    var waits = env.pause.waits()
    assert_equal(len(waits), 1)
    assert_true(waits[0] == _reported(Tool.APT_MARK, 0, String(APT_HOLDER)))


# Proves a long wait is reported at its start and every thirty seconds while it lasts, each
# report with the seconds waited so far and the bound: a purge whose lock is never let go within
# a bound of 64 seconds is reported at 0, 30 and 60 seconds, tried 33 times with 32 pauses, and
# ends `package_manager_busy` at 64 seconds, never past the bound.
# Catches a wait reported at every try (a line every two seconds), or never again after its
# start.
def test_a_long_wait_is_reported_every_thirty_seconds() raises:
    var env = Env("apt-lock-reports")
    _ = env.installed(mdm_deb(V1), RUN3())
    env.lock_wait_secs = 64
    env.host.set_busy("purge", FOREVER)
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(failure.reason() == Reason.PACKAGE_MANAGER_BUSY)
    assert_true(
        failure.detail().startswith("the package manager's lock was held for 64s of 64s (dpkg): "),
        String(failure),
    )
    assert_true(_same(env.pause.calls(), _twos(32)))
    assert_equal(len(env.host.calls_of("dpkg --purge")), 33)
    var holder = "dpkg: error: dpkg frontend lock was locked by another process with pid 4321"
    var waits = env.pause.waits()
    assert_equal(len(waits), 3)
    var at: List[UInt64] = [0, 30, 60]
    for i in range(3):
        assert_true(waits[i].tool == Tool.DPKG)
        assert_equal(waits[i].holder, holder)
        assert_equal(waits[i].waited_secs, at[i])
        assert_equal(waits[i].bound_secs, 64)


# Proves a remove's release of the hold waits for the lock as the hold does: `apt-mark unhold`
# finding the lock held twice is tried a third time, and the package is then purged.
# Catches a remove that fails at a lock its first tool finds, before the purge's own wait.
def test_a_remove_whose_unhold_finds_the_lock_held_waits_and_purges() raises:
    var env = Env("apt-lock-unhold")
    _ = env.installed(mdm_deb(V1), RUN3())
    env.host.set_busy("hold", 2)
    _ = env.installer().remove(service(SERVICE), REMOVE_SECS)
    assert_true(_same(env.pause.calls(), _twos(2)))
    assert_equal(len(env.host.calls_of("apt-mark unhold")), 3)
    assert_false(Bool(env.host.installed(PACKAGE)))
    assert_false(Bool(env.records.get(SERVICE)))


# Proves a try that fails for another reason than the lock ends the wait at once with its own
# failure: an `apt-mark hold` that finds the lock held once, then fails, is `io_error` after one
# pause, not tried again.
# Catches a wait that retries any failure until its bound, hiding a fault of the host for
# minutes.
def test_a_failure_that_is_not_the_lock_ends_the_wait() raises:
    var env = Env("apt-lock-other-failure")
    var planned = env.staged(mdm_deb(V1), RUN3())
    env.host.set_busy("hold", 1)
    env.host.answer(
        "apt-mark hold",
        1,
        Answer.output(out(1, "", "E: Unable to write the selections\n")),
    )
    var failure = env.activate_refusal(planned.order, planned.dir)
    assert_true(failure.reason() == Reason.IO_ERROR)
    assert_equal(failure.detail(), "apt-mark: E: Unable to write the selections")
    assert_true(_same(env.pause.calls(), _twos(1)))
    assert_equal(len(env.host.calls_of("apt-mark hold")), 2)


# New in the Mojo port. Proves the constants of the wait are the ones the tests count with: a
# try every two seconds, a report every thirty. Catches a constant changed without the
# documentation of the wait.
def test_the_wait_polls_every_two_seconds_and_reports_every_thirty() raises:
    assert_equal(LOCK_POLL_SECS, 2)
    assert_equal(LOCK_REPORT_SECS, 30)


# New in the Mojo port. Proves a bound of 0 is no wait at all: a purge that finds the lock held
# is `package_manager_busy` at the first try, with no pause and no report, and the
# detail naming 0s of 0s. Catches a wait that pauses once for a bound of 0.
def test_a_bound_of_zero_waits_for_nothing() raises:
    var env = Env("apt-lock-zero")
    _ = env.installed(mdm_deb(V1), RUN3())
    env.lock_wait_secs = 0
    env.host.set_busy("purge", FOREVER)
    var failure = env.remove_refusal(service(SERVICE), REMOVE_SECS)
    assert_true(failure.reason() == Reason.PACKAGE_MANAGER_BUSY)
    assert_true(
        failure.detail().startswith("the package manager's lock was held for 0s of 0s (dpkg): "),
        String(failure),
    )
    assert_equal(len(env.pause.calls()), 0)
    assert_equal(len(env.host.calls_of("dpkg --purge")), 1)
    assert_equal(len(env.pause.waits()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
