# =============================================================================
# test_operator_layout_rpc.mojo -- the twelve calls of `Layout` as the operator API answers them: the adapter `layout_call`.
# =============================================================================
#
# The adapter of crates/hostkeeper-coordinator/src/grpc/operator_layout.rs "has no rule of its own: each method calls its handler
# in operator_layout with the caller the router admitted, and a refusal is the status `refusal::layout` makes of it". These tests
# prove those three things over the twelve methods, with the handlers' own tests (the groups' test_operator_layout*.mojo, which port
# operator_layout_tests.rs, operator_layout_sled_tests.rs) left where they are: the caller is judged first, the request is read from
# its protobuf bytes, the answer is the handler's encoded response, and each refusal of the handler is the status of its value in
# `LayoutRefusal` (the code, and the token as the message).
#
# Ports (over the adapter): `the_calls_build_the_layout_and_each_write_is_audited` and the sled and device builds of
# operator_layout_tests.rs and operator_layout_sled_tests.rs as the one build below; `a_refused_write_changes_nothing_and_leaves_no_
# audit_line` and `the_sixty_fifth_row_is_refused_as_capacity` as the status table; the `Layout` rows of `every_operator_method_
# admits_exactly_its_credential` (credentials.rs; its gRPC half is G7's `test_operator_credentials`) as the caller test.
#
# Differences from the Rust: there is no Rust test file for the `Layout` adapter (the gateway half is test_operator_wires'); the
# tests of the status of each refusal, of the bytes that are no message and of a method `Layout` lacks are new.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from proto_codec import decode_proto, encode_proto

from hostkeeper_proto.layout import (
    AddLayoutRowResponse,
    GetLayoutRequest,
    GetLayoutResponse,
    PlaceLayoutResponse,
    PutLayoutDeviceResponse,
    PutLayoutNameResponse,
    PutLayoutRackResponse,
    PutLayoutSledResponse,
    RemoveLayoutRowResponse,
)

from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_groups.testing import caller
from hostkeeper_coordinator_groups.testing_calls import (
    add_row,
    entry_subject,
    host_subject,
    name_of,
    on_sled,
    place_at,
    rack_of,
    remove_device,
    remove_rack,
    remove_row,
    remove_sled,
    sled_at,
    switch,
    unplace,
)
from hostkeeper_coordinator_store.fake import audit_failure, store_failure

from hostkeeper_coordinator_api.grpc_status import (
    GRPC_ALREADY_EXISTS,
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
from hostkeeper_coordinator_api.operator_layout_rpc import layout_call
from hostkeeper_coordinator_api.testing import ApiRig

comptime _BMC = 1
"""`NETWORK_ROLE_BMC`."""


def _call(mut rig: ApiRig, method: String, who: Caller, bytes: List[UInt8]) -> GrpcAnswer:
    """`Layout.<method>` of the encoded request `bytes` as `who`, over the adapter."""
    return layout_call(rig.api, method, who, Span(bytes))


def _ok(mut rig: ApiRig, method: String, bytes: List[UInt8]) raises -> List[UInt8]:
    """The encoded answer of the operator's call, which must be an OK one."""
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus.ok())
    return answer.body.copy()


def _refused(mut rig: ApiRig, method: String, bytes: List[UInt8], code: UInt8, token: String) raises:
    """The operator's call is refused as `code` with the message `token` and answers no message."""
    var answer = _call(rig, method, caller(), bytes)
    assert_equal(answer.status, GrpcStatus(code, token))
    assert_equal(len(answer.body), 0)


def _get(mut rig: ApiRig) raises -> GetLayoutResponse:
    return decode_proto[GetLayoutResponse](_ok(rig, "Get", encode_proto(GetLayoutRequest())))


def _audit_lines(rig: ApiRig) -> Int:
    return len(rig.fake.audit())


def _all_methods() -> List[String]:
    var out = List[String]()
    out.append(String("Get"))
    out.append(String("PutName"))
    out.append(String("AddRow"))
    out.append(String("RemoveRow"))
    out.append(String("PutRack"))
    out.append(String("RemoveRack"))
    out.append(String("Place"))
    out.append(String("Unplace"))
    out.append(String("PutDevice"))
    out.append(String("RemoveDevice"))
    out.append(String("PutSled"))
    out.append(String("RemoveSled"))
    return out^


