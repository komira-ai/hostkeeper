# =============================================================================
# test_operator_repositories_rpc.mojo -- the six calls of `Repositories` as the operator API answers them: the adapter
# `repositories_call` (List, Get, Put, Remove) and `repositories_call_with` (Discover and Add, which read an origin).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/repositories.rs over the adapter (its gRPC half; the gateway half, the 256 KiB /
# 4 KiB limits of `a_put_reads_256_kib_and_every_other_method_4_kib` and the heartbeat of
# `a_grpc_heartbeat_is_answered_the_set_until_the_daemon_reports_it` are test_operator_wires', test_grpc_route's and
# test_agent_wires'; `a_set_with_a_repository_entry_is_refused_until_the_repository_is_put` is in test_operator_set_desired):
#   put_and_remove_by_the_gateway_and_by_grpc_leave_the_same_files   -> test_put_remove_get_and_list_answer_and_are_audited
#   get_and_list_and_their_refusals_are_the_same_on_both_routes      -> test_get_and_list_and_their_refusals, test_each_call_refuses_a_caller_that_is_not_the_operator
# and, from crates/hostkeeper-coordinator/src/repository_discover_tests.rs, what the adapter adds to `Discover` and `Add`: the origin
# the handlers read is the adapter's seam (`repositories_call_with` takes it; `repositories_call` reads the real one).
#
# Differences from the Rust: the registry is the fake store's seeded with `komira` at generation 0 (as the groups' tests seed it), where
# the Rust world starts empty and its first `Put` is generation 1 of `komira`; so the first `Put` here replaces `komira` and answers
# generation 1 as well, and the one after it generation 2.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.release import Repository
from hostkeeper_proto.repositories import (
    DiscoverRepositoryResponse,
    GetRepositoryResponse,
    ListRepositoriesRequest,
    ListRepositoriesResponse,
    PutRepositoryRequest,
    PutRepositoryResponse,
    RemoveRepositoryResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_fleet.testing_releases import komira, repository
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_repositories import (
    BASE,
    FakeOrigin,
    add_of,
    discover_of,
    get_of,
    names_of,
    put_of,
    remove_of,
    seeded_fake,
    serve_repository,
)
from hostkeeper_coordinator_store.fake import audit_failure, store_failure

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_FAILED_PRECONDITION,
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_repositories_rpc import repositories_call, repositories_call_with
from hostkeeper_coordinator_api.testing import ApiRig


def _rig() raises -> ApiRig:
    """A coordinator running `web` and `db` over a registry that holds `komira` at generation 0, past its quiet start."""
    var rig = ApiRig()
    rig.fake = seeded_fake()
    rig.restart()
    rig.api.coordinator.core.services = web_db_services()
    rig.at(2000)
    return rig^


def _call(mut rig: ApiRig, method: String, who: Caller, bytes: List[UInt8]) -> GrpcAnswer:
    return repositories_call(rig.api, method, who, Span(bytes))


def _with(mut rig: ApiRig, mut origin: FakeOrigin, method: String, who: Caller, bytes: List[UInt8]) -> GrpcAnswer:
    return repositories_call_with(rig.api, origin, method, who, Span(bytes))


def _ok(mut rig: ApiRig, method: String, bytes: List[UInt8]) raises -> List[UInt8]:
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus.ok())
    return answer.body.copy()


def _refused(mut rig: ApiRig, method: String, bytes: List[UInt8], code: UInt8, token: String) raises:
    """The operator's call is refused as `code` with the message `token`, and answers no message."""
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _listed(mut rig: ApiRig) raises -> ListRepositoriesResponse:
    return decode_proto[ListRepositoriesResponse](_ok(rig, "List", encode_proto(ListRepositoriesRequest())))


