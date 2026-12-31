# =============================================================================
# test_grpc_stand_in.mojo -- the stand-in coordinator on the wire: komira's HttpServer over TLS with ALPN h2 on loopback
# (port 0), answered from a CoordinatorModel, called with komira's own gRPC client.
# =============================================================================
#
# The server runs on an I/O lane thread and the client blocks on the test thread, as the consumers' tests use them. The
# framing of requests and answers (the gRPC codec, the percent-encoded message of a status, the refusal of other
# codecs, unknown methods, malformed bodies and streaming calls) is also held without a socket, by calling the dispatch
# seam directly. Every wait of the server is a count; no test reads a clock or sleeps.
# =============================================================================

from http_core.transport.grpc_metadata import GrpcMetadata
from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from connect import GRPC_CONTENT_TYPE_PROTO, grpc_decode_unary, grpc_encode_unary, grpc_percent_encode_message
from crypto.cert import P256PrivateKey, csr_build
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto, parse_grpc_error_message
from http_client.client import HttpClient
from http_client.client_tls import ClientIdentity, ClientTlsConnector, TlsTrust
from http_client.url import Url
from http_core.tls import tls_init
from http_core.transport.grpc_emit import GRPC_KIND_SERVER_STREAM, GRPC_KIND_UNARY
from http_core.transport.grpc_metadata import GrpcMetadata
from http_core.transport.kernel_tcp import KernelTcpConnector
from proto_codec import Serializable, decode_proto, encode_proto
from runtime_paths import test_tmpdir

from hostkeeper_enrollment import KeyHash
from hostkeeper_proto.agent import (
    Claims,
    EnrollRequest,
    EnrollResponse,
    EnrollState,
    HeartbeatRequest,
    HeartbeatResponse,
    PollRequest,
    PollResponse,
    PollState,
    RenewRequest,
    RenewResponse,
)
from hostkeeper_testkit.coordinator_model import (
    CoordinatorModel,
    RPC_HEARTBEAT,
    Refusal,
    Scripted,
    empty_heartbeat_response,
)
from hostkeeper_testkit.grpc_stand_in import (
    ENROLL_PATH,
    GrpcServing,
    HEARTBEAT_PATH,
    POLL_PATH,
    RENEW_PATH,
    StandInGrpc,
    serve_grpc,
)
from hostkeeper_testkit.loopback import closed_port, lane
from hostkeeper_testkit.p256_sign import sign_p256_der
from hostkeeper_testkit.tls_pki import TestPki

comptime _Rt = BlockingRuntime[NoopSink]
comptime _Tls = ClientTlsConnector[KernelTcpConnector]
comptime _REQUEST_TIMEOUT_US = 10_000_000
comptime _GRPC = "application/grpc+proto"


def _pki() raises -> ArcPointer[TestPki]:
    return ArcPointer[TestPki](TestPki())


@fieldwise_init
struct _Host(Movable):
    var pkcs8: List[UInt8]
    var csr: List[UInt8]
    var request_id: String


def _host() raises -> _Host:
    var key = P256PrivateKey.generate()
    var spki = key.public_key_der()
    return _Host(key.pkcs8_der(), csr_build(key, String("host:pending")), KeyHash.of_spki(Span(spki)).to_hex())


def _enroll_of(csr: List[UInt8]) -> EnrollRequest:
    return EnrollRequest(csr.copy(), Optional[Claims](), String("image"), String(), List[UInt8](), List[String]())


def _unsigned(request_id: String) -> PollRequest:
    return PollRequest(request_id.copy(), List[UInt8](), List[UInt8]())


def _signed(host: _Host, nonce: List[UInt8]) raises -> PollRequest:
    var tag = String("hostkeeper-enroll-poll-v1")
    var id = host.request_id.copy()
    var message = List[UInt8]()
    for b in tag.as_bytes():
        message.append(b)
    message.append(UInt8(0))
    for b in id.as_bytes():
        message.append(b)
    message.append(UInt8(0))
    for b in nonce:
        message.append(b)
    var signature = sign_p256_der(Span(host.pkcs8), Span(message))
    return PollRequest(host.request_id.copy(), nonce.copy(), signature^)


def _heartbeat_request() raises -> HeartbeatRequest:
    return decode_proto[HeartbeatRequest](List[UInt8]())


