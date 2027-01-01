# =============================================================================
# test_clear_record_rig.mojo -- `Hosts.ClearRecord` over a coordinator answering heartbeats (clear_record_call.mojo, orders.mojo).
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/clear_record_tests.rs, the five tests, over the rig of testing.mojo: the call
# is made over the coordinator's ops store and fleet state (`call_clear_record`), the order read off the typed answer of the
# next heartbeats. The call at function level and the refusals' texts are tested in test_clear_record.mojo.
#
# Differences from the Rust: the audit log is the ops store's (`audit_after`); the `abort` the Rust queues through the
# operator's call is queued in the fleet state (`queue_abort`), which is what the call does; the ops store that cannot be
# written is the fake backend refusing every commit, the audit file that takes no lines the fake refusing a commit that
# carries a line.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire import Heartbeat, ServiceBeat, ServiceReply

from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_decide.testing import version

from hostkeeper_coordinator_fleet.clear_record import FEATURE, order_id
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.testing import DB, WEB, Rig, ask, beat_of, new_daemon, runs, web_rig
from hostkeeper_coordinator_fleet.testing_calls import (
    ask_json,
    ask_typed,
    call_clear_record,
    entries,
    queue_abort,
    set_plain,
)


def _clearer_features() -> List[String]:
    """The features of a daemon that takes the `clear_record` order: `new_daemon`'s and `FEATURE`."""
    var out = new_daemon()
    out.append(String(FEATURE))
    return out^


def _clearer(running: String) raises -> Heartbeat:
    """A heartbeat of a daemon that announces `FEATURE`, running `running` of `web`."""
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), running))
    return beat_of(_clearer_features(), services^)


def _daemon(running: String) raises -> Heartbeat:
    """A heartbeat of a daemon of today, which does not announce `FEATURE`, running `running` of `web`."""
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), running))
    return beat_of(new_daemon(), services^)


def _both() raises -> Heartbeat:
    """A heartbeat of a daemon that announces `FEATURE` and runs `web` and `db` at 1.0."""
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), String("1.0")))
    services.append(runs(String(DB), String("1.0")))
    return beat_of(_clearer_features(), services^)


def _refused(mut rig: Rig, node: String, service: String) raises -> Int:
    """The refusal of the call, as its number."""
    try:
        _ = call_clear_record(rig, node, service)
    except refused:
        return Int(refused.refusal.value)
    raise Error("the call was accepted")


def _nothing(order: Optional[Order]) -> Bool:
    return not Bool(order)


# Proves: a host whose daemon did not announce `clear-record-v1` in its last heartbeat is refused `daemon_too_old`; nothing is
# audited; and nothing is ordered, not at its next typed heartbeat and not after its daemon later announces the feature,
# because nothing was queued. A host whose daemon announced it and then a heartbeat without it is refused too: the last
# heartbeat decides.
# Catches: a refusal that queues the order all the same (sent once the daemon can read it, or at once to a daemon that cannot),
# that writes the audit line, that is answered with another token, or a feature read from any heartbeat but the last.
def test_clear_record_is_refused_daemon_too_old_and_nothing_is_ordered() raises:
    """A clear record is refused `daemon_too_old` and nothing is ordered."""
    var rig = web_rig()
    assert_true(ask(rig, String("d1"), String("daemon"), _daemon(String("1.0"))) == ServiceReply.nothing())
    var before = len(rig.core.ops.audit_after(0))

    assert_equal(_refused(rig, String("d1"), String(WEB)), HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD)
    assert_equal(len(rig.core.ops.audit_after(0)), before)
    var first = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("1.0")))
    assert_true(first.reply == ServiceReply.nothing())
    assert_true(_nothing(first.order))
    var second = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("1.0")))
    assert_true(second.reply == ServiceReply.nothing())
    assert_true(_nothing(second.order))  # nothing waited for a daemon that can read it

    # The daemon announced the feature in the heartbeat before; its last one does not.
    var third = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("1.0")))
    assert_true(_nothing(third.order))
    assert_equal(_refused(rig, String("d1"), String(WEB)), HostsRefusal.HOSTS_REFUSAL_DAEMON_TOO_OLD)
    assert_equal(len(rig.core.ops.audit_after(0)), before)


