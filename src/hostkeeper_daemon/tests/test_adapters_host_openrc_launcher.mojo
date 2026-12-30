# =============================================================================
# test_adapters_host_openrc_launcher.mojo -- the step launcher of an OpenRC host (`host_openrc_launcher`): process groups of the
# daemon, which run no tool of a format's installer.
# =============================================================================
#
# The port of `Adapters::openrc` of crates/hostkeeper-daemon/src/adapters.rs, which builds `OpenrcLauncher::system()` with the
# hook's log on standard error. The Rust tests of the OpenRC adapters (ported in test_openrc_adapters.mojo) run the launcher over
# fakes; this test calls the host's launcher itself, with the one call that starts nothing: a tool run, which an OpenRC launcher
# refuses by naming the program.
#
# Not ported: a step run by the host's launcher. It starts a process group on the machine that runs the tests.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_steps.launcher import LaunchError, ToolCall, ToolEnv, ToolNetwork

from hostkeeper_daemon.adapters import host_openrc_launcher


# Proves the host's OpenRC launcher starts no tool: a tool run is refused as not started (`NO_START`), naming the program and the
# service, as the trait's default does. Catches a launcher that runs a format's installer in a process group of the daemon, where
# OpenRC has no transient unit to bound it.
def test_the_host_launcher_refuses_a_tool_run_naming_the_program() raises:
    var launcher = host_openrc_launcher()
    var call = ToolCall(
        "web",
        "updater-web-tool-1",
        "/usr/bin/no-such-tool",
        List[String](),
        UInt64(5),
        ToolNetwork.OFFLINE,
        Optional[List[String]](),
        Optional[String](),
        List[ToolEnv](),
    )
    var refused = Optional[LaunchError]()
    try:
        _ = launcher.run_tool(call)
    except e:
        refused = Optional[LaunchError](e.copy())
    assert_true(Bool(refused), "the tool was run")
    assert_equal(refused.value().kind, LaunchError.NO_START)
    assert_equal(
        refused.value().message,
        "this launcher runs no tool, so /usr/bin/no-such-tool for web did not start",
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
