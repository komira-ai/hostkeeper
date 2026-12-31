# =============================================================================
# trust.mojo -- whom the link trusts and who it is: the coordinator's address, the pinned roots, the TLS configuration.
# =============================================================================
#
# The port of the trust half of crates/hostkeeper-link/src/mtls.rs: `Endpoint` and `EndpointError` (the host and port the
# daemon config's coordinator is dialed at, and the name its certificate must be for), and `client_config` (the TLS
# configuration of one heartbeat of either link: the certificates of the CA bundle whose SHA-256 the daemon config pins as
# the only roots, the heartbeat's client identity, one protocol offered in ALPN).
#
# Deviations from the Rust: komira's TLS client (s2n) takes the roots and the identity as PEM text, so `pinned_roots` gives
# the PEM of the pinned blocks and `client_config` gives them to the configuration; an identity that s2n does not accept
# (not PEM, a key it cannot use, a key that is not the certificate's) is `UNTRUSTED(CLIENT_IDENTITY)` where rustls refused it
# at the same place. `is_server_name` is the rule of rustls-pki-types 1.15 for a `ServerName`: an IP address, or a DNS name
# with the labels of `validate` there (letters, digits, `-` and `_`, a label of 1 to 63 bytes, no `-` at either end, the
# last label not all digits).
# =============================================================================

from crypto import hex_lower_array_32, sha256
from encoding.pem import pem_decode
from hostkeeper_config import debug_str
from hostkeeper_config.daemon import HttpsUrl, Sha256Hex
from hostkeeper_config.ip import IpAddr
from hostkeeper_steps._sys import read_file
from hostkeeper_steps._text import is_utf8, utf8_lossy
from hostkeeper_wire.wire import HEARTBEAT_PATH
from http_client.tls_connector import default_client_tls_config
from http_core.tls import TlsConfig

from hostkeeper_link.ports import ClientIdentity, LinkError, TrustFault

comptime _BEGIN: StaticString = "-----BEGIN CERTIFICATE-----"
comptime _END: StaticString = "-----END CERTIFICATE-----"
comptime _MAX_NAME_BYTES: Int = 253
comptime _MAX_LABEL_BYTES: Int = 63


struct EndpointError(Copyable, Equatable, Movable, Writable):
    """Why the daemon config's coordinator address is not one the link dials."""

    comptime PATH: Int = 0
    """The address has a path."""
    comptime HOST: Int = 1
    """The address has no host a certificate can be checked against."""

    var kind: Int
    """`PATH` or `HOST`."""
    var url: String
    """The address, as the config writes it."""

    def __init__(out self, kind: Int, url: String):
        self.kind = kind
        self.url = url.copy()

    @staticmethod
    def path(url: String) -> Self:
        """The address `url` has a path."""
        return Self(Self.PATH, url)

    @staticmethod
    def host(url: String) -> Self:
        """The address `url` has no host a certificate can be checked against."""
        return Self(Self.HOST, url)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.url == other.url

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PATH:
            writer.write(
                "the coordinator address ",
                debug_str(self.url),
                " has a path: the heartbeat goes to ",
                HEARTBEAT_PATH,
                " at its root",
            )
        else:
            writer.write(
                "the coordinator address ", debug_str(self.url), " has no host a certificate can be checked against"
            )


def is_server_name(host: String) -> Bool:
    """Whether `host` is a name a certificate can be checked against: an IP address (IPv4 or IPv6, no brackets), or a DNS
    name as rustls-pki-types 1.15 reads one."""
    if IpAddr.parse(host):
        return True
    var bytes = host.as_bytes()
    var n = len(bytes)
    if n == 0 or n > _MAX_NAME_BYTES:
        return False
    # The state of the label being read: 0 empty, 1 has a letter, 2 all digits so far, 3 ends in a hyphen.
    var state = 0
    var start = 0
    var idx = 0
    while True:
        var at_end = idx >= n
        var ch = UInt8(0) if at_end else bytes[idx]
        var is_letter = (
            (ch >= UInt8(ord("a")) and ch <= UInt8(ord("z")))
            or (ch >= UInt8(ord("A")) and ch <= UInt8(ord("Z")))
            or ch == UInt8(ord("_"))
        )
        var is_digit = ch >= UInt8(ord("0")) and ch <= UInt8(ord("9"))
        if not at_end and is_letter:
            state = 1
        elif not at_end and is_digit:
            if state == 0 or state == 2:
                state = 2
            else:
                state = 1
        elif at_end or ch == UInt8(ord(".")):
            var width = idx - start
            if width == 0 or width > _MAX_LABEL_BYTES or state == 3:
                return False
            if idx + 1 >= n:
                break
            idx += 1
            start = idx
            state = 0
            continue
        elif ch == UInt8(ord("-")):
            if idx == start:
                return False
            state = 3
        else:
            return False
        idx += 1
    # The last label, with or without a trailing dot, is not all digits: that would read as an IPv4 address.
    return state != 2


def _port_of(text: String) -> Optional[UInt16]:
    """The port `text` writes as Rust's `u16::from_str` reads it: digits, a leading `+` allowed, at most 65535."""
    var bytes = text.as_bytes()
    var i = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        i = 1
    if i >= len(bytes):
        return None
    var value = 0
    while i < len(bytes):
        var b = bytes[i]
        if b < UInt8(ord("0")) or b > UInt8(ord("9")):
            return None
        value = value * 10 + (Int(b) - ord("0"))
        if value > 65535:
            return None
        i += 1
    return Optional[UInt16](UInt16(value))


