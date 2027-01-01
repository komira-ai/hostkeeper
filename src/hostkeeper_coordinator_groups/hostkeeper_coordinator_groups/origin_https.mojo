# =============================================================================
# origin_https.mojo -- the TLS client that fetches from a repository origin, trusting the roots it is given.
# =============================================================================
#
# The port of `OriginTlsError`, `connector` and `tcp_dial` of crates/hostkeeper-coordinator/src/origin_https.rs (the origin's
# URL, `OriginUrl`, is origin_url.mojo). The certificate of an origin must chain to the roots the caller gives, as the OIDC key
# fetch's does. `ClientOrigin[C]` is the `Origin` seam over the one GET engine of http_get.mojo, generic over komira's
# `Connector` so that a test runs it over a scripted connection; `https_origin` is its instance over TLS on TCP.
#
# Differences from the Rust:
# - there is no cryptographic code here: the TLS client is komira's `ClientTlsConnector`, over the roots `hostkeeper_oidc`'s
#   `Roots` names (`Roots.system()` is komira's bundled public roots, as for the OIDC key fetch), where the Rust builds a
#   rustls `ClientConfig` over `rustls_native_certs`; a roots file that holds no certificate, or none that can be read, is
#   `NO_ROOTS`, and any other refusal of the TLS client is `TLS`;
# - `tcp_dial` is komira's `KernelTcpConnector`, which the TLS connector wraps; its test is the fetch of
#   tests/test_origin_https.mojo from a loopback port nothing listens on (port 0, then closed).
# =============================================================================

from http_client.client_tls import ClientTlsConnector, TlsTrust
from http_core.transport.io_stream import Connector
from http_core.transport.kernel_tcp import KernelTcpConnector

from hostkeeper_oidc.https import Roots

from hostkeeper_coordinator_groups.http_get import ClientGet
from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.seams import Origin, ReadError

comptime USER_AGENT: StaticString = "hostkeeper-coordinator"
"""The `User-Agent` of a fetch from an origin."""


struct OriginTlsError(Copyable, Equatable, Movable, Writable):
    """Why the TLS client of an origin could not be made."""

    comptime NO_ROOTS: UInt8 = 0
    """The roots hold no usable certificate."""
    comptime TLS: UInt8 = 1
    """The TLS client configuration is refused; `detail` says why."""

    var kind: UInt8
    var detail: String
    """Why (`TLS`)."""

    def __init__(out self, kind: UInt8, detail: String = String()):
        self.kind = kind
        self.detail = detail.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.detail == other.detail

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NO_ROOTS:
            writer.write("no trusted root certificates for fetching from a repository origin")
        else:
            writer.write("the TLS client configuration: ", self.detail)


struct ClientOrigin[C: Connector](Origin, Movable):
    """The `Origin` seam over komira's client: one GET of a path under an origin's base URL."""

    var _get: ClientGet[Self.C]

    def __init__(out self, var connector: Self.C):
        self._get = ClientGet[Self.C](connector^, String(USER_AGENT))

    def get(
        mut self,
        origin: OriginUrl,
        path: String,
        authorization: Optional[String],
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        """The body of the 200 the origin answers for `path`, of at most `max_bytes` bytes, with the `Authorization` header
        `authorization` when there is one; a 200 with no length is `NO_LENGTH`, a length over `max_bytes` is `TOO_LARGE`."""
        var url = String("https://") + origin.authority() + origin.target(path)
        return self._get.fetch(url, authorization, True, max_bytes, within_secs)


comptime HttpsOrigin = ClientOrigin[ClientTlsConnector[KernelTcpConnector]]
"""The `Origin` of a coordinator: HTTPS over TCP, trusting the roots it was made with."""


def _trust_of(roots: Roots) raises -> TlsTrust:
    """The trust `roots` names; raises when a given file cannot be read or holds no certificate."""
    if roots.is_system:
        return TlsTrust.bundled()
    return TlsTrust.from_pem_file(roots.pem_path)


def https_origin(roots: Roots) raises OriginTlsError -> HttpsOrigin:
    """The TLS client that trusts `roots` and speaks HTTP/1.1 only, as a fetch over HTTPS makes it. Raises `NO_ROOTS` when
    `roots` holds no usable certificate, `TLS` when the TLS client configuration is refused."""
    var trust: TlsTrust
    try:
        trust = _trust_of(roots)
    except:
        raise OriginTlsError(OriginTlsError.NO_ROOTS)
    try:
        return HttpsOrigin(ClientTlsConnector[KernelTcpConnector](KernelTcpConnector.new(), trust^))
    except e:
        raise OriginTlsError(OriginTlsError.TLS, String(e))
