# =============================================================================
# origin_url.mojo -- a repository origin's base URL, checked once.
# =============================================================================
#
# The port of `OriginUrl` and `OriginUrlError` of crates/hostkeeper-coordinator/src/origin_https.rs. The URL is checked once
# (`OriginUrl.parse`): `https://`, a host TLS can verify a certificate for, and no user, query or fragment. The TLS client
# that trusts the roots the caller gives and the dial are origin_https.mojo's.
#
# Differences from the Rust: hyper's `Uri` parser is not there, so the parts are read by hand with the rules the tests hold:
# a text with a blank or a control character is not a URL, an address with no `https://` in front of its authority is not
# https, an authority is `host[:port]` with a port of 1 to 65535, a host is a DNS name of labels of letters, digits, `-` and
# `_` (a label does not start or end with `-`) or an IPv4 address, and a bracketed IPv6 address is a host no certificate can
# be checked for. `server` is the host, which is the name TLS checks the certificate for (a `ServerName` in the Rust).
# =============================================================================

from hostkeeper_config import debug_str


struct OriginUrlError(Copyable, Equatable, Movable, Writable):
    """Why a repository origin's URL is refused."""

    comptime NOT_URL: UInt8 = 0
    """Not a URL."""
    comptime NOT_HTTPS: UInt8 = 1
    """Not `https://`."""
    comptime HOST: UInt8 = 2
    """No host, or one TLS cannot verify a certificate for."""
    comptime NOT_BASE: UInt8 = 3
    """A user, a query or a fragment."""

    var kind: UInt8
    var text: String
    """The URL that was refused."""

    def __init__(out self, kind: UInt8, text: String):
        self.kind = kind
        self.text = text.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.text == other.text

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        var quoted = debug_str(self.text)
        if self.kind == Self.NOT_URL:
            writer.write(quoted, " is not a URL")
        elif self.kind == Self.NOT_HTTPS:
            writer.write(quoted, " is not an https:// URL: an origin is fetched over HTTPS only")
        elif self.kind == Self.HOST:
            writer.write(quoted, " names no host a certificate can be checked for")
        else:
            writer.write(quoted, " has a user, a query or a fragment: an origin's URL is a base URL")


def _is_label_byte(b: Int) -> Bool:
    return (b >= 48 and b <= 57) or (b >= 65 and b <= 90) or (b >= 97 and b <= 122) or b == 45 or b == 95


def _is_dns_name(host: String) -> Bool:
    """Whether `host` is a DNS name a certificate can be checked for: 1 to 253 bytes of labels of 1 to 63 letters, digits, `-`
    and `_`, none starting or ending with `-`, joined by single dots."""
    var bytes = host.as_bytes()
    if len(bytes) == 0 or len(bytes) > 253:
        return False
    var label_len = 0
    var previous = 0
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b == 46:
            if label_len == 0 or previous == 45:
                return False
            label_len = 0
        else:
            if not _is_label_byte(b):
                return False
            if label_len == 0 and b == 45:
                return False
            label_len += 1
            if label_len > 63:
                return False
        previous = b
    return label_len > 0 and previous != 45


def _port_of(text: String) -> Optional[Int]:
    """The port `text` is: 1 to 5 digits, 1 to 65535."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > 5:
        return Optional[Int]()
    var value = 0
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            return Optional[Int]()
        value = value * 10 + (b - 48)
    if value < 1 or value > 65535:
        return Optional[Int]()
    return Optional[Int](value)


def _has_blank_or_control(text: String) -> Bool:
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b <= 32 or b == 127:
            return True
    return False


struct OriginUrl(Copyable, Equatable, Movable, Writable):
    """A repository origin's base URL: `https://<host>[:<port>][/<path>]`."""

    var _host: String
    var _port: Int
    var _authority: String
    var _base: String
    """The path under the host, without a final `/`: empty for the host's root."""

    def __init__(out self, host: String, port: Int, authority: String, base: String):
        self._host = host.copy()
        self._port = port
        self._authority = authority.copy()
        self._base = base.copy()

    @staticmethod
    def parse(text: String) raises OriginUrlError -> Self:
        """`text` as an origin's base URL. Raises `OriginUrlError`: `NOT_BASE` for a user, a query or a fragment, `NOT_URL` for
        what is no URL, `NOT_HTTPS` for any other scheme or none, `HOST` for a host TLS cannot check a certificate for."""
        if "@" in text or "?" in text or "#" in text:
            raise OriginUrlError(OriginUrlError.NOT_BASE, text)
        if text.byte_length() == 0 or _has_blank_or_control(text):
            raise OriginUrlError(OriginUrlError.NOT_URL, text)
        var split = text.find("://").or_else(-1)
        if split < 0:
            # No scheme: a path (`/debian`) or an authority (`origin.example`), neither of them https.
            raise OriginUrlError(OriginUrlError.NOT_HTTPS, text)
        var scheme = String(text[byte=:split]).lower()
        if scheme != "https":
            raise OriginUrlError(OriginUrlError.NOT_HTTPS, text)
        var rest = String(text[byte = split + 3 :])
        var slash = rest.find("/").or_else(-1)
        var authority = rest.copy()
        var path = String("/")
        if slash >= 0:
            authority = String(rest[byte=:slash])
            path = String(rest[byte=slash:])
        if authority.byte_length() == 0:
            raise OriginUrlError(OriginUrlError.NOT_URL, text)
        var host = authority.copy()
        var port = 443
        if authority.startswith("["):
            # An IPv6 address: hyper keeps its brackets, and no certificate is checked for such a name.
            raise OriginUrlError(OriginUrlError.HOST, text)
        var colon = authority.find(":").or_else(-1)
        if colon >= 0:
            host = String(authority[byte=:colon])
            var named = _port_of(String(authority[byte = colon + 1 :]))
            if not named:
                raise OriginUrlError(OriginUrlError.NOT_URL, text)
            port = named.value()
        if not _is_dns_name(host):
            raise OriginUrlError(OriginUrlError.HOST, text)
        var end = path.byte_length()
        while end > 0 and path.as_bytes()[end - 1] == 47:
            end -= 1
        var base = String(path[byte=:end])
        return Self(host, port, authority, base)

    def host(self) -> String:
        """The host, to dial."""
        return self._host.copy()

    def port(self) -> Int:
        """The port, to dial."""
        return self._port

    def authority(self) -> String:
        """The authority (`host[:port]`), as the `Host` header names it."""
        return self._authority.copy()

    def target(self, path: String) -> String:
        """The path under the host that `path` is requested at: the base, a `/`, then `path`."""
        return self._base + "/" + path

    def server(self) -> String:
        """The name TLS checks the certificate for."""
        return self._host.copy()

    def __eq__(self, other: Self) -> Bool:
        return (
            self._host == other._host
            and self._port == other._port
            and self._authority == other._authority
            and self._base == other._base
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("https://", self._authority, self._base)
