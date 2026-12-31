# =============================================================================
# grpc.mojo -- the CoordinatorEnroll port over gRPC with TLS: `GrpcEnroll`.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/grpc.rs onto komira's `grpc` client and `http_client`, to the coordinator's `Enroll`,
# `Poll` and `Renew` (`hostkeeper.agent.v1.Coordinator`). Which coordinator it talks to is decided in two steps:
#
#   1. `presented_ca_der` asks the `CaProbe` for the CA the coordinator's chain ends in: in production the `HandshakeProbe`
#      (`handshake_client`), a TLS handshake that sends nothing, as the Rust probe (probe.mojo). It returns that CA, which the enroller
#      compares with the pin again. A CA whose SHA-256 is the pin is the only root of every call after it; any other is returned and
#      trusted by nothing.
#   2. Every call after it makes a new connection whose TLS trusts that CA alone, so a coordinator whose chain does not end in it
#      fails the handshake and receives nothing. A call made before the first successful probe, or after a failed one, sends nothing.
#
# `Enroll` and `Poll` present no client certificate: the host has none yet. `Renew` presents the host's current certificate and key,
# read from the files of `CurrentPaths` when it is called (the certificate as PEM, the key as the PKCS#8 DER the store keeps), made
# a TLS identity in memory, and checked to be a pair before anything is dialed. Each call builds its own connector and client, so a
# pair replaced on disk is the pair of the next call.
#
# Differences from the Rust client, each stated in the design (step H18): the endpoint is dialed through komira's connector, which
# resolves its name to an IPv4 address and connects within a fixed bound (the Rust client dialed the coordinator's reach); a failure
# that is not a gRPC status is `cannot connect to <host:port>: <komira's text>`; no runtime object is made, so there is no
# `Runtime` error.
#
# The messages are turned into the port's types and back by convert.mojo; this file moves bytes.
# =============================================================================

from std.memory import ArcPointer

from async_rt.cancellation.token import CancellationToken
from async_rt.ops.waker_sink import NoopSink
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import now_ns
from crypto import zeroize_list
from crypto.cert import P256PrivateKey
from encoding import pem_decode, pem_encode
from grpc import CallOptions, GrpcClient, ProtocolGrpcProto, parse_grpc_error_message, parse_grpc_status_code
from http_client.client import HttpClient
from http_client.pool import VERIFY_PEER
from http_client.tls_connector import TlsConnector, default_client_tls_config
from http_client.url import Url
from http_core.transport.kernel_tcp import KernelTcpConnector
from proto_codec import Serializable, decode_proto, encode_proto

from hostkeeper_config.daemon import Sha256Hex
from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.ip import IpAddr
from hostkeeper_proto.agent import EnrollResponse, PollResponse, RenewResponse
from hostkeeper_steps._sys import read_file, read_text

from hostkeeper_enroll.convert import (
    enroll_answer,
    enroll_request,
    poll_answer,
    poll_request,
    renew_answer_ok,
    renew_answer_status,
    renew_request,
    status_error,
)
from hostkeeper_enroll.probe import CaProbe, HandshakeProbe
from hostkeeper_enroll.store_types import CurrentPaths
from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import (
    CoordinatorEnroll,
    EnrollAnswer,
    EnrollRequest,
    Poll,
    PollAnswer,
    RenewAnswer,
    RenewRequest,
    TransportError,
)


comptime HTTPS_PORT: UInt16 = 443
"""The port of an `https://` endpoint that names none."""

comptime ENROLL_PATH = "/hostkeeper.agent.v1.Coordinator/Enroll"
comptime POLL_PATH = "/hostkeeper.agent.v1.Coordinator/Poll"
comptime RENEW_PATH = "/hostkeeper.agent.v1.Coordinator/Renew"

comptime _Rt = BlockingRuntime[NoopSink]
comptime _Tls = TlsConnector[KernelTcpConnector]

