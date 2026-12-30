# =============================================================================
# test_testing_apt_services_based.mojo -- an update order of a service that is not running yet: the services of the apt host's
# tests run `BASE` first, so that the update has a version to replace.
# =============================================================================
#
# The port of `update_of` of crates/hostkeeper-daemon/tests/support_apt/services.rs. The Rust has no test of its harness; this
# test runs the order `update_of` builds for a service the host has not installed, and asserts what the harness promises: `BASE` is
# installed and linked, and the order then succeeds as an update from it.
#
# Not ported: none.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._sys import join, lstat, readlink

from hostkeeper_daemon.testing_apt import StdApt
from hostkeeper_daemon.testing_apt_services import update_of
from hostkeeper_daemon.testing_assert import succeeded
from hostkeeper_daemon.testing_orders import BASE


# Proves `update_of` of a service with no `current` installs `BASE` first and then orders the update: before the call the service
# has no `current`, after it `current` names `BASE`, and running the order updates the service to the ordered version (`current`
# names it and `previous` names `BASE`). Catches an update order built for a service that has nothing to update, which every test
# of such a service would fail on for the wrong reason.
def test_an_update_of_a_service_that_is_not_running_runs_base_first() raises:
    var apt = StdApt.new("apt-services-based")
    var dir = join(apt.rig.packages_dir, "fresh")
    assert_false(Bool(lstat(join(dir, "current"))))
    var order = update_of(apt, "fresh", "2.0.0", 1)
    assert_equal(readlink(join(dir, "current")), String(BASE))
    var daemon = apt.daemon()
    assert_equal(daemon.order(order), succeeded())
    assert_equal(readlink(join(dir, "current")), "2.0.0")
    assert_equal(readlink(join(dir, "previous")), String(BASE))
    assert_true(Bool(lstat(join(dir, "2.0.0"))))
    _ = apt^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
