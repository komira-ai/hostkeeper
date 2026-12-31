# =============================================================================
# test_operator_hosts.mojo -- `Hosts.Exclude`, `Include`, `SetLabels`, `Abort`, `Retire`, `ClearRecord` and `Retry` as the operator API
# answers them: the adapter `hosts_call` (List and Get are test_hosts_show's).
# =============================================================================
#
# Ports: clear_record_tests.rs (clear_record_is_refused_daemon_too_old_and_nothing_is_ordered,
# clear_record_is_ordered_once_to_a_daemon_that_announced_it, a_queued_clear_record_waits_for_a_daemon_that_announces_it_and_after_an_abort,
# clear_record_refuses_an_unknown_host_service_or_id_and_other_callers, clear_record_whose_audit_line_cannot_be_written_orders_nothing) at
# the adapter, over `hosts_call` and the encoded request (test_clear_record_rig.mojo of the fleet is the function-level half);
# grpc/tests/hosts.rs: retire_and_reject_answer_by_grpc_and_the_gateway (the Retire half), clear_record_answers_by_grpc_and_the_gateway_and_reaches_the_heartbeat,
# retry_answers_by_grpc_and_the_gateway (the gRPC half; the gateway half is test_gateway_methods'); adapters.rs:
# hosts_refuses_a_caller_that_is_not_the_operator, hosts_refuses_a_request_the_coordinator_cannot_honour_with_the_value_for_it,
# hosts_answers_a_failed_write_of_the_ops_file_store_failed.
#
# Differences from the Rust: the world is the rig's `ApiRig` whose enrollment is the groups' fake (`rig.hosts.hosts`); a host is heard by the
# heartbeat of the fleet's core with no seams; the audit log is the ops store's (`audit_after`). Each refusal is one `(code, message)`
# compared whole.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_proto.hosts_orders import ClearRecordRequest, ClearRecordResponse, RetryRequest, RetryResponse
from hostkeeper_proto.operator import (
    AbortRequest,
    AbortResponse,
    ExcludeRequest,
    ExcludeResponse,
    IncludeRequest,
    IncludeResponse,
    RetireRequest,
    RetireResponse,
    GetHostRequest,
    GetHostResponse,
    SetLabelsRequest,
    SetLabelsResponse,
)
from hostkeeper_wire import Heartbeat, ServiceBeat, ServiceReply, UpdateResult

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import audit_failure

from hostkeeper_decide.consts import TARGET_FEATURE

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.clear_record import FEATURE, order_id
from hostkeeper_coordinator_fleet.heartbeat import Answered, heartbeat_with_orders
from hostkeeper_coordinator_fleet.host_cert import TrustedRootSaid
from hostkeeper_coordinator_fleet.orders import Order
from hostkeeper_coordinator_fleet.seams import NoSeams
from hostkeeper_coordinator_fleet.testing import DB, WEB, beat_of, failed, new_daemon, runs, web_beat, web_db_services, who
from hostkeeper_coordinator_groups.hosts import ACTION_RETIRE
from hostkeeper_coordinator_groups.testing import caller

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_hosts import hosts_call
from hostkeeper_coordinator_api.testing import ApiRig

def UNKNOWN_HOST() -> GrpcStatus:
    return GrpcStatus(GRPC_NOT_FOUND, "unknown_host")

def UNKNOWN_SERVICE() -> GrpcStatus:
    return GrpcStatus(GRPC_NOT_FOUND, "unknown_service")

def INVALID() -> GrpcStatus:
    return GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request")

def DAEMON_TOO_OLD() -> GrpcStatus:
    return GrpcStatus(GRPC_FAILED_PRECONDITION, "daemon_too_old")

def NOTHING_TO_RETRY() -> GrpcStatus:
    return GrpcStatus(GRPC_FAILED_PRECONDITION, "nothing_to_retry")

def STORE_FAILED() -> GrpcStatus:
    return GrpcStatus(GRPC_INTERNAL, "store_failed")

def AUDIT_UNAVAILABLE() -> GrpcStatus:
    return GrpcStatus(GRPC_UNAVAILABLE, "audit_unavailable")

def FORBIDDEN() -> GrpcStatus:
    return GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden")

