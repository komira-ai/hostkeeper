# =============================================================================
# test_operator_audit.mojo -- `Audit.List` as the operator API answers it: the adapter `audit_call` over `Audit.List`.
# =============================================================================
#
# Proves what the adapter of crates/hostkeeper-coordinator/src/grpc/operator.rs (`AuditService`) does and the handler
# (`audit_list` of hostkeeper_coordinator_groups, tested there) does not: the caller the router admitted is judged first, the
# request is read from its protobuf bytes, each refusal is the status of its value in `AuditRefusal` (the code, and the token as
# the message), and the answer is the encoded `ListAuditResponse`.
#
# Ports, from crates/hostkeeper-coordinator/src/grpc/tests:
#   adapters.rs: `services_and_audit_refuse_a_caller_that_is_not_the_operator` (the `Audit` half) and
#                `audit_list_answers_the_entries_made_and_refuses_a_filter_that_is_no_actor`;
#   operator_desired.rs: the `Audit.List` half of `an_operator_set_writes_the_state_ci_would_and_one_audit_entry` (the entry as
#                the operator's, with its time and its token name);
#   host_group_requests.rs: `an_audit_filter_by_host_group_lists_no_entry` (its gRPC half; the gateway half is test_operator_wires).
#
# Differences from the Rust: the Rust tests call a tonic service with the admission the router found; here the adapter takes the
# `Caller` the router (G7's `operator_admit`) made of it. The audit is the fake store's, not a file, so the Rust file-and-line
# time of an entry is the store's `at_unix` of the wall clock the rig drives.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.entry import Actor
from hostkeeper_proto.operator import ListAuditRequest, ListAuditResponse

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_groups.testing import UNIX, caller
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import store_failure
from hostkeeper_coordinator_store.ops_store import Write

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INVALID_ARGUMENT,
    GRPC_INTERNAL,
    GRPC_UNIMPLEMENTED,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_audit import audit_call
from hostkeeper_coordinator_api.testing import ApiRig


def _rig() raises -> ApiRig:
    """A coordinator that manages `web` and `db`, with an empty audit."""
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services()
    return rig^


def _request() -> ListAuditRequest:
    """`Audit.List` with no filter and no limit."""
    return ListAuditRequest(UInt64(0), UInt32(0), None, None, None, None, None, False, None)


def _record(mut rig: ApiRig, by: String, action: String, service: String, node: Optional[String]) raises:
    """One audited change made as `by`, as the handlers of the other services make theirs."""
    var entry = AuditEntry.new(by, action)
    entry.service = Optional[String](service.copy())
    entry.node_id = node.copy()
    var open = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = rig.api.coordinator.core.ops.land(open^, entry^)


def _list(mut rig: ApiRig, who: Caller, request: ListAuditRequest) raises -> GrpcAnswer:
    """`Audit.List` of `request` as `who` over the adapter."""
    return audit_call(rig.api, "List", who, Span(encode_proto(request)))


def _page(mut rig: ApiRig, request: ListAuditRequest) raises -> ListAuditResponse:
    """The page the operator is answered, which must be an OK one."""
    var answer = _list(rig, caller(), request)
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[ListAuditResponse](answer.body.copy())


# Proves: `Audit.List` of no caller is UNAUTHENTICATED `unauthorized` and of CI PERMISSION_DENIED `forbidden`, each with no message
# in the answer, before the request is read (bytes that are no message get the same refusal).
# Catches: a listing of the audit that CI's token may read, or an adapter that reads the request before it knows who asks.
def test_audit_refuses_a_caller_that_is_not_the_operator() raises:
    var rig = _rig()
    _record(rig, "operator", "exclude", "web", Optional[String]("d1"))
    var nobody = _list(rig, Caller.anonymous(), _request())
    assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
    assert_equal(len(nobody.body), 0)
    var by_ci = _list(rig, Caller.ci(), _request())
    assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
    assert_equal(len(by_ci.body), 0)
    var not_a_message: List[UInt8] = [0xFF, 0xFF, 0xFF]
    assert_equal(audit_call(rig.api, "List", Caller.anonymous(), Span(not_a_message)).status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
    assert_equal(audit_call(rig.api, "List", Caller.ci(), Span(not_a_message)).status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))


