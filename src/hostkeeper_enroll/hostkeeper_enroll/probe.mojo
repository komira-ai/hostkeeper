# =============================================================================
# probe.mojo -- where the gRPC client of the enrollment gets the coordinator's CA.
# =============================================================================
#
# The port of crates/hostkeeper-enroll/src/grpc/probe.rs. `CaProbe` is the CA the coordinator's chain ends in, read before anything
# is sent to it.
#
#   * `HandshakeProbe`, the production probe, does what the Rust probe does. It runs a TLS handshake with komira's
#     `UnverifiedChainProbe`, which checks nothing and can send no application data, reads the chain the coordinator presented and
#     takes its last certificate (`ca_of_chain`): the CA it ends in. When that CA's SHA-256 is not the pin, it is returned as it
#     is, for the enroller to refuse, and nothing more is done. When it is the pin, a second handshake, which trusts that CA alone
#     and checks the coordinator's certificate for the coordinator's name as every call does, must complete before the CA is
#     returned, as the Rust verifier takes a chain of the pinned CA only when the coordinator's certificate chains to it for that
#     name. Neither connection carries a request: each is closed once its handshake completed.
#   * `FakeProbe`, for the tests, gives the CA a test sets (as the handshake would), or raises a given error. Its copies share
#     state, so a test changes the CA of a probe a client already owns.
#
# Every call after the probe trusts only the CA the probe gave, as in Rust (grpc.mojo).
#
# Differences from the Rust probe, which dialed the coordinator's reach and went past an address whose chain it refused: this
# one dials the one address komira's resolver gives for the coordinator's name, IPv4 only, as the calls do (grpc.mojo). A
# failed handshake says what s2n said, where the Rust one said what rustls said.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.socket_setup import wait_readable
from async_rt.runtime.blocking_runtime import BlockingRuntime
from clock import now_ns
from encoding import pem_encode
from http_client.pool import VERIFY_PEER
from http_client.tls_connector import TlsConnector, default_client_tls_config
from http_core.tls import (
    TLS_OUTCOME_BLOCKED_ON_READ,
    TLS_OUTCOME_DONE,
    TLS_OUTCOME_ERROR,
    UnverifiedChainProbe,
    last_s2n_errno,
    s2n_strerror_message,
)
from http_core.transport.kernel_tcp import KernelTcpConnector
from net.dns import resolve_host_be

from hostkeeper_config.daemon import Sha256Hex

from hostkeeper_enroll.verify import sha256_hex
from hostkeeper_enroll.wire import TransportError

comptime _Rt = BlockingRuntime[NoopSink]

comptime NO_CERTIFICATE = "the coordinator presented no certificate"
"""Why a chain with no certificate gives no CA: the text of the Rust client."""

comptime _WRITE_PARK_MS = 1
"""How long a handshake blocked on a write waits before it is stepped again, in milliseconds: `wait_readable` is the one
wait komira gives on a descriptor, and a write that blocks is one the kernel frees by itself."""


trait CaProbe(Deinitable, Movable):
    """The CA the coordinator's chain ends in, read before anything is sent to it."""

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        """The DER of that CA; raises why it could not be read."""
        ...


def ca_of_chain(chain: List[List[UInt8]]) raises TransportError -> List[UInt8]:
    """The CA a chain ends in: its last certificate, as the Rust probe takes it (a chain of the coordinator's certificate alone
    ends in that certificate). A chain of no certificate raises `NO_CERTIFICATE`."""
    if len(chain) == 0:
        raise TransportError(NO_CERTIFICATE)
    return chain[len(chain) - 1].copy()


def _handshake_failed() -> Error:
    var errno = last_s2n_errno()
    return Error("the TLS handshake failed: " + s2n_strerror_message(errno) + " (s2n_errno " + String(Int(errno)) + ")")


def _presented_chain(host: String, port: UInt16, timeout_us: Int64) raises -> List[List[UInt8]]:
    """The chain the server at `host:port` presents in a handshake that checks nothing and sends no application data, completed
    within `timeout_us` of its start (the connect is komira's, bounded by its own 5 seconds)."""
    var ip_be = resolve_host_be(host, port)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var connector = KernelTcpConnector.new()
    var stream = connector.connect[_Rt](reactor, ip_be, port)
    var fd = stream.fd()
    var probe = UnverifiedChainProbe()
    probe.set_server_name(host)
    probe.bind_fd(fd)
    var deadline_ns = Int64(now_ns()) + timeout_us * 1000
    while True:
        var outcome = probe.handshake()
        if outcome == TLS_OUTCOME_DONE:
            break
        if outcome == TLS_OUTCOME_ERROR:
            raise _handshake_failed()
        var left_ms = (deadline_ns - Int64(now_ns())) // 1_000_000
        if left_ms <= 0:
            raise Error("the TLS handshake did not complete in " + String(timeout_us) + " microseconds")
        var park_ms = Int(left_ms) if outcome == TLS_OUTCOME_BLOCKED_ON_READ else _WRITE_PARK_MS
        _ = wait_readable(fd, Int32(-1), park_ms)
    var chain = probe.server_cert_chain()
    # The probe is dropped before the socket it is bound to is closed; nothing was sent on it.
    _ = probe^
    _ = stream^
    # The runtime, whose reactor the socket was registered with, outlives the socket.
    _ = rt^
    return chain^


