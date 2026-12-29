# =============================================================================
# test_clear_record.mojo -- `Hosts.ClearRecord`: the order an operator queues, and the verdict of the one sent.
# =============================================================================
#
# The port of the behaviour crates/hostkeeper-coordinator/src/clear_record_tests.rs and clear_record_verdict_tests.rs assert of
# clear_record.rs. Ported as `test_<rust_name>`: only_an_order_id_of_clear_record_and_a_number_is_a_clear_record_verdict
# (clear_record_verdict_tests.rs).
#
# The other tests run a coordinator: a rig of heartbeats answered through `heartbeat_native` and `Order`s read off the answers.
# Here the call (`clear_record`) runs on a fleet state, an ops store and the services, over a fake backend, and the queue is read
# directly, under descriptive names; the Rust names are those of the rig tests deferred to the Core unit:
#
#   - clear_record_is_refused_daemon_too_old_and_nothing_is_ordered, clear_record_is_ordered_once_to_a_daemon_that_announced_it
#     (the order id and the audit line; the typed heartbeat that carries it is the order queue's),
#     clear_record_refuses_an_unknown_host_service_or_id_and_other_callers,
#     clear_record_whose_audit_line_cannot_be_written_orders_nothing, and the verdict's a_clear_record_verdict_leaves_the_failure_
#     the_gate_reads (the queue takes the verdict out of the heartbeat).
#   - not ported, the reply of the coordinator and the order's wire form (`Order::ClearRecord`, `agent::Order`):
#     a_queued_clear_record_waits_for_a_daemon_that_announces_it_and_after_an_abort (the order queue's `next`),
#     a_failed_clear_record_verdict_on_an_unhealthy_host_holds_no_update_slot (the update slot of the decision).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire import Health, Heartbeat, OrderId, Outcome, UpdateResult

from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.services import Services
from hostkeeper_decide.testing import beat, id, role, version
from hostkeeper_wire import Platform

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.clear_record import ClearQueue, FEATURE, is_verdict, order_id
from hostkeeper_coordinator_fleet.clear_record_call import ClearRefused, clear_record
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.testing_halts import daemon_node, web_services, web_says

comptime NOW = 1000


def _cleared(outcome: Outcome, reason: String) raises -> UpdateResult:
    """The verdict of the `clear_record` order `clear-record-7`, try 1, from a host at 1.0: `outcome` with `reason`."""
    var report = UpdateResult(version("1.0"), outcome)
    report.order_id = OrderId.parse("clear-record-7")
    report.order_try = Optional[UInt64](1)
    return report^


def _with_order(order: String) raises -> UpdateResult:
    var report = _cleared(Outcome.FAILED, "record_reads")
    report.order_id = OrderId.parse(order)
    return report^


def _operator() raises -> Caller:
    return Caller.of_operator(Operator.named(TokenName.parse("operator")))


def _state(features: List[String]) raises -> FleetState:
    """A fleet state that has heard `d1`, a daemon whose agent announced `features`."""
    var state = FleetState(0, QUIET_START)
    var node = daemon_node(NOW)
    node.features = features.copy()
    state.note_node(id("d1"), node^)
    return state^


def _announcing() -> List[String]:
    var out = List[String]()
    out.append(String(FEATURE))
    return out^


def _refusal(caller: Caller, ops: OpsStore[Fake], mut state: FleetState, node: String, service: String) raises -> Int:
    """The refusal `Hosts.ClearRecord` gives, -1 for none."""
    var services = web_services()
    try:
        _ = clear_record(caller, ops, services, state, node, service)
    except why:
        return why.refusal.value
    return -1


