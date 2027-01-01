# =============================================================================
# test_fleet_access.mojo -- what the coordinator's fleet state reads of and writes to the fleet's model.
# =============================================================================
#
# New behaviour tests of the accessors of `Fleet` the service layer around it needs (the fleet state of
# hostkeeper_coordinator_fleet, which ports fleet_retry.rs, fleet_autoretry.rs and fleet_shared.rs): `hear_try`,
# `order_of`, `orders`/`set_orders`, `sent_tries`/`keep_sent`, `clear_bakes`/`put_bake`, `streak_of`, `forget_in`,
# `take_failed_report`, and the quiet time of a store's rows (`set_quiet_until`). The Rust fleet reads and writes these
# fields directly, inside its crate; no Rust test names them apart from the tests of those modules.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import DeferredReport, Outcome, Token, UpdateResult

from hostkeeper_decide.bake import Bake
from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.fleet import Fleet
from hostkeeper_decide.ordered import pair_key
from hostkeeper_decide.testing import beat, id, version


# Proves: a try heard of a host and service moves the next order past it, and a lower one heard later does not lower it.
# Catches: a try that is forgotten or lowered, which makes the host refuse the next order as stale.
def test_a_try_heard_moves_the_next_order_past_it() raises:
    """A try heard moves the next order past it."""
    var f = Fleet(0, QUIET_START)
    assert_equal(f.next_try("web", id("h1")), 1)
    f.hear_try("web", id("h1"), 5)
    assert_equal(f.next_try("web", id("h1")), 6)
    f.hear_try("web", id("h1"), 2)
    assert_equal(f.next_try("web", id("h1")), 6)
    assert_equal(f.next_try("db", id("h1")), 1)


# Proves: the orders are read as a map by host and service, one order is read by its service and host, and the whole map
# can be replaced; the tries of the orders no longer outstanding are read as a map and the highest of one is kept.
# Catches: a replacement that keeps an order it was not given, and a try kept lower than the highest given.
def test_the_orders_and_the_tries_sent_are_read_and_replaced() raises:
    """The orders and the tries sent are read and replaced."""
    var f = Fleet(0, QUIET_START)
    assert_false(Bool(f.order_of("web", id("h1"))))
    f.order("web", id("h1"), version("2.0"), 10)
    f.order("web", id("h2"), version("3.0"), 11)
    var order = f.order_of("web", id("h1"))
    assert_true(Bool(order))
    assert_equal(order.value().at, 10)
    assert_true(order.value().target == version("2.0"))
    var all = f.orders()
    assert_equal(len(all), 2)
    all.remove(pair_key("h2", "web"))
    f.set_orders(all^)
    assert_true(Bool(f.order_of("web", id("h1"))))
    assert_false(Bool(f.order_of("web", id("h2"))))

    assert_equal(len(f.sent_tries()), 0)
    f.keep_sent("web", id("h1"), 4)
    f.keep_sent("web", id("h1"), 2)
    assert_equal(f.sent_tries().get(pair_key("h1", "web")).value(), 4)
    assert_equal(f.next_try("web", id("h1")), 5)


