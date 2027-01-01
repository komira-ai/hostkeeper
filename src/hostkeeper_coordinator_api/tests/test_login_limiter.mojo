# =============================================================================
# test_login_limiter.mojo -- the limiter of failed logins: consecutive failures per name, the lock, the success that clears, the bound.
# =============================================================================
#
# Proves that `LoginLimiter` (login_limiter.mojo) keeps what the limiter half of crates/hostkeeper-coordinator/src/session_tests.rs pins,
# over unix seconds the caller passes (`Api.unix_now()`).
#
# Ports, under their Rust names: `the_defaults_are_the_numbers_of_the_design` (its limiter half),
# `the_fifth_failure_locks_the_name_and_the_lock_ends_by_the_clock`, `only_the_first_failure_and_the_lock_are_for_the_audit`,
# `a_limit_of_one_locks_at_the_first_failure_and_a_limit_of_zero_means_one`, `a_success_clears_the_count_and_the_lock`,
# `a_lock_is_of_one_name_alone`, `a_name_nobody_owns_is_counted_and_locked_like_any_other`,
# `a_failure_that_lands_during_a_lock_does_not_move_it`, `a_run_of_failures_is_forgotten_a_lockout_length_after_its_last`,
# `a_lock_is_kept_while_it_lasts_however_old_its_last_failure`, `a_clock_that_steps_back_does_not_end_a_lock_early_or_forget_a_run`,
# `the_refusals_and_the_limiter_say_no_name_and_no_count` (the refusal texts), `past_the_tracking_cap_the_oldest_unlocked_name_is_dropped`,
# `a_locked_name_outlasts_a_flood_of_unlocked_ones`, `when_every_tracked_name_is_locked_the_oldest_is_dropped_for_a_new_one`,
# `a_tracking_cap_of_zero_holds_one_name`.
# Not here: `a_free_hash_slot_is_given_and_a_full_cap_is_busy_until_one_is_given_back` and `a_locked_name_takes_no_hash_slot` are the
# tests of `login.admit` (the lock check, then a hash slot), which is the login group's: test_login. The Mojo limiter holds no slots.
# Differences: the Rust `Debug` text of the limiter has no Mojo form (the limiter writes nothing), so the no-leak half of
# `the_refusals_and_the_limiter_say_no_name_and_no_count` asserts the two refusal texts alone.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_api.login_limiter import Failure, LimiterRefused, LoginLimiter

comptime START: UInt64 = 1_800_000_000


def _first() -> Failure:
    return Failure(Failure.FIRST)


def _counted() -> Failure:
    return Failure(Failure.COUNTED)


def _locked() -> Failure:
    return Failure(Failure.LOCKED)


# Catches: a default changed from the numbers the design page and the flags' help name.
def test_the_defaults_are_the_numbers_of_the_design() raises:
    """Proves: `LoginLimiter()` locks at 5 failures for 900 seconds and tracks at most 4096 names."""
    var limiter = LoginLimiter()
    assert_equal(limiter.max_failures, 5)
    assert_equal(limiter.lockout_secs, UInt64(900))
    assert_equal(limiter.max_tracked, 4096)
    assert_equal(limiter.tracked(), 0)


# Catches: a lock that ends a second early or late, or one that is not set by the fifth failure.
def test_the_fifth_failure_locks_the_name_and_the_lock_ends_by_the_clock() raises:
    """Proves: four failures do not lock, the fifth does, the name is locked at +899 and free at +900."""
    var limiter = LoginLimiter(5, 900, 4096)
    for _ in range(4):
        assert_false(limiter.locked("admin", START))
        _ = limiter.failed("admin", START)
    assert_false(limiter.locked("admin", START))
    assert_equal(limiter.failed("admin", START), _locked())
    assert_true(limiter.locked("admin", START))
    assert_true(limiter.locked("admin", START + 899))
    assert_false(limiter.locked("admin", START + 900))


# Catches: an audit line for every failure of a flood, or none for the lock.
def test_only_the_first_failure_and_the_lock_are_for_the_audit() raises:
    """Proves: with a limit of 4, `failed` answers FIRST, COUNTED, COUNTED, LOCKED."""
    var limiter = LoginLimiter(4, 900, 4096)
    assert_equal(limiter.failed("admin", START), _first())
    assert_equal(limiter.failed("admin", START), _counted())
    assert_equal(limiter.failed("admin", START), _counted())
    assert_equal(limiter.failed("admin", START), _locked())


