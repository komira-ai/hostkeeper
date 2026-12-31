# =============================================================================
# test_serve_host_stop.mojo -- the host's stop ends at SIGTERM.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/tests/edges.rs's the_host_stop_ends_at_sigterm. It is the one test of this file
# because komira's signal flag lasts for the process: a run that follows it on a host would see the stop already requested.
#
# Where this differs from the Rust: the Rust test polls the host's stop future once, then signals itself and awaits it; here
# the run itself is started with the host's stop (SIGINT or SIGTERM), the signal is sent to this process, and the run ends
# with its last line `stopped`, with nobody having requested the stop by any other means.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from libc.process_calls import Signal, kill

from hostkeeper_pxe.serve_kit import Client, Kit, Running
from hostkeeper_pxe.serve_sys import current_pid


def test_the_host_stop_ends_at_sigterm() raises:
    """Proves that the host's stop waits until the signal comes, and that the signal does not end the process, whose handler
    the stop installed: the run ends with its stop line. Catches a `serve` that SIGTERM kills without its stop line, or one
    that stops at once."""
    var kit = Kit("edges-host-stop")
    var run = Running(kit.args("router", Client().local()), None, True)
    assert_equal(run.lines.find_from("stopped", 0), -1)
    kill(current_pid(), Signal.TERM)
    var line = run.wait("stopped")
    assert_true(line.endswith(" stopped"), line)
    var end = run^.stop()
    assert_true(end.ok(), end.why())
    kit.alive()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