# Proves: the bakes are forgotten all together and one is put for a service and host; the count is read back as it was put.
# Catches: a bake that survives the take of a store's rows, and one put under the wrong service or host.
def test_the_bakes_are_cleared_and_put() raises:
    """The bakes are cleared and put."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("web", id("h1"), "storage", beat("1.0"), 10)
    assert_equal(f.bake_beats("web", id("h1"), version("1.0")), 1)
    f.clear_bakes()
    assert_equal(f.bake_beats("web", id("h1"), version("1.0")), 0)
    f.put_bake("web", id("h1"), Bake(version("1.0"), 4, 10))
    assert_equal(f.bake_beats("web", id("h1"), version("1.0")), 4)
    assert_equal(f.bake_beats("db", id("h1"), version("1.0")), 0)


# Proves: the reason a host declined a version for, and how many episodes in a row gave it, is read for that version alone.
# Catches: a streak read for another version or another host.
def test_a_deferral_streak_is_read_for_its_version_alone() raises:
    """A deferral streak is read for its version alone."""
    var f = Fleet(0, QUIET_START)
    var b = beat("1.0")
    b.deferred = Optional[DeferredReport](DeferredReport(version("2.0"), Token.parse("busy").value().copy(), 0))
    f.record_named_in("web", id("h1"), "storage", b^, 10)
    var streak = f.streak_of("web", id("h1"), version("2.0"))
    assert_true(Bool(streak))
    assert_equal(streak.value().reason.as_str(), "busy")
    assert_equal(streak.value().episodes, 1)
    assert_false(Bool(f.streak_of("web", id("h1"), version("3.0"))))
    assert_false(Bool(f.streak_of("web", id("h2"), version("2.0"))))


# Proves: a host the service stops counting keeps its record as one the service still holds, with its report, and is no
# longer in the service's hosts; a host the service never heard of changes nothing.
# Catches: a host dropped altogether (its update lost to the slot count), or one kept as counted.
def test_a_host_no_longer_counted_stays_as_an_occupant() raises:
    """A host no longer counted stays as an occupant."""
    var f = Fleet(0, QUIET_START)
    f.record_named_in("web", id("h1"), "storage", beat("1.0"), 10)
    f.forget_in("web", id("h9"))
    f.forget_in("db", id("h1"))
    assert_true(Bool(f.get_in("web", id("h1"))))
    f.forget_in("web", id("h1"))
    assert_false(Bool(f.get_in("web", id("h1"))))
    assert_true(Bool(f.occupant("web", id("h1"))))
    assert_equal(len(f.hosts_of("web")), 0)
    assert_equal(len(f.occupants_of("web")), 1)


def _failed() raises -> UpdateResult:
    return UpdateResult(version("2.0"), Outcome.FAILED)


# Proves: a failed report is taken out of the last heartbeat of a host, counted or not, and left out of it from then on; a
# report that did not fail, a host with none and a host never heard of give none and change nothing.
# Catches: a success taken out of a beat, a failure left in it, and a report taken from the wrong record.
def test_a_failed_report_is_taken_out_of_the_hosts_last_beat() raises:
    """A failed report is taken out of the host's last beat."""
    var f = Fleet(0, QUIET_START)
    var b = beat("1.0")
    b.last_update = Optional[UpdateResult](_failed())
    f.record_named_in("web", id("h1"), "storage", b.copy(), 10)
    f.record_outside_in("web", id("h2"), "storage", b.copy(), 10)
    var ok = beat("1.0")
    ok.last_update = Optional[UpdateResult](UpdateResult(version("1.0"), Outcome.SUCCEEDED))
    f.record_named_in("web", id("h3"), "storage", ok^, 10)
    f.record_named_in("web", id("h4"), "storage", beat("1.0"), 10)
    assert_true(Bool(f.take_failed_report("web", id("h1"))))
    assert_false(Bool(f.get_in("web", id("h1")).value().beat.last_update))
    assert_false(Bool(f.take_failed_report("web", id("h1"))))
    assert_true(Bool(f.take_failed_report("web", id("h2"))))
    assert_false(Bool(f.occupant("web", id("h2")).value().beat.last_update))
    assert_false(Bool(f.take_failed_report("web", id("h3"))))
    assert_true(Bool(f.get_in("web", id("h3")).value().beat.last_update))
    assert_false(Bool(f.take_failed_report("web", id("h4"))))
    assert_false(Bool(f.take_failed_report("web", id("h9"))))


# Proves: once a store's rows said until when the fleet is quiet, that time and not the start decides, and a lost store is
# quiet whatever it says.
# Catches: a coordinator that started a moment ago and is quiet though the rows show no gap, and a quiet time never read.
def test_the_quiet_time_of_the_rows_replaces_the_start() raises:
    """The quiet time of the rows replaces the start."""
    var f = Fleet(1000, QUIET_START)
    assert_false(Bool(f.quiet_until()))
    assert_true(f.is_quiet(1001))
    f.set_quiet_until(Optional[Int](1000))
    assert_equal(f.quiet_until().value(), 1000)
    assert_false(f.is_quiet(1001))
    f.set_quiet_until(Optional[Int](1020))
    assert_true(f.is_quiet(1019))
    assert_false(f.is_quiet(1020))
    f.store_lost = True
    assert_true(f.is_quiet(1020))
    f.store_lost = False
    f.set_quiet_until(Optional[Int]())
    assert_true(f.is_quiet(1001))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
