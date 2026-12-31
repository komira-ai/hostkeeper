# =============================================================================
# test_operator_services.mojo -- the adapters of `Services` (operator_services.mojo): List, Assign, Unassign, SetMinVersion,
# SetRepository, Put, Remove, Hold and Unhold, over the H10 functions they call.
# =============================================================================
#
# What this file proves: each method answers what the coordinator's function answers (the marks, the entries), each refusal is the gRPC
# status of the value its cause names (code and token exactly), a call admitted for no one is `unauthorized` and a CI caller `forbidden`,
# and a refused call changes nothing (no audit entry, no registered package, no repository moved).
#
# Ports (crates/hostkeeper-coordinator/src/grpc/tests/):
#   adapters.rs: services_hold_unhold_and_list_answer_their_marks_and_their_refusals,
#                services_assign_unassign_and_set_min_version_answer_their_entries_and_refusals,
#                services_and_audit_refuse_a_caller_that_is_not_the_operator (the Services part; Audit's is `test_operator_audit`).
#   services_put.rs: put_and_remove_are_answered_and_refused_alike_over_both_wires (the gRPC wire; the gateway agrees in
#                `test_operator_wires`).
#   services_repository.rs: set_repository_is_answered_and_refused_alike_over_both_wires (the same).
# Differences: the Rust compares the ops file bytes of two worlds; here each state is read from the audit (what was written) and from
# `List`'s answer (what stands), since the Fake backend has no files; the `services` field of `ListServicesResponse` carries a service per row.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.operator import (
    AssignRequest,
    AssignResponse,
    HoldRequest,
    HoldResponse,
    HoldScope as ProtoScope,
    ListServicesRequest,
    ListServicesResponse,
    MinVersion as ProtoMinVersion,
    SetMinVersionRequest,
    SetMinVersionResponse,
    UnassignRequest,
    UnassignResponse,
    UnholdRequest,
    UnholdResponse,
    WholeFleet,
)
from hostkeeper_proto.services_repository import (
    PutServiceRequest,
    PutServiceResponse,
    RemoveServiceRequest,
    RemoveServiceResponse,
    SetRepositoryRequest,
    SetRepositoryResponse,
)

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired as StoreDesired
from hostkeeper_coordinator_store.desired_store import KeepAll
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_repositories import names_of, put_of, seeded_fake
from hostkeeper_coordinator_fleet.testing_releases import repository
from hostkeeper_decide.testing import KBF_ENTRY, LEGACY, digest

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_FAILED_PRECONDITION,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.operator_repositories_rpc import repositories_call
from hostkeeper_coordinator_api.operator_services import services_call
from hostkeeper_coordinator_api.testing import ApiRig, RigSetup, TestApi


def _rig() raises -> ApiRig:
    """A coordinator that manages `kbf` (the legacy service), `other` (roles daemon and search) and `floor` (minimum version 1.0) over a
    registry that holds `komira`, past its quiet start, with `other` at 2.0 desired."""
    var setup = RigSetup()
    setup.services_text = (
        String(KBF_ENTRY)
        + String('\n[[service]]\nname = "other"\nroles = ["daemon", "search"]\n')
        + String('\n[[service]]\nname = "floor"\nroles = ["daemon", "storage"]\nmin_version = "1.0"\n')
    )
    setup.legacy = Optional[String](String(LEGACY))
    var rig = ApiRig(setup^)
    rig.fake = seeded_fake()
    rig.restart()
    rig.at(2000)
    _set_native(rig.api, "other", '{"version":"2.0","min_up":{"storage":0,"frontend":0}}')
    return rig^


def _set_native(mut api: TestApi, service: String, body: String) raises:
    """Sets the desired state of `service` from `body` with a release that lists the entry `apt`."""
    var wanted = StoreDesired.parse(body)
    var targets = String('{"linux-x86_64":{"entries":[{"installer":"apt","digest":"', digest(1), '"}]}}')
    var release = Kept.new(parse_document(targets), Optional[Digest]())
    _ = api.coordinator.core.desired.record_as(service, wanted^, KeepAll(), WriteAsk(), Optional[Kept](release^))


