# =============================================================================
# test_grpc_calls.mojo -- `GrpcEnroll` against a stand-in coordinator on loopback.
# =============================================================================
#
# crates/hostkeeper-enroll/src/grpc/tests.rs, the tests that run a coordinator: the stand-in of `hostkeeper_testkit` serves
# `Enroll`, `Poll` and `Renew` over TLS and HTTP/2 on 127.0.0.1 at a port the kernel picks, under the name `localhost` that its
# certificate names, and records what it was sent. The CA the client trusts is given by a `FakeProbe` (what the handshake probe of
# the Rust crate returned). The stand-in checks no client certificate, so what `Renew` presents is tested in
# test_pair_replaced.mojo. Nothing here waits on a clock.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from runtime_paths import test_tmpdir

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_proto.agent import (
    EnrollResponse,
    EnrollState as PbEnrollState,
    PollResponse,
    PollState as PbPollState,
    RenewResponse,
)
from hostkeeper_steps._sys import mkdir_p, write_private
from hostkeeper_steps.fakes import scratch
from hostkeeper_testkit.coordinator_model import CoordinatorModel
from hostkeeper_testkit.coordinator_model import RPC_ENROLL, RPC_POLL, RPC_RENEW, Refusal as ModelRefusal, Scripted
from hostkeeper_testkit.grpc_stand_in import serve_grpc
from hostkeeper_testkit.loopback import lane
from hostkeeper_testkit.tls_pki import TestPki

from std.pathlib import Path

from hostkeeper_enroll._certs import pem_certificates
from hostkeeper_enroll.grpc import GrpcEnroll, decode_reply
from hostkeeper_enroll.probe import FakeProbe
from hostkeeper_enroll.store_types import CurrentPaths
from hostkeeper_enroll.wire import (
    Claims,
    EnrollAnswer,
    EnrollRequest,
    EnrollState,
    HostId,
    Issued,
    MacNonce,
    Poll,
    PollAnswer,
    Reason,
    RenewAnswer,
    RenewRequest,
    RequestId,
)

comptime TIMEOUT_US = Int64(30_000_000)
comptime NOT_READ = "the coordinator's CA has not been read: presented_ca_der comes first"

# gRPC status codes of the stand-in's answers
comptime INVALID_ARGUMENT = UInt8(3)
comptime NOT_FOUND = UInt8(5)
comptime PERMISSION_DENIED = UInt8(7)
comptime RESOURCE_EXHAUSTED = UInt8(8)
comptime FAILED_PRECONDITION = UInt8(9)
comptime UNAVAILABLE = UInt8(14)


def _bytes(text: String) -> List[UInt8]:
    return List[UInt8](text.as_bytes())


def _repeat(unit: String, count: Int) -> String:
    var out = String()
    for _ in range(count):
        out += unit
    return out^