def _requests() raises -> List[List[UInt8]]:
    """A well-formed request for each of `_all_methods`, in its order, that the operator's call would accept on a layout that has a
    row-1, a rack-1 and placements."""
    var out = List[List[UInt8]]()
    out.append(encode_proto(GetLayoutRequest()))
    out.append(encode_proto(name_of(String("Lab"), String())))
    out.append(encode_proto(add_row()))
    out.append(encode_proto(remove_row(String("row-1"))))
    out.append(encode_proto(rack_of(String("row-1"), 10)))
    out.append(encode_proto(remove_rack(String("rack-1"))))
    out.append(encode_proto(place_at(host_subject("a"), String("rack-1"), 1, 1)))
    out.append(encode_proto(unplace(String("a"))))
    out.append(encode_proto(switch(String("sw"), _BMC)))
    out.append(encode_proto(remove_device(String("net.1"))))
    out.append(encode_proto(sled_at(String("rack-1"), 5, 2)))
    out.append(encode_proto(remove_sled(String("sled-1"))))
    return out^


# Proves: each of the twelve methods answers its handler's response over the adapter, as the operator: a name, a row, a rack, a
# placement on a rack and on a sled, a network device, a sled, and then their removals, each write one audit line, and `Get` reads
# the whole back.
# Catches: a method of `Layout` wired to another's handler, or one whose answer is not the handler's.
def test_the_calls_build_the_layout_and_each_write_is_audited() raises:
    var rig = ApiRig()
    var named = decode_proto[PutLayoutNameResponse](_ok(rig, "PutName", encode_proto(name_of(String("Lab 1"), String("first")))))
    assert_equal(named.name, "Lab 1")
    assert_equal(named.entry.value().reason.value(), "first")
    var row = decode_proto[AddLayoutRowResponse](_ok(rig, "AddRow", encode_proto(add_row()))).row.value().copy()
    assert_equal(row.id, "row-1")
    var rack = decode_proto[PutLayoutRackResponse](_ok(rig, "PutRack", encode_proto(rack_of(String("row-1"), 24)))).rack.value().copy()
    assert_equal(rack.id, "rack-1")
    assert_equal(rack.height_u, 24)
    var placed = decode_proto[PlaceLayoutResponse](_ok(rig, "Place", encode_proto(place_at(host_subject("n1"), String("rack-1"), 5, 2))))
    assert_equal(placed.placement.value().u, 5)
    var wide = sled_at(String("rack-1"), 10, 3)
    wide.slots = 8  # a sled left with no slots has one (operator_layout.rs, `request.slots == 0`), and the test places on slot 1
    var on_a_sled = decode_proto[PutLayoutSledResponse](_ok(rig, "PutSled", encode_proto(wide)))
    assert_equal(on_a_sled.sled.value().id, "sled-2")
    var carried = decode_proto[PlaceLayoutResponse](
        _ok(rig, "Place", encode_proto(on_sled(host_subject("n2"), String("sled-2"), Optional[UInt32](1))))
    )
    assert_equal(carried.placement.value().sled, "sled-2")
    assert_equal(carried.placement.value().slot, 1)
    var device = decode_proto[PutLayoutDeviceResponse](_ok(rig, "PutDevice", encode_proto(switch(String("bmc-switch"), _BMC))))
    assert_equal(device.device.value().id, "net.1")
    _ = _ok(rig, "Place", encode_proto(place_at(entry_subject("net.1"), String("rack-1"), 20, 1)))
    var read = _get(rig)
    assert_equal(read.name, "Lab 1")
    assert_equal(len(read.rows), 1)
    assert_equal(len(read.racks), 1)
    assert_equal(len(read.placements), 3)
    assert_equal(len(read.devices), 1)
    assert_equal(len(read.sleds), 3)
    var lines = _audit_lines(rig)
    assert_equal(lines, 8)
    _ = _ok(rig, "Unplace", encode_proto(unplace(String("n2"))))
    _ = _ok(rig, "RemoveSled", encode_proto(remove_sled(String("sled-2"))))
    _ = _ok(rig, "RemoveDevice", encode_proto(remove_device(String("net.1"))))
    _ = _ok(rig, "Unplace", encode_proto(unplace(String("n1"))))
    _ = _ok(rig, "RemoveRack", encode_proto(remove_rack(String("rack-1"))))
    var removed = decode_proto[RemoveLayoutRowResponse](_ok(rig, "RemoveRow", encode_proto(remove_row(String("row-1")))))
    assert_equal(removed.entry.value().reason.value(), "layout edit")
    var after = _get(rig)
    assert_equal(len(after.rows) + len(after.racks) + len(after.placements) + len(after.devices) + len(after.sleds), 0)
    assert_equal(_audit_lines(rig), lines + 6)


