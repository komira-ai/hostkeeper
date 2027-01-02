# =============================================================================
# test_operator_ssh.mojo -- `Ssh` of the operator API through `ssh_call` and `ssh_tunnel_open_call` (operator_ssh.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/grpc/tests/ssh.rs:
#   every_method_is_refused_not_configured_for_an_operator
#       -> a_coordinator_with_no_ca_refuses_every_method_not_configured_for_an_operator,
#   ssh_takes_the_operators_credential_on_the_private_listener_only
#       -> an_anonymous_caller_and_a_ci_caller_are_refused_before_the_service_is_reached (the bearer itself is judged by the router, whose matrix is
#          test_operator_credentials; UNIMPLEMENTED on the heartbeat listener is test_operator_table's unserved-method test),
#   signing_and_revoking_answer_over_both_wires_and_refuse_by_token
#       -> signing_and_revoking_answer_and_refuse_by_token (the JSON wire of the gateway is test_operator_wires' and test_gateway_*'s),
#   host_keys_and_pin_host_keys_answer_over_both_wires_with_tunnels
#       -> host_keys_and_pin_host_keys_answer_with_tunnels.
# `Ssh/Tunnel`'s first half (the Rust `ssh_tunnel` adapter) is `ssh_tunnel_open_call`: a_tunnel_opens_for_an_operator_with_a_certificate and
# a_tunnel_is_refused_before_a_frame_is_answered.
#
# Not ported, with the reason: the Rust test that a book that panics is answered `INTERNAL store_failed` (the fourth test of ssh.rs) has no Mojo
# counterpart, for Mojo has no panic to catch; the ledger's own failure (`audit_unavailable`, `store_failed`) is tested in hostkeeper_coordinator_ssh
# (test_ssh_sign, test_ssh_access).
#
# Differences from the Rust: the methods are called as functions with the `Caller` the router admitted (the Rust's tonic requests carry it as an
# extension); a message that does not decode is `invalid_request`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_coordinator_fleet.stream_port import DuplexConn
from hostkeeper_coordinator_fleet.caller import Caller
from hostkeeper_coordinator_ssh.ssh_access import hear_ssh
from hostkeeper_coordinator_ssh.ssh_testing import ED25519_KEY
from hostkeeper_coordinator_ssh.ssh_testing_rig import named, operator_caller
from hostkeeper_coordinator_ssh.ssh_tunnel import open_frame
from hostkeeper_proto.ssh import (
    HostKeysRequest,
    HostKeysResponse,
    PinHostKeysRequest,
    RevokeRequest,
    RevokeResponse,
    SignUserCertRequest,
    SignUserCertResponse,
    TunnelFrame,
)

from hostkeeper_coordinator_api.grpc_status import (
    GrpcStatus,
    GRPC_FAILED_PRECONDITION,
    GRPC_INVALID_ARGUMENT,
    GRPC_NOT_FOUND,
    GRPC_OK,
    GRPC_PERMISSION_DENIED,
    GRPC_UNAUTHENTICATED,
    GRPC_UNIMPLEMENTED,
    GrpcAnswer,
)
from hostkeeper_coordinator_api.operator_ssh import ssh_call, ssh_tunnel_open_call
from hostkeeper_coordinator_api.testing import ApiRig
from hostkeeper_coordinator_api.testing_attach import attach_ssh

comptime FP_A: StaticString = "SHA256:AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"
comptime FP_B: StaticString = "SHA256:BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB"


def _ask[M: Serializable](mut rig: ApiRig, method: String, caller: Caller, request: M) raises -> GrpcAnswer:
    return ssh_call(rig.api, method, caller, Span(encode_proto(request)))


def _sign(host: String, key: String) -> SignUserCertRequest:
    return SignUserCertRequest(key.copy(), String(), host.copy())


def _is(answer: GrpcAnswer, code: UInt8, message: String) -> Bool:
    return answer.status.code == code and answer.status.message == message


