# =============================================================================
# grpc_stand_in.mojo -- the stand-in coordinator on the wire: komira's HttpServer over TLS with ALPN h2, serving the
# four RPCs of the `Coordinator` service from a `CoordinatorModel`.
# =============================================================================
#
# The port of the `Loopback` and the `Coordinator` impl of crates/hostkeeper-enroll/src/grpc/server.rs. komira's
# `ConnectService` is not used: its handlers are `thin` functions with no state and no request headers, so a stand-in
# that scripts answers and records calls could not be written in them. `StandInGrpc` conforms to komira's `GrpcDispatch`
# and `GrpcStreamDispatch` itself, decodes the request with komira's gRPC envelope and the proto codec, calls the
# model, and frames the answer (or the status of a `Refusal`, in the trailer) as `ConnectService` does for the gRPC codec.
#
# The server runs as an `IoWork` on an I/O lane thread (`submit_blocking`), stepped one bounded poll at a time until the
# test's `Stop` is set; the client runs blocking on the test thread. The model's lock makes `approve()`, the scripts and
# `calls()` safe from the test thread while the server is in a poll. No client certificate is requested: komira's
# `HttpServer` has no client-authentication option, so a client that presents one is served and none is recorded.
#
# Every wait is a count: the server gives up with an error after `max_rounds` polls, so a stand-in nobody stops ends
# its job instead of hanging. A job is ended with `GrpcServing.finish()` before the lane is shut down.
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.io_lane import IoTicket, IoWork, submit_blocking
from async_rt.runtime.runtime import PerCoreAsyncRuntime
from connect import (
    CODEC_ID_GRPC,
    GRPC_CONTENT_TYPE_PROTO,
    GRPC_STATUS_INTERNAL,
    GRPC_STATUS_INVALID_ARGUMENT,
    GRPC_STATUS_OK,
    GRPC_STATUS_UNIMPLEMENTED,
    codec_id_for_content_type,
    grpc_decode_unary,
    grpc_encode_unary,
    grpc_percent_encode_message,
)
from grpc import parse_grpc_status_code
from http_core.tls import TlsConfig, tls_init
from http_core.transport.grpc_emit import (
    GRPC_KIND_SERVER_STREAM,
    GRPC_KIND_UNARY,
    GrpcDispatch,
    GrpcResponse,
    GrpcStreamDispatch,
    GrpcStreamResponse,
)
from http_core.transport.grpc_metadata import GrpcMetadata
from http_server.routing import Router
from http_server.server import HttpServer, HttpServerConfig
from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_proto.agent import (
    EnrollRequest,
    HeartbeatRequest,
    PollRequest,
    RenewRequest,
)
from hostkeeper_testkit.coordinator_model import (
    CoordinatorModel,
    RPC_ENROLL,
    RPC_HEARTBEAT,
    RPC_POLL,
    RPC_RENEW,
    Refusal,
)
from hostkeeper_testkit.loopback import Stop
from hostkeeper_testkit.tls_pki import ServerIdentity

comptime HEARTBEAT_PATH = "/hostkeeper.agent.v1.Coordinator/Heartbeat"
"""The path of the `Heartbeat` RPC."""
comptime ENROLL_PATH = "/hostkeeper.agent.v1.Coordinator/Enroll"
"""The path of the `Enroll` RPC."""
comptime POLL_PATH = "/hostkeeper.agent.v1.Coordinator/Poll"
"""The path of the `Poll` RPC."""
comptime RENEW_PATH = "/hostkeeper.agent.v1.Coordinator/Renew"
"""The path of the `Renew` RPC."""


def _rpc_of(path: String) -> Int:
    """The RPC a path names, or -1."""
    if path == HEARTBEAT_PATH:
        return RPC_HEARTBEAT
    if path == ENROLL_PATH:
        return RPC_ENROLL
    if path == POLL_PATH:
        return RPC_POLL
    if path == RENEW_PATH:
        return RPC_RENEW
    return -1


def _status(code: UInt8, message: String) -> GrpcResponse:
    """A call that ends with `code`: no body, HTTP 200, the status and the percent-encoded message in the trailer."""
    return GrpcResponse(
        List[UInt8](),
        UInt16(200),
        code,
        grpc_percent_encode_message(message),
        String(GRPC_CONTENT_TYPE_PROTO),
        True,
    )


def _refused(refusal: Refusal) -> GrpcResponse:
    return _status(refusal.code, refusal.message)


def _bad_message() -> GrpcResponse:
    return _status(GRPC_STATUS_INVALID_ARGUMENT, String("bad_message"))


