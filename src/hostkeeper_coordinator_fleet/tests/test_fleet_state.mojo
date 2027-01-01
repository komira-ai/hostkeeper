# =============================================================================
# test_fleet_state.mojo -- the fleet and what the coordinator keeps around it.
# =============================================================================
#
# New behaviour tests of the parts of crates/hostkeeper-coordinator/src/fleet.rs that wrap the pure fleet (`note` with the
# retries and the verdicts, `release_if_final` with `drop_orders` and `forget_retries`, `queue_abort`, `take_abort`,
# `note_failed_canary`, `failed_canaries`, the verdicts' accessors, `note_node`), which the Rust crate tests through the
# coordinator's rig (fleet_orders_tests.rs, try_refusal_tests.rs, verdict_acks_tests.rs, force_tests.rs). The report set
# aside, the orders named and the cache of the rows have tests of their own (test_retries.mojo, test_shared.mojo).
#
# Not ported here: the tests of the rig (Coordinator, the verdict file, the gRPC route) which drive these calls. Some of those
# Rust tests are ported elsewhere: the pure tests of fleet_orders_tests.rs and try_refusal_tests.rs in the decide package's
# test_fleet_model.mojo, and those of force_tests.rs in test_force_rig.mojo and the groups package's test_force_world.mojo. The
# rest, among them the tests of verdict_acks_tests.rs, are not ported in this package.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import Class, Heartbeat, Outcome, Phase, Platform, Token, UpdateResult

from hostkeeper_coordinator_store.decision import OrderRow, Rows
from hostkeeper_coordinator_store.halts import FailureAck

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.settings import DeferBackoff
from hostkeeper_decide.testing import beat, id, role, version

from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing import WEB, web_beat