def _client(pki: ArcPointer[TestPki], port: Int, identity: Optional[ClientIdentity]) raises -> GrpcClient[_Tls]:
    """The caller's gRPC client: trusts the pki's CA only, offers h2, presents `identity` when it has one."""
    var connector = _Tls(KernelTcpConnector.new(), TlsTrust(pem=pki[].ca_pem()), identity.copy(), True)
    var http = HttpClient[_Tls].with_request_timeout_us(connector^, _REQUEST_TIMEOUT_US)
    return GrpcClient[_Tls](http^, Url.https(String("localhost"), UInt16(port), String("/")))


def _plain_client(pki: ArcPointer[TestPki], port: Int) raises -> GrpcClient[_Tls]:
    return _client(pki, port, Optional[ClientIdentity]())


def _call_raw(mut client: GrpcClient[_Tls], path: String, bytes: List[UInt8]) raises -> List[UInt8]:
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var token = CancellationToken.new()
    var result = client.unary_call[_Rt, ProtocolGrpcProto](path, Span(bytes), CallOptions(), 0, reactor, token)
    return result.message_bytes.copy()


def _call[Resp: Serializable, Req: Serializable](mut client: GrpcClient[_Tls], path: String, request: Req) raises -> Resp:
    return decode_proto[Resp](_call_raw(client, path, encode_proto(request)))


def _error_of[Req: Serializable](mut client: GrpcClient[_Tls], path: String, request: Req) raises -> Tuple[UInt8, String]:
    """The status and message a call fails with, read as komira's client words them: `[grpc:<code>] <message>`."""
    var text = String()
    try:
        _ = _call_raw(client, path, encode_proto(request))
    except e:
        text = String(e)
    if text.byte_length() == 0:
        raise Error("the call was answered")
    return parse_grpc_error_message(text)


def _serve(
    mut rt: PerCoreAsyncRuntime[NoopSink], pki: ArcPointer[TestPki], model: CoordinatorModel, max_rounds: Int = 200_000
) raises -> GrpcServing:
    var names = List[String]()
    names.append(String("localhost"))
    return serve_grpc(rt, pki[].server_identity(names), model.copy(), max_rounds=max_rounds)


# ---- on the wire -------------------------------------------------------------------------------------------------


# Proves a heartbeat over h2 is answered with the scripted response, then with an empty one once the script is spent, each
# recorded, and the server wrote one response per call.
# Catches a stand-in that does not speak h2 or the gRPC framing, a script not consumed in order, or a response not counted.
def test_a_heartbeat_over_h2_is_answered_with_the_scripted_response_and_recorded() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var model = CoordinatorModel(pki)
    var scripted = empty_heartbeat_response()
    scripted.features.append(String("halt-v1"))
    model.script_heartbeat(Scripted[HeartbeatResponse].answer(scripted^))
    var serving = _serve(rt, pki, model)
    var client = _plain_client(pki, serving.port)
    var first = _call[HeartbeatResponse](client, HEARTBEAT_PATH, _heartbeat_request())
    assert_equal(len(first.features), 1)
    assert_equal(first.features[0], "halt-v1")
    var second = _call[HeartbeatResponse](client, HEARTBEAT_PATH, _heartbeat_request())
    assert_equal(len(second.features), 0)
    var calls = serving.model.calls()
    assert_equal(len(calls), 2)
    assert_equal(calls[0].rpc, RPC_HEARTBEAT)
    var done = serving.finish()
    assert_equal(done.requests_handled, 2)
    _ = client^
    rt.shutdown()


# Proves enroll, poll, approve, poll and renew work through the wire: pending, a challenge, pending, issued once the
# operator approved (the test thread approving while the server runs), and a renewal for the same key.
# Catches a message lost in the proto codec, an approval the server does not see, or a certificate for another key.
def test_enroll_poll_approve_poll_renew_through_the_wire() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var client = _plain_client(pki, serving.port)
    var host = _host()
    var enrolled = _call[EnrollResponse](client, ENROLL_PATH, _enroll_of(host.csr))
    assert_equal(enrolled.request_id, host.request_id)
    assert_equal(enrolled.state.number(), EnrollState.ENROLL_STATE_PENDING)
    var challenge = _call[PollResponse](client, POLL_PATH, _unsigned(host.request_id))
    assert_equal(len(challenge.nonce), 32)
    var waiting = _call[PollResponse](client, POLL_PATH, _signed(host, challenge.nonce))
    assert_equal(waiting.state.number(), PollState.POLL_STATE_PENDING)
    serving.model.approve("host-a")
    var again = _call[PollResponse](client, POLL_PATH, _unsigned(host.request_id))
    var issued = _call[PollResponse](client, POLL_PATH, _signed(host, again.nonce))
    assert_equal(issued.state.number(), PollState.POLL_STATE_ISSUED)
    assert_equal(issued.host_id, "host-a")
    assert_equal(issued.ca_bundle_pem, pki[].ca_pem())
    var read_back = pki[].ca.bundle().host_certificate(Span(issued.certificate_der))
    assert_true(Bool(read_back))
    assert_equal(read_back.value().host_id.as_str(), "host-a")
    var renewed = _call[RenewResponse](client, RENEW_PATH, RenewRequest(host.csr.copy()))
    assert_true(len(renewed.certificate_der) > 0)
    assert_equal(len(serving.model.calls()), 6)
    var done = serving.finish()
    assert_equal(done.requests_handled, 6)
    _ = client^
    rt.shutdown()