# Proves: to a daemon that announced `clear-record-v1`, the call answers the order id `clear-record-<seq>` of its
# `record_cleared` entry (by the operator's token, naming the host and the service, with no reason); the JSON heartbeat never
# carries the order; the next typed heartbeat carries it once, as the `clear_record` case of `Order` with the try 1; the
# heartbeat after carries nothing. A second call while the order waits answers the same id and audits nothing more; a call
# after it was sent orders again, with its own entry and id. The order takes no update slot: the host behind is still ordered.
# Catches: an order sent on every heartbeat or twice, sent before the audit line names it, with an id that is not its entry's,
# lost to a JSON heartbeat, queued twice with two ids, a repeat audited, or an order that holds the update slot.
def test_clear_record_is_ordered_once_to_a_daemon_that_announced_it() raises:
    """A clear record is ordered once to a daemon that announced it."""
    var rig = web_rig()
    assert_true(ask(rig, String("d1"), String("daemon"), _clearer(String("2.0"))) == ServiceReply.nothing())
    assert_true(ask(rig, String("d2"), String("daemon"), _daemon(String("1.0"))) == ServiceReply.nothing())
    set_plain(rig, String(WEB), String("2.0"), 1)

    var made = call_clear_record(rig, String("d1"), String(WEB))
    var lines = entries(rig, String("record_cleared"))
    assert_equal(len(lines), 1)
    assert_equal(made, order_id(lines[0].seq))
    assert_equal(made, String("clear-record-", lines[0].seq))
    assert_equal(lines[0].by, "operator")
    assert_equal(lines[0].node_id.value(), "d1")
    assert_equal(lines[0].service.value(), String(WEB))
    assert_false(Bool(lines[0].reason))

    assert_equal(call_clear_record(rig, String("d1"), String(WEB)), made)  # the same order
    assert_equal(len(entries(rig, String("record_cleared"))), 1)  # a repeat is not audited

    # The JSON route has nowhere to put an order: it waits for a typed heartbeat.
    assert_true(ask_json(rig, String("d1"), String("daemon"), _clearer(String("2.0"))) == ServiceReply.nothing())
    var sent = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("2.0")))
    assert_true(sent.reply == ServiceReply.nothing())
    assert_true(Bool(sent.order))
    assert_equal(sent.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(sent.order.value().service, String(WEB))
    assert_equal(sent.order.value().order_id, made)
    assert_equal(sent.order.value().order_try, 1)
    var once = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("2.0")))
    assert_true(_nothing(once.order))  # sent once
    var wire = sent.order.value().to_proto()
    assert_equal(wire.order_id, made)
    assert_equal(wire.try_, 1)
    assert_equal(wire.clear_record.value().service, String(WEB))

    # The order took no slot: the host behind is still ordered.
    assert_true(
        ask(rig, String("d2"), String("daemon"), _daemon(String("1.0")))
        == ServiceReply.update(Optional[String](String(WEB)), version("2.0"))
    )

    # Asked again once sent: a new order, with its own entry.
    var again = call_clear_record(rig, String("d1"), String(WEB))
    var both = entries(rig, String("record_cleared"))
    assert_equal(len(both), 2)
    assert_equal(again, order_id(both[1].seq))
    assert_true(again != made)
    var last = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("2.0")))
    assert_equal(last.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(last.order.value().order_id, again)


# Proves: an order queued while the daemon announced the feature waits, unsent, through a heartbeat of the host without it, and
# goes at the next heartbeat with it; an `abort` queued for the same host goes first and the `clear_record` at the heartbeat
# after; two services' orders go one per heartbeat, by service name.
# Catches: an order sent to a daemon that no longer announces the feature, lost when it cannot be sent, an `abort` held behind
# it, or two orders in one answer.
def test_a_queued_clear_record_waits_for_a_daemon_that_announces_it_and_after_an_abort() raises:
    """A queued clear record waits for a daemon that announces it and goes after an abort."""
    var rig = web_rig()
    assert_true(ask(rig, String("d1"), String("daemon"), _both()) == ServiceReply.nothing())

    var web = call_clear_record(rig, String("d1"), String(WEB))
    var db = call_clear_record(rig, String("d1"), String(DB))
    queue_abort(rig, String("d1"), String(WEB), String("abort-1"))

    var aborted = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("1.0")))
    assert_true(Bool(aborted.order))
    assert_equal(aborted.order.value().kind, Order.ABORT)
    var held = ask_typed(rig, String("d1"), String("daemon"), _daemon(String("1.0")))
    assert_true(held.reply == ServiceReply.nothing())
    assert_true(_nothing(held.order))  # not to a daemon without the feature
    var first = ask_typed(rig, String("d1"), String("daemon"), _both())
    var second = ask_typed(rig, String("d1"), String("daemon"), _both())
    assert_equal(first.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(first.order.value().service, String(DB))
    assert_equal(first.order.value().order_id, db)
    assert_equal(second.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(second.order.value().service, String(WEB))
    assert_equal(second.order.value().order_id, web)
    var none = ask_typed(rig, String("d1"), String("daemon"), _both())
    assert_true(none.reply == ServiceReply.nothing())
    assert_true(_nothing(none.order))


# Proves: a host never heard from is `unknown_host`, a service the coordinator does not manage `unknown_service`, a node id
# that is no host id `invalid_request`; each audits nothing and orders nothing. (The callers that are not the operator are
# refused `forbidden` and `unauthorized` at function level, in test_clear_record.mojo.)
# Catches: an order queued for a host nobody heard from or a service nobody runs, a malformed id accepted, or a refusal that
# audits.
def test_clear_record_refuses_an_unknown_host_service_or_id_and_other_callers() raises:
    """A clear record refuses an unknown host, service or id."""
    var rig = web_rig()
    assert_true(ask(rig, String("d1"), String("daemon"), _clearer(String("1.0"))) == ServiceReply.nothing())
    var before = len(rig.core.ops.audit_after(0))

    assert_equal(_refused(rig, String("d9"), String(WEB)), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(_refused(rig, String("d1"), String("nope")), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("D1"))
    bad.append(String("-d1"))
    bad.append(String("d_1"))
    for i in range(len(bad)):
        assert_equal(_refused(rig, bad[i], String(WEB)), HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(len(rig.core.ops.audit_after(0)), before)
    var after = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("1.0")))
    assert_true(after.reply == ServiceReply.nothing())
    assert_true(_nothing(after.order))  # nothing is ordered


# Proves: with an ops store that cannot be written the call is refused `store_failed`, and with an audit file that takes no
# lines `audit_unavailable`; in each case nothing is ordered, and once the audit file takes lines again the same call orders.
# Catches: an order queued before its audit line is written (sent with no `record_cleared` entry naming it), or a failed write
# answered as an accepted order.
def test_clear_record_whose_audit_line_cannot_be_written_orders_nothing() raises:
    """A clear record whose audit line cannot be written orders nothing."""
    var rig = web_rig()
    assert_true(ask(rig, String("d1"), String("daemon"), _clearer(String("1.0"))) == ServiceReply.nothing())
    rig.fake.fail()
    assert_equal(_refused(rig, String("d1"), String(WEB)), HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    var first = ask_typed(rig, String("d1"), String("daemon"), _clearer(String("1.0")))
    assert_true(first.reply == ServiceReply.nothing())
    assert_true(_nothing(first.order))
    rig.fake.heal()

    var down = web_rig()
    assert_true(ask(down, String("d1"), String("daemon"), _both()) == ServiceReply.nothing())
    down.fake.refuse_lines(audit_failure())
    assert_equal(_refused(down, String("d1"), String(WEB)), HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    # `web` 2.0 is desired here, so the reply may be the gate's update; no operator's order.
    assert_true(_nothing(ask_typed(down, String("d1"), String("daemon"), _both()).order))
    down.fake.heal()
    var made = call_clear_record(down, String("d1"), String(WEB))
    var sent = ask_typed(down, String("d1"), String("daemon"), _both())
    assert_equal(sent.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(sent.order.value().order_id, made)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
