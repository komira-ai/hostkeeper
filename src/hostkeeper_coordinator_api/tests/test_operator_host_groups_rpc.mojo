# =============================================================================
# test_operator_host_groups_rpc.mojo -- the five calls of `HostGroups` as the operator API answers them: the adapter
# `host_groups_call`.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/host_groups.rs over the adapter (its gRPC half; what the JSON gateway answers to
# the same calls, and the 64 KiB / 4 KiB limits of `put_reads_64_kib_and_the_other_calls_4_kib`, are test_operator_wires' and
# test_grpc_route's):
#   the_five_calls_answer_the_same_over_both_wires                  -> test_the_five_calls_put_list_move_get_replace_and_remove
#   ci_and_no_token_are_refused_by_each_call_on_both_wires          -> test_each_call_refuses_a_caller_that_is_not_the_operator
#   every_refusal_of_every_call_is_its_status_on_both_wires         -> test_every_refusal_of_every_call_is_its_status_and_changes_nothing
# and, new, the paging of `List` and `Get`, and bytes that are no message. Core behaviour (what a group is, a move, a policy) is
# tested where it lives, in the groups' test_host_group_*.mojo.
#
# Differences from the Rust: the enrollment is the rig's `FakeEnrolling` (hosts enrolled with `rig.hosts.hosts.enroll`), where the Rust
# world has an enrollment over in-memory records; "state" the refused calls leave as it was is the audit's length and the groups the
# list answers, where the Rust compares the fake store's desired and ops state and the memberships.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.hostgroups import (
    GetHostGroupResponse,
    HostGroup as ProtoHostGroup,
    ListHostGroupsResponse,
    MoveHostResponse,
    PutHostGroupRequest,
    PutHostGroupResponse,
    RemoveHostGroupResponse,
    RolloutPolicy,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_fleet.testing import web_db_services
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_host_groups import (
    SELF,
    body,
    empty_policy,
    get_of,
    list_of,
    move_of,
    packages_of,
    put_of,
    remove_of,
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
from hostkeeper_coordinator_api.operator_host_groups_rpc import host_groups_call
from hostkeeper_coordinator_api.testing import ApiRig


def _rig() raises -> ApiRig:
    """A coordinator past its quiet start whose enrollment holds the host `d1`."""
    var rig = ApiRig()
    rig.api.coordinator.core.services = web_db_services()
    rig.at(2000)
    rig.hosts.hosts.enroll("d1", "storage", "")
    return rig^


def _call(mut rig: ApiRig, method: String, who: Caller, bytes: List[UInt8]) -> GrpcAnswer:
    return host_groups_call(rig.api, method, who, Span(bytes))


def _ok(mut rig: ApiRig, method: String, bytes: List[UInt8]) raises -> List[UInt8]:
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus.ok())
    return answer.body.copy()


def _refused(mut rig: ApiRig, method: String, bytes: List[UInt8], code: UInt8, token: String) raises:
    """The operator's call is refused as `code` with the message `token`, and answers no message."""
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _put(group: String, packages: List[String], generation: Optional[UInt64] = Optional[UInt64]()) raises -> List[UInt8]:
    return encode_proto(put_of(body(group, packages), generation))


def _listed(mut rig: ApiRig) raises -> ListHostGroupsResponse:
    return decode_proto[ListHostGroupsResponse](_ok(rig, "List", encode_proto(list_of(0, String()))))


# Proves: the five calls over the adapter on one coordinator: a group is put (generation 1), listed, moved into by a host (from no
# group), got with its host, replaced at the generation the answer named (generation 2), refused its removal while the host is in it
# (`not_empty`), and removed, with the audit entry `host_group_remove`, once the host moved on to another group.
# Catches: an adapter that reads a field another way than the message, or that answers a call with the answer of another.
def test_the_five_calls_put_list_move_get_replace_and_remove() raises:
    var rig = _rig()
    var put = decode_proto[PutHostGroupResponse](_ok(rig, "Put", _put("alpha", packages_of(SELF, "svc"))))
    assert_equal(put.generation, UInt64(1))
    assert_equal(put.entry.value().action, "host_group_put")
    var listed = _listed(rig)
    assert_equal(len(listed.host_groups), 1)
    assert_equal(listed.host_groups[0].group.value().name, "alpha")
    var moved = decode_proto[MoveHostResponse](_ok(rig, "Move", encode_proto(move_of("d1", "alpha"))))
    assert_equal(moved.from_host_group, "")
    assert_equal(moved.entry.value().action, "host_move")
    var got = decode_proto[GetHostGroupResponse](_ok(rig, "Get", encode_proto(get_of("alpha", 0, String()))))
    assert_equal(len(got.node_ids), 1)
    assert_equal(got.node_ids[0], "d1")
    var replaced = decode_proto[PutHostGroupResponse](
        _ok(rig, "Put", _put("alpha", packages_of(SELF, "svc", "cfg"), Optional[UInt64](1)))
    )
    assert_equal(replaced.generation, UInt64(2))
    _refused(rig, "Remove", encode_proto(remove_of("alpha")), GRPC_FAILED_PRECONDITION, "not_empty")
    _refused(rig, "Move", encode_proto(move_of("d1", "beta")), GRPC_NOT_FOUND, "unknown_host_group")
    _ = _ok(rig, "Put", _put("beta", packages_of(SELF)))
    var away = decode_proto[MoveHostResponse](_ok(rig, "Move", encode_proto(move_of("d1", "beta"))))
    assert_equal(away.from_host_group, "alpha")
    var removed = decode_proto[RemoveHostGroupResponse](_ok(rig, "Remove", encode_proto(remove_of("alpha"))))
    assert_equal(removed.entry.value().action, "host_group_remove")


