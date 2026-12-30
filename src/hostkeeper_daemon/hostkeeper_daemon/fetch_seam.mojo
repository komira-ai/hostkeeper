# =============================================================================
# fetch_seam.mojo -- the coordinator's `GET` as the daemon's mirror and package fetcher call it.
# =============================================================================
#
# The names and texts of crates/hostkeeper-link/src/fetch.rs (`Limit`, `Got`, `GetError`) and of the `Fetch` trait of
# crates/hostkeeper-daemon/src/mirror.rs. The Links row of the daemon (step H18, komira-ai/hostkeeper#709) has no library code
# yet, so this module is the daemon's own stand-in; when H18 lands it becomes aliases of that port.
#
# Deviations from the Rust:
#   * `Limit` is `Bound` (it would clash with `hostkeeper_package.ports.Limit`, which this daemon also imports), `Got` is
#     `Answer`, with the kinds `BODY` and `NOT_FOUND`.
#   * `GetError` is one struct with a `kind` and one constructor per variant. `Link(LinkError)` carries the text of the link's
#     error; `Sink(io::ErrorKind)` carries the Display of the kind (`sink_of` gives it from an `IoError`).
#   * The Rust sink, `&mut dyn FnMut(&[u8]) -> io::Result<()>`, is the trait `ByteSink`.
#   * `Fetch` is a handle: its copies share the origin, as the Rust `Arc<dyn Fetch>` clones do.
#   * `NoFetch` is the fetch of a daemon with no coordinator (until H18): every call is `NotEnrolled`.
# =============================================================================

from hostkeeper_config import debug_str

from hostkeeper_steps._sys import IoError


struct Bound(Copyable, Equatable, Movable):
    """What one call may use (`Limit` of the link's fetch.rs): the most bytes of body and the seconds from the start of the call
    after which it is ended."""

    var max_bytes: UInt64
    """The most bytes of body the call takes; a `Content-Length` over it is refused before the body is read."""
    var deadline_secs: UInt64
    """Seconds from the start of the call, on the clock the call was made with, after which it is ended."""

    def __init__(out self, max_bytes: UInt64, deadline_secs: UInt64):
        self.max_bytes = max_bytes
        self.deadline_secs = deadline_secs

    def __eq__(self, other: Self) -> Bool:
        return self.max_bytes == other.max_bytes and self.deadline_secs == other.deadline_secs

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Answer(Copyable, Equatable, Movable):
    """What the coordinator answered (`Got`): a 200 whose body went to the sink, or a 404."""

    comptime BODY: Int = 0
    """A 200; its body, `length` bytes, went to the sink."""
    comptime NOT_FOUND: Int = 1
    """A 404: the coordinator has no such file for this host."""

    var kind: Int
    var length: UInt64
    """`BODY`: the bytes delivered; 0 otherwise."""

    def __init__(out self, kind: Int, length: UInt64):
        self.kind = kind
        self.length = length

    @staticmethod
    def body(length: UInt64) -> Self:
        """A 200 whose body of `length` bytes went to the sink."""
        return Self(Self.BODY, length)

    @staticmethod
    def not_found() -> Self:
        """A 404."""
        return Self(Self.NOT_FOUND, 0)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.length == other.length

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct GetError(Copyable, Equatable, Movable, Writable):
    """Why a call got no body (`GetError` of the link's fetch.rs)."""

    comptime PATH: Int = 0
    """The path is not one the call sends."""
    comptime NOT_ENROLLED: Int = 1
    """The host has no certificate to present."""
    comptime LINK: Int = 2
    """The coordinator could not be reached, was not the coordinator, or answered with a head the call does not read."""
    comptime STATUS: Int = 3
    """The coordinator answered with a status other than 200 and 404."""
    comptime TOO_LONG: Int = 4
    """The body is longer than the call takes."""
    comptime TRUNCATED: Int = 5
    """The connection ended before the whole body came."""
    comptime DEADLINE: Int = 6
    """The call took longer than its bound."""
    comptime SINK: Int = 7
    """The caller's sink refused a chunk."""

    var kind: Int
    var text: String
    """`PATH`: the path; `LINK`: the link's text; `SINK`: the io kind's text; empty otherwise."""
    var code: UInt64
    """`STATUS`: the status; `TOO_LONG`: the body's length."""
    var max: UInt64
    """`TOO_LONG`: the most the call takes."""

    def __init__(out self, kind: Int, text: String, code: UInt64, max: UInt64):
        self.kind = kind
        self.text = text.copy()
        self.code = code
        self.max = max

    @staticmethod
    def path(path: String) -> Self:
        """The path `path` is not one the call sends."""
        return Self(Self.PATH, path, 0, 0)

    @staticmethod
    def not_enrolled() -> Self:
        """The host has no certificate to present."""
        return Self(Self.NOT_ENROLLED, String(), 0, 0)

    @staticmethod
    def link(text: String) -> Self:
        """The link failed; `text` is the link error's Display."""
        return Self(Self.LINK, text, 0, 0)

    @staticmethod
    def status(code: UInt16) -> Self:
        """The coordinator answered `code`."""
        return Self(Self.STATUS, String(), UInt64(code), 0)

    @staticmethod
    def too_long(length: UInt64, max: UInt64) -> Self:
        """The body is `length` bytes, more than the `max` the call takes."""
        return Self(Self.TOO_LONG, String(), length, max)

    @staticmethod
    def truncated() -> Self:
        """The connection ended before the whole body came."""
        return Self(Self.TRUNCATED, String(), 0, 0)

    @staticmethod
    def deadline() -> Self:
        """The call took longer than its bound."""
        return Self(Self.DEADLINE, String(), 0, 0)

    @staticmethod
    def sink(kind_text: String) -> Self:
        """The sink refused the body; `kind_text` is the Display of the `io::ErrorKind` it failed with."""
        return Self(Self.SINK, kind_text, 0, 0)

    @staticmethod
    def sink_of(error: IoError) -> Self:
        """The sink refused the body with `error`: the Display of the `io::ErrorKind` of `error`, as Rust writes it."""
        return Self.sink(_kind_text(error.kind))

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.text == other.text
            and self.code == other.code
            and self.max == other.max
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.PATH:
            writer.write("the path ", debug_str(self.text), " is not a path the call sends")
        elif self.kind == Self.NOT_ENROLLED:
            writer.write("the host has no certificate to present")
        elif self.kind == Self.LINK:
            writer.write(self.text)
        elif self.kind == Self.STATUS:
            writer.write("the coordinator answered ", self.code)
        elif self.kind == Self.TOO_LONG:
            writer.write("the body is ", self.code, " bytes, more than the ", self.max, " the call takes")
        elif self.kind == Self.TRUNCATED:
            writer.write("the connection ended before the whole body came")
        elif self.kind == Self.DEADLINE:
            writer.write("the call took longer than its bound")
        else:
            writer.write("the sink refused the body: ", self.text)