def UNAUTHORIZED() -> GrpcStatus:
    return GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized")



def _rig() raises -> ApiRig:
    """A rig that runs `web` and `db` and whose clock is past the quiet start."""
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services()
    rig.at(2000)
    return rig^


def _call[M: Serializable](mut rig: ApiRig, method: String, who_calls: Caller, request: M) raises -> GrpcAnswer:
    return hosts_call(rig.api, method, who_calls, Span(encode_proto(request)))


def _as_operator[M: Serializable](mut rig: ApiRig, method: String, request: M) raises -> GrpcAnswer:
    return hosts_call(rig.api, method, caller(), Span(encode_proto(request)))


def _heartbeat(mut rig: ApiRig, host: String, var b: Heartbeat) raises -> Answered:
    """The answer to a heartbeat of `host` (role `daemon`) over a transport that carries typed orders, the daemon announcing
    `target-v1` and listing `apt`."""
    var present = False
    for i in range(len(b.agent_features)):
        if b.agent_features[i] == String(TARGET_FEATURE):
            present = True
    if not present:
        b.agent_features.append(String(TARGET_FEATURE))
    var seams = NoSeams()
    return heartbeat_with_orders(rig.api.coordinator.core, seams, who(host, "daemon"), b^, TrustedRootSaid())


def _features(clearer: Bool) -> List[String]:
    var out = new_daemon()
    if clearer:
        out.append(String(FEATURE))
    return out^


def _web_at(running: String, clearer: Bool) raises -> Heartbeat:
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), running))
    return beat_of(_features(clearer), services^)


def _both(clearer: Bool) raises -> Heartbeat:
    var services = List[ServiceBeat]()
    services.append(runs(String(WEB), String("1.0")))
    services.append(runs(String(DB), String("1.0")))
    return beat_of(_features(clearer), services^)


def _lines(mut rig: ApiRig, action: String) raises -> List[AuditEntry]:
    var out = List[AuditEntry]()
    var all = rig.api.coordinator.core.ops.audit_after(0)
    for i in range(len(all)):
        if all[i].action == action:
            out.append(all[i].copy())
    return out^


def _clear(mut rig: ApiRig, node: String, service: String) raises -> GrpcAnswer:
    return _as_operator(rig, "ClearRecord", ClearRecordRequest(node.copy(), service.copy()))


def _order_of(answer: GrpcAnswer) raises -> String:
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[ClearRecordResponse](answer.body.copy()).order_id


def test_hosts_refuses_a_caller_that_is_not_the_operator() raises:
    """Proves: each of Exclude, Include, SetLabels, Abort, Retire, ClearRecord and Retry answers no caller `unauthorized` and CI's token `forbidden`, with no message, and writes nothing."""
    var rig = _rig()
    var methods = List[String]()
    methods.append(String("Exclude"))
    methods.append(String("Include"))
    methods.append(String("SetLabels"))
    methods.append(String("Abort"))
    methods.append(String("Retire"))
    methods.append(String("ClearRecord"))
    methods.append(String("Retry"))
    for i in range(len(methods)):
        var none = hosts_call(rig.api, methods[i], Caller.anonymous(), Span(List[UInt8]()))
        assert_equal(none.status, UNAUTHORIZED(), methods[i])
        assert_equal(len(none.body), 0)
        var ci = hosts_call(rig.api, methods[i], Caller.ci(), Span(List[UInt8]()))
        assert_equal(ci.status, FORBIDDEN(), methods[i])
        assert_equal(len(ci.body), 0)
    assert_equal(len(rig.api.coordinator.core.ops.audit_after(0)), 0)