def _same(a: List[UInt8], b: List[UInt8]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _the_id() -> RequestId:
    return RequestId.of_spki(String("a key").as_bytes())


def _host() -> HostId:
    return HostId.new("web-1").value().copy()


def _full_request() -> EnrollRequest:
    var claims = Claims()
    claims.machine_id = String("machine-1")
    claims.product_serial = String("serial-1")
    claims.product_uuid = String("uuid-1")
    claims.network_addresses.append("02:00:00:00:00:01")
    claims.network_addresses.append("02:00:00:00:00:02")
    claims.mac_serial = String("mac-serial-1")
    claims.platform_uuid = String("platform-uuid-1")
    claims.bmc_mac = String("0c:c4:7a:00:00:01")
    var nonce = List[UInt8]()
    for _ in range(32):
        nonce.append(UInt8(0x5A))
    return EnrollRequest(_bytes("csr-1"), claims^, String("image-1"), Optional[HostId](_host()), MacNonce.new(nonce^))


def _bare_request() -> EnrollRequest:
    return EnrollRequest(_bytes("csr-2"), Claims(), String(), Optional[HostId](), None)


def _unsigned() -> Poll:
    return Poll(_the_id(), List[UInt8](), List[UInt8]())


def _renew_request() -> RenewRequest:
    return RenewRequest(_host(), _bytes("csr-3"))


def _pb_enroll(id: String, state: Int) -> Scripted[EnrollResponse]:
    return Scripted[EnrollResponse].answer(EnrollResponse(id.copy(), PbEnrollState(state)))


def _pb_poll(state: Int) -> PollResponse:
    return PollResponse(PbPollState(state), List[UInt8](), String(), String(), List[UInt8]())


def _nowhere() -> CurrentPaths:
    return CurrentPaths("cert.pem", "ca.pem", "key")


def _dns() -> List[String]:
    var names = List[String]()
    names.append("localhost")
    return names^


def _client(endpoint: String, pki: ArcPointer[TestPki], var current: CurrentPaths) raises -> GrpcEnroll[FakeProbe]:
    """A client of the coordinator at `endpoint` whose CA was read: the pki's."""
    var probe = FakeProbe.giving(Span(pki[].ca_der()))
    var pin = Sha256Hex.parse(pki[].ca_sha256_hex()).value().copy()
    var client = GrpcEnroll[FakeProbe].new(endpoint, probe^, pin^, current^, TIMEOUT_US)
    _ = client.presented_ca_der()
    return client^


def _pair_files(pki: ArcPointer[TestPki], name: String) raises -> CurrentPaths:
    """The files of a current generation, as the store keeps them: the certificate as PEM, the key as PKCS#8 DER."""
    var dir = scratch(test_tmpdir(), name)
    var pair = pki[].host_pair("web-1")
    Path(dir + "/cert.pem").write_text(pair.cert_pem)
    write_private(dir + "/key", Span(pair.key_pkcs8_der))
    return CurrentPaths(dir + "/cert.pem", dir + "/ca.pem", dir + "/key")


def _enroll_failure(mut client: GrpcEnroll[FakeProbe], request: EnrollRequest) -> String:
    try:
        _ = client.enroll(request)
    except e:
        return e.message
    return String()


def _poll_failure(mut client: GrpcEnroll[FakeProbe], poll: Poll) -> String:
    try:
        _ = client.poll(poll)
    except e:
        return e.message
    return String()


def _renew_failure(mut client: GrpcEnroll[FakeProbe], request: RenewRequest) -> String:
    try:
        _ = client.renew(request)
    except e:
        return e.message
    return String()


# Proves Enroll, Poll and Renew go over TLS and HTTP/2 to a coordinator on loopback and reach it field for field: the request of
# Enroll with its claims, image, renewal_of and Mac nonce, an unsigned Poll with an empty nonce and signature answered a nonce, a
# signed Poll with that nonce and the signature given, and a Renew with its CSR; each answer is read into the port's type.
# Catches a field lost or changed on the way, a call to another method, and an answer read as another state.
def test_enroll_poll_and_renew_go_over_tls_to_a_stand_in_coordinator_on_loopback() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var id = _the_id()
    model.script_enroll(_pb_enroll(id.as_str(), PbEnrollState.ENROLL_STATE_PENDING))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _pair_files(pki, "calls_wire"))
    var enrolled = client.enroll(_full_request())
    assert_true(enrolled == EnrollAnswer(id, EnrollState.pending()))
    var challenge = client.poll(_unsigned())
    var nonce = List[UInt8]()
    for _ in range(32):
        nonce.append(UInt8(9))
    assert_true(challenge == PollAnswer.challenge(nonce.copy()))
    var signature = _bytes("a signature")
    var signed = client.poll(Poll(id, nonce.copy(), signature.copy()))
    assert_true(signed == PollAnswer.pending())
    var renewed = client.renew(_renew_request())
    assert_true(renewed.kind == RenewAnswer.ISSUED)
    var issued = renewed.certificate.value().copy()
    assert_equal(issued.host_id, "web-1")
    assert_equal(issued.ca_bundle_pem, "a bundle")
    var certificates = pem_certificates(issued.cert_pem)
    assert_equal(len(certificates), 1)
    assert_true(_same(certificates[0], _bytes("a renewed certificate")))

    var calls = model.calls()
    assert_equal(len(calls), 4)
    assert_equal(calls[0].rpc, RPC_ENROLL)
    assert_equal(calls[1].rpc, RPC_POLL)
    assert_equal(calls[2].rpc, RPC_POLL)
    assert_equal(calls[3].rpc, RPC_RENEW)
    var request = calls[0].enroll.value().copy()
    assert_true(_same(request.csr_der, _bytes("csr-1")))
    assert_equal(request.image, "image-1")
    assert_equal(request.renewal_of, "web-1")
    assert_equal(len(request.mac_nonce), 32)
    assert_equal(Int(request.mac_nonce[0]), 0x5A)
    assert_equal(len(request.host_key_fingerprints), 0)
    var claims = request.claims.value().copy()
    assert_equal(claims.machine_id, "machine-1")
    assert_equal(claims.dmi_serial, "serial-1")
    assert_equal(claims.product_uuid, "uuid-1")
    assert_equal(len(claims.addresses), 2)
    assert_equal(claims.addresses[1], "02:00:00:00:00:02")
    assert_equal(claims.mac_serial, "mac-serial-1")
    assert_equal(claims.platform_uuid, "platform-uuid-1")
    assert_equal(claims.bmc_mac, "0c:c4:7a:00:00:01")
    var first = calls[1].poll.value().copy()
    assert_equal(first.request_id, id.as_str())
    assert_equal(len(first.nonce), 0)
    assert_equal(len(first.signature), 0)
    var second = calls[2].poll.value().copy()
    assert_equal(second.request_id, id.as_str())
    assert_true(_same(second.nonce, nonce))
    assert_true(_same(second.signature, signature))
    assert_true(_same(calls[3].renew.value().csr_der, _bytes("csr-3")))
    var finished = serving.finish()
    assert_equal(finished.requests_handled, 4)
    rt.shutdown()