# Proves: a coordinator that holds no SSH user CA refuses each of the four unary methods for a listed operator with FAILED_PRECONDITION
# `not_configured` and no message body, so nothing is signed or dialled before the CA and the tunnels exist; `Tunnel`'s first half says the same.
# Catches: a method of `Ssh` that answers UNIMPLEMENTED (not routed) or succeeds with an empty certificate.
def test_a_coordinator_with_no_ca_refuses_every_method_not_configured_for_an_operator() raises:
    """Proves: SignUserCert, Revoke, HostKeys, PinHostKeys and the tunnel's first frame are `not_configured` with no body."""
    var rig = ApiRig()
    var who = operator_caller()
    assert_true(_is(_ask(rig, "SignUserCert", who, _sign("node-07", String(ED25519_KEY))), GRPC_FAILED_PRECONDITION, "not_configured"))
    assert_true(_is(_ask(rig, "Revoke", who, RevokeRequest(String("operator"), UInt64(0))), GRPC_FAILED_PRECONDITION, "not_configured"))
    assert_true(_is(_ask(rig, "HostKeys", who, HostKeysRequest(String("node-07"))), GRPC_FAILED_PRECONDITION, "not_configured"))
    assert_true(
        _is(_ask(rig, "PinHostKeys", who, PinHostKeysRequest(String("node-07"), List[String]())), GRPC_FAILED_PRECONDITION, "not_configured")
    )
    var answer = _ask(rig, "Revoke", who, RevokeRequest(String("operator"), UInt64(0)))
    assert_equal(len(answer.body), 0)
    var opened = ssh_tunnel_open_call(rig.api, who, Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_false(opened.opened())
    assert_true(opened.status.value().code == GRPC_FAILED_PRECONDITION)
    assert_equal(opened.status.value().message, "not_configured")


# Proves: a caller with no credential is UNAUTHENTICATED `unauthorized` and a CI caller PERMISSION_DENIED `forbidden`, for the four unary methods and the
# tunnel, whether or not the coordinator holds a CA (the caller is judged before the bytes are read, so not even an empty message is decoded), and a
# method that is none of the four is UNIMPLEMENTED with no message.
# Catches: a method of `Ssh` that a caller with no credential could call, or one that reads its message before it judges its caller.
def test_an_anonymous_caller_and_a_ci_caller_are_refused_before_the_service_is_reached() raises:
    """Proves: anonymous is `unauthorized`, CI is `forbidden`, on every method, configured or not; an unknown method is UNIMPLEMENTED alone."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-credentials")
    for method in ["SignUserCert", "Revoke", "HostKeys", "PinHostKeys"]:
        var nothing = List[UInt8]()
        var anonymous = ssh_call(rig.api, String(method), Caller.anonymous(), Span(nothing))
        assert_true(_is(anonymous, GRPC_UNAUTHENTICATED, "unauthorized"), String(method))
        var ci = ssh_call(rig.api, String(method), Caller.ci(), Span(nothing))
        assert_true(_is(ci, GRPC_PERMISSION_DENIED, "forbidden"), String(method))
    var tunnel = ssh_tunnel_open_call(rig.api, Caller.anonymous(), Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_true(tunnel.status.value() == _status(GRPC_UNAUTHENTICATED, "unauthorized"))
    var ci_tunnel = ssh_tunnel_open_call(rig.api, Caller.ci(), Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_true(ci_tunnel.status.value() == _status(GRPC_PERMISSION_DENIED, "forbidden"))
    var other = ssh_call(rig.api, "Tunnel", operator_caller(), Span(List[UInt8]()))
    assert_equal(other.status.code, GRPC_UNIMPLEMENTED)
    assert_equal(other.status.message, "")
    assert_equal(len(other.body), 0)
    _ = world^


def _status(code: UInt8, message: String) -> GrpcStatus:
    return GrpcStatus(code, message)


# Proves: a message that is no `SignUserCertRequest` (and none of the three others) is INVALID_ARGUMENT `invalid_request` for an operator, and the
# refusal of a message comes after the judging of the caller.
# Catches: bytes that crash a handler, or an adapter that judges the message before the caller.
def test_bytes_that_are_no_message_are_invalid_request_for_an_operator() raises:
    """Proves: a truncated message is `invalid_request` on each of the four methods."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-invalid")
    var bad = List[UInt8]()
    bad.append(0x0A)
    bad.append(0xFF)
    for method in ["SignUserCert", "Revoke", "HostKeys", "PinHostKeys"]:
        var answer = ssh_call(rig.api, String(method), operator_caller(), Span(bad))
        assert_true(_is(answer, GRPC_INVALID_ARGUMENT, "invalid_request"), String(method))
    _ = world^