# Proves: each of the five calls refuses CI `forbidden` (PERMISSION_DENIED) and no caller `unauthorized` (UNAUTHENTICATED), with no
# message, before the request is read (bytes that are no message get the same refusal), and nothing changes.
# Catches: a call of `HostGroups` open to CI, or one that reads the request before it knows the caller.
def test_each_call_refuses_a_caller_that_is_not_the_operator() raises:
    var rig = _rig()
    _ = _ok(rig, "Put", _put("alpha", packages_of(SELF)))
    var lines = len(rig.fake.audit())
    var methods = List[String]()
    methods.append(String("List"))
    methods.append(String("Get"))
    methods.append(String("Put"))
    methods.append(String("Remove"))
    methods.append(String("Move"))
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var fine = encode_proto(list_of(0, String()))
    for i in range(len(methods)):
        for bytes in [fine.copy(), junk.copy()]:
            var by_ci = _call(rig, methods[i], Caller.ci(), bytes)
            assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
            assert_equal(len(by_ci.body), 0)
            var nobody = _call(rig, methods[i], Caller.anonymous(), bytes)
            assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
            assert_equal(len(nobody.body), 0)
    assert_equal(len(rig.fake.audit()), lines)
    assert_equal(len(_listed(rig).host_groups), 1)


# Proves: every refusal of every call is the status of its value (its code, and its token as the message) and changes nothing:
# `List` and `Get` of a bad page token, a name that is none and a group not held; `Put` of a name, a list, a policy, a generation and
# a reason that break their rules; `Remove` of a name that is none, a group not held and a group a host is in; `Move` of a node id
# that is none, a host not enrolled, a group not held and the group the host is in.
# Catches: a refusal that changes code or token on the way out, or one that changes the store.
def test_every_refusal_of_every_call_is_its_status_and_changes_nothing() raises:
    var rig = _rig()
    _ = _ok(rig, "Put", _put("alpha", packages_of(SELF)))
    _ = _ok(rig, "Move", encode_proto(move_of("d1", "alpha")))
    var lines = len(rig.fake.audit())
    var invalid = GRPC_INVALID_ARGUMENT
    var precondition = GRPC_FAILED_PRECONDITION
    var not_found = GRPC_NOT_FOUND
    _refused(rig, "List", encode_proto(list_of(0, String("Bad"))), invalid, "invalid_request")
    _refused(rig, "Get", encode_proto(get_of("Alpha", 0, String())), invalid, "invalid_request")
    _refused(rig, "Get", encode_proto(get_of("alpha", 0, String("Up"))), invalid, "invalid_request")
    _refused(rig, "Get", encode_proto(get_of("beta", 0, String())), not_found, "unknown_host_group")
    _refused(rig, "Put", _put("Beta", packages_of(SELF)), invalid, "invalid_host_group")
    _refused(rig, "Put", _put("beta", List[String]()), precondition, "hostkeeper_not_listed")
    _refused(rig, "Put", _put("beta", packages_of("svc")), precondition, "hostkeeper_not_listed")
    var many = packages_of(SELF)
    for n in range(1, 65):
        many.append(String("p", n))
    _refused(rig, "Put", _put("beta", many), invalid, "too_many_packages")
    _refused(rig, "Put", _put("beta", packages_of(SELF, "bad name")), invalid, "invalid_package")
    _refused(rig, "Put", _put("beta", packages_of(SELF, "svc", "svc")), invalid, "invalid_package")
    var policy = empty_policy()
    policy.min_up = 10001
    _refused(
        rig,
        "Put",
        encode_proto(put_of(body("beta", packages_of(SELF), Optional[RolloutPolicy](policy^)), Optional[UInt64]())),
        invalid,
        "invalid_policy",
    )
    _refused(rig, "Put", _put("alpha", packages_of(SELF)), precondition, "generation_mismatch")
    _refused(rig, "Put", _put("beta", packages_of(SELF), Optional[UInt64](1)), precondition, "generation_mismatch")
    var no_reason = put_of(body("beta", packages_of(SELF)), Optional[UInt64]())
    no_reason.reason = String()
    _refused(rig, "Put", encode_proto(no_reason), invalid, "invalid_request")
    var no_group = put_of(body("beta", packages_of(SELF)), Optional[UInt64]())
    no_group.host_group = Optional[ProtoHostGroup]()
    _refused(rig, "Put", encode_proto(no_group), invalid, "invalid_request")
    _refused(rig, "Remove", encode_proto(remove_of("Alpha")), invalid, "invalid_request")
    _refused(rig, "Remove", encode_proto(remove_of("beta")), not_found, "unknown_host_group")
    _refused(rig, "Remove", encode_proto(remove_of("alpha")), precondition, "not_empty")
    _refused(rig, "Move", encode_proto(move_of("Bad_Id", "alpha")), invalid, "invalid_request")
    _refused(rig, "Move", encode_proto(move_of("ghost", "alpha")), not_found, "unknown_host")
    _refused(rig, "Move", encode_proto(move_of("d1", "beta")), not_found, "unknown_host_group")
    _refused(rig, "Move", encode_proto(move_of("d1", "alpha")), precondition, "same_host_group")
    assert_equal(len(rig.fake.audit()), lines)
    assert_equal(len(_listed(rig).host_groups), 1)
    assert_equal(_listed(rig).host_groups[0].generation, UInt64(1))