comptime _STATUS_INTERNAL = 13


struct GrpcError(Writable, Copyable, Movable):
    """Why a `GrpcEnroll` could not be made: the endpoint is not one."""

    var text: String
    """The endpoint as given."""

    def __init__(out self, var text: String):
        self.text = text^

    @staticmethod
    def endpoint(text: String) -> GrpcError:
        """The error for the endpoint `text`."""
        return GrpcError(text.copy())

    def write_to(self, mut writer: Some[Writer]):
        writer.write(
            "the coordinator endpoint ",
            debug_str(self.text),
            " is not host:port, or an https:// URL of a host with an optional port, with a DNS name or an IP address as the host",
        )


struct Target(Copyable, Movable):
    """The coordinator's address, as the requests name it."""

    var host: String
    """The host, without the brackets of an IPv6 address."""
    var port: UInt16
    var shown: String
    """`host:port` as written (an IPv6 address in brackets), for messages."""
    var https: Bool
    """Whether the endpoint was written as an `https://` URL."""

    def __init__(out self, var host: String, port: UInt16, var shown: String, https: Bool):
        self.host = host^
        self.port = port
        self.shown = shown^
        self.https = https


def _text_of(bytes: Span[UInt8, _], lo: Int, hi: Int) -> String:
    """The text of `bytes[lo:hi]`, of which the callers know every byte is ASCII."""
    return String(StringSlice(unsafe_from_utf8=bytes[lo:hi]))


def _is_digit(byte: UInt8) -> Bool:
    return byte >= 48 and byte <= 57


def _is_dns_name(name: Span[UInt8, _]) -> Bool:
    """Whether `name` is a DNS name as rustls-pki-types 1.15.1 reads one: 1 to 253 bytes of letters, digits, `_`, `-` and `.`; each
    label 1 to 63 bytes that neither starts nor ends with `-`; one trailing dot allowed; the final label not all digits."""
    comptime START = 0
    comptime LETTER = 1
    comptime NUMERIC = 2
    comptime HYPHEN = 3
    var n = len(name)
    if n == 0 or n > 253:
        return False
    var start = 0
    var state = START
    var idx = 0
    while True:
        var more = idx < n
        var ch = name[idx] if more else UInt8(0)
        var letter = (ch >= 97 and ch <= 122) or (ch >= 65 and ch <= 90) or ch == 95
        if more and letter:
            state = LETTER
        elif more and _is_digit(ch):
            state = NUMERIC if (state == START or state == NUMERIC) else LETTER
        elif (more and ch == 46) or not more:
            var length = idx - start
            if length == 0 or length > 63 or state == HYPHEN:
                return False
            if idx + 1 >= n:
                break
            idx += 1
            start = idx
            state = START
            continue
        elif ch == 45:
            if idx == start:
                return False
            state = HYPHEN
        else:
            return False
        idx += 1
    return state != NUMERIC


def _is_server_name(host: String) -> Bool:
    """Whether `host` is an IP address or a DNS name, the two things rustls takes as a server name."""
    if IpAddr.parse(host):
        return True
    return _is_dns_name(host.as_bytes())