# Proves a post with no claims and no nonce reaches the coordinator as empty strings and an empty nonce, with an empty claims
# message present; and that the answer PENDING and DUPLICATE_CLAIM are read as pending, UNSPECIFIED as decided.
# Catches an absent claim sent as something else, an absent claims message left out, and a post answered UNSPECIFIED taken as an error.
def test_an_enroll_is_sent_bare_and_its_answers_are_read() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var id = _the_id()
    model.script_enroll(_pb_enroll(id.as_str(), PbEnrollState.ENROLL_STATE_PENDING))
    model.script_enroll(_pb_enroll(id.as_str(), PbEnrollState.ENROLL_STATE_DUPLICATE_CLAIM))
    model.script_enroll(_pb_enroll(id.as_str(), PbEnrollState.ENROLL_STATE_UNSPECIFIED))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _nowhere())
    assert_true(client.enroll(_bare_request()) == EnrollAnswer(id, EnrollState.pending()))
    assert_true(client.enroll(_full_request()) == EnrollAnswer(id, EnrollState.pending()))
    assert_true(client.enroll(_full_request()) == EnrollAnswer(id, EnrollState.decided()))
    var calls = model.calls()
    var bare = calls[0].enroll.value().copy()
    assert_true(_same(bare.csr_der, _bytes("csr-2")))
    assert_equal(bare.image, "")
    assert_equal(bare.renewal_of, "")
    assert_equal(len(bare.mac_nonce), 0)
    var claims = bare.claims.value().copy()
    assert_equal(claims.machine_id, "")
    assert_equal(len(claims.addresses), 0)
    _ = serving.finish()
    rt.shutdown()


# Proves an Enroll answer the port cannot represent (a request id that is not lower-case hex, a state this daemon does not know)
# is a transport error with the Rust text.
# Catches such an answer taken for an answer or given a default.
def test_an_enroll_answer_the_port_cannot_represent_is_a_transport_error() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var id = _the_id()
    var upper = id.as_str().upper()
    model.script_enroll(_pb_enroll(upper, PbEnrollState.ENROLL_STATE_PENDING))
    model.script_enroll(_pb_enroll(id.as_str(), 99))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _nowhere())
    assert_equal(
        _enroll_failure(client, _bare_request()),
        'Enroll answered the request id "' + upper + '", which is not 64 lower-case hex digits',
    )
    assert_equal(_enroll_failure(client, _bare_request()), "Enroll answered state 99, which this daemon does not know")
    _ = serving.finish()
    rt.shutdown()