def _kind_text(kind: Int) -> String:
    """The Display of the `io::ErrorKind` that `IoError.kind` stands for."""
    if kind == IoError.NOT_FOUND:
        return "entity not found"
    if kind == IoError.PERMISSION_DENIED:
        return "permission denied"
    if kind == IoError.ALREADY_EXISTS:
        return "entity already exists"
    if kind == IoError.INVALID_INPUT:
        return "invalid input parameter"
    if kind == IoError.INVALID_DATA:
        return "invalid data"
    if kind == IoError.INVALID_FILENAME:
        return "invalid filename"
    if kind == IoError.IS_A_DIRECTORY:
        return "is a directory"
    if kind == IoError.NOT_A_DIRECTORY:
        return "not a directory"
    return "other error"


trait ByteSink(Deinitable, Movable):
    """Where a call's body goes, chunk by chunk (the Rust `&mut dyn FnMut(&[u8]) -> io::Result<()>`)."""

    def chunk(mut self, bytes: Span[UInt8, _]) raises IoError:
        """Takes the next chunk of the body; an error stops the call, which reports `GetError.SINK`."""
        ...


trait Fetch(Copyable, Deinitable, Movable):
    """The coordinator, as the mirror reads it: one `GET` of a path, the body given to a sink. A handle: copies share the origin."""

    def get[S: ByteSink](self, path: String, bound: Bound, mut sink: S) raises GetError -> Answer:
        """Reads `path` within `bound`, handing the body to `sink`; why there was no body is the error."""
        ...


struct NoFetch(Fetch, Copyable, Movable):
    """The fetch of a daemon with no coordinator (the Links row is step H18): no call is answered."""

    def __init__(out self):
        pass

    def get[S: ByteSink](self, path: String, bound: Bound, mut sink: S) raises GetError -> Answer:
        """Always `GetError.not_enrolled()`: the host has no certificate to present. The sink is never touched."""
        raise GetError.not_enrolled()