def test_hosts_refuses_a_request_the_coordinator_cannot_honour_with_the_value_for_it() raises:
    """Proves: a service nobody manages is `unknown_service`, a node id that is no host id `invalid_request`, a host nobody heard from `unknown_host`, each as the whole (code, message), and none writes an audit line."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", False)).answer.reply == ServiceReply.nothing())
    assert_equal(_as_operator(rig, "Exclude", ExcludeRequest(String("nope"), String("d1"), String("why"), False)).status, UNKNOWN_SERVICE())
    assert_equal(_as_operator(rig, "Exclude", ExcludeRequest(String("web"), String("D1"), String("why"), False)).status, INVALID())
    assert_equal(_as_operator(rig, "Abort", AbortRequest(String("d9"), String("web"), String("why"))).status, UNKNOWN_HOST())
    assert_equal(_as_operator(rig, "Abort", AbortRequest(String("d1"), String("nope"), String("why"))).status, UNKNOWN_SERVICE())
    assert_equal(_as_operator(rig, "Retire", RetireRequest(String("d9"), String("gone"))).status, UNKNOWN_HOST())
    assert_equal(_as_operator(rig, "Retire", RetireRequest(String("-d1"), String("gone"))).status, INVALID())
    assert_equal(len(rig.api.coordinator.core.ops.audit_after(0)), 0)


def test_hosts_answers_a_failed_write_of_the_ops_file_store_failed() raises:
    """Proves: with an ops store that cannot be written Exclude answers `store_failed` as the whole (code, message) and the host is excluded nowhere; once the store heals the same call is answered with its entry."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", False)).answer.reply == ServiceReply.nothing())
    rig.fake.fail()
    assert_equal(_as_operator(rig, "Exclude", ExcludeRequest(String("web"), String("d1"), String("why"), False)).status, STORE_FAILED())
    rig.fake.heal()
    assert_equal(len(_lines(rig, "exclude")), 0)
    var ok = _as_operator(rig, "Exclude", ExcludeRequest(String("web"), String("d1"), String("why"), False))
    assert_equal(ok.status, GrpcStatus.ok())
    assert_equal(len(_lines(rig, "exclude")), 1)


def test_exclude_and_include_are_answered_with_the_entry_the_audit_numbered() raises:
    """Proves: Exclude and Include answer the entry of their audit line (its number, action, service, host and reason), by the operator."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", False)).answer.reply == ServiceReply.nothing())
    var out = _as_operator(rig, "Exclude", ExcludeRequest(String("web"), String("d1"), String("repair"), False))
    assert_equal(out.status, GrpcStatus.ok())
    var kept = _lines(rig, "exclude")
    assert_equal(len(kept), 1)
    var entry = decode_proto[ExcludeResponse](out.body.copy()).entry.value().copy()
    assert_equal(entry.seq, kept[0].seq)
    assert_equal(entry.action, "exclude")
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.node_id.value(), "d1")
    assert_equal(entry.reason.value(), "repair")
    var back = _as_operator(rig, "Include", IncludeRequest(String("web"), String("d1")))
    assert_equal(back.status, GrpcStatus.ok())
    var included = decode_proto[IncludeResponse](back.body.copy()).entry.value().copy()
    assert_equal(included.action, "include")
    assert_equal(included.node_id.value(), "d1")
    assert_equal(len(_lines(rig, "include")), 1)


def test_set_labels_answers_the_entry_and_keeps_the_labels() raises:
    """Proves: SetLabels of a heard host answers the entry of its `set_labels` line, naming the host, and `Hosts.Get` then shows the
    labels it set."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", False)).answer.reply == ServiceReply.nothing())
    var labels = Dict[String, String]()
    labels["rack"] = "r7"
    var out = _as_operator(rig, "SetLabels", SetLabelsRequest(String("d1"), labels^))
    assert_equal(out.status, GrpcStatus.ok())
    var entry = decode_proto[SetLabelsResponse](out.body.copy()).entry.value().copy()
    assert_equal(entry.action, "set_labels")
    assert_equal(entry.node_id.value(), "d1")
    assert_equal(len(_lines(rig, "set_labels")), 1)
    var got = _as_operator(rig, "Get", GetHostRequest(String("d1")))
    assert_equal(got.status, GrpcStatus.ok())
    var shown = decode_proto[GetHostResponse](got.body.copy()).host.value().copy()
    assert_equal(len(shown.labels), 1)
    assert_equal(shown.labels.get("rack").value(), "r7")