def _call(mut rig: ApiRig, method: String, who: Caller, message: List[UInt8]) -> GrpcAnswer:
    return services_call(rig.api, method, who, Span(message))


def _ok(mut rig: ApiRig, method: String, message: List[UInt8]) raises -> List[UInt8]:
    var answer = _call(rig, method, caller(), message)
    assert_equal(Int(answer.status.code), Int(GRPC_OK), method)
    assert_equal(answer.status.message, "", method)
    return answer.body.copy()


def _refused(mut rig: ApiRig, method: String, message: List[UInt8], code: UInt8, token: String) raises:
    """The operator's call is refused as `code` with the message `token`, and answers no message."""
    var answer = _call(rig, method, caller(), message)
    assert_equal(Int(answer.status.code), Int(code), String(method, " ", token))
    assert_equal(answer.status.message, token, method)
    assert_equal(len(answer.body), 0, method)


def _audited(mut rig: ApiRig) raises -> Int:
    return len(rig.api.coordinator.core.ops.audit_after(0))


def _fleet() -> Optional[ProtoScope]:
    return Optional[ProtoScope](ProtoScope(3, Optional[String](), Optional[String](), Optional[WholeFleet](WholeFleet())))


def _hold(service: String, scope: Optional[ProtoScope]) raises -> List[UInt8]:
    return encode_proto(HoldRequest(scope.copy(), service.copy(), String("freeze")))


def _unhold(scope: Optional[ProtoScope]) raises -> List[UInt8]:
    return encode_proto(UnholdRequest(scope.copy(), String("kbf"), String("thaw")))


def _assign(role: String) raises -> List[UInt8]:
    return encode_proto(AssignRequest(String(), String("other"), role.copy()))


def _unassign(service: String) raises -> List[UInt8]:
    return encode_proto(UnassignRequest(String(), service.copy(), False, String("search")))


def _floor(version: String) raises -> List[UInt8]:
    var floor = ProtoMinVersion(version.copy(), 1, Optional[String](String("search")), Optional[String]())
    return encode_proto(SetMinVersionRequest(String("other"), Optional[ProtoMinVersion](floor^)))


def _put(service: String, repository_name: String) raises -> List[UInt8]:
    return encode_proto(PutServiceRequest(service.copy(), repository_name.copy(), String("registered")))


def _remove(service: String) raises -> List[UInt8]:
    return encode_proto(RemoveServiceRequest(service.copy(), String("gone")))


def _set_repository(repository_name: String) raises -> List[UInt8]:
    return encode_proto(SetRepositoryRequest(String("kbf"), repository_name.copy(), String("moved")))


def _register_spare(mut rig: ApiRig) raises:
    """Puts the public repository `spare` into the registry through `Repositories.Put` as the operator."""
    var spare = repository("spare", "https://spare.example.com/apt", names_of("testing"), 2)
    var bytes = encode_proto(put_of(spare))
    var answer = repositories_call(rig.api, "Put", caller(), Span(bytes))
    assert_equal(Int(answer.status.code), Int(GRPC_OK))


# Proves: `Hold` of kbf on the whole fleet answers the mark and the entry `hold`; `List` then names the three services in order and holds
# one mark; `Unhold` answers the entry `unhold` and a second one is FAILED_PRECONDITION `not_held`; a hold of a service the coordinator
# does not manage is NOT_FOUND `unknown_service`, one with no scope INVALID_ARGUMENT `invalid_request`.
# Catches: an adapter that answers a mark other than the one it took, a `List` that omits a service or the holds, a repeated unhold that is
# taken, and a refusal reaching the caller under the status of another value.
def test_services_hold_unhold_and_list_answer_their_marks_and_their_refusals() raises:
    """Proves: hold/list/unhold answer and the three refusals carry their statuses and tokens exactly."""
    var rig = _rig()
    var held = decode_proto[HoldResponse](_ok(rig, "Hold", _hold("kbf", _fleet())))
    assert_equal(held.hold.value().service, "kbf")
    assert_equal(held.entry.value().action, "hold")
    var listed = decode_proto[ListServicesResponse](_ok(rig, "List", encode_proto(ListServicesRequest())))
    var names = List[String]()
    for i in range(len(listed.services)):
        names.append(listed.services[i].service.copy())
    assert_equal(len(names), 3)
    assert_equal(names[0], "floor")
    assert_equal(names[1], "kbf")
    assert_equal(names[2], "other")
    assert_equal(len(listed.holds), 1)
    var released = decode_proto[UnholdResponse](_ok(rig, "Unhold", _unhold(_fleet())))
    assert_equal(released.entry.value().action, "unhold")
    _refused(rig, "Unhold", _unhold(_fleet()), GRPC_FAILED_PRECONDITION, "not_held")
    _refused(rig, "Hold", _hold("nope", _fleet()), GRPC_NOT_FOUND, "unknown_service")
    _refused(rig, "Hold", _hold("kbf", Optional[ProtoScope]()), GRPC_INVALID_ARGUMENT, "invalid_request")


