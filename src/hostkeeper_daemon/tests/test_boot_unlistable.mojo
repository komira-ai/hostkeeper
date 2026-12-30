# =============================================================================
# test_boot_unlistable.mojo -- after the start pass, a packages directory that cannot be listed: no boot step runs, the daemon says so
# in an alert, and it still tells whoever started it that it is ready.
# =============================================================================
#
# The port of the listing failure of `after_boot` of crates/hostkeeper-daemon/src/boot.rs (the `Err` arm of `installed::service_dirs`,
# which alerts `start_incomplete` with "the package directory cannot be listed, so no boot step runs"). tests/boot_steps.rs has no
# test of it; the others of that file are ported in test_boot_steps.mojo.
#
# Not ported: nothing. The directory is made unreadable the way a host can have it (mode 0000), so no test needs root: the test's own
# user is refused the listing.
# =============================================================================

from std.testing import TestSuite, assert_equal

from hostkeeper_steps._sys import chmod, mkdir_p
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon.alerts import ALERT_START, alert_line
from hostkeeper_daemon.boot import after_boot, boot_pass
from hostkeeper_daemon.testing_assert import alerting, lines
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_packages import FakeNotifier


# Proves a packages directory that cannot be listed ends the boot steps with one alert of the kind `start_incomplete` that says the
# directory cannot be listed and why, runs no boot step, and does not hold back the readiness notice, which is sent exactly once.
# Catches a start that stays silent about a host whose boot steps were all skipped, or one that never becomes ready for it.
def test_a_packages_directory_that_cannot_be_listed_alerts_and_runs_no_boot_step() raises:
    var rig = StdHost.new("boot-unlistable")
    mkdir_p(rig.state)
    var pair = alerting(rig.daemon())
    var daemon = pair[0].copy()
    var log = pair[1].copy()
    var report = boot_pass(daemon)
    var told = Notes()
    chmod(rig.packages_dir, 0o000)
    after_boot(daemon, report, FakeNotifier.new(told))
    chmod(rig.packages_dir, 0o755)
    var want = alert_line(String(ALERT_START), "the package directory cannot be listed, so no boot step runs: ")
    var said = 0
    for line in lines(log):
        if line.startswith(want):
            said += 1
    assert_equal(said, 1, "one alert")
    assert_equal(len(rig.launcher.additive_ran()), 0)
    var told_lines = lines(told)
    assert_equal(len(told_lines), 1)
    assert_equal(told_lines[0], "ready")
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
