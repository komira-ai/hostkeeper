# =============================================================================
# test_ctx_deadman_thread.mojo -- a dead-man whose thread cannot be started is said in the daemon's log, and the runner is made all
# the same.
# =============================================================================
#
# New in the Mojo port, with no Rust test: the Rust daemon runs its dead-men as tasks of its runtime, which cannot fail to start;
# the Mojo daemon starts a named thread (`Ctx._watch`), which can. A thread fails to start when its name is longer than a thread may
# carry, so the test gives the context such a name through `Ctx.with_deadman_thread_name`.
#
# Not ported: nothing.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.testing_assert import alerting, lines, name
from hostkeeper_daemon.testing_host import StdHost


# Proves a daemon that has dead-men and cannot start the thread of one logs "the dead-man could not start: " with the reason, which
# names the thread, once for the runner it made, and still hands the runner out. Catches a start failure that is dropped in silence,
# so a step that outlives its bound is never stopped and no one is told.
def test_a_dead_man_thread_that_cannot_start_is_logged() raises:
    var rig = StdHost.new("ctx-deadman-thread")
    var ports = rig.ports()
    ports.poll_secs = Optional[UInt64](1)
    var armed = alerting(rig.daemon_with_ports(ports^))
    var daemon = armed[0].copy()
    var log = armed[1].copy()
    var long_name = String("a-thread-name-past-the-limit")
    daemon.ctx = daemon.ctx^.with_deadman_thread_name(long_name)
    _ = daemon.ctx.runner(name("web"))
    var said = lines(log)
    assert_equal(len(said), 1)
    var want = "hostkeeper daemon: the dead-man could not start: NamedThread " + long_name + ": a thread name is at most "
    assert_true(said[0].startswith(want), said[0])
    _ = rig^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