def _release_failure(order_try: UInt64) raises -> UpdateResult:
    """A failure after the commit of the update to 2.0, at `order_try`: the release's fault."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.phase = Optional[Phase](Phase.AFTER_COMMIT)
    report.order_try = Optional[UInt64](order_try)
    return report^


def _refusal(order_try: UInt64) raises -> UpdateResult:
    """A refusal of the order of the try `order_try`, for its try alone."""
    var report = UpdateResult(version("2.0"), Outcome.FAILED)
    report.reason = Token.parse("stale_try")
    report.order_try = Optional[UInt64](order_try)
    return report^


# Proves: a refusal of an order for its try alone ends the order it refused, moves the next try past it, and is no report of
# the host: the beat the fleet keeps has no `last_update`, and the refusal is not a verdict counted.
# Catches: a refusal read as the host failing the version (the gate would hold the host back from it), and a refusal that
# leaves its order holding the slot for the order's age.
def test_a_refusal_for_the_try_ends_the_order_and_is_no_report() raises:
    """A refusal for the try ends the order and is no report."""
    var state = FleetState(0, QUIET_START)
    var host = id("d1")
    state.record_in(String(WEB), host, role("daemon"), web_beat(Optional[UpdateResult](), False), 1)
    state.fleet.order(String(WEB), host, version("2.0"), 2)
    assert_true(Bool(state.outstanding(String(WEB), host, 2)))
    var given = state.fleet.order_of(String(WEB), host).value().order_try
    state.record_in(String(WEB), host, role("daemon"), web_beat(Optional[UpdateResult](_refusal(given)), False), 3)
    assert_false(Bool(state.outstanding(String(WEB), host, 3)))
    assert_false(Bool(state.fleet.get_in(String(WEB), host).value().beat.last_update))
    assert_equal(state.fleet.next_try(String(WEB), host), given + 1)
    assert_equal(len(state.verdicts_of(String(WEB), version("2.0"))), 0)


# Proves: a release failure a beat reports is counted once however often it is resent, a new try of the same order counts as
# another, and a failure before the commit is not counted.
# Catches: a resent verdict counted again (a rollback on one host's report), and an environment failure counted against a
# release.
def test_a_release_failure_is_counted_once_per_try() raises:
    """A release failure is counted once per try."""
    var state = FleetState(0, QUIET_START)
    var host = id("d1")
    var web = String(WEB)
    var failed = web_beat(Optional[UpdateResult](_release_failure(1)), False)
    state.record_in(web, host, role("daemon"), failed.copy(), 1)
    state.record_in(web, host, role("daemon"), failed.copy(), 2)
    var counted = state.verdicts_of(web, version("2.0"))
    assert_equal(len(counted), 1)
    assert_equal(counted[0].host.as_str(), "d1")
    state.record_in(web, host, role("daemon"), web_beat(Optional[UpdateResult](_release_failure(2)), False), 3)
    assert_equal(len(state.verdicts_of(web, version("2.0"))), 2)
    var before = UpdateResult(version("2.0"), Outcome.FAILED)
    before.phase = Optional[Phase](Phase.BEFORE_COMMIT)
    state.record_in(web, id("d2"), role("daemon"), web_beat(Optional[UpdateResult](before^), False), 4)
    assert_equal(len(state.verdicts_of(web, version("2.0"))), 2)
    assert_equal(len(state.verdicts_of(web, version("3.0"))), 0)
    assert_equal(len(state.counted_of(web)), 2)


# Proves: a verdict counted before a restart is counted again by `restore_verdict`, and `keep_verdicts_of` forgets the
# verdicts about other versions and those an ack acknowledges.
# Catches: a verdict restored under the wrong service, and an acknowledged verdict that counts again.
def test_verdicts_are_restored_and_kept_only_for_the_desired_version() raises:
    """Verdicts are restored and kept only for the desired version."""
    var state = FleetState(0, QUIET_START)
    var web = String(WEB)
    state.restore_verdict(web, id("d1"), _release_failure(1))
    var other = _release_failure(1)
    other.target = version("3.0")
    state.restore_verdict(web, id("d2"), other^)
    state.restore_verdict("db", id("d1"), _release_failure(1))
    assert_equal(len(state.counted_of(web)), 2)
    var acked = List[FailureAck]()
    state.keep_verdicts_of(web, version("2.0"), acked)
    assert_equal(len(state.counted_of(web)), 1)
    assert_equal(len(state.counted_of("db")), 1)
    acked.append(FailureAck(String("d1"), _release_failure(1)))
    state.keep_verdicts_of(web, version("2.0"), acked)
    assert_equal(len(state.counted_of(web)), 0)


def _row(host: String, at_unix: Int64) -> OrderRow:
    return OrderRow(host, "web", "2.0", Optional[String](), at_unix, 1)


# Proves: a host released from the fleet leaves nothing in memory, and its orders are marked dropped in the rows once they
# were read, so the next take of the rows leaves them out; a host that is still updating is not released and nothing of it
# is dropped.
# Catches: a retired host whose order the next take of the rows puts back, and a host released while it updates.
def test_a_released_host_has_its_orders_dropped_in_the_rows_too() raises:
    """A released host has its orders dropped in the rows too."""
    var now = 1000
    var now_unix: Int64 = 2_000_000_000
    var state = FleetState(0, QUIET_START)
    var rows = Rows()
    rows.now_unix = now_unix
    rows.quiet_until = now_unix - 1
    rows.orders.append(_row("d1", now_unix - 5))
    rows.orders.append(_row("d2", now_unix - 5))
    _ = state.take_rows(rows, now)
    var web = String(WEB)
    state.record_in(web, id("d2"), role("daemon"), web_beat(Optional[UpdateResult](), True), now)
    assert_false(state.release_if_final(id("d2"), now + 200))
    assert_true(state.release_if_final(id("d1"), now + 200))
    var kept = state.take_rows(rows, now + 200)
    assert_equal(len(kept), 2)
    assert_false(Bool(state.fleet.order_of(web, id("d1"))), "the row given before the drop is left out")
    assert_true(Bool(state.fleet.order_of(web, id("d2"))))


# Proves: an abort is queued once per host and service, the first order id standing; taking aborts for a host gives them by
# service name, once each, and none for another host.
# Catches: an abort sent twice, and one of another host taken.
def test_an_abort_is_queued_once_and_taken_once() raises:
    """An abort is queued once and taken once."""
    var state = FleetState(0, QUIET_START)
    state.queue_abort(id("d1"), "web", "abort-1")
    state.queue_abort(id("d1"), "web", "abort-2")
    state.queue_abort(id("d1"), "db", "abort-3")
    state.queue_abort(id("d2"), "web", "abort-4")
    assert_false(Bool(state.take_abort(id("d3"))))
    var first = state.take_abort(id("d1"))
    assert_equal(first.value().service, "db")
    assert_equal(first.value().order_id, "abort-3")
    var second = state.take_abort(id("d1"))
    assert_equal(second.value().service, "web")
    assert_equal(second.value().order_id, "abort-1")
    assert_false(Bool(state.take_abort(id("d1"))))
    assert_true(Bool(state.take_abort(id("d2"))))


# Proves: a canary that failed a version is noted with its node, a later canary failing the same version replaces it, and a
# service lists only its own.
# Catches: a failed canary listed under another service, and a replaced one listed twice.
def test_a_failed_canary_is_noted_per_service_and_version() raises:
    """A failed canary is noted per service and version."""
    var state = FleetState(0, QUIET_START)
    state.note_failed_canary("web", version("2.0"), "d1")
    state.note_failed_canary("web", version("3.0"), "d2")
    state.note_failed_canary("web", version("2.0"), "d3")
    state.note_failed_canary("db", version("2.0"), "d9")
    var failed = state.failed_canaries("web")
    assert_equal(len(failed), 2)
    assert_equal(failed[0].version, "2.0")
    assert_equal(failed[0].node_id, "d3")
    assert_equal(failed[1].version, "3.0")
    assert_equal(len(state.failed_canaries("db")), 1)
    assert_equal(len(state.failed_canaries("cache")), 0)


# Proves: a node noted is the one the fleet reads for the host.
# Catches: a node dropped on the way to the fleet.
def test_a_node_noted_is_read_back() raises:
    """A node noted is read back."""
    var state = FleetState(0, QUIET_START)
    state.note_node(id("d1"), Node(String("daemon"), Platform.LINUX_X86_64, 10))
    assert_equal(state.fleet.node(id("d1")).value().role, "daemon")
    assert_false(Bool(state.fleet.node(id("d2"))))


# Proves: a heartbeat of a host the service no longer counts is kept apart: it is no counted record, yet the host still
# occupies the service, and a host with no report is not retried by itself.
# Catches: an outside record counted against the service's limits, and a retry made for a host that reported nothing.
def test_a_host_the_service_no_longer_counts_stays_an_occupant() raises:
    """A host the service no longer counts stays an occupant."""
    var state = FleetState(0, QUIET_START)
    var web = String(WEB)
    state.record_outside_in(web, id("d1"), "daemon", web_beat(Optional[UpdateResult](), False), 1)
    assert_false(Bool(state.fleet.get_in(web, id("d1"))))
    assert_true(Bool(state.fleet.occupant(web, id("d1"))))
    state.record_in(web, id("d2"), role("daemon"), web_beat(Optional[UpdateResult](), False), 1)
    assert_false(state.retry_by_itself(web, id("d2"), DeferBackoff(10, 2, 40), 100))
    assert_false(state.retry_by_itself(web, id("d3"), DeferBackoff(10, 2, 40), 100))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