# Proves a refusal of the model reaches komira's client as the gRPC status and the token: NOT_FOUND unknown_request,
# UNAUTHENTICATED bad_signature and FAILED_PRECONDITION renewal_not_allowed.
# Catches a status swapped, a token lost in the trailer, or a refusal answered as a success.
def test_a_refusal_reaches_the_client_as_grpc_status_and_token() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var client = _plain_client(pki, serving.port)
    var host = _host()
    var stranger = _host()
    _ = _call[EnrollResponse](client, ENROLL_PATH, _enroll_of(host.csr))
    var nonce = _call[PollResponse](client, POLL_PATH, _unsigned(host.request_id)).nonce.copy()
    var unknown = _error_of(client, POLL_PATH, _signed(stranger, nonce))
    assert_equal(Int(unknown[0]), 5)
    assert_equal(unknown[1], "unknown_request")
    var spent = _error_of(client, POLL_PATH, _signed(host, nonce))
    assert_equal(Int(spent[0]), 16)
    assert_equal(spent[1], "bad_signature")
    var renewal = _error_of(client, RENEW_PATH, RenewRequest(stranger.csr.copy()))
    assert_equal(Int(renewal[0]), 9)
    assert_equal(renewal[1], "renewal_not_allowed")
    var recorded = len(serving.model.calls())
    var done = serving.finish()
    assert_equal(done.requests_handled, recorded)
    _ = client^
    rt.shutdown()


# Proves a scripted status reaches the client with its message intact, a percent sign included.
# Catches a message mangled by the trailer's percent encoding.
def test_a_scripted_status_reaches_the_client() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var model = CoordinatorModel(pki)
    model.script_enroll(Scripted[EnrollResponse].status(Refusal.token(UInt8(7), "100% not sure")))
    var serving = _serve(rt, pki, model)
    var client = _plain_client(pki, serving.port)
    var refused = _error_of(client, ENROLL_PATH, _enroll_of(_host().csr))
    assert_equal(Int(refused[0]), 7)
    assert_equal(refused[1], "100% not sure")
    _ = serving.finish()
    _ = client^
    rt.shutdown()


# Proves a client that presents a certificate is served and none is recorded: the gRPC route asks for none.
# Catches a stand-in that refuses a client for its certificate, or one that claims to have checked it.
def test_the_stand_in_serves_a_client_that_presents_a_certificate_and_records_none() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var pair = pki[].host_pair("host-a")
    var files = pki[].write_pair(pair, test_tmpdir(), "grpc-stand-in-client")
    var identity = Optional[ClientIdentity](ClientIdentity(files.cert_path.copy(), files.key_path.copy()))
    var client = _client(pki, serving.port, identity)
    var answer = _call[HeartbeatResponse](client, HEARTBEAT_PATH, _heartbeat_request())
    assert_equal(len(answer.features), 0)
    assert_equal(len(serving.model.calls()), 1)
    _ = serving.finish()
    _ = client^
    rt.shutdown()


# Proves one pooled h2 connection carries every call of a client: the server counts one open connection after several
# RPCs. The consumers plan around this: a client certificate replaced on disk is presented only by a new connection.
# Catches a client or server that opens a connection per call.
def test_the_h2_connection_is_reused_across_calls() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var client = _plain_client(pki, serving.port)
    for _ in range(4):
        _ = _call[HeartbeatResponse](client, HEARTBEAT_PATH, _heartbeat_request())
    var done = serving.finish()
    assert_equal(done.requests_handled, 4)
    assert_equal(done.live_connections, 1)
    _ = client^
    rt.shutdown()