# Proves: an order id of `clear-record-` and a number alone is a verdict of a `clear_record`; `clear-record-` with no number,
# one with more after the number, another order's id and a report with no order id are not.
# Catches: an order id taken for a `clear_record`'s by its prefix alone, which would take another order's verdict out of the
# rules that read it.
def test_only_an_order_id_of_clear_record_and_a_number_is_a_clear_record_verdict() raises:
    """Only an order id of clear-record and a number is a clear-record verdict."""
    assert_true(is_verdict(_cleared(Outcome.FAILED, "record_reads")))
    assert_true(is_verdict(_with_order("clear-record-0")))
    assert_false(is_verdict(_with_order("clear-record-")))
    assert_false(is_verdict(_with_order("clear-record-7a")))
    assert_false(is_verdict(_with_order("clear-record-7-1")))
    assert_false(is_verdict(_with_order("o-1")))
    assert_false(is_verdict(UpdateResult(version("1.0"), Outcome.FAILED)))
    assert_equal(order_id(12), "clear-record-12")


# Proves: to a daemon that announced `clear-record-v1` the call answers the order id `clear-record-<seq>` of its
# `record_cleared` entry (by the operator's token, naming the host and the service, with no reason) and queues the order; a
# second call while it waits answers the same id and audits nothing more; taken, it is not sent again, and a call after
# it was taken orders again, with its own entry and id.
# Catches: an order sent twice, with an id that is not its entry's, queued twice with two ids, a repeat audited, or an
# order kept after it was taken.
def test_a_clear_record_is_ordered_once_to_a_daemon_that_announced_it() raises:
    """A clear record is ordered once to a daemon that announced it."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _state(_announcing())
    var made = clear_record(_operator(), ops, web_services(), state, "d1", "web")
    var line = fake.audit()[0].copy()
    assert_equal(made, order_id(line.seq))
    assert_equal(line.action, "record_cleared")
    assert_equal(line.by, "operator")
    assert_equal(line.detail.node_id.value(), "d1")
    assert_equal(line.detail.service.value(), "web")
    assert_false(Bool(line.detail.reason))
    assert_equal(clear_record(_operator(), ops, web_services(), state, "d1", "web"), made)
    assert_equal(len(fake.audit()), 1)
    assert_equal(state.clear_records.queued(id("d1"), "web").value(), made)
    var taken = state.clear_records.take(id("d1")).value().copy()
    assert_equal(taken.service, "web")
    assert_equal(taken.order_id, made)
    assert_false(Bool(state.clear_records.take(id("d1"))))
    var again = clear_record(_operator(), ops, web_services(), state, "d1", "web")
    assert_equal(len(fake.audit()), 2)
    assert_true(again != made)
    assert_equal(again, order_id(fake.audit()[1].seq))


# Proves: a call is refused `daemon_too_old` for a host whose last heartbeat did not announce the feature, `unknown_host` for a
# host not heard from, `unknown_service` for a service no definition names, `invalid_request` for a node id that is none,
# `unauthorized` and `forbidden` for a caller that is no operator; nothing is audited or queued.
# Catches: a refusal that queues the order all the same, writes the audit line, or is answered with another token.
def test_a_clear_record_is_refused_and_nothing_is_ordered() raises:
    """A clear record is refused and nothing is ordered."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var old = _state(List[String]())
    assert_equal(_refusal(_operator(), ops, old, "d1", "web"), HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD)
    var state = _state(_announcing())
    assert_equal(_refusal(_operator(), ops, state, "d2", "web"), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(_refusal(_operator(), ops, state, "d1", "db"), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_refusal(_operator(), ops, state, "D 1", "web"), HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_refusal(Caller.anonymous(), ops, state, "d1", "web"), HostsRefusal.HOSTS_REFUSAL_UNAUTHORIZED)
    assert_equal(_refusal(Caller.ci(), ops, state, "d1", "web"), HostsRefusal.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(len(fake.audit()), 0)
    assert_false(Bool(state.clear_records.queued(id("d1"), "web")))


# Proves: a call whose audit line cannot be written is refused `store_failed` and orders nothing.
# Catches: an order queued before the line that names it is written.
def test_a_clear_record_whose_audit_line_cannot_be_written_orders_nothing() raises:
    """A clear record whose audit line cannot be written orders nothing."""
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var state = _state(_announcing())
    fake.fail()
    assert_equal(_refusal(_operator(), ops, state, "d1", "web"), HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    assert_false(Bool(state.clear_records.queued(id("d1"), "web")))


# Proves: the verdict of a `clear_record` is taken out of the heartbeat before any rule reads it, from a service entry and from
# the top level (the legacy service), and shown for the host and service until the host reports a verdict of another order of
# the service, which ends it; an entry with no verdict is left as it is.
# Catches: a clear-record verdict left in the heartbeat for the failure rules to count, or one shown after the host reported
# something else.
def test_the_verdict_of_a_clear_record_is_taken_out_of_the_heartbeat_and_shown() raises:
    """The verdict of a clear record is taken out of the heartbeat and shown."""
    var queue = ClearQueue()
    var heard = web_says("1.0", Optional[UpdateResult](_cleared(Outcome.FAILED, "record_reads")), Health.HEALTHY)
    var taken = queue.take_verdicts(id("d1"), Optional[String](), heard)
    assert_equal(len(taken), 1)
    assert_equal(taken[0].service, "web")
    assert_false(Bool(heard.services.value()[0].last_update))
    assert_equal(queue.shown(id("d1"), "web").value().target, version("1.0"))
    var top = beat("1.0")
    top.last_update = Optional[UpdateResult](_cleared(Outcome.SUCCEEDED, ""))
    var legacy = queue.take_verdicts(id("d2"), Optional[String]("web"), top)
    assert_equal(len(legacy), 1)
    assert_false(Bool(top.last_update))
    assert_true(Bool(queue.shown(id("d2"), "web")))
    var other = web_says("1.0", Optional[UpdateResult](UpdateResult(version("2.0"), Outcome.FAILED)), Health.HEALTHY)
    var none = queue.take_verdicts(id("d1"), Optional[String](), other)
    assert_equal(len(none), 0)
    assert_true(Bool(other.services.value()[0].last_update))
    assert_false(Bool(queue.shown(id("d1"), "web")))
    var silent = web_says("1.0", Optional[UpdateResult](), Health.HEALTHY)
    assert_equal(len(queue.take_verdicts(id("d1"), Optional[String](), silent)), 0)
    assert_true(Bool(queue.shown(id("d2"), "web")))


# Proves: the first order queued for a host and service stands, and the orders of one host are taken one at a time, by service
# name, none of another host's.
# Catches: a second queue that replaces an order not yet sent, or an order of another host taken.
def test_the_queue_keeps_the_first_order_and_hands_them_out_by_service_name() raises:
    """The queue keeps the first order and hands them out by service name."""
    var queue = ClearQueue()
    queue.queue(id("d1"), "web", "clear-record-1")
    queue.queue(id("d1"), "web", "clear-record-2")
    queue.queue(id("d1"), "db", "clear-record-3")
    queue.queue(id("d2"), "api", "clear-record-4")
    assert_equal(queue.queued(id("d1"), "web").value(), "clear-record-1")
    var first = queue.take(id("d1")).value().copy()
    assert_equal(first.service, "db")
    var second = queue.take(id("d1")).value().copy()
    assert_equal(second.service, "web")
    assert_equal(second.order_id, "clear-record-1")
    assert_false(Bool(queue.take(id("d1"))))
    assert_equal(queue.take(id("d2")).value().service, "api")


# Proves: the refusal of a `clear_record` call reads as the hosts refusal it carries.
# Catches: a refusal that answers no text to the caller who reads it.
def test_the_refusal_of_a_clear_record_names_the_hosts_refusal() raises:
    """The refusal of a clear_record names the hosts refusal."""
    assert_equal(String(ClearRefused(HostsRefusal(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST))), "hosts refusal 5")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