# Proves: a `Put` of `komira` is generation 1 and answers it with its keyring hash and the audit entry `repository_put`; `Get` answers
# it as put; `List` shows it without its keyring; `Remove` of it is FAILED_PRECONDITION `in_use` (the services name it as their default
# repository); a second repository is generation 2 and its `Remove` answers generation 3 and the entry `repository_remove`.
# Catches: an adapter that answers a different generation than the handler's, a keyring in the list, or a removal of a repository a
# service still names.
def test_put_remove_get_and_list_answer_and_are_audited() raises:
    var rig = _rig()
    var put = decode_proto[PutRepositoryResponse](_ok(rig, "Put", encode_proto(put_of(komira(1)))))
    var held = put.repository.value().copy()
    assert_equal(held.generation, UInt64(1))
    assert_equal(put.entry.value().action, "repository_put")
    var got = decode_proto[GetRepositoryResponse](_ok(rig, "Get", encode_proto(get_of("komira"))))
    assert_equal(got.repository.value().repository.value().name, "komira")
    assert_true(got.repository.value().repository.value().keyring == komira(1).keyring)
    var listed = _listed(rig)
    assert_equal(listed.generation, UInt64(1))
    assert_equal(len(listed.repositories), 1)
    assert_equal(len(listed.repositories[0].repository.value().keyring), 0)
    _refused(rig, "Remove", encode_proto(remove_of("komira")), GRPC_FAILED_PRECONDITION, "in_use")
    var spare = repository("spare", "https://spare.example.com/", names_of("x"), 2)
    var second = decode_proto[PutRepositoryResponse](_ok(rig, "Put", encode_proto(put_of(spare))))
    assert_equal(second.repository.value().generation, UInt64(2))
    var gone = decode_proto[RemoveRepositoryResponse](_ok(rig, "Remove", encode_proto(remove_of("spare"))))
    assert_equal(gone.generation, UInt64(3))
    assert_equal(gone.entry.value().action, "repository_remove")


# Proves: `Get` of a repository the registry lacks is NOT_FOUND `unknown_repository`; a `Put` with no repository is INVALID_ARGUMENT
# `invalid_request`, one with a keyring that is no keyring `keyring_invalid`; none changes the registry.
# Catches: a refusal that changes with the route, or a bad repository stored.
def test_get_and_list_and_their_refusals() raises:
    var rig = _rig()
    var generation = _listed(rig).generation
    _refused(rig, "Get", encode_proto(get_of("absent")), GRPC_NOT_FOUND, "unknown_repository")
    _refused(rig, "Put", encode_proto(PutRepositoryRequest(Optional[Repository](), String("first"))), GRPC_INVALID_ARGUMENT, "invalid_request")
    var bad = komira(1)
    bad.keyring = List[UInt8](length=3, fill=1)
    _refused(rig, "Put", encode_proto(put_of(bad)), GRPC_INVALID_ARGUMENT, "keyring_invalid")
    _refused(rig, "Remove", encode_proto(remove_of("absent")), GRPC_NOT_FOUND, "unknown_repository")
    assert_equal(_listed(rig).generation, generation)


# Proves: each of the six calls refuses CI `forbidden` (PERMISSION_DENIED) and no caller `unauthorized` (UNAUTHENTICATED), with no
# message, before the request is read (bytes that are no message get the same refusal), and the registry is as it was.
# Catches: a read or a write of the registry open to a token that may not, or a request read before the caller is known.
def test_each_call_refuses_a_caller_that_is_not_the_operator() raises:
    var rig = _rig()
    var lines = len(rig.fake.audit())
    var origin = FakeOrigin()
    var methods = List[String]()
    methods.append(String("List"))
    methods.append(String("Get"))
    methods.append(String("Put"))
    methods.append(String("Remove"))
    methods.append(String("Discover"))
    methods.append(String("Add"))
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var fine = encode_proto(ListRepositoriesRequest())
    for i in range(len(methods)):
        for bytes in [fine.copy(), junk.copy()]:
            var by_ci = _with(rig, origin, methods[i], Caller.ci(), bytes)
            assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
            assert_equal(len(by_ci.body), 0)
            var nobody = _with(rig, origin, methods[i], Caller.anonymous(), bytes)
            assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
            assert_equal(len(nobody.body), 0)
    assert_equal(len(rig.fake.audit()), lines)
    assert_equal(len(origin.heard), 0)


