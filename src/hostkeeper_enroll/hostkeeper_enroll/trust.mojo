# =============================================================================
# trust.mojo -- reading a file the host trusts: owned by the trusted account, not
# writable by anyone else.
# =============================================================================
#
# The port of crates/hostkeeper-config/src/trust.rs. It is here and not in
# hostkeeper_config because step H3 left it out of that package (it waited for
# komira's trusted open) and its one user in this port is the managed preferences
# (managed.mojo); it moves to hostkeeper_config when a second user comes. No other
# package of this repository ports it.
#
# komira's `open_trusted` is not used: its refusals read differently from the
# `Owner` and `Writable` texts of the Rust crate, which a Mac's operator sees.
# The file is opened as Rust opens it, without following a link or waiting on a
# pipe (`O_NOFOLLOW | O_NONBLOCK`, through hostkeeper_steps' file layer), and the
# checks are made on the open file, so the file that is checked is the file that
# is read. A link at the end of the path is the operating system's `ELOOP`.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError, fstat_fd, lstat, open_nofollow, read_some

comptime _CHUNK = 65536
"""How many bytes a read takes at a time."""


struct TrustError(Copyable, Equatable, Movable, Writable):
    """Why a file or directory is not trusted."""

    comptime IO: Int = 0
    """An `io::Error` (`#[error("{0}")]`): it writes as the error does."""
    comptime NOT_REGULAR: Int = 1
    """The path is not a regular file."""
    comptime NOT_DIRECTORY: Int = 2
    """The path is not a directory (a link to one is not)."""
    comptime OWNER: Int = 3
    """Another account owns it."""
    comptime WRITABLE: Int = 4
    """The group or others can write it."""
    var kind: Int
    """One of the constants."""
    var cause: IoError
    """The error of `IO`."""
    var found: UInt32
    """The owner of `OWNER`."""
    var wanted: UInt32
    """The trusted account of `OWNER`."""
    var mode: Int
    """The permission bits of `WRITABLE`."""

    def __init__(out self, kind: Int, cause: IoError, found: UInt32, wanted: UInt32, mode: Int):
        self.kind = kind
        self.cause = cause.copy()
        self.found = found
        self.wanted = wanted
        self.mode = mode

    @staticmethod
    def from_io(cause: IoError) -> Self:
        """An `io::Error`, converted as `#[from]` does."""
        return Self(Self.IO, cause, 0, 0, 0)

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, IoError.other(String()), 0, 0, 0)

    @staticmethod
    def not_directory() -> Self:
        return Self(Self.NOT_DIRECTORY, IoError.other(String()), 0, 0, 0)

    @staticmethod
    def owner(found: UInt32, wanted: UInt32) -> Self:
        """Owned by uid `found`, not the trusted uid `wanted`."""
        return Self(Self.OWNER, IoError.other(String()), found, wanted, 0)

    @staticmethod
    def writable(mode: Int) -> Self:
        """Writable by the group or others, as `mode` says."""
        return Self(Self.WRITABLE, IoError.other(String()), 0, 0, mode)

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and String(self) == String(other)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.cause)
        elif self.kind == Self.NOT_REGULAR:
            writer.write("not a regular file")
        elif self.kind == Self.NOT_DIRECTORY:
            writer.write("not a directory")
        elif self.kind == Self.OWNER:
            writer.write("owned by uid ", self.found, ", not the trusted uid ", self.wanted)
        else:
            writer.write("mode ", _octal(self.mode), " lets the group or others write it")


def _octal(value: Int) -> String:
    """`value` in octal, as Rust's `{:o}` writes it."""
    if value == 0:
        return String("0")
    var digits = String()
    var rest = value
    while rest > 0:
        var prefixed = String(rest % 8) + digits
        digits = prefixed^
        rest = rest // 8
    return digits^


def _judge(st: FileStat, trusted_uid: UInt32) raises TrustError:
    """Refuses a file another account owns, or that the group or others can write."""
    if st.uid != trusted_uid:
        raise TrustError.owner(st.uid, trusted_uid)
    if st.mode & 0o022 != 0:
        raise TrustError.writable(st.mode & 0o7777)


def read_trusted(path: String, trusted_uid: UInt32) raises TrustError -> List[UInt8]:
    """Reads a regular file that `trusted_uid` owns and that only its owner can write. The file is opened without following
    a link or waiting on a pipe, and the checks are made on the open file."""
    var fd: OwnedFd
    var st: FileStat
    try:
        fd = open_nofollow(path, True)
        st = fstat_fd(fd)
    except e:
        raise TrustError.from_io(e)
    if st.kind != FileKind.REGULAR:
        raise TrustError.not_regular()
    _judge(st, trusted_uid)
    var out = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n: Int
        try:
            n = read_some(fd, chunk, _CHUNK)
        except e:
            raise TrustError.from_io(e)
        if n == 0:
            break
        out.extend(Span(chunk)[0:n])
    return out^


def check_dir(dir: String, trusted_uid: UInt32) raises TrustError:
    """Checks that `dir` is a directory (not a link to one) that `trusted_uid` owns and only its owner can write."""
    var found: Optional[FileStat]
    try:
        found = lstat(dir)
    except e:
        raise TrustError.from_io(e)
    if not found:
        raise TrustError.from_io(IoError.os(2))
    var st = found.value()
    if st.kind != FileKind.DIRECTORY:
        raise TrustError.not_directory()
    _judge(st, trusted_uid)