# Proves a method the service does not have is answered UNIMPLEMENTED naming the path, over the wire.
# Catches an unknown path answered as one of the four RPCs, or as a transport failure.
def test_an_unknown_method_is_unimplemented_over_the_wire() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var client = _plain_client(pki, serving.port)
    var path = String("/hostkeeper.agent.v1.Coordinator/Rekey")
    var refused = _error_of(client, path, _heartbeat_request())
    assert_equal(Int(refused[0]), 12)
    assert_equal(refused[1], "unknown method " + path)
    _ = serving.finish()
    _ = client^
    rt.shutdown()


# Proves a server nobody stopped ends at its round cap with an error instead of a hang, finish says so, and a second
# finish says the first happened.
# Catches a stand-in whose job can outlive its test.
def test_a_server_nobody_stops_ends_at_its_round_cap() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki), max_rounds=0)
    var text = String()
    try:
        _ = serving.finish()
    except e:
        text = String(e)
    assert_equal(text, "stand-in: the gRPC server was not stopped")
    var again = String()
    try:
        _ = serving.finish()
    except e:
        again = String(e)
    assert_equal(again, "stand-in: the gRPC server was already finished")
    rt.shutdown()


# Proves a closed port and a stand-in that was finished both refuse a dial: nothing answers there.
# Catches a stand-in that keeps its listener after finish, or a closed port that someone answers.
def test_a_closed_port_and_a_finished_server_refuse_the_dial() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var never = _plain_client(pki, closed_port())
    var refused = String()
    try:
        _ = _call_raw(never, HEARTBEAT_PATH, encode_proto(_heartbeat_request()))
    except e:
        refused = String(e)
    assert_true(refused.byte_length() > 0)
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    var port = serving.port
    _ = serving.finish()
    var gone = _plain_client(pki, port)
    var refused_after = String()
    try:
        _ = _call_raw(gone, HEARTBEAT_PATH, encode_proto(_heartbeat_request()))
    except e:
        refused_after = String(e)
    assert_true(refused_after.byte_length() > 0)
    rt.shutdown()


# Proves the endpoint names localhost and the port, which is not zero.
# Catches an endpoint a client could not verify against the certificate's name.
def test_the_endpoint_is_localhost_and_the_port() raises:
    tls_init()
    var rt = lane()
    var pki = _pki()
    var serving = _serve(rt, pki, CoordinatorModel(pki))
    assert_true(serving.port > 0)
    assert_equal(serving.endpoint(), "https://localhost:" + String(serving.port))
    _ = serving.finish()
    rt.shutdown()


# ---- the dispatch seam, without a socket -------------------------------------------------------------------------


def _framed[T: Serializable](message: T) raises -> List[UInt8]:
    var bytes = encode_proto(message)
    return grpc_encode_unary(Span(bytes))


def _inner(body: List[UInt8]) raises -> List[UInt8]:
    """The one message of a framed answer."""
    var framed = grpc_decode_unary(Span(body))
    var out = List[UInt8]()
    for i in range(len(framed)):
        out.append(framed[i])
    return out^


# Proves each of the four RPCs, dispatched directly, is framed as one gRPC envelope with status OK, HTTP 200 and a trailer,
# and decodes to the model's answer.
# Catches an answer framed without its envelope, a status other than OK, or a path routed to another RPC.
def test_each_rpc_is_answered_as_one_envelope_with_status_ok() raises:
    var pki = _pki()
    var stand = StandInGrpc(CoordinatorModel(pki))
    var host = _host()
    var heartbeat = stand.dispatch_grpc(HEARTBEAT_PATH, _GRPC, GrpcMetadata(), _framed(_heartbeat_request()))
    assert_equal(Int(heartbeat.grpc_status), 0)
    assert_equal(Int(heartbeat.http_status), 200)
    assert_true(heartbeat.emit_trailer)
    assert_equal(heartbeat.content_type, String(GRPC_CONTENT_TYPE_PROTO))
    assert_equal(len(decode_proto[HeartbeatResponse](_inner(heartbeat.body)).features), 0)
    var enroll = stand.dispatch_grpc(ENROLL_PATH, _GRPC, GrpcMetadata(), _framed(_enroll_of(host.csr)))
    assert_equal(Int(enroll.grpc_status), 0)
    assert_equal(decode_proto[EnrollResponse](_inner(enroll.body)).request_id, host.request_id)
    var poll = stand.dispatch_grpc(POLL_PATH, _GRPC, GrpcMetadata(), _framed(_unsigned(host.request_id)))
    assert_equal(len(decode_proto[PollResponse](_inner(poll.body)).nonce), 32)
    stand.model.approve("host-a")
    var renew = stand.dispatch_grpc(RENEW_PATH, _GRPC, GrpcMetadata(), _framed(RenewRequest(host.csr.copy())))
    assert_equal(Int(renew.grpc_status), 0)
    assert_true(len(decode_proto[RenewResponse](_inner(renew.body)).certificate_der) > 0)


