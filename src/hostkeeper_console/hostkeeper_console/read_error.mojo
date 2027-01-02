# =============================================================================
# read_error.mojo -- reading one of the console's plain files: a regular file of at most a cap, as UTF-8.
# =============================================================================
#
# The port of crates/hostkeeper-console/src/file.rs. The text of an error names the file's flag, never its path.
#
# Differences from the Rust:
#   * The file is opened with komira's `openat` and read with the wire package's `read_fd_limited` (at most `limit + 1` bytes,
#     so that a longer file is seen to be too long). The `ErrorKind` text of an open that fails is the wire package's
#     `error_kind_text` of its errno (Rust 1.95's Display text), so a missing file reads `entity not found` as in Rust.
#   * A read that fails after the open is `uncategorized error`, as in the wire package (Mojo's read has no errno).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_wire.secret import _is_utf8, error_kind_text, read_fd_limited


struct ReadError(Copyable, Equatable, Movable, Writable):
    """Why a console file could not be read. Its text names the file's flag, never its path."""

    comptime IO = 0
    """The file could not be opened or read: `detail` is the text of Rust's `ErrorKind`."""
    comptime NOT_A_FILE = 1
    """The path is not a regular file."""
    comptime TOO_LONG = 2
    """The file is over its cap: `limit` is the most bytes it may hold."""
    comptime NOT_TEXT = 3
    """The file is not UTF-8."""

    var kind: Int
    var flag: String
    """The flag that names the file."""
    var detail: String
    """For `IO`, the text of the `ErrorKind`; else empty."""
    var limit: UInt64
    """For `TOO_LONG`, the most bytes the file may hold; else 0."""

    def __init__(out self, kind: Int, flag: String, detail: String, limit: UInt64):
        self.kind = kind
        self.flag = flag.copy()
        self.detail = detail.copy()
        self.limit = limit

    @staticmethod
    def io(flag: String, kind: String) -> Self:
        """The file of `flag` could not be opened or read; `kind` is the text of Rust's `ErrorKind`."""
        return Self(Self.IO, flag, kind, 0)

    @staticmethod
    def not_a_file(flag: String) -> Self:
        """The path of `flag` is not a regular file."""
        return Self(Self.NOT_A_FILE, flag, String(), 0)

    @staticmethod
    def too_long(flag: String, limit: UInt64) -> Self:
        """The file of `flag` is over `limit` bytes."""
        return Self(Self.TOO_LONG, flag, String(), limit)

    @staticmethod
    def not_text(flag: String) -> Self:
        """The file of `flag` is not UTF-8."""
        return Self(Self.NOT_TEXT, flag, String(), 0)

    def __eq__(self, other: Self) -> Bool:
        return (
            self.kind == other.kind
            and self.flag == other.flag
            and self.detail == other.detail
            and self.limit == other.limit
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.flag, ": ", self.detail)
        elif self.kind == Self.NOT_A_FILE:
            writer.write(self.flag, ": it is not a regular file")
        elif self.kind == Self.TOO_LONG:
            writer.write(self.flag, ": it is over ", self.limit, " bytes")
        else:
            writer.write(self.flag, ": it is not UTF-8")


def checked(bytes: List[UInt8], flag: String, limit: UInt64) raises ReadError -> String:
    """`bytes` as text, when they are at most `limit` bytes of UTF-8 (too long is judged first)."""
    if UInt64(len(bytes)) > limit:
        raise ReadError.too_long(flag, limit)
    if not _is_utf8(bytes):
        raise ReadError.not_text(flag)
    return String(unsafe_from_utf8=Span(bytes))


def read_bytes(path: String, flag: String, limit: UInt64) raises ReadError -> List[UInt8]:
    """The first `limit + 1` bytes at most of the regular file at `path`; the error names `flag`."""
    var fd: OwnedFd
    try:
        fd = openat(at_cwd(), path, OpenFlags.READ_ONLY)
    except e:
        raise ReadError.io(flag, error_kind_text(Int(e.code)))
    var kind = FileKind.OTHER
    var failed = Optional[ReadError]()
    try:
        kind = fstat(fd.raw()).kind
    except e:
        failed = Optional[ReadError](ReadError.io(flag, error_kind_text(Int(e.code))))
    if failed:
        raise failed.take()
    if kind != FileKind.REGULAR:
        raise ReadError.not_a_file(flag)
    var bytes = List[UInt8]()
    try:
        bytes = read_fd_limited(Int(fd.raw()), flag, limit)
    except e:
        raise ReadError.io(flag, e.detail)
    _ = fd^  # The descriptor stays open until the read is done: `raw()` lends its number, not its ownership.
    return bytes^


def read_text(path: String, flag: String, limit: UInt64) raises ReadError -> String:
    """The text of the regular file at `path`, of at most `limit` bytes, named `flag` in errors."""
    return checked(read_bytes(path, flag, limit), flag, limit)
