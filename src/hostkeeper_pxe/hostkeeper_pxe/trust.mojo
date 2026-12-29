# =============================================================================
# trust.mojo -- reading a file the host trusts: owned by the trusted account, not writable by anyone else. The port of
# crates/hostkeeper-config/src/trust.rs, which `pxe` is the only user of in Mojo so far (it reads its settings file through
# `read_trusted`).
#
# hostkeeper_package's `OwnedBy` also checks the directory above the file, which this rule does not, so `read_trusted` and
# `check_dir` are written here, with the Rust `TrustError`'s texts word for word.
# =============================================================================

from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError, fstat_fd, lstat, open_nofollow, read_some

comptime _CHUNK: Int = 65536


def _octal(n: UInt32) -> String:
    """`n` in base 8 (Rust's `{:o}`)."""
    if n == 0:
        return String("0")
    var digits = List[UInt8]()
    var rest = n
    while rest > 0:
        digits.append(UInt8(ord("0")) + UInt8(rest & 7))
        rest = rest >> 3
    var out = String()
    for i in range(len(digits)):
        out += chr(Int(digits[len(digits) - 1 - i]))
    return out^


struct TrustError(Copyable, Movable, Writable):
    """Why a file or directory is not trusted."""

    comptime IO: Int = 0
    """The file could not be opened or examined or read."""
    comptime NOT_REGULAR: Int = 1
    """It is not a regular file."""
    comptime NOT_DIRECTORY: Int = 2
    """It is not a directory."""
    comptime OWNER: Int = 3
    """It belongs to someone else."""
    comptime WRITABLE: Int = 4
    """Its group or others can write it."""
    var kind: Int
    var io: IoError
    """For `IO`: why."""
    var found: UInt32
    """For `OWNER`: the uid that owns it."""
    var wanted: UInt32
    """For `OWNER`: the uid that was trusted."""
    var mode: UInt32
    """For `WRITABLE`: the permission bits."""

    def __init__(out self, kind: Int, var io: IoError, found: UInt32, wanted: UInt32, mode: UInt32):
        self.kind = kind
        self.io = io^
        self.found = found
        self.wanted = wanted
        self.mode = mode

    @staticmethod
    def from_io(var io: IoError) -> Self:
        return Self(Self.IO, io^, 0, 0, 0)

    @staticmethod
    def not_regular() -> Self:
        return Self(Self.NOT_REGULAR, IoError.other(""), 0, 0, 0)

    @staticmethod
    def not_directory() -> Self:
        return Self(Self.NOT_DIRECTORY, IoError.other(""), 0, 0, 0)

    @staticmethod
    def owner(found: UInt32, wanted: UInt32) -> Self:
        return Self(Self.OWNER, IoError.other(""), found, wanted, 0)

    @staticmethod
    def writable(mode: UInt32) -> Self:
        return Self(Self.WRITABLE, IoError.other(""), 0, 0, mode)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.IO:
            writer.write(self.io)
        elif self.kind == Self.NOT_REGULAR:
            writer.write("not a regular file")
        elif self.kind == Self.NOT_DIRECTORY:
            writer.write("not a directory")
        elif self.kind == Self.OWNER:
            writer.write("owned by uid ", self.found, ", not the trusted uid ", self.wanted)
        else:
            writer.write("mode ", _octal(self.mode), " lets the group or others write it")


def _judge(meta: FileStat, trusted_uid: UInt32) raises TrustError:
    """The owner is judged first, then the mode."""
    if meta.uid != trusted_uid:
        raise TrustError.owner(meta.uid, trusted_uid)
    var mode = UInt32(meta.mode)
    if mode & 0o022 != 0:
        raise TrustError.writable(mode & 0o7777)


def read_trusted(path: String, trusted_uid: UInt32) raises TrustError -> List[UInt8]:
    """Reads a regular file that `trusted_uid` owns and that only its owner can write. The file is opened without following a
    link or waiting on a pipe, and the checks are made on the open file, so the file that is checked is the file that is
    read."""
    var fd: OwnedFd
    var meta: FileStat
    try:
        fd = open_nofollow(path, True)
        meta = fstat_fd(fd)
    except e:
        raise TrustError.from_io(e.copy())
    if meta.kind != FileKind.REGULAR:
        raise TrustError.not_regular()
    _judge(meta, trusted_uid)
    var bytes = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n: Int
        try:
            n = read_some(fd, chunk, _CHUNK)
        except e:
            raise TrustError.from_io(e.copy())
        if n == 0:
            break
        bytes.extend(Span(chunk))
    return bytes^


def check_dir(dir: String, trusted_uid: UInt32) raises TrustError:
    """Checks that `dir` is a directory (not a link to one) that `trusted_uid` owns and only its owner can write."""
    var found: Optional[FileStat]
    try:
        found = lstat(dir)
    except e:
        raise TrustError.from_io(e.copy())
    if not found:
        raise TrustError.from_io(IoError.os(2))
    var meta = found.value()
    if meta.kind != FileKind.DIRECTORY:
        raise TrustError.not_directory()
    _judge(meta, trusted_uid)