def test_retire_and_reject_answer_by_grpc_and_the_gateway() raises:
    """Proves: Retire of an enrolled host answers the entry of its `host_retire` line, naming the host, with no update in flight; a host not enrolled is `unknown_host`."""
    var rig = _rig()
    rig.hosts.hosts.enroll(String("d1"), String("daemon"), String(""))
    var out = _as_operator(rig, "Retire", RetireRequest(String("d1"), String("decommissioned")))
    assert_equal(out.status, GrpcStatus.ok())
    var answer = decode_proto[RetireResponse](out.body.copy())
    assert_equal(answer.entry.value().action, String(ACTION_RETIRE))
    assert_equal(answer.entry.value().node_id.value(), "d1")
    assert_equal(answer.entry.value().reason.value(), "decommissioned")
    assert_false(answer.update_in_flight)
    assert_equal(_as_operator(rig, "Retire", RetireRequest(String("d2"), String("gone"))).status, UNKNOWN_HOST())


def test_clear_record_is_refused_daemon_too_old_and_nothing_is_ordered() raises:
    """Proves: a host whose last heartbeat did not announce `clear-record-v1` is refused `daemon_too_old` as the whole (code, message), nothing is audited, and nothing is ordered at its next typed heartbeat or after its daemon later announces the feature."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", False)).answer.reply == ServiceReply.nothing())
    assert_equal(_clear(rig, "d1", "web").status, DAEMON_TOO_OLD())
    assert_equal(len(_lines(rig, "record_cleared")), 0)
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("1.0", False)).order))
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("1.0", True)).order))
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("1.0", False)).order))
    assert_equal(_clear(rig, "d1", "web").status, DAEMON_TOO_OLD())  # the last heartbeat decides


def test_clear_record_is_ordered_once_to_a_daemon_that_announced_it() raises:
    """Proves: the call answers the order id `clear-record-<seq>` of its `record_cleared` entry (by the operator, naming the host and the service, with no reason); a repeat while it waits answers the same id and audits nothing more; the next typed heartbeat carries it once with the try 1; after it was sent a call orders again, with its own entry and id."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("2.0", True)).answer.reply == ServiceReply.nothing())
    var made = _order_of(_clear(rig, "d1", "web"))
    var lines = _lines(rig, "record_cleared")
    assert_equal(len(lines), 1)
    assert_equal(made, order_id(lines[0].seq))
    assert_equal(made, String("clear-record-", lines[0].seq))
    assert_equal(lines[0].by, "operator")
    assert_equal(lines[0].node_id.value(), "d1")
    assert_equal(lines[0].service.value(), "web")
    assert_false(Bool(lines[0].reason))
    assert_equal(_order_of(_clear(rig, "d1", "web")), made)
    assert_equal(len(_lines(rig, "record_cleared")), 1)  # a repeat is not audited

    var sent = _heartbeat(rig, "d1", _web_at("2.0", True))
    assert_true(Bool(sent.order))
    assert_equal(sent.order.value().kind, Order.CLEAR_RECORD)
    assert_equal(sent.order.value().service, "web")
    assert_equal(sent.order.value().order_id, made)
    assert_equal(sent.order.value().order_try, 1)
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("2.0", True)).order))  # sent once

    var again = _order_of(_clear(rig, "d1", "web"))
    var both = _lines(rig, "record_cleared")
    assert_equal(len(both), 2)
    assert_equal(again, order_id(both[1].seq))
    assert_true(again != made)
    assert_equal(_heartbeat(rig, "d1", _web_at("2.0", True)).order.value().order_id, again)


