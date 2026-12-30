# =============================================================================
# test_boot_sweep_b.mojo -- the start after a reboot killed at every write of its own, then started a third time: each update still
# reaches the verdict the resume table gives the record the first start found.
# =============================================================================
#
# The port of the second test of crates/hostkeeper-daemon/tests/boot_sweep.rs:
# a_start_killed_at_every_write_of_its_own_still_reaches_the_table_verdict. The first is test_boot_sweep_a.mojo's. Nothing is left
# out.
#
# The sweep is `testing_boot_more`. Deviations from the Rust, none of them a weaker assertion: a run makes its host from scratch where
# Rust copies a template (`NativeHost::like`), and the points run one after the other where Rust spreads them over eight threads.
# =============================================================================

from std.testing import TestSuite

from hostkeeper_daemon.testing_boot_more import (
    COMMITTED_THEN_VERIFY_FAILS,
    DEFERRED,
    SUCCESS,
    WATCHED,
    baseline,
    crash_during_start,
    points,
)


def _sweep_starts(fixture: Int) raises:
    """The fixture's update killed at every write, then its start killed at every write of its own, then a third start."""
    var base = baseline(fixture)
    var want = base[0].copy()
    var all = points(base[1])
    for i in range(len(all)):
        crash_during_start(fixture, all[i], want)


# Proves four updates (a clean one, one committed and then failing in `verify`, one deferred in `prepare`, one that reaches the
# post-success watcher), each killed before and after each of its record writes and the host rebooted, with the start after the
# reboot killed before and after each of its own writes (the rewrites of the record and the resumed update), end, at the third
# start, as the table's cell for the record the first start found says, with no committed step run again and no rollback skipped.
#
# Catches a start that, killed itself, leaves an update somewhere the table does not.
def test_a_start_killed_at_every_write_of_its_own_still_reaches_the_table_verdict() raises:
    _sweep_starts(SUCCESS)
    _sweep_starts(COMMITTED_THEN_VERIFY_FAILS)
    _sweep_starts(DEFERRED)
    _sweep_starts(WATCHED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
