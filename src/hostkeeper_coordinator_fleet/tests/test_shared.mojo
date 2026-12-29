# =============================================================================
# test_shared.mojo -- the fleet in memory as a cache of the fleet's rows.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/fleet_shared_tests.rs, all seven tests, to `FleetState`: a row's time placed on the
# coordinator's clock and back, the rows' orders, bakes and tries becoming the fleet's, the rows' quiet time replacing the
# fleet's own start, what a decision writes back, a second order of one host, a host's row taken in once until it changes, and
# an order older than the coordinator's start keeping its own time. With them new tests of `drop_orders` (the orders the next
# take of the rows leaves out once the rows were taken) and of an order kept for a host silent past the bound.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.decision import BakeRow, OrderRow, Replaced, Rows, TryRow, Writes

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.ordered import pair_key
from hostkeeper_wire import UpdateResult

from hostkeeper_decide.testing import id, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.shared import placed, unplaced
from hostkeeper_coordinator_fleet.testing import WEB, web_beat

comptime NOW_UNIX: Int64 = 2_000_000_000
"""The database's clock when the rows below were taken."""


def _order(host: String, target: String, ago: Int64, order_try: Int64) -> OrderRow:
    return OrderRow(host, "web", target, Optional[String](), NOW_UNIX - ago, order_try)


def _rows(orders: List[OrderRow]) -> Rows:
    var rows = Rows()
    rows.now_unix = NOW_UNIX
    rows.quiet_until = NOW_UNIX - 1
    rows.orders = orders.copy()
    return rows^


def _one(row: OrderRow) -> List[OrderRow]:
    var rows = List[OrderRow]()
    rows.append(row.copy())
    return rows^


def _none() -> List[OrderRow]:
    return List[OrderRow]()


def _fresh() -> FleetState:
    return FleetState(0, QUIET_START)


# Proves: a time of the database's clock is placed as far from the coordinator's `now` as it is from the database's, ahead or
# behind, and placed back where it was; a time before the coordinator's start is its start.
# Catches: a quiet time ahead of the rows' clock placed behind `now` (the gap's quiet would never hold), or an order's time
# placed back off by the offset of the two clocks.
def test_a_rows_time_is_placed_on_the_coordinators_clock_and_back() raises:
    """A row's time is placed on the coordinator's clock and back."""
    var now = 1000
    assert_equal(placed(NOW_UNIX + 30, now, NOW_UNIX), 1030)
    assert_equal(placed(NOW_UNIX - 30, now, NOW_UNIX), 970)
    assert_equal(placed(NOW_UNIX - 5000, now, NOW_UNIX), 0)
    assert_equal(unplaced(970, now, NOW_UNIX), NOW_UNIX - 30)
    assert_equal(unplaced(1030, now, NOW_UNIX), NOW_UNIX, "a time ahead is now")


# Proves: the rows' orders, bakes and tries become the fleet's; an order memory held that the rows do not is no longer
# outstanding and the next order of it numbers past its try; a row that cannot be read is left out.
# Catches: a fleet that keeps an order another coordinator's beat ended (its slot held for good), forgets the try of an order it
# dropped (the host refuses the next order as stale), or fails on a row it cannot parse, or answers that row as read (a
# decision would then end an order a newer release gave).
def test_the_rows_orders_bakes_and_tries_become_the_fleets() raises:
    """The rows' orders, bakes and tries become the fleet's."""
    var now = 1000
    var state = _fresh()
    var web = String(WEB)
    state.fleet.order(web, id("h4"), version("1.0"), now)
    var held_try = state.fleet.next_try(web, id("h9"))
    var orders = List[OrderRow]()
    orders.append(_order("h1", "2.0", 10, 3))
    orders.append(_order("not a host!", "2.0", 10, 1))
    orders.append(_order("h2", "not a version", 10, 1))
    var taken = _rows(orders)
    taken.bakes.append(BakeRow("h2", "web", "2.0", 4, NOW_UNIX - 5))
    taken.bakes.append(BakeRow("h3", "web", "bad version", 4, NOW_UNIX - 5))
    taken.tries.append(TryRow("h3", "web", 7))
    taken.tries.append(TryRow("not a host!", "web", 9))
    var kept = state.take_rows(taken, now)
    assert_equal(len(kept), 1, "only the rows it can read are answered")
    assert_true(kept[0] == _order("h1", "2.0", 10, 3))
    var given = state.outstanding(web, id("h1"), now)
    assert_true(Bool(given))
    assert_equal(given.value().order_try, 3)
    assert_true(given.value().target == version("2.0"))
    assert_false(state.fleet.is_ordered(web, id("h4"), now), "the rows hold no order of h4")
    assert_equal(state.fleet.next_try(web, id("h4")), 2, "past the try of h4's order")
    assert_equal(state.fleet.next_try(web, id("h3")), 8, "past the rows' try")
    assert_equal(state.fleet.next_try(web, id("h9")), held_try)
    assert_equal(state.fleet.bake_beats(web, id("h2"), version("2.0")), 4)
    assert_false(state.fleet.is_ordered(web, id("h2"), now), "a row that cannot be read")