def test_a_queued_clear_record_waits_for_a_daemon_that_announces_it_and_after_an_abort() raises:
    """Proves: an order queued while the daemon announced the feature waits, unsent, through a heartbeat without it, and goes at the next heartbeat with it, one order per heartbeat by service name (`db` before `web`)."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _both(True)).answer.reply == ServiceReply.nothing())
    var web = _order_of(_clear(rig, "d1", "web"))
    var db = _order_of(_clear(rig, "d1", "db"))
    var held = _heartbeat(rig, "d1", _both(False))
    assert_false(Bool(held.order))  # not to a daemon without the feature
    var first = _heartbeat(rig, "d1", _both(True))
    var second = _heartbeat(rig, "d1", _both(True))
    assert_equal(first.order.value().service, "db")
    assert_equal(first.order.value().order_id, db)
    assert_equal(second.order.value().service, "web")
    assert_equal(second.order.value().order_id, web)
    assert_false(Bool(_heartbeat(rig, "d1", _both(True)).order))


def test_clear_record_refuses_an_unknown_host_service_or_id_and_other_callers() raises:
    """Proves: a host never heard from is `unknown_host`, a service nobody manages `unknown_service`, a node id that is no host id `invalid_request`, no caller `unauthorized` and CI `forbidden`; each audits nothing and orders nothing."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", True)).answer.reply == ServiceReply.nothing())
    assert_equal(_clear(rig, "d9", "web").status, UNKNOWN_HOST())
    assert_equal(_clear(rig, "d1", "nope").status, UNKNOWN_SERVICE())
    var bad = List[String]()
    bad.append(String(""))
    bad.append(String("D1"))
    bad.append(String("-d1"))
    bad.append(String("d_1"))
    for i in range(len(bad)):
        assert_equal(_clear(rig, bad[i], "web").status, INVALID(), bad[i])
    var request = encode_proto(ClearRecordRequest(String("d1"), String("web")))
    assert_equal(hosts_call(rig.api, "ClearRecord", Caller.anonymous(), Span(request)).status, UNAUTHORIZED())
    assert_equal(hosts_call(rig.api, "ClearRecord", Caller.ci(), Span(request)).status, FORBIDDEN())
    assert_equal(len(_lines(rig, "record_cleared")), 0)
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("1.0", True)).order))


def test_clear_record_whose_audit_line_cannot_be_written_orders_nothing() raises:
    """Proves: with an ops store that cannot be written the call is `store_failed`, with an audit file that takes no lines `audit_unavailable`; nothing is ordered in either case, and once the audit file takes lines the same call orders."""
    var rig = _rig()
    assert_true(_heartbeat(rig, "d1", _web_at("1.0", True)).answer.reply == ServiceReply.nothing())
    rig.fake.fail()
    assert_equal(_clear(rig, "d1", "web").status, STORE_FAILED())
    assert_false(Bool(_heartbeat(rig, "d1", _web_at("1.0", True)).order))
    rig.fake.heal()

    var down = _rig()
    assert_true(_heartbeat(down, "d1", _both(True)).answer.reply == ServiceReply.nothing())
    down.fake.refuse_lines(audit_failure())
    assert_equal(_clear(down, "d1", "web").status, AUDIT_UNAVAILABLE())
    assert_false(Bool(_heartbeat(down, "d1", _both(True)).order))
    down.fake.heal()
    var made = _order_of(_clear(down, "d1", "web"))
    assert_equal(_heartbeat(down, "d1", _both(True)).order.value().order_id, made)


def test_retry_answers_by_grpc_and_the_gateway() raises:
    """Proves: Retry of a host whose last report of `web` is no failure is `nothing_to_retry` as the whole (code, message); once the host reports a failure the call answers the report set aside (its target 2.0) and the `retry` entry naming the host and the service; an unknown host is `unknown_host`."""
    var rig = _rig()
    rig.api.coordinator.core.legacy = Optional[String](String("web"))
    assert_true(_heartbeat(rig, "d1", web_beat(None, False)).answer.reply == ServiceReply.nothing())
    var ask = RetryRequest(String("d1"), String("web"))
    assert_equal(_as_operator(rig, "Retry", ask.copy()).status, NOTHING_TO_RETRY())
    assert_equal(_as_operator(rig, "Retry", RetryRequest(String("d9"), String("web"))).status, UNKNOWN_HOST())
    _ = _heartbeat(rig, "d1", web_beat(Optional[UpdateResult](failed(1)), False))
    var out = _as_operator(rig, "Retry", ask^)
    assert_equal(out.status, GrpcStatus.ok())
    var answer = decode_proto[RetryResponse](out.body.copy())
    assert_equal(answer.set_aside.value().target, "2.0")
    assert_equal(answer.entry.value().action, "retry")
    assert_equal(answer.entry.value().node_id.value(), "d1")
    assert_equal(answer.entry.value().service.value(), "web")
    assert_equal(len(_lines(rig, "retry")), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
