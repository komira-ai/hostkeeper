# =============================================================================
# grpc_call.mojo -- one unary gRPC call to the coordinator, over the addresses of the reach, and the reading of its failures.
# =============================================================================
#
# The port of `GrpcCaller`, `handshake` and `refusal` of crates/hostkeeper-link/src/grpc.rs, on komira's gRPC client. A call
# tries the addresses of `Reach` in order, as `mtls.handshaken` does for JSON: komira's `JudgedAddressConnector` dials the
# address while the TLS handshake and the certificate check stay on the coordinator's name, the pinned CA is the only root, the
# host's pair is the client identity, and `h2` is the one protocol offered. A dial or handshake failure goes on to the next
# address; any other failure ends the call, the address whose handshake had completed (a gRPC status, a reply over the bound
# or a reset after it) having been told to the reach, as the Rust tells it as soon as the handshake is done. komira's gRPC
# client does not say when the handshake ended, so a failure that is not a dial or handshake failure stands for it.
#
# `refusal` reads a failure as komira raises it: a `[grpc:<code>] <message>` is the coordinator's status, any other text is a
# transport failure. The mapping, in order: no status anchor means transport: a response over the bound is `BAD_REPLY(OVER_BOUND)`, a
# handshake that refused a certificate `UNTRUSTED(SERVER_CERTIFICATE)`, else a `TRANSPORT` of the kind the text says (a timeout is
# `TIMED_OUT`); with a status: a message that is a refusal word is `REFUSED` whatever the code, else `INTERNAL` is `MALFORMED`,
# `OUT_OF_RANGE` is `OVER_BOUND`, `UNIMPLEMENTED` is `TRANSPORT(UNSUPPORTED)`, `DEADLINE_EXCEEDED` is `TRANSPORT(TIMED_OUT)` and
# anything else `TRANSPORT(OTHER)`.
#
# Deviations from the Rust: the bound of a call that komira's HTTP client keeps is its own real-time request timeout (the share of
# the call that is left when the address is dialed); the injected clock bounds the dials and starts the call's bound after the
# lookup.
# =============================================================================

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import now_ns
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto, parse_grpc_error_message, parse_grpc_status_code
from http_client.client import HttpClient, HttpClientConfig
from http_client.judged_address import JudgedAddressConnector
from http_client.pool import VERIFY_PEER
from http_client.tls_connector import TlsConnector
from http_client.url import Url
from http_core.tls import TlsConfig
from http_core.transport.kernel_tcp import KernelTcpConnector
from net.dns import IpAddr as NetIpAddr

from hostkeeper_steps.clock import StepClock

from hostkeeper_link._errors import ErrorKind
from hostkeeper_link.dial import CALL_SECS, failure_of, is_dial_failure
from hostkeeper_link.names import Reason
from hostkeeper_link.port_traits import Lookup
from hostkeeper_link.ports import ClientIdentity, LinkError, Log, ReplyFault
from hostkeeper_link.reach import Candidate, Reach, ipv4_be, link_error_of
from hostkeeper_link.stream_io import left_of, share_of
from hostkeeper_link.trust import client_config, server_config

comptime ALPN_H2: StaticString = "h2"
comptime _Rt = BlockingRuntime[NoopSink]
comptime _Tls = TlsConnector[KernelTcpConnector]
comptime _Judged = JudgedAddressConnector[_Tls]

comptime _STATUS_DEADLINE_EXCEEDED = 4
comptime _STATUS_OUT_OF_RANGE = 11
comptime _STATUS_UNIMPLEMENTED = 12
comptime _STATUS_INTERNAL = 13


def refusal(text: String) -> LinkError:
    """The link's error of a call that failed with `text`."""
    var code = parse_grpc_status_code(text)
    if code < 0:
        if "BODY_TOO_LARGE" in text:
            return LinkError.bad_reply(ReplyFault.OVER_BOUND)
        return failure_of(text)
    var message = parse_grpc_error_message(text)[1].copy()
    try:
        return LinkError.refused(Reason.new(message))
    except:
        pass
    if code == _STATUS_INTERNAL:
        return LinkError.bad_reply(ReplyFault.MALFORMED)
    if code == _STATUS_OUT_OF_RANGE:
        return LinkError.bad_reply(ReplyFault.OVER_BOUND)
    if code == _STATUS_UNIMPLEMENTED:
        return LinkError.transport(ErrorKind.UNSUPPORTED)
    if code == _STATUS_DEADLINE_EXCEEDED:
        return LinkError.transport(ErrorKind.TIMED_OUT)
    return LinkError.transport(ErrorKind.OTHER)


