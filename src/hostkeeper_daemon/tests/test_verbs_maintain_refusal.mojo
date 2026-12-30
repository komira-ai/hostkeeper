# =============================================================================
# test_verbs_maintain_refusal.mojo -- `maintain`, which this daemon does not run yet: every order is refused `not_implemented`
# with one fixed detail, whatever its action, and nothing is written.
# =============================================================================
#
# The seam of crates/hostkeeper-daemon/src/verbs/maintain.rs. The Rust sequencer (step H22) has tests of its own that this seam
# replaces; the Mojo seam has none in the Rust, so these tests assert what it does: the reply, by exact equality, for each action
# an order can carry, and that the host's directories are as they were.
#
# Not ported: the sequencer's tests (step H22).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind
from hostkeeper_steps._sys import list_names

from hostkeeper_daemon.refusal import Refusal
from hostkeeper_daemon.reply import Reply
from hostkeeper_daemon.testing_orders import maintain_default_order
from hostkeeper_daemon_health.testing_scratch import Scratch
from hostkeeper_daemon.verb import Verb
from hostkeeper_daemon.verbs_maintain import MAINTAIN_NOT_IMPLEMENTED, run


def _verb(action: Int) raises -> Verb:
    """The verb of a `maintain` order of the run `run-1` that asks for `action`, for the Linux kind."""
    var order = maintain_default_order()
    order.order_id = "order-1"
    ref maintain = order.maintain.value()
    maintain.run_id = "run-1"
    maintain.action = MaintainAction(action)
    maintain.kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX))
    return Verb.decode(order)


# Proves a `maintain` of each action (run, retry, put back) is answered `refused` with `not_implemented` and the one detail
# `MAINTAIN_NOT_IMPLEMENTED`, which says this daemon does not implement it. Catches a seam that answers an action as run, or an
# answer that differs by action.
def test_every_action_is_refused_not_implemented_with_one_detail() raises:
    var want = Reply.refused(Refusal.NOT_IMPLEMENTED, "maintain is not implemented by this daemon")
    assert_equal(String(MAINTAIN_NOT_IMPLEMENTED), "maintain is not implemented by this daemon")
    var actions: List[Int] = [
        MaintainAction.MAINTAIN_ACTION_RUN,
        MaintainAction.MAINTAIN_ACTION_RETRY,
        MaintainAction.MAINTAIN_ACTION_PUT_BACK,
    ]
    for i in range(len(actions)):
        var verb = _verb(actions[i])
        assert_equal(verb.kind, Verb.MAINTAIN)
        var reply = run(verb.maintained.value())
        assert_true(reply.kind == Reply.REFUSED, String(reply))
        assert_true(reply.refusal() == Optional[Refusal](Refusal.NOT_IMPLEMENTED), String(reply))
        assert_equal(reply, want, "action " + String(actions[i]))


# Proves the refusal writes nothing: a scratch directory beside the call holds the same names after it. Catches a seam that records
# a run, or leaves a step record or a lock behind, for an order it does not run.
def test_the_refusal_writes_nothing() raises:
    var scratch = Scratch.new("verbs-maintain-nothing")
    var before = list_names(scratch.path)
    var verb = _verb(MaintainAction.MAINTAIN_ACTION_RUN)
    var reply = run(verb.maintained.value())
    assert_false(reply.kind == Reply.FINISHED, String(reply))
    assert_equal(list_names(scratch.path), before)
    _ = scratch^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
