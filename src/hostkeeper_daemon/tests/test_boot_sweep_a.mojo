# =============================================================================
# test_boot_sweep_a.mojo -- the daemon killed before and after every write of a step record of an update, then started again after a
# reboot: each update reaches the verdict the resume table gives the record the first start found, and a committed step is never run
# again nor a rollback skipped. The expected cells are this file's own reading of the table, not the daemon's.
# =============================================================================
#
# The port of the first test of crates/hostkeeper-daemon/tests/boot_sweep.rs:
# a_boot_id_sweep_over_every_step_position_reaches_the_table_verdict. The second, a_start_killed_at_every_write_of_its_own_still_
# reaches_the_table_verdict, is test_boot_sweep_b.mojo's. Nothing is left out.
#
# The sweep itself (the five fixtures, the table's cells, the checks) is `testing_boot_more`, which both files read. Deviations from
# the Rust, none of them a weaker assertion: a run of the sweep makes its host from scratch where Rust copies a template
# (`NativeHost::like`), and the points run one after the other where Rust spreads them over eight threads.
# =============================================================================

from std.testing import TestSuite

from hostkeeper_daemon.testing_boot_more import (
    COMMITTED_THEN_VERIFY_FAILS,
    DEFERRED,
    ROLLED_BACK_BEFORE_COMMIT,
    SUCCESS,
    WATCHED,
    sweep,
)


# Proves each of five updates (a clean one, one rolled back before the commit, one committed and then failing in `verify`, one
# deferred in `prepare`, one that reaches the post-success watcher), killed before and after each of its record writes and then
# started after a reboot, ends as the table's cell for the record it left says (a rollback first for a `prepare`, a `cutover`
# before its commit, a `verify` before it), runs no committed step again and skips no rollback; every update takes at least seven
# writes.
#
# Catches a start after a reboot that leaves an update somewhere the table does not.
def test_a_boot_id_sweep_over_every_step_position_reaches_the_table_verdict() raises:
    sweep(SUCCESS)
    sweep(ROLLED_BACK_BEFORE_COMMIT)
    sweep(COMMITTED_THEN_VERIFY_FAILS)
    sweep(DEFERRED)
    sweep(WATCHED)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
