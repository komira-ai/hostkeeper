# =============================================================================
# test_verb_maintain.mojo -- the decoding of a `maintain` order into a verb: its order id, its action, its run id and its kinds
# are checked, in that order, and a good one decodes to the `MAINTAIN` verb with its arguments.
# =============================================================================
#
# The port of the `maintain` arm of `TryFrom<&Order> for Verb` and of `maintained` (crates/hostkeeper-daemon/src/verb.rs, lines
# 183-297) with the checks of `MaintainParams::new` (src/maintenance_hook/params.rs, lines 140-160) that `verb.decode` makes
# itself. The Rust tests of those checks are the table of tests/orders.rs (a `maintain` with no action, ported in
# test_orders_a.mojo) and those of params.rs (run id, kind count, unknown and repeated kinds), which this file ports as decodes of
# whole orders; the rest of the cases below have no Rust test and assert what the code does.
# `Maintained.params` is the `MaintainParams` of the maintenance hook (step H22): the run id and the kinds are checked by
# `MaintainParams.new()`, and what a decoded order holds is read through `params.run_id()` and `params.maintain()` (the order's own
# `Maintain`, kinds in the order given). The tests of a built `MaintainParams` (its `kinds()` cutover order, its JSON) are
# test_maintain_params.mojo's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.agent import Order
from hostkeeper_proto.agent_maintenance import MaintainAction, MaintenanceKind

from hostkeeper_daemon.order_types import (
    ACTION_RULE,
    KINDS_RULE,
    ORDER_ID_RULE,
    RUN_ID_RULE,
    BadOrder,
    TurnAction,
)
from hostkeeper_daemon.testing_orders import maintain_default_order
from hostkeeper_daemon.verb import Verb


# A `maintain` order of `order_id` whose `Maintain` has the run id `run_id`, the action number `action` and the kind numbers `kinds`.
def _order(order_id: String, run_id: String, action: Int, kinds: List[Int]) -> Order:
    var order = maintain_default_order()
    order.order_id = order_id.copy()
    ref m = order.maintain.value()
    m.run_id = run_id.copy()
    m.action = MaintainAction(action)
    for i in range(len(kinds)):
        m.kinds.append(MaintenanceKind(kinds[i]))
    return order^


# The `BadOrder` that decoding `order` raises; an order that decodes is an error of the test.
def _refused(order: Order) raises -> BadOrder:
    try:
        _ = Verb.decode(order)
    except bad:
        return BadOrder(bad.field, bad.rule)
    raise Error("the order decoded")


def _one() -> List[Int]:
    var kinds = List[Int]()
    kinds.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    return kinds^


