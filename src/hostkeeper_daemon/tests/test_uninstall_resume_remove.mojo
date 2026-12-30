# =============================================================================
# test_uninstall_resume_remove.mojo -- the removal of a service whose hook is done: a read of `placed.json` that fails anywhere in
# it leaves the uninstall to be resumed, and the next order finishes it.
# =============================================================================
#
# The port of the claim of design section 4.7 that tests/uninstall_crash.rs makes for writes ("a crash resumes at the tombstone;
# every step is idempotent") for the reads of `placed.json`: the Rust tests fail the n-th write; here the n-th read fails, for every
# n of an uninstall whose tombstone already says the hook is done, which is the removal alone (`remove` of crates/hostkeeper-daemon/
# src/uninstall.rs). One of the reads is the load of `placed.json` that starts the removal; its failure is `link_failed`.
#
# Deviations from the Rust: a read fails once (`FaultFs.failing_read(n, False)`), where the Rust fails a write and every later one.
# The package is put on the host with `Versions.add_entry` and no order, and its tombstone written as an earlier daemon that died
# after the hook left it.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_placed.fakes import FaultFs, Log
from hostkeeper_placed.rig import there
from hostkeeper_placed.store import Tombstone
from hostkeeper_steps._sys import join

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_host import StdHost, placed_manifest
from hostkeeper_daemon.testing_orders import d, uninstall_order
from hostkeeper_daemon.testing_versions import entry_of


def _seeded(name: String) raises -> StdHost:
    """A host with `web` at 1.0.0 as a sealed package that `current` names, and a tombstone that says its hook is done."""
    var farm = StdHost.new(name)
    var made = entry_of("web", "1.0.0", placed_manifest("web", "1.0.0", Optional[UInt64](300)))
    _ = farm.rig.store.add_entry("web", "1.0.0", made.entry, made.hook)
    farm.seal("web", "1.0.0", d())
    farm.link("web", "current", "1.0.0")
    var record = farm.rig.placed_record()
    record.put_tombstone("web", Tombstone(True, False))
    farm.rig.save_placed(record)
    return farm^


def _gone(farm: StdHost) raises -> Bool:
    """Whether nothing of `web` is left: no package directory and no tombstone."""
    return not there(join(farm.packages_dir, "web")) and not farm.rig.placed_record().tombstone("web")


# Proves a read of `placed.json` that fails once, at any read of an uninstall whose hook is done, never leaves a service half
# removed with nothing to resume it: an uninstall whose n-th read fails (each n of the reads of one that succeeds) either succeeds
# with the service gone or ends without a success; after it the next order, with no fault, ends `Succeeded` and nothing of the
# service is left; and at least one n is the read that starts the removal, which ends interrupted `link_failed`. Catches a removal
# that takes a `placed.json` it cannot read for one with nothing in it and removes the package under a tombstone it never lifts.
def test_a_read_that_fails_anywhere_in_the_removal_leaves_it_to_be_resumed() raises:
    var counted = _seeded("uninstall-remove-count")
    var counting = FaultFs.new(counted.rig.dir.path, Log())
    var done = counted.daemon_with(counting, counted.rig.units).order(uninstall_order("web", 1))
    assert_equal(done, succeeded())
    assert_true(_gone(counted))
    var reads = Int(counting.reads())
    assert_true(reads > 3, String(reads) + " reads")

    var link_failed = 0
    for n in range(1, reads + 1):
        var farm = _seeded("uninstall-remove-" + String(n))
        var failing = FaultFs.new(farm.rig.dir.path, Log()).failing_read(UInt64(n), False)
        var first = farm.daemon_with(failing, farm.rig.units).order(uninstall_order("web", 1))
        if first.refusal() == Optional(Refusal.LINK_FAILED):
            link_failed += 1
        if first == succeeded():
            assert_true(_gone(farm), "n=" + String(n) + ": a success that left something of web")
        var again = farm.daemon().order(uninstall_order("web", 2))
        assert_equal(again, succeeded(), "n=" + String(n))
        assert_true(_gone(farm), "n=" + String(n) + ": something of web is left")
        _ = farm.state  # the host's directory goes with its last use: keep it until here
    assert_true(link_failed > 0, "no read was the one that starts the removal")
    _ = counted.state


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
