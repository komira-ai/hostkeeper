# =============================================================================
# test_selfupdate_start_no_state.mojo -- the `activate` of hostkeeper's own package at start, on a host whose state directory cannot
# be listed: nothing waits, nothing is run.
# =============================================================================
#
# The port of `activate_own_package` of crates/hostkeeper-daemon/src/selfupdate_start.rs (the `let Ok(services) = ... else {
# return None }` of its first lines). The Rust tests of it (ported in test_archive_units_a.mojo, test_archive_units_b.mojo and
# test_own_package_faults.mojo) run it on a state directory that lists; this one does not.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_false, assert_true

from hostkeeper_steps._sys import remove_tree, write_private

from hostkeeper_daemon.selfupdate_start import activate_own_package
from hostkeeper_daemon.testing_host import StdHost


# Proves a state directory that is a file (and so cannot be listed) leaves nothing to activate: the answer is none, and the file is
# as it was. Catches a start that stops, or runs an `activate`, for want of a directory to read the services from.
def test_a_state_directory_that_cannot_be_listed_has_nothing_to_activate() raises:
    var host = StdHost.new("selfupdate-start-no-state")
    var daemon = host.daemon()
    var state = daemon.ctx.dirs.state.copy()
    remove_tree(state)
    write_private(state, "not a directory".as_bytes())
    var found = activate_own_package(daemon.ctx)
    assert_false(Bool(found))
    assert_true(len(host.tools()) == 0, "nothing was run")
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