def parse_target(text: String) raises GrpcError -> Target:
    """The coordinator named by `text`: `host:port`, or an `https://` URL of a host with an optional port (443 when it names none),
    the host a DNS name or an IP address (an IPv6 address in brackets). A final `/` after the authority is allowed; a user, a path, a
    query, a space, a port that is not a number up to 65535, a bare host with no port and a host that is no name are refused."""
    var bytes = text.as_bytes()
    var total = len(bytes)
    var has_scheme = text.startswith("https://")
    var lo = 8 if has_scheme else 0
    var hi = total
    if hi > lo and bytes[hi - 1] == 47:
        hi -= 1
    if hi <= lo:
        raise GrpcError.endpoint(text)
    for i in range(lo, hi):
        var byte = bytes[i]
        if byte <= 32 or byte >= 127 or byte == 47 or byte == 63 or byte == 35 or byte == 64 or byte == 92:
            raise GrpcError.endpoint(text)
    var host_hi = hi
    var port_lo = -1
    var inner_lo = lo
    var inner_hi = hi
    if bytes[lo] == 91:
        var close = -1
        for i in range(lo, hi):
            if bytes[i] == 93:
                close = i
                break
        if close < 0:
            raise GrpcError.endpoint(text)
        host_hi = close + 1
        inner_lo = lo + 1
        inner_hi = close
        if host_hi < hi:
            if bytes[host_hi] != 58:
                raise GrpcError.endpoint(text)
            port_lo = host_hi + 1
    else:
        var colon = -1
        for i in range(lo, hi):
            if bytes[i] == 58:
                if colon >= 0:
                    raise GrpcError.endpoint(text)
                colon = i
        if colon >= 0:
            host_hi = colon
            inner_hi = colon
            port_lo = colon + 1
    if inner_hi <= inner_lo:
        raise GrpcError.endpoint(text)
    var port: Int
    if port_lo >= 0:
        if port_lo >= hi:
            raise GrpcError.endpoint(text)
        port = 0
        for i in range(port_lo, hi):
            if not _is_digit(bytes[i]):
                raise GrpcError.endpoint(text)
            port = port * 10 + Int(bytes[i]) - 48
            if port > 65535:
                raise GrpcError.endpoint(text)
    elif has_scheme:
        port = Int(HTTPS_PORT)
    else:
        raise GrpcError.endpoint(text)
    var host = _text_of(bytes, inner_lo, inner_hi)
    if not _is_server_name(host):
        raise GrpcError.endpoint(text)
    var shown = _text_of(bytes, lo, host_hi) + ":" + String(port)
    return Target(host^, UInt16(port), shown^, has_scheme)


def encode_request[T: Serializable](call: String, message: T) raises TransportError -> List[UInt8]:
    """The protobuf bytes of the request message of `call`."""
    try:
        return encode_proto(message)
    except e:
        raise TransportError("cannot encode the request of " + call + ": " + String(e))


def decode_reply[T: Serializable](call: String, var bytes: List[UInt8]) raises TransportError -> T:
    """The answer message of `call` in `bytes`; bytes that are no such message are the status Internal, as tonic's decoder gave."""
    try:
        return decode_proto[T](bytes^)
    except e:
        raise status_error(call, _STATUS_INTERNAL, String(e))


struct _Answer(Movable):
    """What one unary call came to: the reply bytes, or the status the coordinator answered with."""

    var ok: Bool
    var bytes: List[UInt8]
    var code: Int
    var message: String

    def __init__(out self, var bytes: List[UInt8]):
        self.ok = True
        self.bytes = bytes^
        self.code = 0
        self.message = String()

    def __init__(out self, code: Int, var message: String):
        self.ok = False
        self.bytes = List[UInt8]()
        self.code = code
        self.message = message^


