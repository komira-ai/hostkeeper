# =============================================================================
# url.mojo -- `HealthUrl`: a health URL the probe may ask, checked once when it is made.
# =============================================================================
#
# The port of crates/hostkeeper-observe/src/url.rs. The scheme is `http` and the host is a loopback literal, `127.0.0.1` or
# `[::1]` (any spelling of `::1` inside the brackets), never a name: nothing is resolved, so no DNS answer can send the probe
# elsewhere. The same two addresses the manifest loader accepts, and no others: a name is not resolved; the rest of the
# loopback block is loopback too, but the design names `127.0.0.1` alone; the unspecified address is not a loopback one; and
# an IPv4 address written as IPv6 is not `::1`. No user name or password. The port is explicit or 80. The path and query are
# kept as written, in the characters of a URL path and query (no space, control character, `#` or byte above ASCII), so the
# request line the probe writes cannot be split.
#
# Deviations from the Rust:
# - `HealthAddr` stands for the `SocketAddr` of the Rust: the URL's host is only ever the one IPv4 or the one IPv6 loopback
#   address, so the address is the family and the port (written as `SocketAddr` writes it: `127.0.0.1:9301`, `[::1]:80`).
# - `UrlRefusal` is a struct with instance constants (`UrlRefusal.SCHEME` ...), its text written by `write_to`.
# - A refusal is raised as a typed error (`raises UrlRefusal`), where the Rust returns a `Result`.
# =============================================================================

from hostkeeper_config.ip import IpAddr


struct UrlRefusal(Equatable, ImplicitlyCopyable, Movable, Writable):
    """Why a text is not a `HealthUrl`."""

    var kind: Int
    """Which rule the text breaks: one of the constants below."""

    comptime SCHEME = UrlRefusal(0)
    """It does not start with `http://`."""
    comptime USERINFO = UrlRefusal(1)
    """It has a user name or password (`user@`)."""
    comptime HOST = UrlRefusal(2)
    """Its host is not `127.0.0.1` or `[::1]`."""
    comptime PORT = UrlRefusal(3)
    """Its port is not a number from 1 to 65535."""
    comptime PATH = UrlRefusal(4)
    """Its path or query holds a character a request line may not."""

    def __init__(out self, kind: Int):
        self.kind = kind

    def token(self) -> String:
        """The refusal as a stable token."""
        if self.kind == 0:
            return "scheme"
        if self.kind == 1:
            return "userinfo"
        if self.kind == 2:
            return "host"
        if self.kind == 3:
            return "port"
        return "path"

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == 0:
            writer.write("the health URL is not http://")
        elif self.kind == 1:
            writer.write("the health URL has a user name")
        elif self.kind == 2:
            writer.write("the health URL's host is not 127.0.0.1 or [::1]")
        elif self.kind == 3:
            writer.write("the health URL's port is not a number from 1 to 65535")
        else:
            writer.write("the health URL's path or query holds a character it may not")


@fieldwise_init
struct HealthAddr(Copyable, Equatable, Movable, Writable):
    """The address a probe connects to: the IPv4 loopback address or the IPv6 one, and a port."""

    var is_v6: Bool
    """Whether the address is `::1` (otherwise `127.0.0.1`)."""
    var port: UInt16
    """The port, 1 to 65535."""

    def __eq__(self, other: Self) -> Bool:
        return self.is_v6 == other.is_v6 and self.port == other.port

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.is_v6:
            writer.write("[::1]:", Int(self.port))
        else:
            writer.write("127.0.0.1:", Int(self.port))


