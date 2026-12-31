# =============================================================================
# test_retry.mojo -- `Hosts.Retry`: an operator lets a host be ordered again a version it failed.
# =============================================================================
#
# New behaviour tests of crates/hostkeeper-coordinator/src/retry.rs, over the ops store on the fake backend and the fleet
# state: the refusals in the order the call makes them, the report set aside after its `retry` audit line is written, the
# second call that answers again and writes nothing, and a write that fails (`store_failed`, `audit_unavailable`), which sets
# nothing aside.
#
# Not ported: retry_tests.rs and group_retry_tests.rs drive the call through the coordinator's rig and the gRPC response
# (`grpc::report::update_result`), and the host-group and plan-position cases need the coordinator; the call here takes the
# package the request names, which the coordinator resolves, and answers the report.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.operator import HostsRefusal
from hostkeeper_wire import Platform, UpdateResult

from hostkeeper_coordinator_store.fake import Fake, audit_failure
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake

from hostkeeper_decide.consts import QUIET_START
from hostkeeper_decide.host import Node
from hostkeeper_decide.testing import id, role

from hostkeeper_coordinator_fleet.caller import Caller, Operator, TokenName
from hostkeeper_coordinator_fleet.fleet_state import FleetState
from hostkeeper_coordinator_fleet.retry import HostsRefused, RetryAnswer, retry
from hostkeeper_coordinator_fleet.testing import WEB, failed, web_beat


def _ana() raises -> Caller:
    return Caller.of_operator(Operator.with_token(TokenName.parse("ana"), TokenName.parse("laptop")))


def _failing_state() raises -> FleetState:
    """A fleet that heard `d1`, which failed the update of `web` to 2.0 at the try 1."""
    var state = FleetState(0, QUIET_START)
    state.note_node(id("d1"), Node(String("daemon"), Platform.LINUX_X86_64, 1))
    state.record_in(String(WEB), id("d1"), role("daemon"), web_beat(Optional[UpdateResult](failed(1)), False), 1)
    return state^


def _refused(
    store: OpsStore[Fake], mut state: FleetState, caller: Caller, node: String, package: Optional[String]
) raises -> Int:
    """The value of the refusal the call is answered with; -1 when it was made."""
    try:
        _ = retry(store, state, caller, node, package)
    except refused:
        return refused.value
    return -1


# Proves: a CI token is refused `forbidden` and no token `unauthorized`, a node id that is no host id `invalid_request`, an
# unnamed package `unknown_service`, a host the coordinator never heard `unknown_host`, and a host with no failed report
# `nothing_to_retry`, each before anything is written or set aside.
# Catches: a refusal made after a write, or in another order than the Rust makes them (the node id is read before the
# service is found, and the host before its report).
def test_each_refusal_is_made_in_its_order_before_anything_is_written() raises:
    """Each refusal is made in its order before anything is written."""
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var state = _failing_state()
    var web = Optional[String](String(WEB))
    assert_equal(_refused(store, state, Caller.ci(), "d1", web), HostsRefusal.HOSTS_REFUSAL_FORBIDDEN)
    assert_equal(_refused(store, state, Caller.anonymous(), "d1", web), HostsRefusal.HOSTS_REFUSAL_UNAUTHORIZED)
    assert_equal(_refused(store, state, _ana(), "Not A Host", web), HostsRefusal.HOSTS_REFUSAL_INVALID_REQUEST)
    assert_equal(_refused(store, state, _ana(), "d1", Optional[String]()), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_SERVICE)
    assert_equal(_refused(store, state, _ana(), "d9", web), HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    var quiet = FleetState(0, QUIET_START)
    quiet.note_node(id("d1"), Node(String("daemon"), Platform.LINUX_X86_64, 1))
    quiet.record_in(String(WEB), id("d1"), role("daemon"), web_beat(Optional[UpdateResult](), False), 1)
    assert_equal(_refused(store, quiet, _ana(), "d1", web), HostsRefusal.HOSTS_REFUSAL_NOTHING_TO_RETRY)
    assert_equal(fake.commits(), 0)
    assert_equal(len(fake.audit()), 0)
    assert_false(Bool(state.set_aside_of(String(WEB), id("d1"))))


# Proves: the call writes its `retry` line (the operator's name, the API token it called with, the service and the host)
# and sets the report aside, answering the report and the entry.
# Catches: a report set aside before its audit line is written, a line under the API token's name, and an answer that lacks
# the entry.
def test_a_retry_is_audited_then_sets_the_report_aside() raises:
    """A retry is audited, then sets the report aside."""
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var state = _failing_state()
    var answer = retry(store, state, _ana(), "d1", Optional[String](String(WEB)))
    assert_true(answer.set_aside == failed(1))
    var entry = answer.entry.value().copy()
    assert_equal(entry.action, "retry")
    assert_equal(entry.by, "ana")
    assert_equal(entry.api_token.value(), "laptop")
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.node_id.value(), "d1")
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].action, "retry")
    assert_true(Bool(state.set_aside_of(String(WEB), id("d1"))))


# Proves: a second call while the report is set aside answers the report again, with no entry, and writes nothing.
# Catches: a second audit line for one retry, and a second call refused `nothing_to_retry`.
def test_a_second_retry_answers_again_and_writes_nothing() raises:
    """A second retry answers again and writes nothing."""
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var state = _failing_state()
    _ = retry(store, state, _ana(), "d1", Optional[String](String(WEB)))
    var again = retry(store, state, _ana(), "d1", Optional[String](String(WEB)))
    assert_true(again.set_aside == failed(1))
    assert_false(Bool(again.entry))
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.commits(), 1)


# Proves: a write that fails is refused `store_failed`, one whose audit line cannot be appended `audit_unavailable`, and
# neither sets the report aside; the call made again once the store is back succeeds.
# Catches: a report set aside though the line was not written, and the two failures answered alike.
def test_a_write_that_fails_sets_nothing_aside() raises:
    """A write that fails sets nothing aside."""
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var state = _failing_state()
    var web = Optional[String](String(WEB))
    fake.fail()
    assert_equal(_refused(store, state, _ana(), "d1", web), HostsRefusal.HOSTS_REFUSAL_STORE_FAILED)
    assert_false(Bool(state.set_aside_of(String(WEB), id("d1"))))
    fake.heal()
    fake.refuse(audit_failure())
    assert_equal(_refused(store, state, _ana(), "d1", web), HostsRefusal.HOSTS_REFUSAL_AUDIT_UNAVAILABLE)
    assert_false(Bool(state.set_aside_of(String(WEB), id("d1"))))
    fake.heal()
    assert_equal(_refused(store, state, _ana(), "d1", web), -1)
    assert_true(Bool(state.set_aside_of(String(WEB), id("d1"))))


def test_a_refusal_writes_its_value_and_reads_it_back() raises:
    """A refusal is its value and reads back as the proto enum."""
    var refused = HostsRefused(HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(refused.refusal().value, HostsRefusal.HOSTS_REFUSAL_UNKNOWN_HOST)
    assert_equal(String(refused), "HostsRefusal(5)")
    assert_true(refused == HostsRefused(5))
    assert_true(refused != HostsRefused(6))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
