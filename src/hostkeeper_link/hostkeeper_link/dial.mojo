# =============================================================================
# dial.mojo -- the one way out of this package to the network: a TLS connection to one address, bounded by seconds.
# =============================================================================
#
# The port of the connecting half of crates/hostkeeper-link/src/dial.rs (`TcpTransport`, `Handshook`, `Staged`). `dial_tls`
# connects to an IPv4 address and completes the TLS handshake for the coordinator's name, in `share` seconds: komira's TCP
# connector (a fixed 5 seconds to connect) and `TlsConnector` (a handshake budget in microseconds, set to the share) bound
# it. A handshake that fails over a certificate is `UNTRUSTED(SERVER_CERTIFICATE)`; any other failure is a `TRANSPORT` error
# of the kind its text says. The transfer after it is `stream_io`'s, bounded by the call's deadline on the injected clock.
#
# `TlsLine` keeps the connector and the stream together: the connector owns the TLS configuration the stream borrows, so the
# connector must be closed after the stream. `TlsLine.close()` does that and is the one way a line ends.
#
# Deviations from the Rust: the Rust resolves a name inside `TcpTransport` (`BackgroundLookup`, with the 5 second
# `LOOKUP_SECS`); here the lookup is `reach.SystemLookup`, called inline by the caller before the call's clock starts, and
# `LOOKUP_SECS` is kept as the bound a lookup is read to have. Only IPv4 addresses are dialed (komira's connector has no
# IPv6 at the pin).
# =============================================================================

from async_rt.ops.waker_sink import NoopSink
from async_rt.reactor.reactor import Reactor
from http_client.tls_connector import TlsClientStream, TlsConnector
from http_core.tls import TlsConfig
from http_core.transport.kernel_tcp import KernelTcpConnector, TcpIoStream

from hostkeeper_link._errors import ErrorKind, is_certificate_refusal, kind_of_failure
from hostkeeper_link.port_traits import SockAddr4
from hostkeeper_link.ports import LinkError, TrustFault
from hostkeeper_link.reach import ipv4_be
from hostkeeper_link.stream_io import LinkRuntime

comptime CALL_SECS: UInt64 = 10
"""The seconds one call of a link has, from after its lookup to the end of the reply."""

comptime LOOKUP_SECS: UInt64 = 5
"""The seconds a lookup of the coordinator's name is read to take at most."""


def failure_of(text: String) -> LinkError:
    """The link's error of a failure komira raised as `text`: a TLS handshake that refused a certificate is
    `UNTRUSTED(SERVER_CERTIFICATE)`, anything else a transport error of the kind the text says."""
    if is_certificate_refusal(text):
        return LinkError.untrusted(TrustFault.SERVER_CERTIFICATE)
    return LinkError.transport(kind_of_failure(text))


def is_dial_failure(text: String) -> Bool:
    """Whether `text` is the failure of a dial (the TCP connect or the TLS handshake) and not of a call made over a
    connection: the failures after which the next address is tried."""
    return (
        "handshake failed" in text
        or "CONNECT_FAILED" in text
        or "TcpStream.connect" in text
        or "CONNECT_TIMEOUT" in text
    )


struct TlsLine(Movable):
    """A TLS connection, and the connector that owns the configuration it was made with."""

    var connector: TlsConnector[KernelTcpConnector]
    var stream: TlsClientStream[TcpIoStream]

    def __init__(
        out self, var connector: TlsConnector[KernelTcpConnector], var stream: TlsClientStream[TcpIoStream]
    ):
        self.connector = connector^
        self.stream = stream^

    def close(deinit self):
        """Closes the stream, then the connector that owns what the stream borrowed."""
        _ = self.stream^
        _ = self.connector^


def dial_tls(
    var config: TlsConfig, name: String, addr: SockAddr4, share_secs: UInt64, mut reactor: Reactor[NoopSink]
) raises LinkError -> TlsLine:
    """Connects to `addr` and completes the TLS handshake as `name` with `config`, in `share_secs` seconds. An IPv6 address
    is `UNSUPPORTED`: komira's connector dials IPv4 alone."""
    if not addr.ip.is_v4():
        raise LinkError.transport(ErrorKind.UNSUPPORTED)
    var connector = TlsConnector[KernelTcpConnector](config^, KernelTcpConnector.new())
    connector.set_server_name_for_next_connect(name.copy())
    connector.set_handshake_deadline_us(Int64(share_secs) * 1_000_000)
    try:
        var stream = connector.connect[LinkRuntime](reactor, ipv4_be(addr.ip), addr.port)
        return TlsLine(connector^, stream^)
    except e:
        raise failure_of(String(e))
