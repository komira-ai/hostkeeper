# =============================================================================
# test_order_types_maintained.mojo -- the arguments of a `maintain` an order decodes to: the order's id and try, what the order does
# with the host's turn, and the run it carries.
# =============================================================================
#
# The port of the success arm of the `maintain` rows of crates/hostkeeper-daemon/src/verb.rs's decoding (the refusals are
# test_orders_a.mojo's): a `maintain` whose id, action, run id and kinds are all sound decodes to `Maintained`, whatever the action.
#
# Not ported: none. Deviations: the Rust matches `Verb::Maintain(Maintained { .. })` as a pattern; here the verb's `maintained`
# field is read. `Maintained.params` is the `MaintainParams` of the maintenance hook: the run id and the kinds are read through
# `params.run_id()` and `params.maintain()` (the order's own `Maintain`, kinds in the order given).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_daemon.order_types import KINDS_RULE, BadOrder, TurnAction
from hostkeeper_daemon.testing_orders import maintain_default_order, with_order_id
from hostkeeper_daemon.verb import Verb
from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind


# The order `order_id` of try 1 whose `maintain` has the action `action`, the run `run-7` and the kinds Linux and Reboot.
def _order(order_id: String, action: Int) -> Order:
    var order = with_order_id(maintain_default_order(), order_id)
    order.maintain.value().run_id = "run-7"
    order.maintain.value().action = MaintainAction(action)
    var kinds = List[MaintenanceKind]()
    kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_LINUX))
    kinds.append(MaintenanceKind(MaintenanceKind.MAINTENANCE_KIND_REBOOT))
    order.maintain.value().kinds = kinds^
    return order^


def _decoded(order: Order) raises -> Verb:
    try:
        return Verb.decode(order)
    except e:
        raise Error("the order was refused: " + String(e))


def _action_of(action: Int) raises -> TurnAction:
    var verb = _decoded(_order("order-1", action))
    assert_equal(verb.kind, Verb.MAINTAIN)
    assert_true(Bool(verb.maintained), msg="the verb carries its arguments")
    return verb.maintained.value().action


# Proves each of the three actions of a `maintain` decodes to its own turn action: `RUN` to `Run`, `RETRY` to `Retry` and
# `PUT_BACK` to `PutBack`, and the arguments are the order's id, its try and the run as the order carried it. Catches a decoding
# that mixes the actions, or one that drops the order's id or try on the way to the executor.
def test_a_sound_maintain_decodes_to_its_turn_action_and_keeps_the_run() raises:
    assert_true(_action_of(MaintainAction.MAINTAIN_ACTION_RUN) == TurnAction.RUN)
    assert_true(_action_of(MaintainAction.MAINTAIN_ACTION_RETRY) == TurnAction.RETRY)
    assert_true(_action_of(MaintainAction.MAINTAIN_ACTION_PUT_BACK) == TurnAction.PUT_BACK)

    var verb = _decoded(_order("order-1", MaintainAction.MAINTAIN_ACTION_RUN))
    ref maintained = verb.maintained.value()
    assert_equal(maintained.order_id, "order-1")
    assert_equal(maintained.order_try, UInt64(1))
    assert_equal(maintained.params.run_id(), "run-7")
    var terms = maintained.params.maintain()
    assert_equal(len(terms.kinds), 2)
    assert_equal(terms.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(terms.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_REBOOT)


# Proves a `maintain` with a run that is sound whatever its action is decoded as is: the run is checked for a `PUT_BACK` too, so
# the one with no kinds is refused naming `maintain.kinds`. Catches a decoding that skips the run's rules for the actions that
# end a turn.
def test_the_run_is_checked_whatever_the_action() raises:
    var order = _order("order-1", MaintainAction.MAINTAIN_ACTION_PUT_BACK)
    order.maintain.value().kinds = List[MaintenanceKind]()
    var caught = Optional[BadOrder]()
    try:
        _ = Verb.decode(order)
    except e:
        caught = Optional[BadOrder](e.copy())
    assert_true(Bool(caught), msg="the order was taken")
    assert_equal(String(caught.value()), "the order's maintain.kinds " + KINDS_RULE)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
