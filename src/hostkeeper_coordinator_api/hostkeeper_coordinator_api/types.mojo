# =============================================================================
# types.mojo -- what a request and an answer are, to the routed entry point of this package.
# =============================================================================
#
# The plain-data form of the `http::Request` and `Response<RouteBody>` that `grpc::route` of
# crates/hostkeeper-coordinator/src/grpc/mod.rs takes and gives, with the `Surface` of `http.rs` and the `Peer` of the connection:
# the leaf of the client certificate (DER) and the address the connection came from. The listener (listen.mojo) builds an
# `ApiRequest` from what it reads off a connection; a test builds one by hand; both go through `route` (route.mojo).
#
# Differences from the Rust:
#   * An answer of `101` carries an `Upgrade` (the Rust hands hyper's `OnUpgrade` to a spawned task): after the listener wrote it, it gives
#     the connection to `Handler.upgraded`.
#   * A body is read whole before the call (`body`), so the Rust body-reading timeouts (`patience`) do not exist here: the
#     listener bounds the read, and `route` sees bytes.
#   * `http2` stands for `request.version() == HTTP_2`, which with a gRPC content type selects the gRPC arm of `route`.
#   * A header name is lower case in `Header`, as `http` keeps it; `header` and `headers_named` compare without case, so a hand-built
#     request may spell a name as it likes.
# =============================================================================

from hostkeeper_coordinator_fleet.stream_port import PollStream


struct Surface(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Which listener a request came in on (the Rust `Surface`)."""

    comptime HEARTBEAT: UInt8 = 0
    """The mutual-TLS listener of the updaters, and the LAN listener of `--lan-listen`."""
    comptime CONTROL: UInt8 = 1
    """The private listener: the listener of CI, the operator and the browser."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.CONTROL:
            writer.write("control")
        else:
            writer.write("heartbeat")


struct Header(Copyable, Equatable, Movable, Writable):
    """One header field: its name in lower case, and its value as sent."""

    var name: String
    var value: String

    def __init__(out self, name: String, value: String):
        self.name = ascii_lower(name)
        self.value = value.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.name == other.name and self.value == other.value

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name, ": ", self.value)


def ascii_lower(text: String) -> String:
    """`text` with the ASCII capitals made small."""
    var out = String()
    var bytes = text.as_bytes()
    for i in range(len(bytes)):
        var b = bytes[i]
        if b >= 65 and b <= 90:
            b += 32
        out += chr(Int(b))
    return out^


struct Peer(Copyable, Movable):
    """What the connection says of the caller: the leaf of the client certificate it presented, and the address it came from."""

    var der: Optional[List[UInt8]]
    """The leaf of the client certificate, DER; none for a connection without one."""
    var address: Optional[String]
    """The address the connection came from as the PROXY header or the socket gave it (`ip` or `ip:port` text); none when its
    transport has none."""

    def __init__(out self):
        """A peer with no certificate and no address."""
        self.der = Optional[List[UInt8]]()
        self.address = Optional[String]()

    def __init__(out self, var der: Optional[List[UInt8]], var address: Optional[String]):
        self.der = der^
        self.address = address^


struct ApiRequest(Copyable, Movable):
    """One request, read whole, as `route` takes it."""

    var method: String
    """`GET`, `POST`, ... in upper case, as sent."""
    var path: String
    """The path without its query: `/v1/status`."""
    var query: String
    """The query without its `?`; empty for none."""
    var headers: List[Header]
    var body: List[UInt8]
    var surface: Surface
    var peer: Peer
    var http2: Bool
    """Whether the request came over HTTP/2: with a `application/grpc` content type it is a gRPC call."""

    def __init__(
        out self,
        method: String,
        path: String,
        surface: Surface,
        var body: List[UInt8] = List[UInt8](),
        var headers: List[Header] = List[Header](),
        query: String = "",
        var peer: Peer = Peer(),
        http2: Bool = False,
    ):
        self.method = method.copy()
        self.path = path.copy()
        self.query = query.copy()
        self.headers = headers^
        self.body = body^
        self.surface = surface
        self.peer = peer^
        self.http2 = http2

    def header(self, name: String) -> Optional[String]:
        """The value of the first header named `name` (compared without case), if the request has one."""
        var want = ascii_lower(name)
        for i in range(len(self.headers)):
            if self.headers[i].name == want:
                return Optional[String](self.headers[i].value.copy())
        return Optional[String]()

    def headers_named(self, name: String) -> List[String]:
        """The values of every header named `name` (compared without case), in the order sent."""
        var want = ascii_lower(name)
        var out = List[String]()
        for i in range(len(self.headers)):
            if self.headers[i].name == want:
                out.append(self.headers[i].value.copy())
        return out^


