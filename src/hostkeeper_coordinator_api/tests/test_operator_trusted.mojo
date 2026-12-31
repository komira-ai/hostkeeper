# =============================================================================
# test_operator_trusted.mojo -- `Services.ListTrustedPublishers`, `PutTrustedPublisher` and `RemoveTrustedPublisher` as the operator
# API answers them: the adapter `trusted_call`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/trusted_publishers.rs, whose one test
# `the_calls_are_answered_and_refused_alike_over_both_wires` is split here by what it asserts, over the gRPC half (the JSON gateway
# half, and the check that the two wires leave the same ops file, are test_operator_wires'):
#   a list answers the entries the allow-list file stands for          -> test_a_list_answers_the_entries_the_allow_list_file_stands_for
#   CI's token is `forbidden`, no bearer `unauthorized`                -> test_each_call_refuses_a_caller_that_is_not_the_operator
#   a package nobody knows is `unknown_service`                        -> test_a_package_nobody_knows_is_unknown_service
#   a remove of an entry the package lacks is `publisher_unknown`      -> test_a_remove_of_an_entry_the_package_lacks_is_publisher_unknown
#   a put adds one, answers `trusted_publisher_put` and the list after -> test_a_put_adds_one_and_answers_the_entry_and_the_list_after_it
#   a remove takes it out with `trusted_publisher_remove`              -> test_a_remove_takes_the_entry_out_and_is_audited
#   the state's list stands in the ops state a later start reads       -> test_the_list_a_put_made_stands_after_a_restart
# and, new, the checks of the fields and of the store (trusted_publishers.rs of the coordinator: `MAX_FIELD`, `printable`).
#
# Differences from the Rust: the world is the rig's `ApiRig` whose coordinator trusts the testkit's allow-list for `web` and `db`
# (`allow_list_text` of the groups' `testing_ci`), where the Rust world's one service is `kbf`; the state "stands in the ops file" is
# the ops state of the fake store, read by a restarted coordinator.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.services_repository import (
    ListTrustedPublishersRequest,
    ListTrustedPublishersResponse,
    PutTrustedPublisherRequest,
    PutTrustedPublisherResponse,
    RemoveTrustedPublisherRequest,
    RemoveTrustedPublisherResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_ci import allow_list
from hostkeeper_coordinator_groups.trusted_match import import_allow_list
from hostkeeper_coordinator_store.fake import audit_failure, store_failure

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_INTERNAL,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNAVAILABLE,
    GrpcAnswer,
    GrpcStatus,
)
from hostkeeper_coordinator_api.operator_trusted import trusted_call
from hostkeeper_coordinator_api.testing import ApiRig

comptime WORKFLOW = ".github/workflows/release.yml"
comptime REPOSITORY = "acme/web"


def _trust(mut rig: ApiRig) raises:
    """The coordinator holds the publishers the allow-list file stands for: one entry (repository id 4242) for `web` and `db`."""
    rig.api.coordinator.listed_publishers = import_allow_list(allow_list(), Optional[String]())
    rig.api.coordinator.core.legacy = Optional[String]()


def _rig() raises -> ApiRig:
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services()
    _trust(rig)
    return rig^


def _restarted(mut rig: ApiRig) raises:
    """A start again over what the store committed: the file's publishers are read again, the state's own stand over them."""
    rig.restart()
    rig.api.coordinator.core.services = web_db_services()
    _trust(rig)


def _put_message(service: String) raises -> PutTrustedPublisherRequest:
    var message = decode_proto[PutTrustedPublisherRequest](List[UInt8]())
    message.service = service.copy()
    message.repository = String(REPOSITORY)
    message.workflow = String(WORKFLOW)
    message.ref_ = String()
    message.environment = String()
    message.reason = String("trust it")
    return message^


def _remove_message(service: String, branch: String) raises -> RemoveTrustedPublisherRequest:
    var message = decode_proto[RemoveTrustedPublisherRequest](List[UInt8]())
    message.service = service.copy()
    message.repository = String(REPOSITORY)
    message.workflow = String(WORKFLOW)
    message.ref_ = branch.copy()
    message.environment = String()
    message.reason = String("gone")
    return message^


def _list(mut rig: ApiRig, who: Caller, service: String) raises -> GrpcAnswer:
    var message = decode_proto[ListTrustedPublishersRequest](List[UInt8]())
    message.service = service.copy()
    return trusted_call(rig.api, "ListTrustedPublishers", who, Span(encode_proto(message)))


def _put(mut rig: ApiRig, who: Caller, request: PutTrustedPublisherRequest) raises -> GrpcAnswer:
    return trusted_call(rig.api, "PutTrustedPublisher", who, Span(encode_proto(request)))


def _remove(mut rig: ApiRig, who: Caller, request: RemoveTrustedPublisherRequest) raises -> GrpcAnswer:
    return trusted_call(rig.api, "RemoveTrustedPublisher", who, Span(encode_proto(request)))