def _encoded[T: Serializable](message: T) -> GrpcResponse:
    """The answer `message`: one gRPC envelope, status OK."""
    try:
        var bytes = encode_proto(message)
        return GrpcResponse(
            grpc_encode_unary(Span(bytes)),
            UInt16(200),
            GRPC_STATUS_OK,
            String(),
            String(GRPC_CONTENT_TYPE_PROTO),
            True,
        )
    except e:
        return _status(GRPC_STATUS_INTERNAL, String(e))


def _heartbeat(model: CoordinatorModel, var body: List[UInt8]) -> GrpcResponse:
    var request: HeartbeatRequest
    try:
        request = decode_proto[HeartbeatRequest](body^)
    except:
        return _bad_message()
    try:
        return _encoded(model.heartbeat(request))
    except refusal:
        return _refused(refusal)


def _enroll(model: CoordinatorModel, var body: List[UInt8]) -> GrpcResponse:
    var request: EnrollRequest
    try:
        request = decode_proto[EnrollRequest](body^)
    except:
        return _bad_message()
    try:
        return _encoded(model.enroll(request))
    except refusal:
        return _refused(refusal)


def _poll(model: CoordinatorModel, var body: List[UInt8]) -> GrpcResponse:
    var request: PollRequest
    try:
        request = decode_proto[PollRequest](body^)
    except:
        return _bad_message()
    try:
        return _encoded(model.poll(request))
    except refusal:
        return _refused(refusal)


def _renew(model: CoordinatorModel, var body: List[UInt8]) -> GrpcResponse:
    var request: RenewRequest
    try:
        request = decode_proto[RenewRequest](body^)
    except:
        return _bad_message()
    try:
        return _encoded(model.renew(request))
    except refusal:
        return _refused(refusal)


comptime _FRAME_BYTES = 16384
"""The bytes of a piece of a chunked answer: the frame size every h2 peer accepts."""