# Proves: a store that cannot write is INTERNAL `store_failed` and one whose audit line cannot be kept UNAVAILABLE `audit_unavailable`
# for a `Put`, with the group not put; once mended the same `Put` lands.
# Catches: a write answered success over a store that refused it.
def test_a_store_that_cannot_write_is_store_failed_and_a_resend_lands() raises:
    var rig = _rig()
    rig.fake.refuse(store_failure())
    _refused(rig, "Put", _put("beta", packages_of(SELF)), GRPC_INTERNAL, "store_failed")
    rig.fake.heal()
    rig.fake.refuse(audit_failure())
    _refused(rig, "Put", _put("beta", packages_of(SELF)), GRPC_UNAVAILABLE, "audit_unavailable")
    rig.fake.heal()
    assert_equal(len(_listed(rig).host_groups), 0)
    _ = _ok(rig, "Put", _put("beta", packages_of(SELF)))
    assert_equal(len(_listed(rig).host_groups), 1)


# Proves (new): `List` and `Get` page: a limit of 1 over two groups lists one and names a page token, the token continues with the
# other and ends with none; `Get` of a group of two hosts with a limit of 1 lists one host and a token, and the token lists the rest.
# Catches: an adapter that drops the request's limit or page token on the way to the handler.
def test_list_and_get_page_by_their_limit_and_token() raises:
    var rig = _rig()
    rig.hosts.hosts.enroll("d2", "storage", "")
    _ = _ok(rig, "Put", _put("alpha", packages_of(SELF)))
    _ = _ok(rig, "Put", _put("beta", packages_of(SELF)))
    _ = _ok(rig, "Move", encode_proto(move_of("d1", "alpha")))
    _ = _ok(rig, "Move", encode_proto(move_of("d2", "alpha")))
    var first = decode_proto[ListHostGroupsResponse](_ok(rig, "List", encode_proto(list_of(1, String()))))
    assert_equal(len(first.host_groups), 1)
    assert_equal(first.host_groups[0].group.value().name, "alpha")
    assert_true(first.next_page_token != "")
    var second = decode_proto[ListHostGroupsResponse](_ok(rig, "List", encode_proto(list_of(1, first.next_page_token))))
    assert_equal(len(second.host_groups), 1)
    assert_equal(second.host_groups[0].group.value().name, "beta")
    assert_equal(second.next_page_token, "")
    var hosts = decode_proto[GetHostGroupResponse](_ok(rig, "Get", encode_proto(get_of("alpha", 1, String()))))
    assert_equal(len(hosts.node_ids), 1)
    assert_equal(hosts.node_ids[0], "d1")
    assert_true(hosts.next_page_token != "")
    var rest = decode_proto[GetHostGroupResponse](_ok(rig, "Get", encode_proto(get_of("alpha", 1, hosts.next_page_token))))
    assert_equal(len(rest.node_ids), 1)
    assert_equal(rest.node_ids[0], "d2")
    assert_equal(rest.next_page_token, "")


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each of the five calls, a method `HostGroups` does
# not have is UNIMPLEMENTED with no message, and nothing is written.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_host_groups_lacks_are_refused() raises:
    var rig = _rig()
    var lines = len(rig.fake.audit())
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    _refused(rig, "List", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Get", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Put", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Remove", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Move", junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "Nope", encode_proto(list_of(0, String())), GRPC_UNIMPLEMENTED, "")
    assert_equal(len(rig.fake.audit()), lines)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