# Proves: `Audit.List` answers the entries of the changes made, oldest first, with `next_seq` the last entry's, and a filter that is
# no actor token is INVALID_ARGUMENT `invalid_request`.
# Catches: a listing that is newest first, a `next_seq` that is not the last entry's, or a bad filter taken as no filter.
def test_audit_list_answers_the_entries_made_and_refuses_a_filter_that_is_no_actor() raises:
    var rig = _rig()
    _record(rig, "operator", "include", "web", Optional[String]("d1"))
    var listed = _page(rig, _request())
    assert_equal(len(listed.entries), 1)
    assert_equal(listed.entries[0].seq, UInt64(1))
    assert_equal(listed.entries[0].action, "include")
    assert_equal(listed.next_seq, UInt64(1))
    var robot = _request()
    robot.actor = Optional[String]("robot")
    var refused = _list(rig, caller(), robot)
    assert_equal(refused.status, GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request"))
    assert_equal(len(refused.body), 0)


# Proves: an entry of the operator's change is listed as ACTOR_OPERATOR, with its action, its service, the node and the reason it
# was written with, the name of the token it was made under, and the time of its line (the wall clock the stores read).
# Catches: an entry listed under the coordinator's or CI's name, with no time, or without the token name the audit keeps.
def test_an_operators_entry_is_listed_with_its_actor_its_time_and_its_token_name() raises:
    var rig = _rig()
    var entry = AuditEntry.new("operator", "set_desired")
    entry.service = Optional[String]("web")
    entry.reason = Optional[String]("2.0")
    var open = rig.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    _ = rig.api.coordinator.core.ops.land(open^, entry^)
    var listed = _page(rig, _request())
    assert_equal(len(listed.entries), 1)
    var seen = listed.entries[0].copy()
    assert_equal(seen.seq, UInt64(1))
    assert_equal(seen.by.number(), Actor.ACTOR_OPERATOR)
    assert_equal(seen.action, "set_desired")
    assert_equal(seen.service.value(), "web")
    assert_false(Bool(seen.node_id))
    assert_equal(seen.reason.value(), "2.0")
    assert_equal(seen.at_unix.value(), UNIX + 1000)
    assert_equal(seen.by_name.value(), "operator")
    assert_false(Bool(seen.host_group))
    assert_false(Bool(seen.api_token))


# Proves: the `host_group` filter of a coordinator that holds no host group lists no entry, answers `next_seq` as the request's
# `since_seq`, and the same request with no filter lists the entry.
# Catches: a filter ignored, which would list every entry as if each were about the group.
def test_an_audit_filter_by_host_group_lists_no_entry() raises:
    var rig = _rig()
    _record(rig, "operator", "hold", "web", Optional[String]())
    var filtered = _request()
    filtered.host_group = Optional[String]("web")
    var none = _page(rig, filtered)
    assert_equal(len(none.entries), 0)
    assert_equal(none.next_seq, UInt64(0))
    assert_equal(len(_page(rig, _request()).entries), 1)
    var since = _request()
    since.since_seq = 1
    since.host_group = Optional[String]("web")
    assert_equal(_page(rig, since).next_seq, UInt64(1))


# Proves: a limit above 256 lists 256 entries (the cap of the handler reaches the caller), `next_seq` continues the listing, and the
# rest follows with no entry listed twice.
# Catches: an adapter that drops the request's limit or since_seq on the way to the handler.
def test_a_limit_above_256_lists_256_and_since_seq_continues_the_listing() raises:
    var rig = _rig()
    for _ in range(300):
        _record(rig, "operator", "exclude", "web", Optional[String]("d1"))
    var wide = _request()
    wide.limit = 1000
    var first = _page(rig, wide)
    assert_equal(len(first.entries), 256)
    assert_equal(first.next_seq, UInt64(256))
    var next = _request()
    next.since_seq = first.next_seq
    var rest = _page(rig, next)
    assert_equal(len(rest.entries), 44)
    assert_equal(rest.entries[0].seq, UInt64(257))
    assert_equal(rest.next_seq, UInt64(300))


# Proves: an audit that cannot be read is INTERNAL `store_failed` and no page, not an empty page; once the store is mended the
# entries are listed.
# Catches: an unreadable audit answered as "no entries".
def test_an_audit_that_cannot_be_read_is_store_failed() raises:
    var rig = _rig()
    _record(rig, "operator", "exclude", "web", Optional[String]("d1"))
    rig.fake.refuse_reads(store_failure())
    var answer = _list(rig, caller(), _request())
    assert_equal(answer.status, GrpcStatus(GRPC_INTERNAL, "store_failed"))
    assert_equal(len(answer.body), 0)
    rig.fake.heal()
    assert_equal(len(_page(rig, _request()).entries), 1)


# Proves (new: the adapter's own rule, the Rust decodes before the handler): a message that does not decode is INVALID_ARGUMENT
# `invalid_request`, a method `Audit` does not have is UNIMPLEMENTED with no message, and neither writes anything.
# Catches: an adapter that raises out of the dispatch on bytes a client sent, which no refusal enum names.
def test_bytes_that_are_no_message_and_a_method_audit_lacks_are_refused() raises:
    var rig = _rig()
    var not_a_message: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var bad = audit_call(rig.api, "List", caller(), Span(not_a_message))
    assert_equal(bad.status, GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request"))
    var other = audit_call(rig.api, "Nope", caller(), Span(encode_proto(_request())))
    assert_equal(other.status, GrpcStatus(GRPC_UNIMPLEMENTED, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