# Proves: `Assign` of `other` to its role `search` answers the entry `assign`, a role it does not have is NOT_FOUND `unknown_role`;
# `Unassign` answers the entry `unassign` and a second one is FAILED_PRECONDITION `not_assigned`; `SetMinVersion` of 1.5 for the
# role answers the entry `set_min_version` and 3.0, above the desired 2.0, is FAILED_PRECONDITION `below_min_version`.
# Catches: an entry that is not the change's, an unassign of nothing that is taken, and a floor above the desired version that is accepted.
def test_services_assign_unassign_and_set_min_version_answer_their_entries_and_refusals() raises:
    """Proves: the three adapters answer their entries and the three refusals carry their statuses and tokens exactly."""
    var rig = _rig()
    var assigned = decode_proto[AssignResponse](_ok(rig, "Assign", _assign("search")))
    assert_equal(assigned.entry.value().action, "assign")
    _refused(rig, "Assign", _assign("nowhere"), GRPC_NOT_FOUND, "unknown_role")
    var unassigned = decode_proto[UnassignResponse](_ok(rig, "Unassign", _unassign("other")))
    assert_equal(unassigned.entry.value().action, "unassign")
    _refused(rig, "Unassign", _unassign("other"), GRPC_FAILED_PRECONDITION, "not_assigned")
    var min = decode_proto[SetMinVersionResponse](_ok(rig, "SetMinVersion", _floor("1.5")))
    assert_equal(min.entry.value().action, "set_min_version")
    _refused(rig, "SetMinVersion", _floor("3.0"), GRPC_FAILED_PRECONDITION, "below_min_version")


# Proves: every method of `Services` takes the caller the router admitted: a call admitted for no one is UNAUTHENTICATED `unauthorized` and
# CI's caller PERMISSION_DENIED `forbidden`, each with no response message, before the message is read, and nothing is written.
# Catches: an adapter that trusts the path it came by, one that reads its message before it knows its caller, and a refusal that writes.
def test_services_refuse_a_caller_that_is_not_the_operator() raises:
    """Proves: all nine methods are unauthorized for no one and forbidden for CI, and the audit stays empty."""
    var rig = _rig()
    var nothing = List[UInt8]()
    for method in ["List", "Assign", "Unassign", "SetMinVersion", "SetRepository", "Put", "Remove", "Hold", "Unhold"]:
        var nobody = _call(rig, String(method), Caller.anonymous(), nothing)
        assert_equal(Int(nobody.status.code), Int(GRPC_UNAUTHENTICATED), method)
        assert_equal(nobody.status.message, "unauthorized", method)
        assert_equal(len(nobody.body), 0, method)
        var ci = _call(rig, String(method), Caller.ci(), nothing)
        assert_equal(Int(ci.status.code), Int(GRPC_PERMISSION_DENIED), method)
        assert_equal(ci.status.message, "forbidden", method)
        assert_equal(len(ci.body), 0, method)
    assert_equal(_audited(rig), 0)