struct Endpoint(Copyable, Movable):
    """Where the coordinator is: the host and port to dial, and the name its certificate must be for."""

    var authority: String
    """`host:port` as the URL spells it, for the `Host` header."""
    var host: String
    """The host without brackets: a DNS name or an address."""
    var port: UInt16
    """The port, 443 when the URL names none."""

    def __init__(out self, authority: String, host: String, port: UInt16):
        self.authority = authority.copy()
        self.host = host.copy()
        self.port = port

    @staticmethod
    def of(url: HttpsUrl) raises EndpointError -> Endpoint:
        """The endpoint of an `https://` URL of the daemon config: its host and its port (443 when it names none); its path
        must be empty or `/`."""
        var text = url.as_str()
        var rest = text.copy()
        if text.startswith("https://"):
            rest = String(text[byte = 8 : text.byte_length()])
        var slash = rest.find("/").or_else(-1)
        var authority = rest.copy()
        var path = String()
        if slash >= 0:
            authority = String(rest[byte = 0 : slash])
            path = String(rest[byte = slash : rest.byte_length()])
        if path != "" and path != "/":
            raise EndpointError.path(text)
        var host = authority.copy()
        var port = UInt16(443)
        var colon = _last_colon(authority)
        if colon >= 0:
            var after = String(authority[byte = colon + 1 : authority.byte_length()])
            if "]" not in after:
                var parsed = _port_of(after)
                if not parsed:
                    raise EndpointError.host(text)
                host = String(authority[byte = 0 : colon])
                port = parsed.value()
        var bare = host.copy()
        if host.startswith("[") and host.endswith("]"):
            bare = String(host[byte = 1 : host.byte_length() - 1])
        if not is_server_name(bare):
            raise EndpointError.host(text)
        return Endpoint(authority, bare, port)


def _last_colon(text: String) -> Int:
    """The byte index of the last `:` of `text`, or -1."""
    var bytes = text.as_bytes()
    var i = len(bytes) - 1
    while i >= 0:
        if bytes[i] == UInt8(ord(":")):
            return i
        i -= 1
    return -1


def pem_blocks(text: String) -> List[String]:
    """The `CERTIFICATE` blocks of `text`, each from its BEGIN line to its END line, in order; what lies between them is
    skipped, as is a block that never ends."""
    var out = List[String]()
    var at = 0
    while True:
        var begin = text.find(String(_BEGIN), at).or_else(-1)
        if begin < 0:
            break
        var end = text.find(String(_END), begin + _BEGIN.byte_length()).or_else(-1)
        if end < 0:
            break
        var stop = end + _END.byte_length()
        out.append(String(text[byte = begin : stop]))
        at = stop
    return out^


def pinned_roots(bundle_path: String, pin: Sha256Hex) raises LinkError -> String:
    """The PEM of the certificates of the CA bundle at `bundle_path` whose SHA-256 is `pin`: the roots a heartbeat trusts.
    The file is read at every call. A bundle that cannot be read, or holds no such certificate, is `NO_PINNED_CA`."""
    var bytes: List[UInt8]
    try:
        bytes = read_file(bundle_path)
    except:
        raise LinkError.untrusted(TrustFault.NO_PINNED_CA)
    var blocks = pem_blocks(utf8_lossy(Span(bytes)))
    var roots = String()
    for i in range(len(blocks)):
        var der: List[UInt8]
        try:
            der = pem_decode(blocks[i] + "\n", "CERTIFICATE")
        except:
            continue
        if hex_lower_array_32(sha256(Span(der))) == pin.as_str():
            roots += blocks[i] + "\n"
    if roots.byte_length() == 0:
        raise LinkError.untrusted(TrustFault.NO_PINNED_CA)
    return roots^


def server_config(trust_pem: String, alpn: String) raises LinkError -> TlsConfig:
    """The TLS configuration that trusts the certificates of `trust_pem` alone and offers `alpn` as the one protocol, with no
    client identity: the enrollment's, which has no certificate yet."""
    try:
        var config = default_client_tls_config(False)
        config.wipe_trust()
        config.add_trust_pem(trust_pem)
        var protocols = List[String]()
        protocols.append(alpn.copy())
        config.set_alpn_protocols(protocols)
        return config^
    except:
        raise LinkError.untrusted(TrustFault.NO_PINNED_CA)


def client_config(trust_pem: String, identity: ClientIdentity, alpn: String) raises LinkError -> TlsConfig:
    """The TLS configuration of one heartbeat: `trust_pem` as the only roots, `identity` as the client's, `alpn` as the one
    protocol offered. An identity that is no TLS client identity is `CLIENT_IDENTITY`, before anything is dialed."""
    var config = server_config(trust_pem, alpn)
    var certificate = identity.certificate()
    var key = identity.key()
    if not is_utf8(Span(certificate)) or not is_utf8(Span(key)):
        raise LinkError.untrusted(TrustFault.CLIENT_IDENTITY)
    try:
        config.load_cert(String(unsafe_from_utf8=Span(certificate)), String(unsafe_from_utf8=Span(key)))
    except:
        raise LinkError.untrusted(TrustFault.CLIENT_IDENTITY)
    return config^