def _held(mut rig: ApiRig, service: String) raises -> ListTrustedPublishersResponse:
    var answer = _list(rig, caller(), service)
    assert_equal(answer.status, GrpcStatus.ok())
    return decode_proto[ListTrustedPublishersResponse](answer.body.copy())


# Proves: a list answers the entries the allow-list file stands for: `web` has one, the repository id 4242 of the testkit's run.
# Catches: a list that answers nothing for a package whose entries are the file's, or that reads the request's service as another.
def test_a_list_answers_the_entries_the_allow_list_file_stands_for() raises:
    var rig = _rig()
    var held = _held(rig, "web")
    assert_equal(len(held.publishers), 1)
    assert_equal(held.publishers[0].repository_id, "4242")


# Proves: each of the three calls refuses CI's token `forbidden` (PERMISSION_DENIED) and no caller `unauthorized` (UNAUTHENTICATED),
# with no message in the answer, and a refused put writes nothing: the list is as it was.
# Catches: a trusted-publisher control that CI's token, which only sets versions, can reach.
def test_each_call_refuses_a_caller_that_is_not_the_operator() raises:
    var rig = _rig()
    var forbidden = GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden")
    var unauthorized = GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized")
    assert_equal(_put(rig, Caller.ci(), _put_message("web")).status, forbidden)
    assert_equal(_put(rig, Caller.anonymous(), _put_message("web")).status, unauthorized)
    assert_equal(_remove(rig, Caller.ci(), _remove_message("web", "main")).status, forbidden)
    assert_equal(_remove(rig, Caller.anonymous(), _remove_message("web", "main")).status, unauthorized)
    assert_equal(_list(rig, Caller.ci(), "web").status, forbidden)
    assert_equal(_list(rig, Caller.anonymous(), "web").status, unauthorized)
    assert_equal(len(_put(rig, Caller.ci(), _put_message("web")).body), 0)
    assert_equal(len(_held(rig, "web").publishers), 1)


# Proves: a put for a package nobody knows is NOT_FOUND `unknown_service`, and so is a list of it.
# Catches: an entry put for a package the coordinator does not manage, which no run could ever set.
def test_a_package_nobody_knows_is_unknown_service() raises:
    var rig = _rig()
    var unknown = GrpcStatus(GRPC_NOT_FOUND, "unknown_service")
    assert_equal(_put(rig, caller(), _put_message("nobody")).status, unknown)
    assert_equal(_list(rig, caller(), "nobody").status, unknown)
    assert_equal(_remove(rig, caller(), _remove_message("nobody", "main")).status, unknown)


# Proves: a remove of an entry the package lacks is NOT_FOUND `publisher_unknown`, and writes nothing.
# Catches: a remove that answers success for an entry that was never there.
def test_a_remove_of_an_entry_the_package_lacks_is_publisher_unknown() raises:
    var rig = _rig()
    var answer = _remove(rig, caller(), _remove_message("web", "main"))
    assert_equal(answer.status, GrpcStatus(GRPC_NOT_FOUND, "publisher_unknown"))
    assert_equal(len(answer.body), 0)
    assert_equal(len(_held(rig, "web").publishers), 1)


# Proves: a put adds an entry (its ref left empty is `refs/heads/main`), answers the audit entry `trusted_publisher_put` about the
# package, under the operator's name, whose reason ends with the reason given, and the list after it (two entries).
# Catches: a put that leaves the list as it was, answers no entry, or keeps the ref as empty text.
def test_a_put_adds_one_and_answers_the_entry_and_the_list_after_it() raises:
    var rig = _rig()
    var answer = _put(rig, caller(), _put_message("web"))
    assert_equal(answer.status, GrpcStatus.ok())
    var done = decode_proto[PutTrustedPublisherResponse](answer.body.copy())
    var entry = done.entry.value().copy()
    assert_equal(entry.action, "trusted_publisher_put")
    assert_equal(entry.service.value(), "web")
    assert_equal(entry.by_name.value(), "operator")
    assert_true(entry.reason.value().endswith(": trust it"))
    assert_equal(len(done.publishers), 2)
    assert_equal(done.publishers[1].repository, REPOSITORY)
    assert_equal(done.publishers[1].workflow, WORKFLOW)
    assert_equal(done.publishers[1].ref_, "refs/heads/main")
    var listed = _held(rig, "web")
    assert_equal(len(listed.publishers), 2)