struct StandInGrpc(GrpcDispatch, GrpcStreamDispatch, Movable):
    """The `Coordinator` service of the stand-in: komira's gRPC dispatch seam over a `CoordinatorModel`. Unary RPCs of
    the gRPC codec only: any other codec, an unknown method and every streaming call answer UNIMPLEMENTED."""

    var model: CoordinatorModel
    """The model the RPCs are answered from; its copies share its state."""
    var chunked: Bool
    """Whether the `Heartbeat` answer is written through komira's streaming emit: its one message is split into
    frames of 16 KiB and held to the client's flow-control window, where the unary emit writes the whole message as one frame
    (which a client refuses beyond 16 KiB). Each piece is a message of the streaming emit, which puts it in one frame, so no
    piece is over a frame; the bytes the client reads are those of a unary answer."""

    def __init__(out self, var model: CoordinatorModel, chunked: Bool = False):
        self.model = model^
        self.chunked = chunked

    def dispatch_grpc(
        mut self,
        path: String,
        content_type: String,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcResponse:
        if codec_id_for_content_type(content_type) != CODEC_ID_GRPC:
            return _status(GRPC_STATUS_UNIMPLEMENTED, String("only the gRPC codec is served"))
        var rpc = _rpc_of(path)
        if rpc < 0:
            return _status(GRPC_STATUS_UNIMPLEMENTED, String("unknown method ") + path)
        var inner = List[UInt8]()
        try:
            var framed = grpc_decode_unary(Span(request_body))
            for i in range(len(framed)):
                inner.append(framed[i])
        except e:
            var text = String(e)
            var code = parse_grpc_status_code(text)
            if code < 0:
                return _status(GRPC_STATUS_INTERNAL, text)
            return _status(UInt8(code), text)
        if rpc == RPC_HEARTBEAT:
            return _heartbeat(self.model, inner^)
        if rpc == RPC_ENROLL:
            return _enroll(self.model, inner^)
        if rpc == RPC_POLL:
            return _poll(self.model, inner^)
        return _renew(self.model, inner^)

    def dispatch_grpc_stream(
        mut self,
        path: String,
        content_type: String,
        kind: UInt8,
        metadata: GrpcMetadata,
        request_body: List[UInt8],
    ) -> GrpcStreamResponse:
        if not self.chunked or path != HEARTBEAT_PATH:
            return GrpcStreamResponse.unimplemented()
        var answer = self.dispatch_grpc(path, content_type, metadata, request_body.copy())
        var messages = List[List[UInt8]]()
        var at = 0
        while at < len(answer.body):
            var end = min(at + _FRAME_BYTES, len(answer.body))
            messages.append(List[UInt8](answer.body[at:end]))
            at = end
        return GrpcStreamResponse(
            messages^, answer.http_status, answer.grpc_status, answer.grpc_message.copy(), answer.content_type.copy()
        )

    def grpc_stream_kind(self, path: String) -> UInt8:
        if self.chunked and path == HEARTBEAT_PATH:
            return GRPC_KIND_SERVER_STREAM
        return GRPC_KIND_UNARY


struct GrpcRun(IoWork, Movable):
    """The server's job on the I/O lane: poll until the test's `Stop` is set. What it counted at the end is in its fields,
    which `IoTicket.wait` hands back with the job."""

    var server: HttpServer[StandInGrpc]
    var stop: Stop
    var poll_us: Int32
    """The time one poll waits for an event at most: a bound on one round, never asserted on."""
    var max_rounds: Int
    """The polls after which a server nobody stopped ends with an error."""
    var requests_handled: Int
    """The responses the server wrote, set when the job ends."""
    var live_connections: Int
    """The connections still open when the job ends, set then."""

    def __init__(out self, var server: HttpServer[StandInGrpc], var stop: Stop, poll_us: Int32, max_rounds: Int):
        self.server = server^
        self.stop = stop^
        self.poll_us = poll_us
        self.max_rounds = max_rounds
        self.requests_handled = 0
        self.live_connections = 0

    def run(mut self) raises:
        var rounds = 0
        while True:
            if rounds >= self.max_rounds:
                raise Error("stand-in: the gRPC server was not stopped")
            if self.stop.is_set():
                break
            _ = self.server.serve_one_iteration(self.poll_us)
            rounds += 1
        var stats = self.server.serve_for_iterations(0, Int32(0))
        self.requests_handled = Int(stats.reqs_handled)
        self.live_connections = self.server.live_conn_count()


@fieldwise_init
struct GrpcFinished(Copyable, Movable):
    """What a stopped stand-in counted."""

    var requests_handled: Int
    """The responses the server wrote: equal to the calls of the model's record when nothing was lost."""
    var live_connections: Int
    """The connections open when the server stopped (a pooled h2 client keeps its one)."""


struct GrpcServing(Movable):
    """A stand-in at work: its port, the model it answers from and the ticket of its job."""

    var port: Int
    var model: CoordinatorModel
    """The model the server answers from: `approve()`, the scripts and `calls()` act on it while the server runs."""
    var _stop: Stop
    var _ticket: Optional[IoTicket[GrpcRun]]

    def __init__(out self, port: Int, var model: CoordinatorModel, var stop: Stop, var ticket: IoTicket[GrpcRun]):
        self.port = port
        self.model = model^
        self._stop = stop^
        self._ticket = Optional[IoTicket[GrpcRun]](ticket^)

    def endpoint(self) -> String:
        """`https://localhost:<port>`, which the test certificate names."""
        return "https://localhost:" + String(self.port)

    def finish(mut self) raises -> GrpcFinished:
        """Stops the server and waits for its job; once. Raises what the job raised (a server that gave up at its round
        cap says `stand-in: the gRPC server was not stopped`)."""
        if not self._ticket:
            raise Error("stand-in: the gRPC server was already finished")
        self._stop.set()
        var ticket = self._ticket.take()
        var run = ticket^.wait()
        return GrpcFinished(run.requests_handled, run.live_connections)


def serve_grpc(
    mut rt: PerCoreAsyncRuntime[NoopSink],
    identity: ServerIdentity,
    var model: CoordinatorModel,
    poll_us: Int32 = 1_000,
    max_rounds: Int = 200_000,
    chunked: Bool = False,
    tls_policy: String = "default_tls13",
) raises -> GrpcServing:
    """Starts a stand-in on a port of localhost the kernel picks, presenting `identity` with ALPN h2, answering from
    `model` until `finish()`. With `chunked` the `Heartbeat` answer is written in frames within flow control, so that one over
    16 KiB can be read (see `StandInGrpc.chunked`). `tls_policy` is the s2n security policy the server takes, which names the
    TLS versions it speaks: `default_tls13` speaks TLS 1.2 and 1.3, `20170210` TLS 1.2 at most."""
    tls_init()
    var config = TlsConfig()
    config.set_cipher_preferences(tls_policy)
    config.load_cert(identity.cert_pem, identity.key_pem)
    var alpn = List[String]()
    alpn.append(String("h2"))
    alpn.append(String("http/1.1"))
    config.set_alpn_protocols(alpn)
    var server = HttpServer[StandInGrpc](
        config=HttpServerConfig.default_ephemeral(),
        router=Router(),
        tls_config=config^,
        grpc=StandInGrpc(model.copy(), chunked),
    )
    var port = Int(server.local_port())
    var stop = Stop()
    var submission = submit_blocking(rt.dispatcher(), GrpcRun(server^, stop.copy(), poll_us, max_rounds))
    return GrpcServing(port, model^, stop^, submission.take_ticket())
