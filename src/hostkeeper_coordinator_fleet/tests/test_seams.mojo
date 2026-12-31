# =============================================================================
# test_seams.mojo -- what a heartbeat is decided over and what a coordinator with no later parts answers (seams.mojo).
# =============================================================================
#
# New tests: the seams are the parts of the coordinator that enrollment, the host groups, the move and the maintenance turns will
# build (later steps); the Rust has them as fields of the coordinator, so no Rust test names them. These tests hold what the
# coordinator without any of them (`NoSeams`) answers, and the shapes a heartbeat reads: a `Basis`, a `Turn` and a
# `MaintainNext`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Identity

from hostkeeper_decide.desired import Desired
from hostkeeper_decide.ordered import SMap
from hostkeeper_decide.services import Services
from hostkeeper_decide.settings import GroupName
from hostkeeper_decide.testing import KBF_ENTRY, id, role

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import Basis, MaintainNext, NoSeams, Noted, Seams, Turn
from hostkeeper_decide.consts import QUIET_START


# Proves: the role a heartbeat is recorded under is its certificate's when the services come from the rollout file, the name of
# its group in group mode, and empty for a host in no group.
# Catches: a host of a group recorded under its certificate's role, and a host in no group recorded under one.
def test_a_basis_records_the_certificates_role_or_the_group() raises:
    """A basis records the certificate's role or the group."""
    var who = Identity(id("d1"), role("daemon"))
    var file = Basis.of_file(Services())
    assert_false(file.in_group_mode)
    assert_equal(file.role_of(who), "daemon")
    var grouped = Basis(Services(), True, Optional[GroupName](GroupName(_checked="barn")), False)
    assert_equal(grouped.role_of(who), "barn")
    var none = Basis(Services(), True, Optional[GroupName](), False)
    assert_equal(none.role_of(who), "")


# Proves: a coordinator with no seams has no enrollment, orders every host, places a host by the file when there are no host
# groups and in none of them when there are, knows no group's definition or emptiness, and has no maintenance turn.
# Catches: a coordinator without the later parts that holds a host, places it in a group it has not, or hands a maintenance
# turn out.
def test_a_coordinator_without_seams_orders_every_host_and_places_it_by_the_file() raises:
    """A coordinator without seams orders every host and places it by the file."""
    var seams = NoSeams()
    var host = id("d1")
    assert_false(seams.enrolled())
    assert_true(seams.turn_of(host, Optional[String]("m-1")) == Turn(Turn.ORDER))
    seams.keep_noted(host, Noted())
    var file = seams.basis_of(host, Services.parse(String(KBF_ENTRY)), False)
    assert_false(file.in_group_mode)
    assert_equal(len(file.services.names()), 1)
    var grouped = seams.basis_of(host, Services.parse(String(KBF_ENTRY)), True)
    assert_true(grouped.in_group_mode)
    assert_equal(len(grouped.services.names()), 0)
    assert_false(Bool(grouped.group))
    assert_equal(len(seams.cluster_entries()), 0)
    assert_false(Bool(seams.group_def(GroupName(_checked="barn"), String("kbf"))))
    assert_false(Bool(seams.group_empty(GroupName(_checked="barn"))))
    var state = FleetState(0, QUIET_START)
    seams.step_move(state, file, host, 0, SMap[Desired](), 0)
    seams.settle_maintenance(state, host)
    assert_true(seams.maintenance_next(state, host, True, 0).kind == MaintainNext.FREE)


# Proves: the maintenance turn's answers are three: free, busy, and an order, which is the one it carries.
# Catches: a busy turn read as free, or an order that loses its order.
def test_a_maintenance_answer_is_free_busy_or_an_order() raises:
    """A maintenance answer is free, busy or an order."""
    assert_equal(MaintainNext.free().kind, MaintainNext.FREE)
    assert_equal(MaintainNext.busy().kind, MaintainNext.BUSY)
    var ordering = MaintainNext.ordering(Order.uninstall(String("web"), String("m-1"), 1))
    assert_equal(ordering.kind, MaintainNext.ORDER)
    assert_equal(ordering.order.value().order_id, "m-1")
    assert_true(Turn(Turn.HOLD) != Turn(Turn.ORDER))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