# Proves: `Discover` over the adapter reads the origin it is given and shows what it serves (the descriptor's hash, the fingerprints),
# and `Add` of what it showed stores the repository under the name asked and answers the entry `repository_put` with the generation
# one up; a `Discover` of an origin that serves nothing is UNAVAILABLE `discovery_failed` and an `Add` whose origin now serves another
# repository than was confirmed is FAILED_PRECONDITION `descriptor_changed`, neither storing anything.
# Catches: an adapter that reads no origin or the wrong one, a stored repository that is not the one confirmed, and a failed read that
# is answered as success.
def test_discover_and_add_read_the_origin_and_store_what_was_confirmed() raises:
    var rig = _rig()
    var generation = _listed(rig).generation
    var empty = FakeOrigin()
    var nothing = _with(rig, empty, "Discover", caller(), encode_proto(discover_of(String(BASE))))
    assert_equal(nothing.status, GrpcStatus(GRPC_UNAVAILABLE, "discovery_failed"))
    assert_equal(len(nothing.body), 0)

    var origin = FakeOrigin()
    serve_repository(origin, 1)
    var shown = _with(rig, origin, "Discover", caller(), encode_proto(discover_of(String(BASE))))
    assert_equal(shown.status, GrpcStatus.ok())
    var found = decode_proto[DiscoverRepositoryResponse](shown.body.copy()).discovery.value().copy()
    assert_true(len(found.fingerprints) == 1)
    assert_true(len(origin.heard) > 0)

    var changed = FakeOrigin()
    serve_repository(changed, 2)
    var refused = _with(rig, changed, "Add", caller(), encode_proto(add_of("origin", found)))
    assert_equal(refused.status, GrpcStatus(GRPC_FAILED_PRECONDITION, "descriptor_changed"))
    assert_equal(_listed(rig).generation, generation)

    var added = _with(rig, origin, "Add", caller(), encode_proto(add_of("origin", found)))
    assert_equal(added.status, GrpcStatus.ok())
    var stored = decode_proto[PutRepositoryResponse](added.body.copy())
    assert_equal(stored.repository.value().repository.value().name, "origin")
    assert_equal(stored.entry.value().action, "repository_put")
    assert_equal(_listed(rig).generation, generation + 1)


# Proves: a store that cannot write is INTERNAL `store_failed` and one whose audit line cannot be kept UNAVAILABLE `audit_unavailable`
# for a `Put`, with the registry as it was; once mended the same `Put` lands.
# Catches: a registry changed in memory over a store that refused the write.
def test_a_store_that_cannot_write_is_store_failed_and_a_resend_lands() raises:
    var rig = _rig()
    var generation = _listed(rig).generation
    rig.fake.refuse(store_failure())
    _refused(rig, "Put", encode_proto(put_of(komira(1))), GRPC_INTERNAL, "store_failed")
    rig.fake.heal()
    rig.fake.refuse(audit_failure())
    _refused(rig, "Put", encode_proto(put_of(komira(1))), GRPC_UNAVAILABLE, "audit_unavailable")
    rig.fake.heal()
    assert_equal(_listed(rig).generation, generation)
    _ = _ok(rig, "Put", encode_proto(put_of(komira(1))))
    assert_equal(_listed(rig).generation, generation + 1)


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each of the four calls that read no origin, and a
# method `Repositories` does not have is UNIMPLEMENTED with no message.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_repositories_lacks_are_refused() raises:
    var rig = _rig()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    _refused(rig, "Get", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Put", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Remove", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Nope", encode_proto(ListRepositoriesRequest()), GRPC_UNIMPLEMENTED, "")
    var origin = FakeOrigin()
    var discover = _with(rig, origin, "Discover", caller(), junk)
    assert_equal(discover.status, GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request"))
    assert_equal(len(origin.heard), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
