# =============================================================================
# test_operator_enrollment.mojo -- the calls of `Enrollment` as the operator API answers them: the adapter `enrollment_call` over a
# coordinator whose enrollment is the real one (`EnrollmentPort` over the enrollment package's in-memory rig), for the pending
# requests (List, Approve, Reject) and the host inventory (AddRecord, ListRecords, RemoveRecord, OpenRecord).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/enrollment.rs (its gRPC half, over the adapter's `Caller` for what tonic's
# `Admitted` is there):
#   every_method_refuses_a_caller_that_is_not_the_operator
#       -> test_every_method_refuses_a_caller_that_is_not_the_operator
#   list_and_approve_answer_what_the_coordinator_answers
#       -> test_list_and_approve_answer_what_the_coordinator_answers
#   a_coordinator_without_enrollment_lists_nothing_and_approves_nothing
#       -> test_a_coordinator_without_enrollment_lists_nothing_and_approves_nothing
#   records_are_added_listed_and_removed_and_each_refusal_has_its_status
#       -> test_records_are_added_listed_and_removed_and_each_refusal_has_its_status
#   a_records_platform_is_added_listed_and_a_mac_platform_is_refused
#       -> test_a_records_platform_is_added_listed_and_a_mac_platform_is_refused
#   open_record_opens_a_window_and_each_refusal_has_its_status
#       -> test_open_record_opens_a_window_and_each_refusal_has_its_status
#
# Differences from the Rust: the Rust compares `List` with the handler's own answer (`c.enrollment_list`); here the adapter's answer is
# checked field by field, since the handler is the enrollment's `Enrolling` call and there is no second route to compare with. A request
# message is built by decoding no bytes (every field at its default) and setting what the test names.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_coordinator_enrollment.ops import MemoryOps
from hostkeeper_coordinator_enrollment.random import FixedRandom
from hostkeeper_coordinator_enrollment.testing import Rig, enroll_request
from hostkeeper_coordinator_fleet.clock import Time
from hostkeeper_coordinator_groups.testing import UNIX, caller
from hostkeeper_coordinator_groups.inventory_match import mark_used
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_store import Write
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_decide.testing import KBF_ENTRY
from hostkeeper_enrollment.memory_records import MemoryRecords
from hostkeeper_enrollment.testing import HostKey, NOW, SettableClock
from hostkeeper_oidc.testing import FakeKeys, SettableClock as CiClock, SpentInMemory
from hostkeeper_proto.agent import Platform as ProtoPlatform
from hostkeeper_proto.enrollment import (
    AddRecordRequest,
    AddRecordResponse,
    ApproveRequest,
    ApproveResponse,
    ListPendingRequest,
    ListPendingResponse,
    ListRecordsRequest,
    ListRecordsResponse,
    OpenRecordRequest,
    OpenRecordResponse,
    RejectRequest,
    RemoveRecordRequest,
    RemoveRecordResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller

from hostkeeper_coordinator_api.api import Api
from hostkeeper_coordinator_api.enrollment_port import EnrollmentPort
from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ALREADY_EXISTS,
    GRPC_FAILED_PRECONDITION,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_enrollment import enrollment_call
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, built_with

comptime Port = EnrollmentPort[MemoryRecords, SettableClock, MemoryOps, FixedRandom]
comptime EnrolledApi = Api[Fake, Port, FakeKeys, SpentInMemory, CiClock]


struct _World(Movable):
    var api: EnrolledApi

    def __init__(out self, var api: EnrolledApi):
        self.api = api^


def _over(var rig: Rig[MemoryRecords]) raises -> _World:
    """An `Api` whose enrollment is the one of `rig` and whose coordinator is the groups' rig's, past its quiet start."""
    var ops = rig.ops.copy()
    var clock = rig.clock.copy()
    var setup = RigSetup()
    setup.services_text = String(KBF_ENTRY)
    setup.legacy = Optional[String]("kbf")
    var time = Time.manual(UNIX)
    time.advance_secs(1000)
    var unix = UnixClock.fixed(UNIX + 1000)
    var api = built_with(Fake(), time, unix, Port(rig.enrollment_copy()), CiClock(setup.ci_now), setup)
    _ = ops^
    _ = clock^
    return _World(api^)


def _world() raises -> _World:
    """A coordinator over an enrollment with no request."""
    return _over(Rig[MemoryRecords].memory())



def _bytes_of_blank() -> List[UInt8]:
    return List[UInt8]()


def _call(mut world: _World, method: String, who: Caller, bytes: List[UInt8]) -> GrpcAnswer:
    return enrollment_call(world.api, method, who, Span(bytes))


def _refused(mut world: _World, method: String, bytes: List[UInt8], code: UInt8, token: String) raises:
    var answer = _call(world, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _ok(mut world: _World, method: String, bytes: List[UInt8]) raises -> List[UInt8]:
    var answer = _call(world, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus.ok())
    return answer.body.copy()


def _add_of(host: String, mac: String) raises -> AddRecordRequest:
    var request = decode_proto[AddRecordRequest](_bytes_of_blank())
    request.host_id = host.copy()
    request.role = String("storage")
    request.data_macs = List[String]()
    request.data_macs.append(mac.copy())
    return request^


def _records(mut world: _World) raises -> ListRecordsResponse:
    var none = decode_proto[ListRecordsRequest](_bytes_of_blank())
    return decode_proto[ListRecordsResponse](_ok(world, "ListRecords", encode_proto(none)))


def _remove_of(host: String) raises -> RemoveRecordRequest:
    var request = decode_proto[RemoveRecordRequest](_bytes_of_blank())
    request.host_id = host.copy()
    request.reason = String("rebuilt")
    return request^


def _approval(key: HostKey, host: String) raises -> ApproveRequest:
    var request = decode_proto[ApproveRequest](_bytes_of_blank())
    request.request_id = key.key_hash().to_hex()
    request.key_sha256 = key.key_hash().to_hex()
    request.host_id = host.copy()
    request.role = String("storage")
    request.services = List[String]()
    request.services.append(String("kbf"))
    return request^


def _open_of(host: String, until: UInt64, secs: UInt64) raises -> OpenRecordRequest:
    var request = decode_proto[OpenRecordRequest](_bytes_of_blank())
    request.host_id = host.copy()
    request.approve_until_unix = until
    request.approve_for_secs = secs
    request.reason = String("ready")
    return request^


# Proves: every method of `Enrollment` refuses a call with no caller `unauthorized` (UNAUTHENTICATED) and a call by CI `forbidden`
# (PERMISSION_DENIED), with no message, whatever its bytes (junk is refused the same, the caller being judged first), and records
# nothing.
# Catches: a method open to CI or to no one, or a request read before the caller is known.
def test_every_method_refuses_a_caller_that_is_not_the_operator() raises:
    var world = _world()
    var key = HostKey.new()
    var reject = decode_proto[RejectRequest](_bytes_of_blank())
    reject.request_id = key.key_hash().to_hex()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var methods = List[String]()
    methods.append(String("List"))
    methods.append(String("Approve"))
    methods.append(String("Reject"))
    methods.append(String("AddRecord"))
    methods.append(String("ListRecords"))
    methods.append(String("RemoveRecord"))
    methods.append(String("OpenRecord"))
    var bodies = List[List[UInt8]]()
    bodies.append(encode_proto(decode_proto[ListPendingRequest](_bytes_of_blank())))
    bodies.append(encode_proto(_approval(key, "s1")))
    bodies.append(encode_proto(reject))
    bodies.append(encode_proto(_add_of("db-1", "0c:c4:7a:00:00:02")))
    bodies.append(encode_proto(decode_proto[ListRecordsRequest](_bytes_of_blank())))
    bodies.append(encode_proto(decode_proto[RemoveRecordRequest](_bytes_of_blank())))
    bodies.append(encode_proto(decode_proto[OpenRecordRequest](_bytes_of_blank())))
    for i in range(len(methods)):
        var nobody = _call(world, methods[i], Caller.anonymous(), bodies[i])
        assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
        assert_equal(len(nobody.body), 0)
        var by_ci = _call(world, methods[i], Caller.ci(), bodies[i])
        assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
        assert_equal(len(by_ci.body), 0)
        assert_equal(_call(world, methods[i], Caller.ci(), junk).status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
    assert_equal(len(_records(world).records), 0)


# Proves: `List` shows the pending request with its request id (the key's hash), `Approve` of it names the host, says the certificate
# comes at `Poll` and answers the audit entry, an approval of a request nobody made is NOT_FOUND `unknown_request`, and a `List` with a
# page token that is none is INVALID_ARGUMENT `invalid_request`.
# Catches: an approval that is not audited, one of a request that does not exist that is answered as success, or a bad page token read
# as the first page.
def test_list_and_approve_answer_what_the_coordinator_answers() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var world = _over(rig^)
    var listed = decode_proto[ListPendingResponse](_ok(world, "List", encode_proto(decode_proto[ListPendingRequest](_bytes_of_blank()))))
    assert_equal(len(listed.requests), 1)
    assert_equal(listed.requests[0].request_id, key.key_hash().to_hex())

    var approved = decode_proto[ApproveResponse](_ok(world, "Approve", encode_proto(_approval(key, "s1"))))
    assert_equal(approved.host_id, "s1")
    assert_true(approved.certificate_issued_at_poll)
    assert_true(Bool(approved.entry), "the approval is audited")

    _refused(world, "Approve", encode_proto(_approval(HostKey.new(), "s2")), GRPC_NOT_FOUND, "unknown_request")
    var paged = decode_proto[ListPendingRequest](_bytes_of_blank())
    paged.limit = 1
    paged.page_token = String("not a token")
    _refused(world, "List", encode_proto(paged), GRPC_INVALID_ARGUMENT, "invalid_request")


# Proves: `Reject` of a pending request answers the audit entry and takes it off the list; a second `Reject` of it is answered as
# success with no entry (crates/hostkeeper-coordinator/src/enrollment/reject.rs: `Ok(None)` for a repeat).
# Catches: a rejection that leaves the request listed, or one that is not audited.
def test_a_pending_request_is_rejected_once() raises:
    var rig = Rig[MemoryRecords].memory()
    var key = HostKey.new()
    _ = rig.enrollment.enroll(enroll_request(key, "machine-1"))
    var world = _over(rig^)
    var reject = decode_proto[RejectRequest](_bytes_of_blank())
    reject.request_id = key.key_hash().to_hex()
    reject.reason = String("not ours")
    var answered = _ok(world, "Reject", encode_proto(reject))
    assert_true(len(answered) > 0, "the answer carries the audit entry")
    var listed = decode_proto[ListPendingResponse](_ok(world, "List", encode_proto(decode_proto[ListPendingRequest](_bytes_of_blank()))))
    assert_equal(len(listed.requests), 0)
    # A repeat is answered as success with no entry (Enrollment::reject returns Ok(None) for a request denied before).
    assert_equal(len(_ok(world, "Reject", encode_proto(reject))), 0)


# Proves: a coordinator with no enrollment (the groups' fake one) lists no pending request (an empty answer) and refuses an approval
# NOT_FOUND `unknown_request`.
# Catches: an adapter that raises where the coordinator has no enrollment.
def test_a_coordinator_without_enrollment_lists_nothing_and_approves_nothing() raises:
    var rig = ApiRig()
    var none = encode_proto(decode_proto[ListPendingRequest](_bytes_of_blank()))
    var listed = enrollment_call(rig.api, "List", caller(), Span(none))
    assert_equal(listed.status, GrpcStatus.ok())
    assert_equal(len(decode_proto[ListPendingResponse](listed.body.copy()).requests), 0)
    var approval = encode_proto(_approval(HostKey.new(), "s1"))
    var approved = enrollment_call(rig.api, "Approve", caller(), Span(approval))
    assert_equal(approved.status, GrpcStatus(GRPC_NOT_FOUND, "unknown_request"))


# Proves: a record is added with its MAC in the one spelling (`0C-C4-7A-00-00-02` is kept as `0c:c4:7a:00:00:02`) and audited, listed,
# refused when added again (ALREADY_EXISTS `record_exists`), when another host id claims its MAC (`record_conflict`), or when the host id
# is none (INVALID_ARGUMENT `invalid_host_id`); a list with a page token that is none is `invalid_request`; and a record is removed,
# audited, after which a second removal is NOT_FOUND `no_record`.
# Catches: a MAC kept as typed, two records on one MAC, or a refusal that has another status.
def test_records_are_added_listed_and_removed_and_each_refusal_has_its_status() raises:
    var world = _world()
    var added = decode_proto[AddRecordResponse](_ok(world, "AddRecord", encode_proto(_add_of("db-1", "0C-C4-7A-00-00-02"))))
    var record = added.record.value().copy()
    assert_equal(record.host_id, "db-1")
    assert_equal(len(record.data_macs), 1)
    assert_equal(record.data_macs[0], "0c:c4:7a:00:00:02")
    assert_true(Bool(added.entry), "the add is audited")

    _refused(world, "AddRecord", encode_proto(_add_of("db-1", "0c:c4:7a:00:00:09")), GRPC_ALREADY_EXISTS, "record_exists")
    _refused(world, "AddRecord", encode_proto(_add_of("db-2", "0c:c4:7a:00:00:02")), GRPC_ALREADY_EXISTS, "record_conflict")
    _refused(world, "AddRecord", encode_proto(_add_of("Not A Host!", "0c:c4:7a:00:00:03")), GRPC_INVALID_ARGUMENT, "invalid_host_id")

    var listed = _records(world)
    assert_equal(len(listed.records), 1)
    assert_equal(listed.records[0].host_id, "db-1")
    assert_equal(listed.next_page_token, "")
    var paged = decode_proto[ListRecordsRequest](_bytes_of_blank())
    paged.limit = 1
    paged.page_token = String("Not A Host!")
    _refused(world, "ListRecords", encode_proto(paged), GRPC_INVALID_ARGUMENT, "invalid_request")

    var removed = decode_proto[RemoveRecordResponse](_ok(world, "RemoveRecord", encode_proto(_remove_of("db-1"))))
    assert_true(Bool(removed.entry), "the removal is audited")
    _refused(world, "RemoveRecord", encode_proto(_remove_of("db-1")), GRPC_NOT_FOUND, "no_record")
    assert_equal(len(_records(world).records), 0)


# Proves: the platform of `AddRecordRequest` reaches the record the call answers and the list (LinuxArm64 is stored), and a platform
# that is not a Linux one (DarwinArm64) is INVALID_ARGUMENT `invalid_request` and adds nothing.
# Catches: a record whose platform is dropped on the way in or out, or a Mac installed by network boot.
def test_a_records_platform_is_added_listed_and_a_mac_platform_is_refused() raises:
    var world = _world()
    var mac = _add_of("db-1", "0c:c4:7a:00:00:02")
    mac.platform = ProtoPlatform(ProtoPlatform.PLATFORM_DARWIN_ARM64)
    _refused(world, "AddRecord", encode_proto(mac), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(len(_records(world).records), 0)
    var arm = _add_of("db-1", "0c:c4:7a:00:00:02")
    arm.platform = ProtoPlatform(ProtoPlatform.PLATFORM_LINUX_ARM64)
    var added = decode_proto[AddRecordResponse](_ok(world, "AddRecord", encode_proto(arm)))
    assert_equal(added.record.value().platform.value, ProtoPlatform.PLATFORM_LINUX_ARM64)
    var listed = _records(world)
    assert_equal(len(listed.records), 1)
    assert_equal(listed.records[0].platform.value, ProtoPlatform.PLATFORM_LINUX_ARM64)


# Proves: `OpenRecord` opens the window of a record and answers the record (state open) with the entry `record_open` whose reason is
# "until <approve_until_unix>; ready", and each refusal has its status: a record no one holds NOT_FOUND `no_record`, a window given both
# ways INVALID_ARGUMENT `invalid_window`, a used record FAILED_PRECONDITION `record_used`.
# Catches: an open that is not audited with its end time, or a used record opened again.
def test_open_record_opens_a_window_and_each_refusal_has_its_status() raises:
    var world = _world()
    _ = _ok(world, "AddRecord", encode_proto(_add_of("db-1", "0c:c4:7a:00:00:02")))
    var opened = decode_proto[OpenRecordResponse](_ok(world, "OpenRecord", encode_proto(_open_of("db-1", 0, 3600))))
    var record = opened.record.value().copy()
    assert_equal(record.host_id, "db-1")
    assert_equal(record.state.number(), 1)
    var entry = opened.entry.value().copy()
    assert_equal(entry.action, "record_open")
    assert_equal(entry.reason.value(), String("until ", record.approve_until_unix, "; ready"))

    _refused(world, "OpenRecord", encode_proto(_open_of("db-9", 0, 60)), GRPC_NOT_FOUND, "no_record")
    _refused(world, "OpenRecord", encode_proto(_open_of("db-1", 1, 60)), GRPC_INVALID_ARGUMENT, "invalid_window")
    var change = world.api.coordinator.core.ops.open_change(Write.BEFORE_MEMORY)
    mark_used(change.state.inventory, "db-1", "r", 1)
    _ = world.api.coordinator.core.ops.land(change^, AuditEntry.new("inventory", "enrollment.auto_approved"))
    _refused(world, "OpenRecord", encode_proto(_open_of("db-1", 0, 60)), GRPC_FAILED_PRECONDITION, "record_used")


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each method, and a method `Enrollment` lacks is
# UNIMPLEMENTED with no message.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_enrollment_lacks_are_refused() raises:
    var world = _world()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var methods = List[String]()
    methods.append(String("List"))
    methods.append(String("Approve"))
    methods.append(String("Reject"))
    methods.append(String("AddRecord"))
    methods.append(String("ListRecords"))
    methods.append(String("RemoveRecord"))
    methods.append(String("OpenRecord"))
    for i in range(len(methods)):
        _refused(world, methods[i], junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    var unknown = _call(world, "Nope", caller(), junk)
    assert_equal(unknown.status, GrpcStatus(GRPC_UNIMPLEMENTED, ""))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