# Proves a Poll answer is read as its state: PENDING is pending, DENIED is denied with the reason `denied`, ISSUED carries the host
# id, the certificate as PEM of the DER the coordinator sent, and the bundle; a state this daemon does not know is an error.
# Catches a Poll answer read as another state, and a certificate whose DER is not the one sent.
def test_poll_answers_are_read_into_the_ports_types() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var pair = pki[].host_pair("web-1")
    model.script_poll(Scripted[PollResponse].answer(_pb_poll(PbPollState.POLL_STATE_PENDING)))
    model.script_poll(Scripted[PollResponse].answer(_pb_poll(PbPollState.POLL_STATE_DENIED)))
    model.script_poll(
        Scripted[PollResponse].answer(
            PollResponse(
                PbPollState(PbPollState.POLL_STATE_ISSUED), pair.cert_der.copy(), String("web-1"), pki[].ca_pem(), List[UInt8]()
            )
        )
    )
    model.script_poll(Scripted[PollResponse].answer(_pb_poll(7)))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _nowhere())
    assert_true(client.poll(_unsigned()) == PollAnswer.pending())
    assert_true(client.poll(_unsigned()) == PollAnswer.denied(Reason.new("denied").value().copy()))
    assert_true(
        client.poll(_unsigned()) == PollAnswer.issued(Issued(String("web-1"), pair.cert_pem.copy(), pki[].ca_pem()))
    )
    assert_equal(_poll_failure(client, _unsigned()), "Poll answered state 7, which this daemon does not know")
    _ = serving.finish()
    rt.shutdown()


# Proves a refusal of Enroll or Poll (a gRPC status) is a transport error that names the call, the code and the message, and that a
# long message from the coordinator is repeated only in its first 64 characters.
# Catches a refusal lost or turned into an answer, and a long message repeated whole.
def test_a_status_answering_enroll_or_poll_is_a_transport_error_naming_it() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    model.script_enroll(Scripted[EnrollResponse].status(ModelRefusal.token(RESOURCE_EXHAUSTED, "pending_full")))
    model.script_enroll(Scripted[EnrollResponse].status(ModelRefusal.token(INVALID_ARGUMENT, _repeat("x", 100))))
    model.script_poll(Scripted[PollResponse].status(ModelRefusal.token(NOT_FOUND, "unknown_request")))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _nowhere())
    assert_equal(
        _enroll_failure(client, _bare_request()), 'Enroll was answered with the status ResourceExhausted: "pending_full"'
    )
    assert_equal(
        _enroll_failure(client, _bare_request()),
        'Enroll was answered with the status InvalidArgument: "' + _repeat("x", 64) + '"',
    )
    assert_equal(_poll_failure(client, _unsigned()), 'Poll was answered with the status NotFound: "unknown_request"')
    _ = serving.finish()
    rt.shutdown()


# Proves a Renew answer is read into the port's type: a certificate is handed on with the host id of the request and its PEM, a
# status whose message is one reason token is a refusal carrying it (whatever the code), and any other status is a transport error.
# Catches a refusal carried as an error or lost, and any other status taken for a refusal.
def test_renew_answers_are_read_into_the_ports_types() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var pair = pki[].host_pair("web-1")
    model.script_renew(
        Scripted[RenewResponse].answer(RenewResponse(pair.cert_der.copy(), pki[].ca_pem()))
    )
    model.script_renew(Scripted[RenewResponse].status(ModelRefusal.token(PERMISSION_DENIED, "denied")))
    model.script_renew(Scripted[RenewResponse].status(ModelRefusal.token(FAILED_PRECONDITION, "host_excluded")))
    model.script_renew(Scripted[RenewResponse].status(ModelRefusal.token(UNAVAILABLE, "try again later")))
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), pki, _pair_files(pki, "calls_renew"))
    var request = _renew_request()
    assert_true(
        client.renew(request) == RenewAnswer.issued(Issued(String("web-1"), pair.cert_pem.copy(), pki[].ca_pem()))
    )
    assert_true(client.renew(request) == RenewAnswer.refused(Reason.new("denied").value().copy()))
    assert_true(client.renew(request) == RenewAnswer.refused(Reason.new("host_excluded").value().copy()))
    assert_equal(
        _renew_failure(client, request), 'Renew was answered with the status Unavailable: "try again later"'
    )
    assert_true(_same(model.calls()[0].renew.value().csr_der, _bytes("csr-3")))
    _ = serving.finish()
    rt.shutdown()