# Proves: with the CA configured, `SignUserCert` and `Revoke` answer: a listed operator's key is signed (the key id `operator/<serial>`, a certificate
# line of the key's certificate type), a key that is no key is INVALID_ARGUMENT `bad_key`, a host that is none NOT_FOUND `unknown_host`, and a revocation
# by operator name says how many certificates it revoked, the second time none, and one of an operator with no certificate is NOT_FOUND `unknown_cert`.
# Catches: a refusal that changes its token or its code on the way out.
def test_signing_and_revoking_answer_and_refuse_by_token() raises:
    """Proves: a signed certificate, `bad_key`, `unknown_host`, a revocation that counts two then none, and `unknown_cert`."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-signing", tunnels=False)
    var who = operator_caller()
    var first = _ask(rig, "SignUserCert", who, _sign("node-07", String(ED25519_KEY)))
    assert_equal(first.status.code, GRPC_OK)
    var signed = decode_proto[SignUserCertResponse](first.body.copy())
    assert_equal(signed.key_id, "operator/1")
    assert_true(signed.certificate.startswith(String("ssh-ed25519-cert-v01", chr(64), "openssh.com", " ")), signed.certificate)
    var second = decode_proto[SignUserCertResponse](_ask(rig, "SignUserCert", who, _sign("node-08", String(ED25519_KEY))).body.copy())
    assert_equal(second.key_id, "operator/2")
    assert_true(_is(_ask(rig, "SignUserCert", who, _sign("node-07", "nope")), GRPC_INVALID_ARGUMENT, "bad_key"))
    assert_true(_is(_ask(rig, "SignUserCert", who, _sign("node-99", String(ED25519_KEY))), GRPC_NOT_FOUND, "unknown_host"))
    var revoked = decode_proto[RevokeResponse](_ask(rig, "Revoke", who, RevokeRequest(String("operator"), UInt64(0))).body.copy())
    assert_equal(revoked.revoked, UInt64(2))
    var again = decode_proto[RevokeResponse](_ask(rig, "Revoke", who, RevokeRequest(String("operator"), UInt64(0))).body.copy())
    assert_equal(again.revoked, UInt64(0))
    assert_true(_is(_ask(rig, "Revoke", who, RevokeRequest(String("nobody"), UInt64(0))), GRPC_NOT_FOUND, "unknown_cert"))
    assert_true(_is(_ask(rig, "HostKeys", who, HostKeysRequest(String("node-07"))), GRPC_FAILED_PRECONDITION, "not_configured"))
    _ = world^


# Proves: with the CA and the tunnels, `HostKeys` and `PinHostKeys` answer: no pin at first (state `no_pin`, no fingerprints), a set the host did not
# report refused FAILED_PRECONDITION `not_reported`, the host's reported set pinned (state `pinned`, the set in the answer, and a later `HostKeys` says
# the same), and a host that is none NOT_FOUND `unknown_host`.
# Catches: a refusal that changes its token or its code on the way out, and a pin that is not kept.
def test_host_keys_and_pin_host_keys_answer_with_tunnels() raises:
    """Proves: `no_pin`, `not_reported`, `pinned` with its set, and `unknown_host`."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-keys")
    var who = operator_caller()
    var none = decode_proto[HostKeysResponse](_ask(rig, "HostKeys", who, HostKeysRequest(String("node-07"))).body.copy())
    assert_equal(none.state, "no_pin")
    assert_equal(len(none.fingerprints), 0)
    var reported = List[String]()
    reported.append(String(FP_A))
    world.book.heard("node-07", "192.0.2.7", reported)
    var wrong = List[String]()
    wrong.append(String(FP_B))
    assert_true(_is(_ask(rig, "PinHostKeys", who, PinHostKeysRequest(String("node-07"), wrong^)), GRPC_FAILED_PRECONDITION, "not_reported"))
    var right = List[String]()
    right.append(String(FP_A))
    var pinned = decode_proto[HostKeysResponse](_ask(rig, "PinHostKeys", who, PinHostKeysRequest(String("node-07"), right^)).body.copy())
    assert_equal(pinned.state, "pinned")
    assert_equal(len(pinned.fingerprints), 1)
    assert_equal(pinned.fingerprints[0], String(FP_A))
    var later = decode_proto[HostKeysResponse](_ask(rig, "HostKeys", who, HostKeysRequest(String("node-07"))).body.copy())
    assert_equal(later.state, "pinned")
    assert_true(_is(_ask(rig, "HostKeys", who, HostKeysRequest(String("node-99"))), GRPC_NOT_FOUND, "unknown_host"))
    _ = world^


# Proves: a first half with no frame is refused; an operator with a certificate for a host that a heartbeat announced opens a tunnel through
# `ssh_tunnel_open_call`: the answer is the id of the tunnel and the frame it answers first waits in the tunnels.
# Catches: a first half that answers the id of no tunnel, or one that opens nothing.
def test_a_tunnel_opens_for_an_operator_with_a_certificate() raises:
    """Proves: the open answers an id and no status."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-tunnel")
    var who = operator_caller()
    var signed = decode_proto[SignUserCertResponse](_ask(rig, "SignUserCert", who, _sign("node-07", String(ED25519_KEY))).body.copy())
    assert_equal(signed.key_id, "operator/1")
    var none = ssh_tunnel_open_call(rig.api, who, Optional[TunnelFrame]())
    assert_false(none.opened())
    assert_true(Bool(none.status))
    hear_ssh(rig.api.tunnels, String("node-07"), Optional[String]("192.0.2.7"), List[String]())
    var conn = DuplexConn(64)
    var sshd = conn.peer()
    world.dialer.push(conn^)
    var opened = ssh_tunnel_open_call(rig.api, who, Optional[TunnelFrame](open_frame("node-07", 1)))
    assert_true(opened.opened(), String(opened.status.value().code) if opened.status else String("no status"))
    assert_false(Bool(opened.status))
    assert_true(Bool(rig.api.tunnels.value().take(opened.id.value())))
    _ = sshd^
    _ = world^


# Proves: a tunnel asked for a host that no heartbeat announced, or with a serial no certificate holds, is refused with a status before any frame is answered.
# Catches: a tunnel that opens to a host nobody heard from.
def test_a_tunnel_is_refused_before_a_frame_is_answered() raises:
    """Proves: the open says no id and a status for an unheard host."""
    var rig = ApiRig()
    var world = attach_ssh(rig, "operator-ssh-tunnel-refused")
    var opened = ssh_tunnel_open_call(rig.api, named("bob"), Optional[TunnelFrame](open_frame("node-07", 9)))
    assert_false(opened.opened())
    assert_true(Bool(opened.status))
    _ = world^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
