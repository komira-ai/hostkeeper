# =============================================================================
# repository_origin.mojo -- the coordinator's read of a repository origin: what a read gives and why one fails.
# =============================================================================
#
# The port of the part of crates/hostkeeper-coordinator/src/repository_origin.rs that is not the streamed body (docs/design/
# hostgroups.md, section 6.6): one GET over HTTPS, with the `Authorization` header the credential file holds when the repository
# is private, that answers the whole of a small file. Each read is one connection to the host of the repository's `uri`, to the
# path under it. No redirect is followed: a 3xx is a failure, so nothing is ever read from another host or sent the credential.
# 200 with a `Content-Length` is the file, 404 is `FileError.NOT_FOUND`; any other status, and a 200 without a length (the
# daemon needs one), is an `OriginError`. Its text names the kind of failure and never the request, so the credential is in no
# log line.
#
# What the seam (`Origin` of seams.mojo, `ClientOrigin` of origin_https.mojo) hands back is the bytes of the file, so the streamed
# body of the route that serves a private repository to a host (`Origin::Found`, `Forwarded`, `Driver`, the idle deadline of
# `BodyError::Idle`) is step H11's, with that route.
#
# Differences from the Rust:
# - `read_file` is generic over the `Origin` seam where the Rust's is a method of `RepositoryOrigin`; a coordinator with no origin
#   client reads through `NoOrigin`;
# - the one deadline the Rust puts over the whole read (`within`) bounds the request up to the answer's head here (komira's
#   request budget); the connect deadline of the Rust (30 s, `ConnectTimedOut`) is the same budget, so an answer that is too slow
#   is `ConnectTimedOut` in both, and `FileError.TIMED_OUT` is not made;
# - `BodyError` is the text of the two ways a body breaks, which `FileError.BODY` carries; a body cut short is `HTTP` here, as the
#   client reports it, so `BODY` is not made either.
# =============================================================================

from hostkeeper_coordinator_groups.origin_url import OriginUrl
from hostkeeper_coordinator_groups.seams import Origin, ReadError

comptime CONNECT_SECS: Int = 30
"""The deadline over the connection, the TLS handshake and the origin's headers."""

comptime IDLE_SECS: Int = 30
"""The longest the origin may take to give the next frame of a body."""


struct OriginError(Copyable, Equatable, Movable, Writable):
    """Why a read of the origin failed."""

    comptime URI: UInt8 = 0
    """The repository's `uri` is not one the coordinator can read from."""
    comptime CONNECT: UInt8 = 1
    """The connection or the TLS handshake failed."""
    comptime CONNECT_TIMED_OUT: UInt8 = 2
    """The connection, the handshake and the headers took longer than `CONNECT_SECS`."""
    comptime HTTP: UInt8 = 3
    """The HTTP exchange failed or the request cannot be made."""
    comptime NO_LENGTH: UInt8 = 4
    """The origin answered 200 without a `Content-Length`."""
    comptime STATUS: UInt8 = 5
    """The origin answered a status other than 200 and 404: `status` is it."""
    comptime NO_CLIENT: UInt8 = 6
    """The coordinator has no origin client."""

    var kind: UInt8
    var status: Int

    def __init__(out self, kind: UInt8, status: Int = 0):
        self.kind = kind
        self.status = status

    @staticmethod
    def of_status(code: Int) -> Self:
        """The origin answered `code`."""
        return Self(Self.STATUS, code)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.status == other.status

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.URI:
            writer.write("the uri cannot be read from")
        elif self.kind == Self.CONNECT:
            writer.write("the connection failed")
        elif self.kind == Self.CONNECT_TIMED_OUT:
            writer.write("the connection timed out")
        elif self.kind == Self.HTTP:
            writer.write("the HTTP exchange failed")
        elif self.kind == Self.NO_LENGTH:
            writer.write("the origin gave no Content-Length")
        elif self.kind == Self.STATUS:
            writer.write("the origin answered ", self.status)
        else:
            writer.write("the coordinator has no origin client")


struct BodyError(Copyable, Equatable, Movable, Writable):
    """Why the body of an answer broke off."""

    comptime IDLE: UInt8 = 0
    """The origin gave no frame for `IDLE_SECS`."""
    comptime BROKEN: UInt8 = 1
    """The connection to the origin broke."""

    var kind: UInt8

    def __init__(out self, kind: UInt8):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IDLE:
            writer.write("the origin gave no data for ", IDLE_SECS, " seconds")
        else:
            writer.write("the connection to the origin broke")