# Proves a reply that is no message of the type is the status Internal of its call, naming it.
# Catches a bad reply taken for an empty message.
def test_a_reply_that_is_no_message_is_the_status_internal() raises:
    var seen = String()
    var garbage = List[UInt8]()
    garbage.append(UInt8(0xFF))
    try:
        _ = decode_reply[PollResponse]("Poll", garbage^)
    except e:
        seen = e.message
    assert_true(seen.startswith("Poll was answered with the status Internal: "), seen)


# Proves a connection after the probe to a coordinator whose chain ends in another CA than the one read fails its handshake and
# gives the coordinator nothing: the CA read is the only root of the call.
# Catches a call that trusts the CA of whatever answers, and a request sent before the handshake is judged.
def test_a_new_connection_to_a_coordinator_of_another_ca_fails_the_handshake() raises:
    var rt = lane()
    var read = ArcPointer[TestPki](TestPki())
    var other = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(other.copy())
    var serving = serve_grpc(rt, other[].server_identity(_dns()), model.copy())
    var client = _client(serving.endpoint(), read, _nowhere())
    var said = _enroll_failure(client, _bare_request())
    assert_true(said.startswith("cannot connect to localhost:" + String(serving.port) + ": "), said)
    assert_true(("handshake failed" in said), said)
    assert_equal(len(model.calls()), 0)
    var finished = serving.finish()
    assert_equal(finished.requests_handled, 0)
    rt.shutdown()


# Proves a renewal that starts without the host's certificate or key, with a key that is not one, or with a key that is not the
# certificate's, is a transport error that names the file or the TLS setup, and the coordinator receives nothing.
# Catches a renewal that dials with half an identity, and a mismatched pair sent on.
def test_a_renewal_without_a_usable_certificate_and_key_sends_nothing() raises:
    var rt = lane()
    var pki = ArcPointer[TestPki](TestPki())
    var model = CoordinatorModel.double(pki.copy())
    var serving = serve_grpc(rt, pki[].server_identity(_dns()), model.copy())
    var endpoint = serving.endpoint()
    var good = _pair_files(pki, "calls_files")
    var dir = test_tmpdir() + "/calls_files"
    var missing = dir + "/missing"
    Path(dir + "/garbage").write_text("not a key")
    var other = pki[].host_pair("web-2")
    write_private(dir + "/other-key", Span(other.key_pkcs8_der))

    var no_cert = _client(endpoint, pki, CurrentPaths(missing, good.ca, good.key))
    assert_equal(
        _renew_failure(no_cert, _renew_request()),
        "cannot read the host certificate " + missing + ": No such file or directory (os error 2)",
    )
    var no_key = _client(endpoint, pki, CurrentPaths(good.cert, good.ca, missing))
    assert_equal(
        _renew_failure(no_key, _renew_request()),
        "cannot read the host key " + missing + ": No such file or directory (os error 2)",
    )
    var prefix = "cannot set up TLS for localhost:" + String(serving.port) + ": "
    var garbage = _client(endpoint, pki, CurrentPaths(good.cert, good.ca, dir + "/garbage"))
    assert_true(_renew_failure(garbage, _renew_request()).startswith(prefix))
    var mismatch = _client(endpoint, pki, CurrentPaths(good.cert, good.ca, dir + "/other-key"))
    assert_equal(
        _renew_failure(mismatch, _renew_request()), prefix + "the host key is not the key of the host certificate"
    )
    assert_equal(len(model.calls()), 0)
    _ = serving.finish()
    rt.shutdown()


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