# Catches: a limit of 0 that never locks, or a limit of 1 that waits for a second failure.
def test_a_limit_of_one_locks_at_the_first_failure_and_a_limit_of_zero_means_one() raises:
    """Proves: with a limit of 1 and with a limit of 0 the first failure is LOCKED and the name is locked."""
    for limit in [1, 0]:
        var limiter = LoginLimiter(limit, 900, 4096)
        assert_equal(limiter.failed("admin", START), _locked())
        assert_true(limiter.locked("admin", START))


# Catches: a success that leaves the count, so a user who signs in right every fourth try is locked out in the end.
def test_a_success_clears_the_count_and_the_lock() raises:
    """Proves: a success forgets the name (tracked 0), the run starts over (FIRST, COUNTED, LOCKED) and a success lifts a lock."""
    var limiter = LoginLimiter(3, 900, 4096)
    _ = limiter.failed("admin", START)
    _ = limiter.failed("admin", START)
    limiter.succeeded("admin")
    assert_equal(limiter.tracked(), 0)
    assert_equal(limiter.failed("admin", START), _first())
    assert_equal(limiter.failed("admin", START), _counted())
    assert_equal(limiter.failed("admin", START), _locked())
    limiter.succeeded("admin")
    assert_false(limiter.locked("admin", START))
    limiter.succeeded("nobody")
    assert_equal(limiter.tracked(), 0)


# Catches: a lock that spreads from one name to another.
def test_a_lock_is_of_one_name_alone() raises:
    """Proves: after ann is locked, bob's first failure is FIRST and bob is not locked."""
    var limiter = LoginLimiter(2, 900, 4096)
    _ = limiter.failed("ann", START)
    assert_equal(limiter.failed("ann", START), _locked())
    assert_equal(limiter.failed("bob", START), _first())
    assert_true(limiter.locked("ann", START))
    assert_false(limiter.locked("bob", START))


# Catches: a limiter that counts only names that are users, which would tell a prober which names exist.
def test_a_name_nobody_owns_is_counted_and_locked_like_any_other() raises:
    """Proves: a name no one owns is FIRST then LOCKED at a limit of 2 and `locked` says so."""
    var limiter = LoginLimiter(2, 900, 4096)
    _ = limiter.failed("no-such-user", START)
    assert_equal(limiter.failed("no-such-user", START), _locked())
    assert_true(limiter.locked("no-such-user", START))


# Catches: a failure of a hash that was already running that pushes a lock further out, so a lock could be held for ever.
def test_a_failure_that_lands_during_a_lock_does_not_move_it() raises:
    """Proves: a failure at +500 of a lock set at +0 is COUNTED, the lock still ends at +900 and the failure after is FIRST."""
    var limiter = LoginLimiter(2, 900, 4096)
    _ = limiter.failed("admin", START)
    assert_equal(limiter.failed("admin", START), _locked())
    assert_equal(limiter.failed("admin", START + 500), _counted())
    assert_false(limiter.locked("admin", START + 900))
    assert_equal(limiter.failed("admin", START + 900), _first())


# Catches: a count that never ages out, so a name that failed twice last year is one failure from a lock.
def test_a_run_of_failures_is_forgotten_a_lockout_length_after_its_last() raises:
    """Proves: ann's run (limit 3) is one run at +899, and by +2000 her entry is gone; bob and carol go 900 s after their last failures."""
    var limiter = LoginLimiter(3, 900, 4096)
    _ = limiter.failed("ann", START)
    _ = limiter.failed("ann", START)
    assert_equal(limiter.failed("ann", START + 899), _locked())
    _ = limiter.failed("bob", START + 2000)
    assert_equal(limiter.tracked(), 1)
    _ = limiter.failed("carol", START + 2000)
    _ = limiter.failed("dave", START + 2000 + 900)
    assert_equal(limiter.tracked(), 1)


# Catches: a lock dropped because its last failure is older than a lockout, in a limiter whose lock is longer than the lockout of its
# run.
def test_a_lock_is_kept_while_it_lasts_however_old_its_last_failure() raises:
    """Proves: with a limit of 1 and a lock of 5000 s, ann is still locked and tracked at +4000."""
    var limiter = LoginLimiter(1, 5000, 4096)
    _ = limiter.failed("ann", START)
    _ = limiter.failed("bob", START + 4000)
    assert_true(limiter.locked("ann", START + 4000))
    assert_equal(limiter.tracked(), 2)