# Proves: every one of the twelve methods refuses no caller UNAUTHENTICATED `unauthorized` and CI PERMISSION_DENIED `forbidden`,
# with no message, before the request is read (bytes that are no message get the same refusal), and writes nothing.
# Catches: a method of `Layout` that CI's token, or a call no one admitted, can reach.
def test_every_method_refuses_a_caller_that_is_not_the_operator() raises:
    var rig = ApiRig()
    _ = _ok(rig, "AddRow", encode_proto(add_row()))
    _ = _ok(rig, "PutRack", encode_proto(rack_of(String("row-1"), 10)))
    var before = _get(rig)
    var lines = _audit_lines(rig)
    var methods = _all_methods()
    var requests = _requests()
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    for i in range(len(methods)):
        var nobody = _call(rig, methods[i], Caller.anonymous(), requests[i])
        assert_equal(nobody.status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
        assert_equal(len(nobody.body), 0)
        var by_ci = _call(rig, methods[i], Caller.ci(), requests[i])
        assert_equal(by_ci.status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
        assert_equal(len(by_ci.body), 0)
        assert_equal(_call(rig, methods[i], Caller.anonymous(), junk).status, GrpcStatus(GRPC_UNAUTHENTICATED, "unauthorized"))
        assert_equal(_call(rig, methods[i], Caller.ci(), junk).status, GrpcStatus(GRPC_PERMISSION_DENIED, "forbidden"))
    var after = _get(rig)
    assert_equal(len(after.rows), len(before.rows))
    assert_equal(len(after.racks), len(before.racks))
    assert_equal(_audit_lines(rig), lines)


# Proves: each refusal of the handlers reaches the caller as the status of its value: a placement over another is FAILED_PRECONDITION
# `overlap`, one past the rack `out_of_rack`, a row or rack that holds something `in_use`, an unknown row, rack, placement, device
# and sled NOT_FOUND with their own tokens, a device name taken ALREADY_EXISTS `name_taken`, a placement with a U of 0 and a name
# with markup INVALID_ARGUMENT `invalid_request`; none changes the layout or writes an audit line.
# Catches: a refusal that changes code or token on the way out, or a refused call that still writes.
def test_each_refusal_is_the_status_of_its_value_and_changes_nothing() raises:
    var rig = ApiRig()
    _ = _ok(rig, "AddRow", encode_proto(add_row()))
    _ = _ok(rig, "PutRack", encode_proto(rack_of(String("row-1"), 10)))
    _ = _ok(rig, "Place", encode_proto(place_at(host_subject("a"), String("rack-1"), 3, 2)))
    _ = _ok(rig, "PutDevice", encode_proto(switch(String("sw"), _BMC)))
    var lines = _audit_lines(rig)
    var rack = String("rack-1")
    var precondition = GRPC_FAILED_PRECONDITION
    _refused(rig, "Place", encode_proto(place_at(host_subject("b"), rack, 4, 2)), precondition, "overlap")
    _refused(rig, "Place", encode_proto(place_at(host_subject("b"), rack, 10, 2)), precondition, "out_of_rack")
    _refused(rig, "Place", encode_proto(place_at(host_subject("b"), String("rack-9"), 1, 1)), GRPC_NOT_FOUND, "unknown_rack")
    _refused(rig, "Place", encode_proto(place_at(host_subject("b"), rack, 0, 1)), GRPC_INVALID_ARGUMENT, "invalid_request")
    _refused(rig, "RemoveRow", encode_proto(remove_row(String("row-1"))), precondition, "in_use")
    _refused(rig, "RemoveRack", encode_proto(remove_rack(rack)), precondition, "in_use")
    _refused(rig, "RemoveRow", encode_proto(remove_row(String("row-7"))), GRPC_NOT_FOUND, "unknown_row")
    _refused(rig, "PutRack", encode_proto(rack_of(String("row-7"), 5)), GRPC_NOT_FOUND, "unknown_row")
    _refused(rig, "Unplace", encode_proto(unplace(String("zz"))), GRPC_NOT_FOUND, "unknown_placement")
    _refused(rig, "RemoveDevice", encode_proto(remove_device(String("net.9"))), GRPC_NOT_FOUND, "unknown_device")
    _refused(rig, "RemoveSled", encode_proto(remove_sled(String("sled-9"))), GRPC_NOT_FOUND, "unknown_sled")
    _refused(rig, "PutDevice", encode_proto(switch(String("sw"), _BMC)), GRPC_ALREADY_EXISTS, "name_taken")
    _refused(rig, "PutName", encode_proto(name_of(String("<b>"), String())), GRPC_INVALID_ARGUMENT, "invalid_request")
    assert_equal(_audit_lines(rig), lines)
    assert_equal(len(_get(rig).placements), 1)


# Proves: the layout holds at most 64 rows, and the 65th `AddRow` is FAILED_PRECONDITION `capacity`, with nothing added.
# Catches: a layout grown without bound through the API, or a capacity refusal answered as another token.
def test_the_sixty_fifth_row_is_capacity() raises:
    var rig = ApiRig()
    for _ in range(64):
        _ = _ok(rig, "AddRow", encode_proto(add_row()))
    _refused(rig, "AddRow", encode_proto(add_row()), GRPC_FAILED_PRECONDITION, "capacity")
    assert_equal(len(_get(rig).rows), 64)


# Proves: a store that cannot write is INTERNAL `store_failed` and one whose audit line cannot be kept UNAVAILABLE `audit_unavailable`,
# with nothing changed; once mended the same call lands.
# Catches: a write answered success over a store that refused it.
def test_a_store_that_cannot_write_is_store_failed_and_a_resend_lands() raises:
    var rig = ApiRig()
    rig.fake.refuse(store_failure())
    _refused(rig, "AddRow", encode_proto(add_row()), GRPC_INTERNAL, "store_failed")
    rig.fake.heal()
    assert_equal(len(_get(rig).rows), 0)
    rig.fake.refuse(audit_failure())
    _refused(rig, "AddRow", encode_proto(add_row()), GRPC_UNAVAILABLE, "audit_unavailable")
    rig.fake.heal()
    assert_equal(len(_get(rig).rows), 0)
    _ = _ok(rig, "AddRow", encode_proto(add_row()))
    assert_equal(len(_get(rig).rows), 1)


# Proves (new): bytes that are no message are INVALID_ARGUMENT `invalid_request` for each of the twelve methods, a method `Layout`
# does not have is UNIMPLEMENTED with no message, and neither writes.
# Catches: an adapter that raises out of the dispatch on bytes a client sent.
def test_bytes_that_are_no_message_and_a_method_layout_lacks_are_refused() raises:
    var rig = ApiRig()
    var lines = _audit_lines(rig)
    var junk: List[UInt8] = [0xFF, 0xFF, 0xFF]
    var methods = _all_methods()
    for i in range(len(methods)):
        if methods[i] == "Get":
            continue
        _refused(rig, methods[i], junk, GRPC_INVALID_ARGUMENT, "invalid_request")
    var other = _call(rig, "Nope", caller(), encode_proto(GetLayoutRequest()))
    assert_equal(other.status, GrpcStatus(GRPC_UNIMPLEMENTED, ""))
    assert_equal(len(other.body), 0)
    assert_equal(_audit_lines(rig), lines)
    assert_true(len(_get(rig).rows) == 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