# Proves a refusal is a status in the trailer with an empty body and HTTP 200, its message percent-encoded.
# Catches a refusal written into a body, or an HTTP error status.
def test_a_refusal_is_a_status_in_the_trailer_with_no_body() raises:
    var pki = _pki()
    var stand = StandInGrpc(CoordinatorModel(pki))
    var stranger = _host()
    var challenge = stand.dispatch_grpc(POLL_PATH, _GRPC, GrpcMetadata(), _framed(_unsigned(stranger.request_id)))
    var nonce = decode_proto[PollResponse](_inner(challenge.body)).nonce.copy()
    var refused = stand.dispatch_grpc(POLL_PATH, _GRPC, GrpcMetadata(), _framed(_signed(stranger, nonce)))
    assert_equal(Int(refused.grpc_status), 5)
    assert_equal(Int(refused.http_status), 200)
    assert_equal(len(refused.body), 0)
    assert_true(refused.emit_trailer)
    assert_equal(refused.grpc_message, grpc_percent_encode_message("unknown_request"))
    stand.model.script_poll(Scripted[PollResponse].status(Refusal.token(UInt8(7), "100% sure")))
    var scripted = stand.dispatch_grpc(POLL_PATH, _GRPC, GrpcMetadata(), _framed(_unsigned(stranger.request_id)))
    assert_equal(scripted.grpc_message, "100%25 sure")


# Proves a codec other than gRPC and a path that is not one of the four are UNIMPLEMENTED, the second naming the path.
# Catches an unknown method that reaches the model, or a Connect call answered as gRPC.
def test_another_codec_and_an_unknown_method_are_unimplemented() raises:
    var stand = StandInGrpc(CoordinatorModel(_pki()))
    var json = stand.dispatch_grpc(HEARTBEAT_PATH, "application/json", GrpcMetadata(), List[UInt8]())
    assert_equal(Int(json.grpc_status), 12)
    var unknown = stand.dispatch_grpc("/other/Method", _GRPC, GrpcMetadata(), _framed(_heartbeat_request()))
    assert_equal(Int(unknown.grpc_status), 12)
    assert_equal(unknown.grpc_message, "unknown method /other/Method")
    assert_equal(len(stand.model.calls()), 0)


# Proves a body that is not one envelope answers the status komira's decoder anchored it with (INTERNAL for an empty or
# a doubled envelope, UNIMPLEMENTED for a compressed one), and that no call reaches the model.
# Catches a malformed body answered OK, or one that raises out of the server.
def test_a_body_that_is_not_one_envelope_answers_the_codecs_status() raises:
    var stand = StandInGrpc(CoordinatorModel(_pki()))
    var empty = stand.dispatch_grpc(HEARTBEAT_PATH, _GRPC, GrpcMetadata(), List[UInt8]())
    assert_equal(Int(empty.grpc_status), 13)
    var doubled = _framed(_heartbeat_request())
    doubled.extend(_framed(_heartbeat_request()))
    assert_equal(Int(stand.dispatch_grpc(HEARTBEAT_PATH, _GRPC, GrpcMetadata(), doubled).grpc_status), 13)
    var compressed = List[UInt8]()
    compressed.append(UInt8(1))
    for _ in range(4):
        compressed.append(UInt8(0))
    assert_equal(Int(stand.dispatch_grpc(HEARTBEAT_PATH, _GRPC, GrpcMetadata(), compressed).grpc_status), 12)
    assert_equal(len(stand.model.calls()), 0)