struct Upgrade(Copyable, Equatable, Movable, Writable):
    """What an answer of `101` hands over once it is written: which stream takes the connection, and the ticket of what `route` made ready
    for it (`Upgrades` of upgrades.mojo)."""

    comptime CONSOLE: UInt8 = 1
    """A console stream: a session attached to a WebSocket (`/console/v1/stream/<session>`)."""
    comptime TERMINAL: UInt8 = 2
    """The UI's SSH terminal (`/v1/ssh/terminal`)."""

    var kind: UInt8
    var ticket: UInt64

    def __init__(out self, kind: UInt8, ticket: UInt64):
        self.kind = kind
        self.ticket = ticket

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.ticket == other.ticket

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("upgrade ", "console" if self.kind == Self.CONSOLE else "terminal", " #", self.ticket)


struct ApiResponse(Copyable, Movable):
    """One answer: a status, its headers and its body; an answer of `101` also says which stream takes the connection."""

    var status: Int
    var headers: List[Header]
    var body: List[UInt8]
    var upgrade: Optional[Upgrade]
    """Set with a `101`: after the answer is written the listener gives the connection, with the bytes it read past the request, to the
    stream the ticket names (`Handler.upgraded`)."""

    def __init__(
        out self,
        status: Int,
        var headers: List[Header] = List[Header](),
        var body: List[UInt8] = List[UInt8](),
        var upgrade: Optional[Upgrade] = Optional[Upgrade](),
    ):
        self.status = status
        self.headers = headers^
        self.body = body^
        self.upgrade = upgrade^

    @staticmethod
    def of_text(status: Int, content_type: String, text: String) -> Self:
        """An answer of `status` whose body is `text`, with the header `content-type: content_type`."""
        var headers = List[Header]()
        headers.append(Header("content-type", content_type))
        return Self(status, headers^, List[UInt8](text.as_bytes()))

    @staticmethod
    def json(status: Int, text: String) -> Self:
        """An answer of `status` whose body is the JSON `text`."""
        return Self.of_text(status, "application/json", text)

    def header(self, name: String) -> Optional[String]:
        """The value of the first header named `name` (compared without case), if the answer has one."""
        var want = ascii_lower(name)
        for i in range(len(self.headers)):
            if self.headers[i].name == want:
                return Optional[String](self.headers[i].value.copy())
        return Optional[String]()

    def text(self) -> String:
        """The body as text; a byte that is not UTF-8 is replaced."""
        return String(unsafe_from_utf8=Span(self.body))


trait Handler(Movable):
    """What the listener feeds: the routed entry point as a value. `ApiHandler` of route.mojo is the one over an `Api`; a test of the
    listener (listen.mojo) feeds a fake."""

    def handle(mut self, var request: ApiRequest) -> ApiResponse:
        """The answer to `request`. It never raises: a failure is an answer (`500`, or a gRPC status)."""
        ...

    def upgraded[
        P: PollStream & Deinitable
    ](mut self, var stream: P, upgrade: Upgrade, var ahead: List[UInt8], written: Bool):
        """The connection after an answer that carried `upgrade` was written (`written`: false when it could not be): `stream` is the
        connection (its bytes are the client's WebSocket frames and what the stream writes), `ahead` the bytes the listener had read past
        the request. It returns when the stream is over; the connection is then closed."""
        ...