def _now_us() -> Int:
    return Int(now_ns() // 1000)


struct GrpcEnroll[P: CaProbe](CoordinatorEnroll, Movable, Writable):
    """The coordinator's enrollment API over gRPC with TLS; see the header of this file."""

    var target: Target
    var probe: Self.P
    """Gives the CA the coordinator's chain ends in."""
    var pin: Sha256Hex
    """The pinned `ca_sha256`, which the CA of the probe must have to be trusted."""
    var current: CurrentPaths
    """The files of the host's current certificate and key, which `Renew` presents."""
    var timeout_us: Int64
    """Bounds the handshake of every connection and every call."""
    var trusted: Optional[List[UInt8]]
    """The CA the last probe returned and found to be the pinned one, which every call's TLS trusts alone."""

    def __init__(
        out self,
        var target: Target,
        var probe: Self.P,
        var pin: Sha256Hex,
        var current: CurrentPaths,
        timeout_us: Int64,
    ):
        self.target = target^
        self.probe = probe^
        self.pin = pin^
        self.current = current^
        self.timeout_us = timeout_us
        self.trusted = None

    @staticmethod
    def new(
        endpoint: String,
        var probe: Self.P,
        var pin: Sha256Hex,
        var current: CurrentPaths,
        timeout_us: Int64,
    ) raises GrpcError -> GrpcEnroll[Self.P]:
        """A client of the coordinator at `endpoint`: `host:port`, or an `https://` URL of a host with an optional port (443 when it
        names none), the host a DNS name or an IP address; it names the coordinator in the requests and the messages. `probe` gives
        the coordinator's CA, which must have the SHA-256 `pin` to be trusted. `current` names the files of the host's current
        certificate and key, which `Renew` presents. `timeout_us` bounds the handshake of every connection and every call. Nothing is
        connected until `presented_ca_der`."""
        var target = parse_target(endpoint)
        return GrpcEnroll[Self.P](target^, probe^, pin^, current^, timeout_us)

    def write_to(self, mut writer: Some[Writer]):
        """The coordinator, the pin and the bound alone: never the files the client presents."""
        writer.write(
            "GrpcEnroll { target: ", self.target.shown, ", pin: ", self.pin.as_str(), ", timeout_us: ", self.timeout_us, ", .. }"
        )

    def _setup_failed(self, why: String) -> TransportError:
        return TransportError("cannot set up TLS for " + self.target.shown + ": " + why)

    def _connector(self, ca_der: Span[UInt8, _], identity: Optional[CurrentPaths]) raises TransportError -> _Tls:
        """The connector of a call: `ca_der` as the only root, HTTP/2, and the host's certificate and key when `identity` names their
        files. Both files are read and checked to be a pair before the connector exists.

        The host key's DER, read from its file, is wiped (`zeroize_list`) on every path once it has been parsed or refused. Its
        PEM is only dropped (the `String` is reassigned empty) as soon as `load_cert` has copied it, or when the setup fails:
        Mojo cannot zero the heap buffer of a `String`, so that buffer is not wiped. s2n, inside the TLS config, holds its own
        copy of the key, which this function does not touch."""
        var ca_pem: String
        try:
            ca_pem = pem_encode("CERTIFICATE", ca_der)
        except e:
            raise self._setup_failed(String(e))
        var cert_pem = String()
        var key_pem = String()
        if identity:
            var paths = identity.value().copy()
            try:
                cert_pem = read_text(paths.cert)
            except e:
                raise TransportError("cannot read the host certificate " + paths.cert + ": " + String(e))
            var key_der: List[UInt8]
            try:
                key_der = read_file(paths.key)
            except e:
                raise TransportError("cannot read the host key " + paths.key + ": " + String(e))
            try:
                var key = P256PrivateKey.from_pkcs8_der(Span(key_der))
                var leaf = pem_decode(cert_pem, "CERTIFICATE")
                if not key.matches_certificate(Span(leaf)):
                    raise Error("the host key is not the key of the host certificate")
                key_pem = key.pkcs8_pem()
            except e:
                zeroize_list(key_der)
                key_pem = String()
                raise self._setup_failed(String(e))
            zeroize_list(key_der)
        try:
            var config = default_client_tls_config(True)
            config.wipe_trust()
            config.add_trust_pem(ca_pem)
            if identity:
                config.load_cert(cert_pem, key_pem)
                key_pem = String()
            var alpn = List[String]()
            alpn.append("h2")
            config.set_alpn_protocols(alpn)
            var connector = _Tls(config^, KernelTcpConnector.new(), VERIFY_PEER)
            connector.set_handshake_deadline_us(self.timeout_us)
            return connector^
        except e:
            key_pem = String()
            raise self._setup_failed(String(e))

    def _unary(
        mut self, path: String, request: List[UInt8], identity: Optional[CurrentPaths]
    ) raises TransportError -> _Answer:
        """One unary call on a new connection. The CA must have been read; a failure that is not a gRPC status is a connect error."""
        if not self.trusted:
            raise TransportError("the coordinator's CA has not been read: presented_ca_der comes first")
        var ca_der = self.trusted.value().copy()
        var connector = self._connector(Span(ca_der), identity)
        var failure = String()
        try:
            var http = HttpClient[_Tls].with_request_timeout_us(connector^, Int(self.timeout_us))
            var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
            ref reactor = rt.reactor()
            var token = CancellationToken.new()
            var client = GrpcClient[_Tls](http^, Url.https(self.target.host.copy(), self.target.port, String("/")))
            var result = client.unary_call[_Rt, ProtocolGrpcProto](
                path, Span(request), CallOptions(), _now_us(), reactor, token
            )
            return _Answer(result.message_bytes.copy())
        except e:
            failure = String(e)
        if parse_grpc_status_code(failure) >= 0:
            var parsed = parse_grpc_error_message(failure)
            return _Answer(Int(parsed[0]), parsed[1].copy())
        raise TransportError("cannot connect to " + self.target.shown + ": " + failure)

    def presented_ca_der(mut self) raises TransportError -> List[UInt8]:
        """The CA the coordinator's chain ends in, as the probe gives it. One whose SHA-256 is the pin becomes the only root of the
        calls that follow; any other is returned for the enroller to refuse, and is trusted by nothing. A probe that fails clears the
        trust: the calls after it send nothing."""
        self.trusted = None
        var ca: List[UInt8]
        try:
            ca = self.probe.ca_der()
        except e:
            raise TransportError("cannot read the CA of " + self.target.shown + ": " + e.message)
        if sha256_hex(Span(ca)) != self.pin.as_str():
            return ca^
        self.trusted = ca.copy()
        return ca^

    def enroll(mut self, request: EnrollRequest) raises TransportError -> EnrollAnswer:
        var body = encode_request("Enroll", enroll_request(request))
        var answer = self._unary(String(ENROLL_PATH), body, None)
        if not answer.ok:
            raise status_error("Enroll", answer.code, answer.message)
        return enroll_answer(decode_reply[EnrollResponse]("Enroll", answer.bytes.copy()))

    def poll(mut self, poll: Poll) raises TransportError -> PollAnswer:
        var body = encode_request("Poll", poll_request(poll))
        var answer = self._unary(String(POLL_PATH), body, None)
        if not answer.ok:
            raise status_error("Poll", answer.code, answer.message)
        return poll_answer(decode_reply[PollResponse]("Poll", answer.bytes.copy()))

    def renew(mut self, request: RenewRequest) raises TransportError -> RenewAnswer:
        var body = encode_request("Renew", renew_request(request))
        var answer = self._unary(String(RENEW_PATH), body, Optional[CurrentPaths](self.current.copy()))
        if not answer.ok:
            return renew_answer_status(answer.code, answer.message)
        return renew_answer_ok(decode_reply[RenewResponse]("Renew", answer.bytes.copy()), request.host_id.copy())


def handshake_client(
    endpoint: String, var pin: Sha256Hex, var current: CurrentPaths, timeout_us: Int64
) raises GrpcError -> GrpcEnroll[HandshakeProbe]:
    """The client of production: the `GrpcEnroll` that `new` makes of `endpoint`, `pin`, `current` and `timeout_us`, whose probe is the
    `HandshakeProbe` of the coordinator `endpoint` names, for the CA whose SHA-256 is `pin`, each of its handshakes bounded by
    `timeout_us`. Nothing is connected until `presented_ca_der`."""
    var target = parse_target(endpoint)
    var probe = HandshakeProbe.new(target.host.copy(), target.port, pin.copy(), timeout_us)
    return GrpcEnroll[HandshakeProbe](target^, probe^, pin^, current^, timeout_us)