# Proves: once the rows were taken, their quiet time decides whether the fleet is quiet, not the coordinator's own start; before,
# the start does.
# Catches: a coordinator that started a moment ago quiet for its own start while the fleet's beats show no gap (a deploy would
# quiet the fleet), or one that never reads the gap's quiet.
def test_the_rows_quiet_time_replaces_the_fleets_own_start() raises:
    """The rows' quiet time replaces the fleet's own start."""
    var state = FleetState(1000, QUIET_START)
    var now = 1001
    assert_true(state.fleet.is_quiet(now), "within its own start, before the rows")
    _ = state.take_rows(_rows(_none()), now)
    assert_false(state.fleet.is_quiet(now), "the rows show no gap")
    var gap = _rows(_none())
    gap.quiet_until = NOW_UNIX + 20
    _ = state.take_rows(gap, now)
    assert_true(state.fleet.is_quiet(now + 19))
    assert_false(state.fleet.is_quiet(now + 20))
    state.fleet.store_lost = True
    assert_true(state.fleet.is_quiet(now + 20), "a lost store is quiet whatever the rows say")


# Proves: what a decision writes back is the difference between the orders it read and those memory holds: an order replaced is
# written over the row as read, a new one inserted, an aged or ended one deleted with its try kept, and a try memory raised
# kept; nothing for an order unchanged.
# Catches: a decision that rewrites every order (a beat's release of a slot undone), forgets to delete an aged order (its slot
# held for good), or loses the try of an order that ended.
def test_a_decision_writes_back_only_the_orders_that_differ() raises:
    """A decision writes back only the orders that differ."""
    var now = 1000
    var state = _fresh()
    var taken = List[OrderRow]()
    taken.append(_order("h1", "2.0", 10, 3))
    taken.append(_order("h5", "2.0", 20, 2))
    taken.append(_order("h6", "2.0", 130, 4))
    taken.append(_order("h7", "2.0", 30, 1))
    taken.append(_order("h8", "2.0", 30, 1))
    _ = state.take_rows(_rows(taken), now)
    var sent = state.sent_tries()
    state.fleet.order("web", id("h1"), version("3.0"), now)
    state.fleet.order("web", id("h2"), version("2.0"), now)
    state.fleet.drop_in("web", id("h7"))
    state.fleet.drop_in("web", id("h8"))
    state.fleet.order("db", id("h8"), version("5.0"), now)
    var writes = state.writes_since(taken, sent, now, NOW_UNIX)
    var h1 = _order("h1", "3.0", 0, 4)
    h1.at_unix = NOW_UNIX
    var h2 = _order("h2", "2.0", 0, 1)
    h2.at_unix = NOW_UNIX
    var h8 = _order("h8", "5.0", 0, 1)
    h8.at_unix = NOW_UNIX
    h8.service = "db"
    var want = Writes()
    want.ended.append(_order("h6", "2.0", 130, 4))
    want.ended.append(_order("h7", "2.0", 30, 1))
    want.replaced.append(Replaced(_order("h1", "2.0", 10, 3), h1^))
    want.replaced.append(Replaced(_order("h8", "2.0", 30, 1), h8^))
    want.given.append(h2^)
    want.tries.append(TryRow("h6", "web", 4))
    want.tries.append(TryRow("h7", "web", 1))
    want.tries.append(TryRow("h1", "web", 3))
    assert_true(writes == want)


# Proves: a second order of one host in memory is written as given too, so the host's key refuses the decision rather than one
# of the two orders being dropped unseen.
# Catches: a write-back that keeps the first order of a host and silently drops a second one the reply still carries.
def test_a_second_order_of_one_host_is_written_for_its_key_to_refuse() raises:
    """A second order of one host is written for its key to refuse."""
    var now = 1000
    var state = _fresh()
    _ = state.take_rows(_rows(_one(_order("h1", "2.0", 10, 3))), now)
    var sent = state.sent_tries()
    state.fleet.order("db", id("h1"), version("5.0"), now)
    var writes = state.writes_since(_one(_order("h1", "2.0", 10, 3)), sent, now, NOW_UNIX)
    assert_equal(len(writes.given), 1)
    assert_equal(writes.given[0].service, "db")
    assert_true(len(writes.replaced) == 0 and len(writes.ended) == 0)


