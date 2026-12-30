# =============================================================================
# test_macos_host_tools.mojo -- the Mac's own tools, run through `HostTools`.
# =============================================================================
#
# The port of the `impl Tools for HostTools` test of crates/hostkeeper-install/src/tools.rs's real run, which the Rust tests on a
# Mac only (`crates/hostkeeper-install/tests/macos_device`). Here the one run is of `launchctl`: on a host with no
# `/bin/launchctl` it is a `spawn` error naming the arguments, and on a Mac it is a run that exits non-zero for a job that does not
# exist; both are asserted, neither skipped.
#
# No fixture file is read.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_install._sys import is_file
from hostkeeper_install.host_tools import HostTools
from hostkeeper_install.tools import Tool, ToolError


# Proves a tool is run by its absolute path with its arguments, a missing tool is a spawn error naming them and a present one
# answers its exit code. Catches a tool run by another path than its own, or a failure to start taken for an exit code.
def test_a_tool_is_run_by_its_absolute_path_and_a_missing_one_is_a_spawn_error() raises:
    var tools = HostTools()
    var args: List[String] = ["print", "system/dev.hostkeeper.no-such-job"]
    if is_file(Tool.LAUNCHCTL.path()):
        var out = tools.run(Tool.LAUNCHCTL, args, UInt64(30))
        assert_true(out.code and out.code.value() != 0)
        return
    var failed = False
    try:
        _ = tools.run(Tool.LAUNCHCTL, args, UInt64(30))
    except e:
        failed = True
        assert_true(e.kind == ToolError.SPAWN)
        assert_equal(e.args, "print system/dev.hostkeeper.no-such-job")
    assert_true(failed)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