# Proves: a remove names the entry as a put wrote it (its ref `main` for the default), takes it out, answers the audit entry
# `trusted_publisher_remove` and the list after it (one entry); a second remove of it is `publisher_unknown`.
# Catches: a remove that matches on the empty ref a put was given, not the one it kept, or that leaves the entry in the list.
def test_a_remove_takes_the_entry_out_and_is_audited() raises:
    var rig = _rig()
    assert_equal(_put(rig, caller(), _put_message("web")).status, GrpcStatus.ok())
    var answer = _remove(rig, caller(), _remove_message("web", "main"))
    assert_equal(answer.status, GrpcStatus.ok())
    var done = decode_proto[RemoveTrustedPublisherResponse](answer.body.copy())
    assert_equal(done.entry.value().action, "trusted_publisher_remove")
    assert_equal(len(done.publishers), 1)
    assert_equal(_remove(rig, caller(), _remove_message("web", "main")).status, GrpcStatus(GRPC_NOT_FOUND, "publisher_unknown"))


# Proves: the list a put made is the state's own after a restart, over the entries the allow-list file stands for: a restarted
# coordinator lists the two entries, and one removed stays removed.
# Catches: a put kept in memory only, which a restart would lose, or an allow-list file read again over the operator's list.
def test_the_list_a_put_made_stands_after_a_restart() raises:
    var rig = _rig()
    assert_equal(_put(rig, caller(), _put_message("web")).status, GrpcStatus.ok())
    _restarted(rig)
    var held = _held(rig, "web")
    assert_equal(len(held.publishers), 2)
    assert_equal(held.publishers[1].ref_, "refs/heads/main")
    assert_equal(_remove(rig, caller(), _remove_message("web", "main")).status, GrpcStatus.ok())
    _restarted(rig)
    assert_equal(len(_held(rig, "web").publishers), 1)


# Proves (new): the fields of a publisher are checked: a repository or workflow longer than 200 bytes, one with a control character,
# an empty repository and a reason that is empty are INVALID_ARGUMENT `invalid_request`, and nothing is written.
# Catches: an entry that no run could match, or that breaks the audit line, written for a malformed field.
def test_a_field_that_is_too_long_unprintable_or_missing_is_invalid_request() raises:
    var rig = _rig()
    var invalid = GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request")
    var long = _put_message("web")
    long.repository = String("a") * 201
    assert_equal(_put(rig, caller(), long).status, invalid)
    var long_workflow = _put_message("web")
    long_workflow.workflow = String("w") * 201
    assert_equal(_put(rig, caller(), long_workflow).status, invalid)
    var unprintable = _put_message("web")
    unprintable.environment = String("prod\n")
    assert_equal(_put(rig, caller(), unprintable).status, invalid)
    var empty = _put_message("web")
    empty.repository = String()
    assert_equal(_put(rig, caller(), empty).status, invalid)
    var no_reason = _put_message("web")
    no_reason.reason = String()
    assert_equal(_put(rig, caller(), no_reason).status, invalid)
    var at_the_limit = _put_message("web")
    at_the_limit.repository = String("o/") + String("a") * 198
    assert_equal(_put(rig, caller(), at_the_limit).status, GrpcStatus.ok())
    assert_equal(len(_held(rig, "web").publishers), 2)


# Proves (new): a store that cannot write is INTERNAL `store_failed`, one whose audit line cannot be kept is UNAVAILABLE
# `audit_unavailable`, and in neither case is the entry put; once mended the same put lands.
# Catches: a put answered success that was never stored, or a list changed in memory over a store that refused.
def test_a_store_that_cannot_write_is_store_failed_and_a_resend_lands() raises:
    var rig = _rig()
    rig.fake.refuse(store_failure())
    assert_equal(_put(rig, caller(), _put_message("web")).status, GrpcStatus(GRPC_INTERNAL, "store_failed"))
    rig.fake.heal()
    assert_equal(len(_held(rig, "web").publishers), 1)
    rig.fake.refuse(audit_failure())
    assert_equal(_put(rig, caller(), _put_message("web")).status, GrpcStatus(GRPC_UNAVAILABLE, "audit_unavailable"))
    rig.fake.heal()
    assert_equal(len(_held(rig, "web").publishers), 1)
    assert_equal(_put(rig, caller(), _put_message("web")).status, GrpcStatus.ok())
    assert_equal(len(_held(rig, "web").publishers), 2)


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each of the three calls, after the caller is
# known.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_are_invalid_request() raises:
    var rig = _rig()
    var not_a_message: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var invalid = GrpcStatus(GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(trusted_call(rig.api, "ListTrustedPublishers", caller(), Span(not_a_message)).status, invalid)
    assert_equal(trusted_call(rig.api, "PutTrustedPublisher", caller(), Span(not_a_message)).status, invalid)
    assert_equal(trusted_call(rig.api, "RemoveTrustedPublisher", caller(), Span(not_a_message)).status, invalid)
    assert_equal(
        trusted_call(rig.api, "PutTrustedPublisher", Caller.anonymous(), Span(not_a_message)).status,
        GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"),
    )
    assert_equal(len(_held(rig, "web").publishers), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