# Proves a `maintain` with a good order id, run id and kinds decodes to the `MAINTAIN` verb that holds the order id, the try, the
# action `RUN` and the whole `Maintain` (run id and the kinds in the order given), and no other arm is filled. Catches a decode that
# drops the order id or the kinds, or that fills the wrong arm.
def test_a_good_maintain_decodes_to_the_maintain_verb_with_its_arguments() raises:
    var kinds = List[Int]()
    kinds.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    kinds.append(MaintenanceKind.MAINTENANCE_KIND_MACOS)
    kinds.append(MaintenanceKind.MAINTENANCE_KIND_REPAIR)
    var order = _order("order-7", "run-7", MaintainAction.MAINTAIN_ACTION_RUN, kinds)
    order.try_ = 3
    var verb = Verb.decode(order)
    assert_equal(verb.kind, Verb.MAINTAIN)
    assert_false(Bool(verb.hooked))
    assert_false(Bool(verb.unhooked))
    assert_false(Bool(verb.forced))
    assert_false(Bool(verb.service))
    assert_false(Bool(verb.hooked_service()))
    ref got = verb.maintained.value()
    assert_equal(got.order_id, "order-7")
    assert_equal(got.order_try, UInt64(3))
    assert_true(got.action == TurnAction.RUN)
    assert_equal(got.params.run_id(), "run-7")
    var terms = got.params.maintain()
    assert_equal(len(terms.kinds), 3)
    assert_equal(terms.kinds[0].value, MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(terms.kinds[1].value, MaintenanceKind.MAINTENANCE_KIND_MACOS)
    assert_equal(terms.kinds[2].value, MaintenanceKind.MAINTENANCE_KIND_REPAIR)


# Proves the three actions decode to `RUN`, `RETRY` and `PUT_BACK` of the verb. Catches an action read as another.
def test_each_known_action_decodes_to_its_turn_action() raises:
    var run = Verb.decode(_order("o", "r", MaintainAction.MAINTAIN_ACTION_RUN, _one()))
    var retry = Verb.decode(_order("o", "r", MaintainAction.MAINTAIN_ACTION_RETRY, _one()))
    var put_back = Verb.decode(_order("o", "r", MaintainAction.MAINTAIN_ACTION_PUT_BACK, _one()))
    assert_true(run.maintained.value().action == TurnAction.RUN)
    assert_true(retry.maintained.value().action == TurnAction.RETRY)
    assert_true(put_back.maintained.value().action == TurnAction.PUT_BACK)


# Proves an action that is unspecified (0) or beyond the known ones (4) is refused naming `maintain.action` with the action rule.
# Catches an action that falls through to `RUN`.
def test_an_unspecified_or_unknown_action_is_refused_naming_the_action() raises:
    var none = _refused(_order("o", "r", MaintainAction.MAINTAIN_ACTION_UNSPECIFIED, _one()))
    assert_equal(none, BadOrder("maintain.action", ACTION_RULE))
    var unknown = _refused(_order("o", "r", 4, _one()))
    assert_equal(unknown, BadOrder("maintain.action", ACTION_RULE))
    assert_equal(String(unknown), "the order's maintain.action " + ACTION_RULE)


# Proves an order id of 0 bytes or of 65 bytes is refused naming `order_id` (not `maintain.order_id`), that one of 64 bytes decodes,
# and that the order id is checked before the action. Catches an order id bound off by one, or the checks in another order.
def test_an_order_id_of_no_bytes_or_over_64_is_refused_naming_the_order_id() raises:
    var run = MaintainAction.MAINTAIN_ACTION_RUN
    assert_equal(_refused(_order("", "r", run, _one())), BadOrder("order_id", ORDER_ID_RULE))
    assert_equal(_refused(_order("o" * 65, "r", run, _one())), BadOrder("order_id", ORDER_ID_RULE))
    var longest = Verb.decode(_order("o" * 64, "r", run, _one()))
    assert_equal(longest.maintained.value().order_id.byte_length(), 64)
    var unspecified = MaintainAction.MAINTAIN_ACTION_UNSPECIFIED
    assert_equal(_refused(_order("", "r", unspecified, _one())), BadOrder("order_id", ORDER_ID_RULE))


# Proves a run id of 0 bytes or of 65 bytes is refused naming `maintain.run_id`, that one of 64 bytes decodes, and that the action
# is checked before the run id. Catches a run id bound off by one, or the checks in another order.
def test_a_run_id_of_no_bytes_or_over_64_is_refused_naming_the_run_id() raises:
    var run = MaintainAction.MAINTAIN_ACTION_RUN
    assert_equal(_refused(_order("o", "", run, _one())), BadOrder("maintain.run_id", RUN_ID_RULE))
    assert_equal(_refused(_order("o", "r" * 65, run, _one())), BadOrder("maintain.run_id", RUN_ID_RULE))
    var longest = Verb.decode(_order("o", "r" * 64, run, _one()))
    assert_equal(longest.maintained.value().params.run_id().byte_length(), 64)
    var unspecified = MaintainAction.MAINTAIN_ACTION_UNSPECIFIED
    assert_equal(_refused(_order("o", "", unspecified, _one())), BadOrder("maintain.action", ACTION_RULE))


# Proves no kind and five kinds are refused naming `maintain.kinds`, and four kinds decode. Catches a count bound off by one.
def test_the_count_of_kinds_is_one_to_four() raises:
    var run = MaintainAction.MAINTAIN_ACTION_RUN
    var none = List[Int]()
    assert_equal(_refused(_order("o", "r", run, none)), BadOrder("maintain.kinds", KINDS_RULE))
    var five = List[Int]()
    for kind in range(1, 6):
        five.append(kind)
    assert_equal(_refused(_order("o", "r", run, five)), BadOrder("maintain.kinds", KINDS_RULE))
    var four = List[Int]()
    for kind in range(3, 7):
        four.append(kind)
    var verb = Verb.decode(_order("o", "r", run, four))
    assert_equal(len(verb.maintained.value().params.maintain().kinds), 4)


# Proves a kind of 0 (unspecified) and a kind of 7 (beyond the last known) are refused naming `maintain.kinds`, wherever in the list
# they stand, and that 1 and 6, the first and the last known, decode. Catches a range check off by one at either end.
def test_an_unknown_kind_is_refused_naming_the_kinds() raises:
    var run = MaintainAction.MAINTAIN_ACTION_RUN
    var zero = List[Int]()
    zero.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    zero.append(0)
    assert_equal(_refused(_order("o", "r", run, zero)), BadOrder("maintain.kinds", KINDS_RULE))
    var seven = List[Int]()
    seven.append(7)
    assert_equal(_refused(_order("o", "r", run, seven)), BadOrder("maintain.kinds", KINDS_RULE))
    var edges = List[Int]()
    edges.append(1)
    edges.append(6)
    var verb = Verb.decode(_order("o", "r", run, edges))
    assert_equal(len(verb.maintained.value().params.maintain().kinds), 2)


# Proves a kind given twice is refused naming `maintain.kinds`, next to each other or apart, and two different kinds are not.
# Catches a repeat that is applied twice.
def test_a_kind_given_twice_is_refused_naming_the_kinds() raises:
    var run = MaintainAction.MAINTAIN_ACTION_RUN
    var apart = List[Int]()
    apart.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    apart.append(MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    apart.append(MaintenanceKind.MAINTENANCE_KIND_LINUX)
    assert_equal(_refused(_order("o", "r", run, apart)), BadOrder("maintain.kinds", KINDS_RULE))
    var next = List[Int]()
    next.append(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    next.append(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    assert_equal(_refused(_order("o", "r", run, next)), BadOrder("maintain.kinds", KINDS_RULE))
    var distinct = List[Int]()
    distinct.append(MaintenanceKind.MAINTENANCE_KIND_PROBE)
    distinct.append(MaintenanceKind.MAINTENANCE_KIND_REBOOT)
    var verb = Verb.decode(_order("o", "r", run, distinct))
    assert_equal(len(verb.maintained.value().params.maintain().kinds), 2)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