def _verify_for_name(host: String, port: UInt16, ca_der: Span[UInt8, _], timeout_us: Int64) raises:
    """Completes a handshake with the server at `host:port` that trusts `ca_der` alone and checks the server's certificate for
    `host`, as every call does, within `timeout_us`; then closes the connection, having sent no application data."""
    var config = default_client_tls_config(True)
    config.wipe_trust()
    config.add_trust_pem(pem_encode("CERTIFICATE", ca_der))
    var connector = TlsConnector[KernelTcpConnector](config^, KernelTcpConnector.new(), VERIFY_PEER)
    connector.set_server_name_for_next_connect(host.copy())
    connector.set_handshake_deadline_us(timeout_us)
    var ip_be = resolve_host_be(host, port)
    var rt = _Rt.new(NoopSink(_placeholder=UInt8(0)))
    ref reactor = rt.reactor()
    var stream = connector.connect[_Rt](reactor, ip_be, port)
    # The stream borrows the connector's configuration: it is closed first.
    stream^.close()
    _ = connector^
    _ = rt^


struct HandshakeProbe(CaProbe, Copyable, Movable):
    """The probe of production: the CA of the chain the coordinator at `host:port` presents in a handshake; see the header of
    this file."""

    var _host: String
    var _port: UInt16
    var _pin: Sha256Hex
    var _timeout_us: Int64

    def __init__(out self, var host: String, port: UInt16, var pin: Sha256Hex, timeout_us: Int64):
        self._host = host^
        self._port = port
        self._pin = pin^
        self._timeout_us = timeout_us

    @staticmethod
    def new(var host: String, port: UInt16, var pin: Sha256Hex, timeout_us: Int64) -> HandshakeProbe:
        """A probe of the coordinator at `host` (a DNS name or an IP address, without brackets) and `port`, for the CA whose
        SHA-256 is `pin`; `timeout_us` bounds each of its handshakes."""
        return HandshakeProbe(host^, port, pin^, timeout_us)

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        """The last certificate of the chain the coordinator presented. One whose SHA-256 is not the pin is returned at once; one
        whose SHA-256 is the pin is returned once a handshake that trusts it alone completed for the coordinator's name. A failed
        lookup, connect or handshake raises what failed; a chain of no certificate raises `NO_CERTIFICATE`."""
        var chain: List[List[UInt8]]
        try:
            chain = _presented_chain(self._host, self._port, self._timeout_us)
        except e:
            raise TransportError(String(e))
        var ca = ca_of_chain(chain)
        if sha256_hex(Span(ca)) != self._pin.as_str():
            return ca^
        try:
            _verify_for_name(self._host, self._port, Span(ca), self._timeout_us)
        except e:
            raise TransportError(String(e))
        return ca^


struct _ProbeState(Movable):
    var lock: SpinMutex
    var ca: Optional[List[UInt8]]
    var failure: Optional[String]
    var reads: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.ca = None
        self.failure = None
        self.reads = 0


struct FakeProbe(CaProbe, Copyable, Movable):
    """A probe a test controls: it gives the CA set with `give`, or raises the text set with `fail`. Copies share state."""

    var _state: ArcPointer[_ProbeState]

    def __init__(out self):
        self._state = ArcPointer[_ProbeState](_ProbeState())

    @staticmethod
    def giving(ca_der: Span[UInt8, _]) -> FakeProbe:
        """A probe that gives the CA `ca_der`."""
        var probe = FakeProbe()
        probe.give(ca_der)
        return probe^

    def give(self, ca_der: Span[UInt8, _]):
        """From now on the probe gives `ca_der`."""
        self._state[].lock.lock()
        self._state[].ca = List[UInt8](ca_der)
        self._state[].failure = None
        self._state[].lock.unlock()

    def fail(self, why: String):
        """From now on the probe raises `why`."""
        self._state[].lock.lock()
        self._state[].failure = why.copy()
        self._state[].lock.unlock()

    def reads(self) -> Int:
        """How many times the probe was asked."""
        self._state[].lock.lock()
        var n = self._state[].reads
        self._state[].lock.unlock()
        return n

    def ca_der(mut self) raises TransportError -> List[UInt8]:
        self._state[].lock.lock()
        self._state[].reads += 1
        var failure = self._state[].failure.copy()
        var ca = self._state[].ca.copy()
        self._state[].lock.unlock()
        if failure:
            raise TransportError(failure.value())
        if not ca:
            raise TransportError("the fake probe was given no CA")
        return ca.take()
