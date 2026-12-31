# =============================================================================
# metrics_url.mojo -- the address of the job server's metrics, checked once.
# =============================================================================
#
# The port of `MetricsUrl` and `UrlError` of crates/hostkeeper-coordinator/src/job_server.rs: `http://<host>[:<port>]<path>`,
# the value of `--job-server-metrics-url`. The job server serves its metrics in plain HTTP on a private address and with no
# token, so the address is `http://` and names no user, query or fragment.
#
# Differences from the Rust: hyper's `Uri` parser is not there, so the parts are read by hand: a text with a blank or a
# control character, with no `http://` in front of a non-empty authority (the scheme in either case), or with a port that is
# not 1 to 65535 is `NOT_HTTP`; a user, a query (even an empty one) or a fragment is `EXTRA`.
# =============================================================================


struct UrlError(Copyable, Equatable, Movable, Writable):
    """Why `--job-server-metrics-url` is refused."""

    comptime NOT_HTTP: UInt8 = 0
    """Not an absolute `http://` address."""
    comptime EXTRA: UInt8 = 1
    """An address with a user, a query or a fragment."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_HTTP:
            writer.write("not an http:// address (the job server serves its metrics in plain HTTP)")
        else:
            writer.write("an address of the job server's metrics names no user, query or fragment")


def _blank_or_control(text: String) -> Bool:
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        if Int(bytes[i]) <= 32 or Int(bytes[i]) == 127:
            return True
    return False


def _port(text: String) -> Int:
    """The port `text` is (1 to 65535), or -1."""
    var bytes = text.as_bytes()
    if len(bytes) == 0 or len(bytes) > 5:
        return -1
    var value = 0
    for i in range(len(bytes)):
        var b = Int(bytes[i])
        if b < 48 or b > 57:
            return -1
        value = value * 10 + (b - 48)
    if value < 1 or value > 65535:
        return -1
    return value


struct MetricsUrl(Copyable, Equatable, Movable):
    """The address of the job server's metrics."""

    var host: String
    """The host to dial, without the brackets of an IPv6 address."""
    var port: Int
    """The port to dial: the address's, else 80."""
    var authority: String
    """The `Host` header: the address's authority."""
    var path: String
    """The path to ask for."""

    def __init__(out self, host: String, port: Int, authority: String, path: String):
        self.host = host.copy()
        self.port = port
        self.authority = authority.copy()
        self.path = path.copy()

    @staticmethod
    def parse(text: String) raises UrlError -> Self:
        """`text` as the address of the job server's metrics. Raises `UrlError`: `NOT_HTTP` for a text that is no `http://`
        address, `EXTRA` for one that names a user, a query or a fragment."""
        var split = text.find("://").or_else(-1)
        if split < 0 or _blank_or_control(text) or String(text[byte=:split]).lower() != "http":
            raise UrlError(UrlError.NOT_HTTP)
        var rest = String(text[byte = split + 3 :])
        var end = rest.byte_length()
        for i in range(rest.byte_length()):
            var b = Int(rest.as_bytes()[i])
            if b == 47 or b == 63 or b == 35:
                end = i
                break
        var authority = String(rest[byte=:end])
        if authority.byte_length() == 0:
            raise UrlError(UrlError.NOT_HTTP)
        var tail = String(rest[byte=end:])
        var path = String("/")
        var cut = tail.byte_length()
        for i in range(tail.byte_length()):
            var b = Int(tail.as_bytes()[i])
            if b == 63 or b == 35:
                cut = i
                break
        if cut > 0:
            path = String(tail[byte=:cut])
        if "@" in authority or "?" in text or "#" in text:
            raise UrlError(UrlError.EXTRA)
        var host = authority.copy()
        var port = 80
        var colon_from = 0
        if authority.startswith("["):
            var close = authority.find("]").or_else(-1)
            if close < 0:
                raise UrlError(UrlError.NOT_HTTP)
            host = String(authority[byte = 1 : close])
            colon_from = close + 1
            var after = String(authority[byte=colon_from:])
            if after.byte_length() > 0:
                if not after.startswith(":"):
                    raise UrlError(UrlError.NOT_HTTP)
                port = _port(String(after[byte=1:]))
                if port < 0:
                    raise UrlError(UrlError.NOT_HTTP)
        else:
            var colon = authority.find(":").or_else(-1)
            if colon >= 0:
                host = String(authority[byte=:colon])
                port = _port(String(authority[byte = colon + 1 :]))
                if port < 0:
                    raise UrlError(UrlError.NOT_HTTP)
        if host.byte_length() == 0:
            raise UrlError(UrlError.NOT_HTTP)
        return Self(host, port, authority, path)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.host == other.host
            and self.port == other.port
            and self.authority == other.authority
            and self.path == other.path
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def address(self) -> String:
        """The address as `http://<authority><path>`, which a client is given."""
        return String("http://") + self.authority + self.path