# Proves: `Put` registers a package: a repository the registry lacks is NOT_FOUND `repository_unknown`, a `Remove` of a package nothing
# registers is NOT_FOUND `unknown_service`, none of them writes; a `Put` into `spare`, once the registry holds it, answers the entry
# `service_put` of `js-agent` with the reason `repository spare: registered`, and `Remove` answers the entry `service_remove`.
# Catches: a refusal under another code or token, an adapter that answers without the handler's entry, and a refused call that writes.
def test_put_and_remove_are_answered_and_refused() raises:
    """Proves: two refusals write nothing, Put and Remove answer service_put and service_remove, the reason is exact."""
    var rig = _rig()
    _register_spare(rig)
    var before = _audited(rig)
    _refused(rig, "Put", _put("js-agent", "nowhere"), GRPC_NOT_FOUND, "repository_unknown")
    _refused(rig, "Remove", _remove("js-agent"), GRPC_NOT_FOUND, "unknown_service")
    assert_equal(_audited(rig), before)
    var done = decode_proto[PutServiceResponse](_ok(rig, "Put", _put("js-agent", "spare")))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "service_put")
    assert_equal(entry.service.value(), "js-agent")
    assert_equal(entry.reason.value(), "repository spare: registered")
    assert_equal(_audited(rig), before + 1)
    # a coordinator that places by the rollout file lists the services it defines (`Services.List` of a legacy coordinator), so the registration is read in the operations state
    var marks = rig.api.coordinator.core.ops.state().services.get("js-agent")
    assert_true(Bool(marks))
    assert_equal(marks.value().repository.value(), "spare")
    var gone = decode_proto[RemoveServiceResponse](_ok(rig, "Remove", _remove("js-agent")))
    assert_equal(gone.entry.value().action, "service_remove")
    assert_false(Bool(rig.api.coordinator.core.ops.state().services.get("js-agent")))


# Proves: a `Put` whose package name breaks the grammar ("Bad Name") is INVALID_ARGUMENT `invalid_request` and writes nothing.
# Catches: a registered package whose name no host could be asked to install.
def test_put_of_a_name_that_breaks_the_grammar_is_invalid_and_writes_nothing() raises:
    """Proves: Put of `Bad Name` is invalid_request and the audit does not move."""
    var rig = _rig()
    _register_spare(rig)
    var before = _audited(rig)
    _refused(rig, "Put", _put("Bad Name", "spare"), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(_audited(rig), before)


# Proves: `SetRepository` of a repository the registry lacks is NOT_FOUND `repository_unknown`, of a name that breaks the grammar
# ("Bad Name") INVALID_ARGUMENT `invalid_request`, of `spare` once the registry holds it the entry `set_repository` of kbf with the
# reason `repository spare: moved`; the refused calls write nothing.
# Catches: a method missing, a refusal reaching a caller under another code, and an answer without the handler's entry.
def test_set_repository_is_answered_and_refused() raises:
    """Proves: two refusals write nothing and the set answers set_repository with the exact reason."""
    var rig = _rig()
    _register_spare(rig)
    var before = _audited(rig)
    _refused(rig, "SetRepository", _set_repository("nowhere"), GRPC_NOT_FOUND, "repository_unknown")
    _refused(rig, "SetRepository", _set_repository("Bad Name"), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(_audited(rig), before)
    var done = decode_proto[SetRepositoryResponse](_ok(rig, "SetRepository", _set_repository("spare")))
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "set_repository")
    assert_equal(entry.service.value(), "kbf")
    assert_equal(entry.reason.value(), "repository spare: moved")
    assert_equal(_audited(rig), before + 1)


# Proves: a method name `Services` does not have is UNIMPLEMENTED with an empty message and no response message, whoever calls.
# Catches: a dispatch that answers an unknown method as a refusal of the caller or as a success.
def test_a_method_services_does_not_have_is_unimplemented() raises:
    """Proves: `NoSuchMethod` is UNIMPLEMENTED alone for the operator and for no one."""
    var rig = _rig()
    var nothing = List[UInt8]()
    for which in range(2):
        var who = caller()
        if which == 1:
            who = Caller.anonymous()
        var answer = _call(rig, "NoSuchMethod", who^, nothing)
        assert_equal(Int(answer.status.code), 12)
        assert_equal(answer.status.message, "")
        assert_equal(len(answer.body), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
