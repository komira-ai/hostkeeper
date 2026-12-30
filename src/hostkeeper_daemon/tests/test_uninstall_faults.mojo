# =============================================================================
# test_uninstall_faults.mojo -- an uninstall whose hook step meets a fault in the launcher or in the service's own files: it
# ends interrupted with the reason, and the service's package is not removed.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/tests/uninstall_faults.rs, whole:
# an_uninstall_whose_launcher_cannot_clear_the_unit_is_interrupted,
# an_uninstall_whose_params_file_cannot_be_written_is_interrupted,
# an_uninstall_whose_params_file_cannot_be_removed_is_interrupted and
# an_update_of_a_service_being_uninstalled_is_refused_uninstalling.
# Not ported: none. The Rust `during_additive` closure that removes the params file and puts a directory in its place is the
# launcher's `during_additive_replace_params` here (a fault the hook leaves behind, which a closure cannot be in Mojo).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_hook import Step, VerdictKind
from hostkeeper_placed.rig import there
from hostkeeper_steps._sys import join, mkdir
from hostkeeper_steps.record import PARAMS_FILE

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_host import StdHost, TestDaemon
from hostkeeper_daemon.testing_orders import uninstall_order


def _installed(farm: StdHost, daemon: TestDaemon) raises:
    """`web` installed at 1.0.0 with an `uninstall` bound, on a host whose tests may delete it."""
    _ = farm.publish_placed("web", "1.0.0", Optional[UInt64](300))
    var done = daemon.order(farm.install("web", "1.0.0", 1))
    assert_true(done.kind == Reply.FINISHED and done.verdict.kind == VerdictKind.SUCCEEDED, String(done))
    farm.open_up()


# Proves a launcher that cannot clear the unit of an earlier run of the step stops the uninstall before the hook runs:
# `launcher_failed`, no hook run, and the package is still there. Catches an uninstall that runs the hook past a stop it could
# not make, or that removes the package after it.
def test_an_uninstall_whose_launcher_cannot_clear_the_unit_is_interrupted() raises:
    var farm = StdHost.new("uninstall-faults-stop")
    var daemon = farm.daemon()
    _installed(farm, daemon)
    farm.launcher.fail_stops("web")
    var reply = daemon.order(uninstall_order("web", 1))
    assert_true(reply.refusal() == Optional(Refusal.LAUNCHER_FAILED), String(reply))
    assert_equal(len(farm.launcher.additive_runs()), 0)
    assert_true(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a params file that cannot be written (a directory is in its place) stops the uninstall before the hook runs:
# `store_failed`, no hook run, and the package is still there. Catches a params failure taken for a hook that ran, or a package
# removed without its hook.
def test_an_uninstall_whose_params_file_cannot_be_written_is_interrupted() raises:
    var farm = StdHost.new("uninstall-faults-params")
    var daemon = farm.daemon()
    _installed(farm, daemon)
    mkdir(join(join(farm.state, "web"), String(PARAMS_FILE)))
    var reply = daemon.order(uninstall_order("web", 1))
    assert_true(reply.refusal() == Optional(Refusal.STORE_FAILED), String(reply))
    assert_equal(len(farm.launcher.additive_runs()), 0)
    assert_true(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a params file that cannot be removed after the hook ran (the hook left a directory in its place) ends the uninstall
# interrupted, `store_failed`; the package is still there. Catches an uninstall that goes on to remove the package over a
# params file it could not clean up.
def test_an_uninstall_whose_params_file_cannot_be_removed_is_interrupted() raises:
    var farm = StdHost.new("uninstall-faults-remove")
    var daemon = farm.daemon()
    _installed(farm, daemon)
    farm.launcher.during_additive_replace_params()
    var reply = daemon.order(uninstall_order("web", 1))
    assert_true(reply.refusal() == Optional(Refusal.STORE_FAILED), String(reply))
    assert_equal(len(farm.launcher.additive_runs()), 1)
    assert_true(there(join(farm.packages_dir, "web")))
    _ = farm.state  # the host's directory goes with its last use: keep it until here


# Proves a service whose uninstall failed keeps its tombstone: an `update` of it is refused `uninstalling`, and the refusal says
# the release is being uninstalled. Catches a failed uninstall that forgets its tombstone, so an update runs over a service
# that is half removed.
def test_an_update_of_a_service_being_uninstalled_is_refused_uninstalling() raises:
    var farm = StdHost.new("uninstall-faults-update")
    var daemon = farm.daemon()
    _installed(farm, daemon)
    farm.launcher.additive_exits("web", Step.UNINSTALL, 1)
    var failed = daemon.order(uninstall_order("web", 1))
    assert_true(failed.kind == Reply.FINISHED and failed.verdict.kind == VerdictKind.FAILED, String(failed))
    _ = farm.publish_placed("web", "2.0.0", Optional[UInt64]())
    assert_equal(
        daemon.order(farm.update("web", "2.0.0", 2)),
        Reply.refused(
            Refusal.UNINSTALLING,
            "update of web: its installed release is 1.0.0, and it is being uninstalled",
        ),
    )
    _ = farm.state  # the host's directory goes with its last use: keep it until here


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