def _now_us() -> Int:
    return Int(now_ns() // 1000)


struct GrpcCaller[L: Lookup, G: Log, C: StepClock](Copyable, Movable):
    """Makes unary calls to the coordinator at the addresses of its reach."""

    var _reach: Reach[Self.L, Self.G]
    var _clock: Self.C
    var _bound: UInt64

    def __init__(out self, var reach: Reach[Self.L, Self.G], var clock: Self.C):
        self._reach = reach^
        self._clock = clock^
        self._bound = CALL_SECS

    def set_bound(mut self, secs: UInt64):
        """Bounds every later call by `secs` instead of `CALL_SECS`."""
        self._bound = secs

    def _config(self, trust_pem: String, identity: Optional[ClientIdentity]) raises LinkError -> TlsConfig:
        if identity:
            return client_config(trust_pem, identity.value(), String(ALPN_H2))
        return server_config(trust_pem, String(ALPN_H2))

    def _one(
        self,
        var config: TlsConfig,
        candidate: Candidate,
        path: String,
        request: Span[UInt8, _],
        share: UInt64,
        left: UInt64,
        reply_max: Int,
    ) raises Error -> List[UInt8]:
        var tls = _Tls(config^, KernelTcpConnector.new(), VERIFY_PEER)
        tls.set_server_name_for_next_connect(self._reach.name())
        tls.set_handshake_deadline_us(Int64(share) * 1_000_000)
        var judged = _Judged(tls^, NetIpAddr(Int32(2), ipv4_be(candidate.addr.ip)))
        var settings = HttpClientConfig.defaults()
        settings.request_timeout_us = Int(left) * 1_000_000
        settings.max_response_body_bytes = reply_max + 5
        var http = HttpClient[_Judged](settings, judged^)
        var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
        ref reactor = rt.reactor()
        var token = CancellationToken.new()
        var client = GrpcClient[_Judged](http^, Url.https(self._reach.name(), self._reach.port(), String("/")))
        var result = client.unary_call[_Rt, ProtocolGrpcProto](path, request, CallOptions(), _now_us(), reactor, token)
        return result.message_bytes.copy()

    def call(
        mut self,
        path: String,
        request: Span[UInt8, _],
        trust_pem: String,
        identity: Optional[ClientIdentity],
        reply_max: Int,
    ) raises LinkError -> List[UInt8]:
        """The reply message of the call `path` with `request`: trusting `trust_pem` alone, as `identity` when there is one.
        The first config is built before any dial, so an identity TLS cannot use is refused with nothing sent."""
        var first = Optional[TlsConfig](self._config(trust_pem, identity))
        var candidates: List[Candidate]
        try:
            candidates = self._reach.candidates()
        except e:
            raise link_error_of(e)
        var deadline = self._clock.mono_secs() + self._bound
        var share = share_of(left_of(self._clock, deadline), len(candidates))
        var last = LinkError.transport(ErrorKind.NOT_FOUND)
        for i in range(len(candidates)):
            var left = left_of(self._clock, deadline)
            if left == 0:
                last = LinkError.transport(ErrorKind.TIMED_OUT)
                continue
            var mine = share
            if left < mine:
                mine = left
            var config: TlsConfig
            if first:
                config = first.take()
                first = None
            else:
                config = self._config(trust_pem, identity)
            try:
                var bytes = self._one(config^, candidates[i], path, request, mine, left, reply_max)
                self._reach.reached(candidates[i])
                return bytes^
            except e:
                var text = String(e)
                if is_dial_failure(text):
                    last = refusal(text)
                    continue
                # Past the dial the handshake had completed: whatever failed after it (a status, a reply over the bound, a
                # reset) was said by the address that answered, as the Rust records it as soon as the handshake is done.
                self._reach.reached(candidates[i])
                raise refusal(text)
        raise last^
