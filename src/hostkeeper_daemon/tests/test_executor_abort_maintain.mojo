# =============================================================================
# test_executor_abort_maintain.mojo -- two answers of `Daemon.order` the Rust tests do not reach: the resend of an abort order
# that is still waiting for its order to end, and a `maintain` order.
# =============================================================================
#
# The Rust crate has tests/abort.rs `a_resent_abort_order_is_answered_from_the_first_answer` (ported in test_abort.mojo), which
# resends after the first answer; the answer of a resend while the first abort is under way (`Running`) has no Rust test, and
# neither has the refusal of a `maintain` (the maintenance sequencer is step H22's; `verbs_maintain.run` refuses every one). Both
# are tests of what the code does.
# Not ported: none (no Rust test is left out for these lines).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_assert import halted
from hostkeeper_daemon.testing_host import StdHost
from hostkeeper_daemon.testing_orders import abort_order, maintain_default_order
from hostkeeper_daemon.testing_signal import lock_waits
from hostkeeper_daemon.testing_threads import spawn_order
from hostkeeper_daemon.verbs_maintain import MAINTAIN_NOT_IMPLEMENTED
from hostkeeper_hook import Step
from hostkeeper_steps.order import REASON_ABORTED


# Proves the same abort order (same id, same try) sent again while the first is still waiting for its order to end is answered
# `Running` at once, stops nothing more, and that both ends of the abort and the order then say `Halt` for the abort. Catches a
# resend that runs a second abort, or one that waits for the first.
def test_a_resent_abort_order_is_running_while_the_first_waits_for_its_order() raises:
    var rig = StdHost.new("abort-resend-running")
    rig.add("web", "2.0.0")
    var gate = rig.launcher.hold("web", Step.PREPARE)
    var daemon = rig.daemon()
    var order = spawn_order(daemon, rig.update("web", "2.0.0", 1))
    gate.entered(order)
    var waits = lock_waits(daemon.ctx.locks)
    var abort = spawn_order(daemon, abort_order("web", 4))
    assert_equal(waits.wait(abort), "web", "the abort waits for the order")
    var again = daemon.order(abort_order("web", 4))
    assert_equal(again, Reply.running())
    assert_equal(len(rig.launcher.stops()), 1, "the resend stops nothing more")
    gate.release()
    assert_equal(order.result(), halted(REASON_ABORTED))
    assert_equal(abort.result(), halted(REASON_ABORTED))
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


# Proves a well-formed `maintain` order is refused `not_implemented` with the detail of the sequencer's absence, whatever its
# action. Catches a maintain order that is run, dropped, or answered with another token.
def test_a_maintain_order_is_refused_not_implemented() raises:
    var rig = StdHost.new("executor-maintain")
    var daemon = rig.daemon()
    var order = maintain_default_order()
    order.order_id = String("maintain-1")
    ref maintain = order.maintain.value()
    maintain.run_id = String("run-1")
    maintain.action = MaintainAction(MaintainAction.MAINTAIN_ACTION_RUN)
    maintain.kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX))
    var reply = daemon.order(order)
    assert_equal(reply, Reply.refused(Refusal.NOT_IMPLEMENTED, String(MAINTAIN_NOT_IMPLEMENTED)))
    assert_true(rig.state.byte_length() > 0, "the rig outlives the daemon: its scratch directory goes with its last use")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