struct HealthUrl(Copyable, Equatable, Movable, Writable):
    """A health URL that passed every check of this module."""

    var text: String
    """The URL as written."""
    var host: String
    """The host as written (`127.0.0.1`, or an IPv6 literal with its brackets)."""
    var address: HealthAddr
    """The address the probe connects to."""
    var path: String
    """The path and query the request asks for: `/` when the URL has none."""

    def __init__(out self, text: String, host: String, address: HealthAddr, path: String):
        self.text = text.copy()
        self.host = host.copy()
        self.address = address.copy()
        self.path = path.copy()

    @staticmethod
    def parse(text: String) raises UrlRefusal -> HealthUrl:
        """Checks `text`, or says which rule it breaks."""
        var scheme = "http://"
        if not text.startswith(scheme):
            raise UrlRefusal.SCHEME
        var rest = String(text[byte = scheme.byte_length() :])
        var bytes = rest.as_bytes()
        var split = len(bytes)
        for i in range(len(bytes)):
            if bytes[i] == UInt8(ord("/")) or bytes[i] == UInt8(ord("?")):
                split = i
                break
        var authority = String(rest[byte=:split])
        var tail = String(rest[byte=split:])
        var auth = authority.as_bytes()
        for i in range(len(auth)):
            if auth[i] == UInt8(ord("@")):
                raise UrlRefusal.USERINFO
        # The port follows the last `:` outside an IPv6 literal's brackets.
        var host = authority.copy()
        var port = Optional[String]()
        var last = -1
        for i in range(len(auth)):
            if auth[i] == UInt8(ord(":")):
                last = i
        if last >= 0:
            var after = String(authority[byte = last + 1 :])
            var has_bracket = False
            for b in after.as_bytes():
                if b == UInt8(ord("]")):
                    has_bracket = True
            if not has_bracket:
                host = String(authority[byte=:last])
                port = Optional[String](after^)
        var loop = _loopback(host)
        if not loop:
            raise UrlRefusal.HOST
        var number = 80
        if port:
            var parsed = _parse_port(port.value())
            if parsed < 0:
                raise UrlRefusal.PORT
            number = parsed
        var path = tail.as_bytes()
        for i in range(len(path)):
            if not _path_byte(path[i]):
                raise UrlRefusal.PATH
        var target = tail.copy()
        if not tail.startswith("/"):
            target = "/" + tail
        return HealthUrl(text, host, HealthAddr(loop.value() == 6, UInt16(number)), target)

    def addr(self) -> HealthAddr:
        """The address the probe connects to."""
        return self.address.copy()

    def target(self) -> String:
        """The path and query the request asks for: `/` when the URL has none."""
        return self.path.copy()

    def request(self) -> String:
        """The whole request the probe writes: a GET of the target, closing the connection after the answer."""
        return (
            "GET "
            + self.path
            + " HTTP/1.1\r\nHost: "
            + self.host
            + ":"
            + String(Int(self.address.port))
            + "\r\nUser-Agent: hostkeeper\r\nAccept: */*\r\nConnection: close\r\n\r\n"
        )

    def __eq__(self, other: Self) -> Bool:
        return (
            self.text == other.text
            and self.host == other.host
            and self.address == other.address
            and self.path == other.path
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.text)


def _loopback(host: String) -> Optional[Int]:
    """`4` when `host` is `127.0.0.1`, `6` when it is `::1` in brackets, none otherwise."""
    var bytes = host.as_bytes()
    var n = len(bytes)
    if n >= 2 and bytes[0] == UInt8(ord("[")) and bytes[n - 1] == UInt8(ord("]")):
        var inner = IpAddr.parse_v6(String(host[byte = 1 : n - 1]))
        if inner:
            var one = List[UInt16]()
            for _ in range(7):
                one.append(UInt16(0))
            one.append(UInt16(1))
            if inner.value() == IpAddr.v6(one):
                return Optional[Int](6)
        return Optional[Int]()
    var v4 = IpAddr.parse_v4(host)
    if v4 and v4.value() == IpAddr.v4(UInt8(127), UInt8(0), UInt8(0), UInt8(1)):
        return Optional[Int](4)
    return Optional[Int]()


def _parse_port(port: String) -> Int:
    """The port a text of digits only writes, 1 to 65535; -1 for anything else (empty, a sign, 0, too large)."""
    var bytes = port.as_bytes()
    if len(bytes) == 0:
        return -1
    var value = 0
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b < ord("0") or b > ord("9"):
            return -1
        value = value * 10 + (b - ord("0"))
        if value > 65535:
            return -1
    if value == 0:
        return -1
    return value


def _path_byte(b: UInt8) -> Bool:
    """Whether `b` may stand in a URL's path or query: an ASCII letter or digit, or one of `-._~!$&'()*+,;=:@/%?`."""
    var c = Int(b)
    if (c >= ord("0") and c <= ord("9")) or (c >= ord("a") and c <= ord("z")) or (c >= ord("A") and c <= ord("Z")):
        return True
    for allowed in "-._~!$&'()*+,;=:@/%?".as_bytes():
        if allowed == b:
            return True
    return False