# Proves a message that does not decode is INVALID_ARGUMENT bad_message for each RPC, and no call is recorded.
# Catches a malformed request handed to the model as an empty one.
def test_a_malformed_message_is_invalid_argument() raises:
    var stand = StandInGrpc(CoordinatorModel(_pki()))
    var broken = List[UInt8]()
    broken.append(UInt8(0x0A))
    broken.append(UInt8(0x80))
    var body = grpc_encode_unary(Span(broken))
    var paths = List[String]()
    paths.append(String(HEARTBEAT_PATH))
    paths.append(String(ENROLL_PATH))
    paths.append(String(POLL_PATH))
    paths.append(String(RENEW_PATH))
    for i in range(len(paths)):
        var answer = stand.dispatch_grpc(paths[i], _GRPC, GrpcMetadata(), body)
        assert_equal(Int(answer.grpc_status), 3)
        assert_equal(answer.grpc_message, "bad_message")
    assert_equal(len(stand.model.calls()), 0)


# Proves every path is a unary call and the streaming seam answers UNIMPLEMENTED with no message.
# Catches a stream kind that routes a call away from the unary path.
def test_the_stream_dispatch_is_unimplemented_and_kind_is_unary() raises:
    var stand = StandInGrpc(CoordinatorModel(_pki()))
    assert_equal(Int(stand.grpc_stream_kind(HEARTBEAT_PATH)), Int(GRPC_KIND_UNARY))
    assert_equal(Int(stand.grpc_stream_kind("/other/Method")), Int(GRPC_KIND_UNARY))
    var streamed = stand.dispatch_grpc_stream(HEARTBEAT_PATH, _GRPC, UInt8(1), GrpcMetadata(), List[UInt8]())
    assert_equal(Int(streamed.grpc_status), 12)
    assert_equal(len(streamed.messages), 0)


# Proves a chunked stand-in sends the heartbeat through the streaming seam as the one message the unary seam answers (the same
# bytes, status OK, cut in pieces of one frame) and no other method, and a refusal as its status with no message. Catches a chunked answer that differs from
# the unary one, a method sent down the streaming path that the unary seam serves, or a refusal turned into a message.
def test_a_chunked_stand_in_streams_the_heartbeat_answer_as_the_unary_one() raises:
    var plain = StandInGrpc(CoordinatorModel(_pki()))
    var stand = StandInGrpc(CoordinatorModel(_pki()), True)
    var request = _framed(_heartbeat_request())
    assert_equal(Int(stand.grpc_stream_kind(HEARTBEAT_PATH)), Int(GRPC_KIND_SERVER_STREAM))
    assert_equal(Int(stand.grpc_stream_kind(POLL_PATH)), Int(GRPC_KIND_UNARY))
    var unary = plain.dispatch_grpc(HEARTBEAT_PATH, _GRPC, GrpcMetadata(), request.copy())
    var streamed = stand.dispatch_grpc_stream(HEARTBEAT_PATH, _GRPC, GRPC_KIND_SERVER_STREAM, GrpcMetadata(), request.copy())
    assert_equal(Int(streamed.grpc_status), 0)
    assert_equal(len(streamed.messages), 1)
    assert_true(streamed.messages[0] == unary.body)
    var big = empty_heartbeat_response()
    big.features.append(String("x") * 40000)
    stand.model.script_heartbeat(Scripted[HeartbeatResponse].answer(big^))
    var pieces = stand.dispatch_grpc_stream(HEARTBEAT_PATH, _GRPC, GRPC_KIND_SERVER_STREAM, GrpcMetadata(), request.copy())
    assert_equal(len(pieces.messages), 3)
    var joined = List[UInt8]()
    for i in range(len(pieces.messages)):
        assert_true(len(pieces.messages[i]) <= 16384)
        for b in pieces.messages[i]:
            joined.append(b)
    assert_equal(decode_proto[HeartbeatResponse](_inner(joined)).features[0].byte_length(), 40000)
    var other = stand.dispatch_grpc_stream(POLL_PATH, _GRPC, GRPC_KIND_SERVER_STREAM, GrpcMetadata(), request.copy())
    assert_equal(Int(other.grpc_status), 12)
    stand.model.script_heartbeat(Scripted[HeartbeatResponse].status(Refusal.token(UInt8(7), "forbidden")))
    var refused = stand.dispatch_grpc_stream(HEARTBEAT_PATH, _GRPC, GRPC_KIND_SERVER_STREAM, GrpcMetadata(), request.copy())
    assert_equal(Int(refused.grpc_status), 7)
    assert_equal(len(refused.messages), 0)


def main() raises:
    tls_init()
    TestSuite.discover_tests[__functions_in_module()]().run()
