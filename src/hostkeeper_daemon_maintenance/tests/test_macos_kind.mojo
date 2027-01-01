# =============================================================================
# test_macos_kind.mojo -- the `macos` kind as the hook holds it: the stage as `prepare`, the apply as the rest, and the restart of its own.
# =============================================================================
#
# The port of the entry_tests.rs of crates/hostkeeper-daemon/src/maintenance_hook/macos (the kind's steps over its stage and apply).
#
# Tests:
#   test_the_kind_stages_then_plans_then_installs_then_checks_a_minor_update -- one run through the kind: `prepare` downloads, `cutover`
#       keeps the plan and needs a reboot, `restart` installs and answers true, `after_reboot` and `verify` read the new build. Catches
#       a step wired to another's work, or a restart the kind does not make itself.
#   test_the_kind_on_the_path_wait_stages_and_applies_nothing -- `wait`: `prepare` succeeds, the other steps refuse. Catches an
#       install on the path device management owns.
#   test_the_hosts_kind_runs_the_hosts_programs -- `macos_at_host_kind` over the real runner types, building without running
#       anything on this host. Catches a kind that cannot be built for a host.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon_mac.say import KeptSay
from hostkeeper_launchd.launchctl import LaunchctlOutput

from hostkeeper_daemon_maintenance.hook_kind import Cutover, KindError, MaintenanceKind
from hostkeeper_daemon_maintenance.mac_tools import SOFTWAREUPDATE, SW_VERS
from hostkeeper_daemon_maintenance.macos_installers import FakeInstallers
from hostkeeper_daemon_maintenance.macos_kind import MacosKind, macos_at_host_kind
from hostkeeper_daemon_maintenance.macos_stage import Stage
from hostkeeper_daemon_maintenance.testing_look import scratch
from hostkeeper_daemon_maintenance.testing_mac import FixedSpace
from hostkeeper_daemon_maintenance.testing_macos import ACCOUNT_NAME, base_mac, macos_params, rig_apply
from hostkeeper_daemon_maintenance.testing_tool import KeyedToolRunner, args, success
from hostkeeper_daemon_maintenance.words import words


# Proves one run through the kind: `prepare` downloads the update, `cutover` keeps the plan and needs a reboot, `restart` installs it
# and answers true, `after_reboot` reads the build and `verify` passes once the Mac runs the target build. Catches a step wired to
# another's work, or a restart the kind does not make itself.
def test_the_kind_stages_then_plans_then_installs_then_checks_a_minor_update() raises:
    var dir = scratch("macos_kind_run")
    var tool = base_mac()
    var installers = FakeInstallers()
    var kind = MacosKind[KeyedToolRunner, FixedSpace, FakeInstallers, KeptSay](
        Stage[KeyedToolRunner, FixedSpace](tool.copy(), FixedSpace(1_000_000_000_000)),
        rig_apply(dir, tool, installers, KeptSay(), "pw-1"),
    )
    var params = macos_params("run-1", 1, False)
    kind.prepare(params)
    assert_equal(len(tool.calls_of(SOFTWAREUPDATE)), 2)
    assert_equal(kind.cutover(params), Cutover.reboot_needed())
    installers.then(
        words("--install", "macOS Tahoe 26.7-25H62", "--agree-to-license", "--restart", "--user", ACCOUNT_NAME, "--stdinpass"),
        LaunchctlOutput.success(""),
    )
    assert_true(kind.restart(params))
    assert_equal(kind.after_reboot(params), "25G62")
    var seen = KindError.failed("", "")
    try:
        kind.verify(params)
    except e:
        seen = e^
    assert_equal(seen.reason, "macos_build_not_target")
    tool.always(SW_VERS, List[String](), success("ProductVersion:\t26.7\nBuildVersion:\t25H62\n"))
    kind.verify(params)


# Proves on the path `wait` `prepare` succeeds without a program and `cutover`, `restart` and `verify` refuse `macos_path_not_built`.
# Catches an install on the path device management owns.
def test_the_kind_on_the_path_wait_stages_and_applies_nothing() raises:
    var dir = scratch("macos_kind_wait")
    var tool = base_mac()
    var kind = MacosKind[KeyedToolRunner, FixedSpace, FakeInstallers, KeptSay](
        Stage[KeyedToolRunner, FixedSpace](tool.copy(), FixedSpace(0)),
        rig_apply(dir, tool, FakeInstallers(), KeptSay(), "pw-1"),
    )
    var params = macos_params("run-1", 2, False)
    kind.prepare(params)
    var reasons = List[String]()
    try:
        _ = kind.cutover(params)
    except e:
        reasons.append(e.reason)
    try:
        _ = kind.restart(params)
    except e:
        reasons.append(e.reason)
    try:
        kind.verify(params)
    except e:
        reasons.append(e.reason)
    assert_equal(reasons, words("macos_path_not_built", "macos_path_not_built", "macos_path_not_built"))
    assert_equal(len(tool.calls()), 0)


# Proves the host's kind can be built over the real runner types and holds the run directory it was given. Catches a kind that cannot
# be built for a host.
def test_the_hosts_kind_runs_the_hosts_programs() raises:
    var kind = macos_at_host_kind(Optional[String]("/run-dir"))
    assert_equal(kind.apply.plans.dir.value(), "/run-dir")
    var none = macos_at_host_kind(Optional[String]())
    assert_true(not none.apply.plans.dir)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