# Catches: an unsigned subtraction that wraps when the wall clock is corrected backwards and frees every locked name.
def test_a_clock_that_steps_back_does_not_end_a_lock_early_or_forget_a_run() raises:
    """Proves: with `now` 1000 s before the lock, ann is still locked, a failure by bob keeps her entry, and two names are tracked."""
    var limiter = LoginLimiter(2, 900, 4096)
    _ = limiter.failed("ann", START)
    assert_equal(limiter.failed("ann", START), _locked())
    assert_true(limiter.locked("ann", START - 1000))
    _ = limiter.failed("bob", START - 1000)
    assert_true(limiter.locked("ann", START - 1000))
    assert_equal(limiter.tracked(), 2)


# Catches: a refusal text that names the user or says how many failures there were.
def test_the_refusals_and_the_limiter_say_no_name_and_no_count() raises:
    """Proves: the two refusals read, exactly, "the user is locked" and "no password hash slot is free"."""
    assert_equal(String(LimiterRefused(LimiterRefused.LOCKED)), "the user is locked")
    assert_equal(String(LimiterRefused(LimiterRefused.BUSY)), "no password hash slot is free")
    assert_equal(String(Failure(Failure.FIRST)), "first")
    assert_equal(String(Failure(Failure.COUNTED)), "counted")
    assert_equal(String(Failure(Failure.LOCKED)), "locked")


# Catches: a table that grows without bound under a stream of invented names, or one that drops the newest name.
def test_past_the_tracking_cap_the_oldest_unlocked_name_is_dropped() raises:
    """Proves: with room for 2 names, a third drops the oldest ("a"), tracking stays 2 and "a" starts again at FIRST."""
    var limiter = LoginLimiter(2, 900, 2)
    _ = limiter.failed("a", START)
    _ = limiter.failed("b", START + 1)
    _ = limiter.failed("c", START + 2)
    assert_equal(limiter.tracked(), 2)
    assert_equal(limiter.failed("a", START + 2), _first())
    assert_equal(limiter.tracked(), 2)


# Catches: a flood of invented names that pushes a locked name out of the table and so unlocks it.
def test_a_locked_name_outlasts_a_flood_of_unlocked_ones() raises:
    """Proves: with room for 2 names, "a" stays locked while b, c, d and e come."""
    var limiter = LoginLimiter(2, 900, 2)
    _ = limiter.failed("a", START)
    assert_equal(limiter.failed("a", START), _locked())
    var names = List[String]()
    names.append("b")
    names.append("c")
    names.append("d")
    names.append("e")
    for i in range(len(names)):
        _ = limiter.failed(names[i], START + 1 + UInt64(i))
    assert_equal(limiter.tracked(), 2)
    assert_true(limiter.locked("a", START + 4))


# Catches: a table full of locked names that refuses to track a new one, or one that drops the newest lock.
def test_when_every_tracked_name_is_locked_the_oldest_is_dropped_for_a_new_one() raises:
    """Proves: with "a" (+0) and "b" (+1) locked and room for 2, tracking "c" drops "a" and keeps "b"."""
    var limiter = LoginLimiter(2, 900, 2)
    _ = limiter.failed("a", START)
    assert_equal(limiter.failed("a", START), _locked())
    _ = limiter.failed("b", START + 1)
    assert_equal(limiter.failed("b", START + 1), _locked())
    _ = limiter.failed("c", START + 5)
    assert_equal(limiter.tracked(), 2)
    assert_false(limiter.locked("a", START + 5))
    assert_true(limiter.locked("b", START + 5))


# Catches: a bound of 0 that tracks nothing, so no name could ever be locked.
def test_a_tracking_cap_of_zero_holds_one_name() raises:
    """Proves: a limiter built with a bound of 0 holds one name after failures of two."""
    var limiter = LoginLimiter(2, 900, 0)
    _ = limiter.failed("a", START)
    _ = limiter.failed("b", START)
    assert_equal(limiter.tracked(), 1)


# Catches: a `locked` that spends a failure or starts a run, which would let a probe of the lock state lock a name.
def test_a_peek_at_the_lock_spends_nothing() raises:
    """Proves: new. Asking `locked` for a name nobody failed leaves tracked 0 and for a name with one failure leaves its next failure COUNTED."""
    var limiter = LoginLimiter(3, 900, 4096)
    assert_false(limiter.locked("ann", START))
    assert_equal(limiter.tracked(), 0)
    _ = limiter.failed("ann", START)
    assert_false(limiter.locked("ann", START))
    assert_equal(limiter.failed("ann", START), _counted())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