struct FileError(Copyable, Equatable, Movable, Writable):
    """Why a bounded read of a small file failed."""

    comptime ORIGIN: UInt8 = 0
    """The read of the origin failed: `origin` says how."""
    comptime NOT_FOUND: UInt8 = 1
    """The origin answered 404."""
    comptime TOO_LARGE: UInt8 = 2
    """The file is longer than allowed: `max` is the most."""
    comptime BODY: UInt8 = 3
    """The body broke off: `body` says how."""
    comptime TIMED_OUT: UInt8 = 4
    """The whole read took longer than allowed."""

    var kind: UInt8
    var origin: OriginError
    var max: Int
    var body: BodyError

    def __init__(out self, kind: UInt8, origin: OriginError, max: Int, body: BodyError):
        self.kind = kind
        self.origin = origin.copy()
        self.max = max
        self.body = body.copy()

    @staticmethod
    def of_origin(why: OriginError) -> Self:
        """The read of the origin failed."""
        return Self(Self.ORIGIN, why, 0, BodyError(BodyError.IDLE))

    @staticmethod
    def not_found() -> Self:
        """The origin has no such file."""
        return Self(Self.NOT_FOUND, OriginError(OriginError.URI), 0, BodyError(BodyError.IDLE))

    @staticmethod
    def too_large(max: Int) -> Self:
        """The file is longer than `max` bytes."""
        return Self(Self.TOO_LARGE, OriginError(OriginError.URI), max, BodyError(BodyError.IDLE))

    @staticmethod
    def of_body(why: BodyError) -> Self:
        """The body broke off."""
        return Self(Self.BODY, OriginError(OriginError.URI), 0, why)

    @staticmethod
    def timed_out() -> Self:
        """The read took longer than allowed."""
        return Self(Self.TIMED_OUT, OriginError(OriginError.URI), 0, BodyError(BodyError.IDLE))

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.kind == Self.ORIGIN:
            return self.origin == other.origin
        if self.kind == Self.TOO_LARGE:
            return self.max == other.max
        if self.kind == Self.BODY:
            return self.body == other.body
        return True

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.ORIGIN:
            writer.write(self.origin)
        elif self.kind == Self.NOT_FOUND:
            writer.write("the origin has no such file")
        elif self.kind == Self.TOO_LARGE:
            writer.write("the file is longer than ", self.max, " bytes")
        elif self.kind == Self.BODY:
            writer.write(self.body)
        else:
            writer.write("the read took longer than allowed")


def origin_error_of(why: ReadError) -> FileError:
    """The `FileError` a failed read of the `Origin` seam is: a 404 is `NOT_FOUND`, any other status is the origin's, a body over
    the most is `TOO_LARGE`, a read that is too slow is the connect deadline, and each other failure is its own kind."""
    if why.kind == ReadError.STATUS:
        if why.number == 404:
            return FileError.not_found()
        return FileError.of_origin(OriginError.of_status(why.number))
    if why.kind == ReadError.TOO_LARGE:
        return FileError.too_large(why.number)
    if why.kind == ReadError.CONNECT:
        return FileError.of_origin(OriginError(OriginError.CONNECT))
    if why.kind == ReadError.TIMED_OUT:
        return FileError.of_origin(OriginError(OriginError.CONNECT_TIMED_OUT))
    if why.kind == ReadError.NO_LENGTH:
        return FileError.of_origin(OriginError(OriginError.NO_LENGTH))
    if why.kind == ReadError.NO_CLIENT:
        return FileError.of_origin(OriginError(OriginError.NO_CLIENT))
    return FileError.of_origin(OriginError(OriginError.HTTP))


def read_file[
    O: Origin
](
    mut origin: O,
    uri: String,
    path: String,
    authorization: Optional[String],
    max: Int,
    within_secs: Int,
) raises FileError -> List[UInt8]:
    """The whole of the file at `path` under the repository at `uri`, at most `max` bytes, read within `within_secs` (the
    connection and the answer), with `authorization` when there is one. The length the origin gives is judged before a byte of
    the body is read. Raises `FileError`: `ORIGIN` (a `uri` that is no https base, a refused or failed connection, a status
    other than 200 and 404, a 200 with no length, an exchange that fails), `NOT_FOUND`, `TOO_LARGE`."""
    var url: OriginUrl
    try:
        url = OriginUrl.parse(uri)
    except:
        raise FileError.of_origin(OriginError(OriginError.URI))
    try:
        return origin.get(url, path, authorization, max, within_secs)
    except why:
        raise origin_error_of(why)


struct NoOrigin(Origin, Copyable, Movable):
    """The origin client of a coordinator that was given none: every read fails (`--repository-origin` was not set up)."""

    def __init__(out self):
        pass

    def get(
        mut self,
        origin: OriginUrl,
        path: String,
        authorization: Optional[String],
        max_bytes: Int,
        within_secs: Int,
    ) raises ReadError -> List[UInt8]:
        raise ReadError(ReadError.NO_CLIENT)