# Proves: a host's row is taken in when it is new or changed, and not again while unchanged.
# Catches: a fleet that notes every row of every host at every decision (the cost grows with the fleet), or never notes a row
# another coordinator changed.
def test_a_hosts_row_is_taken_in_once_until_it_changes() raises:
    """A host's row is taken in once until it changes."""
    var state = _fresh()
    assert_true(state.row_is_new("h1", 10, 9, "a"))
    assert_false(state.row_is_new("h1", 10, 9, "a"))
    assert_true(state.row_is_new("h1", 25, 24, "a"))
    assert_true(state.row_is_new("h1", 25, 24, "b"))


# Proves: an order row older than the coordinator's own start, taken in and left as it was, is written back as nothing: its
# time is the row's own, not the start it was placed at.
# Catches: a decision that makes every old order younger at each beat after a restart (an order that should age out kept, and
# its row rewritten every beat).
def test_an_order_older_than_the_coordinators_start_keeps_its_own_time() raises:
    """An order older than the coordinator's start keeps its own time."""
    var now = 5
    var state = _fresh()
    var taken = state.take_rows(_rows(_one(_order("h1", "2.0", 60, 3))), now)
    var sent = state.sent_tries()
    assert_true(state.writes_since(taken, sent, now, NOW_UNIX).is_empty())


# Proves: an order memory drops once the rows were taken (a host retired or abandoned) is left out of the next take of the rows,
# so the next decision ends it; a row given after the drop is taken in; the mark goes once no row of the host and service is taken;
# and before the rows were taken nothing is marked.
# Catches: an order of a retired host that the next take puts back, holding its slot for good; a drop that outlives the rows it
# was for and hides a later order; a drop noted for a fleet that never read the rows.
def test_the_orders_memory_drops_are_left_out_of_the_next_take_of_the_rows() raises:
    """An order memory dropped is left out of the next take of the rows."""
    var now = 1000
    var state = _fresh()
    var kept_before = List[String]()
    kept_before.append(pair_key("h1", "web"))
    state.drop_orders(kept_before, now)
    var older = _order("h1", "2.0", 10, 3)
    _ = state.take_rows(_rows(_one(older)), now)
    assert_true(state.fleet.is_ordered("web", id("h1"), now), "nothing was marked before the rows were taken")

    var dropping = List[String]()
    dropping.append(pair_key("h1", "web"))
    state.drop_orders(dropping, now)
    _ = state.take_rows(_rows(_one(older)), now)
    assert_false(state.fleet.is_ordered("web", id("h1"), now), "the row given before the drop is left out")
    var again = _order("h1", "2.0", 0, 4)
    _ = state.take_rows(_rows(_one(again)), now + 5)
    assert_true(state.fleet.is_ordered("web", id("h1"), now + 5), "a row given after the drop is taken in")
    _ = state.take_rows(_rows(_none()), now + 6)
    _ = state.take_rows(_rows(_one(older)), now + 7)
    assert_true(state.fleet.is_ordered("web", id("h1"), now + 7), "the mark went with the last row of the pair")


# Proves: an order given to a host that was silent past the bound is written back while the host has not beaten, though it is
# older than the order age, and is not written once the host heartbeats and the order has aged.
# Catches: an order of a silent host that a decision deletes (its slot freed while the host may be updating), and one that a
# heartbeating host keeps past its age.
def test_an_order_of_a_silent_host_is_kept_and_an_aged_one_of_a_live_host_is_not() raises:
    """An order of a silent host is kept; an aged one of a live host is not."""
    var state = _fresh()
    var web = String(WEB)
    state.record_in(web, id("h1"), role("daemon"), web_beat(Optional[UpdateResult](), False), 100)
    state.fleet.order(web, id("h1"), version("2.0"), 100)
    var silent = state.writes_since(_none(), state.sent_tries(), 100 + 300, NOW_UNIX)
    assert_equal(len(silent.given), 1, "silent for 300 seconds: still kept")
    state.record_in(web, id("h1"), role("daemon"), web_beat(Optional[UpdateResult](), False), 400)
    var aged = state.writes_since(_none(), state.sent_tries(), 400, NOW_UNIX)
    assert_equal(len(aged.given), 0, "the host beats and the order is older than the order age")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
