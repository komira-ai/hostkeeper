# =============================================================================
# _sys.mojo -- the package's file layer: what the Rust crate does with `std::fs` and `libc`, over komira's `libc`.
# =============================================================================
#
# Every function raises an `IoError`, the Rust `io::Error`: the operating system's errno when there is one, its
# `ErrorKind`, and the text Rust prints (`<strerror text> (os error <n>)`; an error of the package's own is its message).
# The functions are the ones the modules of the package use:
#
#   * reading: `read_file` (bytes), `read_text` (UTF-8, as `read_to_string`), `open_nofollow` and `read_up_to` (a file
#     opened without following a link, read to a cap);
#   * making: `open_new` (a new file, exclusively, never through a link), `write_fd`, `fsync_fd`, `fchmod_fd`,
#     `write_atomic`, `mkdir`, `mkdir_p`, `symlink`, `chmod`;
#   * names: `lstat` (a link is described, not followed), `stat_follow` (a link is followed), `real_path`, `unlink`, `list_names` (sorted), `list_entries`;
#   * the process: `getpid`, `geteuid`.
#
# Deviations from the Rust: komira's `path_calls` and `dir_walk` raise a plain `Error` whose text ends `(errno <n>)`; the
# errno is read back from it. A short or failed `write` names no errno (komira's `write_all_fd` raises text), so that error
# is the package's own, of kind `OTHER`, and says what komira says.
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `fsync` and `getpid` external calls of this package (one declaration per symbol).
# Both are fixed-arity libc calls that take integers only: no pointer crosses and nothing is owned or freed. Everything
# else is komira's `libc` (`openat`, `renameat`, `symlinkat`, `unlinkat`, `mkdirat`, `fchmodat`, `fstatat`, `list_dir`,
# `fstat`, `fchmod`, `write_all_fd`) and std's `RawFileDescriptor` for the reads.
# =============================================================================

from libc.at_calls import (
    MkdirAnswer,
    OpenFlags,
    at_cwd,
    fchmodat,
    fstatat,
    mkdirat,
    openat,
    renameat,
    symlinkat,
    unlinkat,
)
from libc.dir_walk import DirEntry, list_dir
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod, fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileStat
from libc.process_calls import geteuid as _geteuid
from hostkeeper_hook.link import real_path as _real_path
from libc.sys_error import Errno, SysError
from std.ffi import ErrNo, external_call, get_errno
from std.io import RawFileDescriptor

from hostkeeper_package._text import is_utf8

comptime _CHUNK: Int = 65536
"""How many bytes a read takes at a time."""


struct IoError(Copyable, Equatable, Movable, Writable):
    """The Rust `io::Error`: an operating-system error with its errno, or an error of the package's own."""

    comptime NOT_FOUND: Int = 0
    """`ErrorKind::NotFound`."""
    comptime PERMISSION_DENIED: Int = 1
    """`ErrorKind::PermissionDenied`."""
    comptime ALREADY_EXISTS: Int = 2
    """`ErrorKind::AlreadyExists`."""
    comptime INVALID_INPUT: Int = 3
    """`ErrorKind::InvalidInput`."""
    comptime INVALID_DATA: Int = 4
    """`ErrorKind::InvalidData`."""
    comptime IS_A_DIRECTORY: Int = 5
    """`ErrorKind::IsADirectory`."""
    comptime NOT_A_DIRECTORY: Int = 6
    """`ErrorKind::NotADirectory`."""
    comptime OTHER: Int = 7
    """`ErrorKind::Other`, and every errno that has no kind of its own here."""
    var errno: Int
    """The operating system's error number; 0 when the error is the package's own."""
    var kind: Int
    """The `ErrorKind`: `NOT_FOUND`, `PERMISSION_DENIED`, ..., `OTHER`."""
    var message: String
    """What the error writes: `<strerror text> (os error <n>)` for an operating-system error, the text given for the package's own."""

    def __init__(out self, errno: Int, kind: Int, message: String):
        self.errno = errno
        self.kind = kind
        self.message = message.copy()

    @staticmethod
    def os(code: Int) -> Self:
        """The error of the operating-system error number `code`."""
        var kind = Self.OTHER
        var errno = SysError(String(), Int32(code)).errno
        if errno == Errno.ENOENT:
            kind = Self.NOT_FOUND
        elif errno == Errno.EACCES or errno == Errno.EPERM:
            kind = Self.PERMISSION_DENIED
        elif errno == Errno.EEXIST:
            kind = Self.ALREADY_EXISTS
        elif errno == Errno.EINVAL:
            kind = Self.INVALID_INPUT
        elif errno == Errno.ENOTDIR:
            kind = Self.NOT_A_DIRECTORY
        elif code == 21:
            kind = Self.IS_A_DIRECTORY
        return Self(code, kind, String(ErrNo(code)) + " (os error " + String(code) + ")")

    @staticmethod
    def own(kind: Int, message: String) -> Self:
        """An error of the package's own: `io::Error::new(kind, message)`."""
        return Self(0, kind, message)

    @staticmethod
    def other(message: String) -> Self:
        """`io::Error::other(message)`."""
        return Self(0, Self.OTHER, message)

    def is_link_loop(self) -> Bool:
        """Whether this is `ELOOP`, which `O_NOFOLLOW` answers for a path that ends in a link."""
        return SysError(String(), Int32(self.errno)).errno == Errno.ELOOP

    def __eq__(self, other: Self) -> Bool:
        return self.errno == other.errno and self.kind == other.kind and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


def _from_sys(e: SysError) -> IoError:
    """The `IoError` of a failed libc call."""
    return IoError.os(Int(e.code))


def _from_text(text: String) -> IoError:
    """The `IoError` of a failed komira call that raises text ending `(errno <n>)`; any other text is the package's own error."""
    var b = text.as_bytes()
    var marker = "(errno ".as_bytes()
    var n = len(b)
    if n > len(marker) + 1 and b[n - 1] == UInt8(ord(")")):
        var start = n - 1
        while start > 0 and b[start - 1] >= UInt8(ord("0")) and b[start - 1] <= UInt8(ord("9")):
            start -= 1
        if start < n - 1 and start >= len(marker):
            var is_marker = True
            for k in range(len(marker)):
                if b[start - len(marker) + k] != marker[k]:
                    is_marker = False
            if is_marker:
                var code = 0
                for k in range(start, n - 1):
                    code = code * 10 + (Int(b[k]) - ord("0"))
                return IoError.os(code)
    return IoError.other(text)


def join(dir: String, name: String) -> String:
    """`<dir>/<name>`, as `Path::join` for a relative `name`."""
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def _split(path: String) -> Tuple[String, String]:
    """The directory of `path` (`.` when it names none) and its last part."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return (String("."), path)
    if cut == 0:
        return (String("/"), String(path[byte=1:]))
    return (String(path[byte=:cut]), String(path[byte = cut + 1 :]))


def fsync_fd(fd: OwnedFd) raises IoError:
    """Flushes the file of `fd` to disk (fsync(2)): `File::sync_all`."""
    # FFI-BOUNDARY: fsync(2) takes the descriptor by value and returns an int; no pointer crosses and nothing is owned or
    # freed.
    var rc = external_call["fsync", Int32](fd.raw())
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def getpid() -> Int:
    """The process id: `std::process::id`."""
    # FFI-BOUNDARY: getpid(2) takes nothing and returns an int; no pointer crosses.
    return Int(external_call["getpid", Int32]())


def geteuid() -> UInt32:
    """The effective user id of this process."""
    return _geteuid()


def fchmod_fd(fd: OwnedFd, mode: Int) raises IoError:
    """Sets the permission bits of the file open as `fd` to exactly `mode`, whatever the umask: `File::set_permissions`."""
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise _from_sys(e)


def write_fd(fd: OwnedFd, data: Span[UInt8, _], path: String) raises IoError:
    """Writes all of `data` to `fd`; `path` names the file in the error."""
    try:
        _ = write_all_fd(fd.raw(), data, "write " + path)
    except e:
        raise _from_text(String(e))


def _open(path: String, flags: OpenFlags, mode: Int = 0o666) raises IoError -> OwnedFd:
    """`openat` of `path` from the current directory, its failure as an `IoError`."""
    try:
        return openat(at_cwd(), path, flags, mode)
    except e:
        raise _from_sys(e)


def open_new(path: String, mode: Int) raises IoError -> OwnedFd:
    """Creates the file `path`, open for writing, exclusively and never through a link: a name that exists in any form is
    `AlreadyExists` and nothing is opened. Its mode is `mode` less the umask."""
    return _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW, mode)


def open_nofollow(path: String) raises IoError -> OwnedFd:
    """Opens the file `path` for reading without following a link at its end (the error `is_link_loop`) and without waiting
    on a pipe."""
    return _open(path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)


def fstat_fd(fd: OwnedFd) raises IoError -> FileStat:
    """The facts of the file open as `fd`: `File::metadata`."""
    try:
        return fstat(fd.raw())
    except e:
        raise _from_sys(e)


def read_up_to(fd: OwnedFd, cap: UInt64) raises IoError -> List[UInt8]:
    """At most `cap` bytes of `fd`, read to the end of the file or the cap: `Read::take(cap).read_to_end`."""
    var out = List[UInt8]()
    var source = RawFileDescriptor(fd.raw())
    while UInt64(len(out)) < cap:
        var room = cap - UInt64(len(out))
        var ask = _CHUNK
        if room < UInt64(_CHUNK):
            ask = Int(room)
        var piece = List[UInt8](length=ask, fill=0)
        var got: Int
        try:
            got = Int(source.read_bytes(Span(piece)))
        except e:
            raise IoError.other(String(e))
        if got <= 0:
            break
        out.extend(Span(piece)[0:got])
    return out^


def read_file(path: String) raises IoError -> List[UInt8]:
    """The bytes of the file `path`: `fs::read`."""
    var fd = _open(path, OpenFlags.READ_ONLY)
    var out = read_up_to(fd, 0xFFFFFFFFFFFFFFFF)
    _ = fd^
    return out^


def read_text(path: String) raises IoError -> String:
    """The text of the file `path`: `fs::read_to_string`, which refuses a file that is not UTF-8 (`InvalidData`)."""
    var bytes = read_file(path)
    if not is_utf8(Span(bytes)):
        raise IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    return String(unsafe_from_utf8=Span(bytes))


def fsync_dir(dir: String) raises IoError:
    """Flushes the directory `dir` to disk: `File::open(dir)?.sync_all()`."""
    var fd = _open(dir, OpenFlags.READ_ONLY)
    fsync_fd(fd)


def lstat(path: String) raises IoError -> Optional[FileStat]:
    """What is at `path`, a link described and not followed: `fs::symlink_metadata`, with a missing path `None` where Rust raises `NotFound`."""
    try:
        return fstatat(at_cwd(), path)
    except e:
        raise _from_sys(e)


def stat_follow(path: String) raises IoError -> FileStat:
    """What is at `path`, a link followed: `fs::metadata`."""
    var fd = _open(path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
    return fstat_fd(fd)


def real_path(path: String) raises IoError -> String:
    """The real path of `path`, every link on the way resolved: `fs::canonicalize`; a path with nothing at its end is
    `NotFound`."""
    var found: Optional[String]
    try:
        found = _real_path(path)
    except e:
        raise IoError.os(e.errno)
    if not found:
        raise IoError.os(2)
    return found.value().copy()


def symlink(target: String, path: String) raises IoError:
    """Makes the link `path` to `target`: `os::unix::fs::symlink`."""
    try:
        symlinkat(target, at_cwd(), path)
    except e:
        raise _from_sys(e)


def rename(src: String, dst: String) raises IoError:
    """Moves `src` to `dst`, replacing it: `fs::rename`."""
    try:
        renameat(at_cwd(), src, at_cwd(), dst)
    except e:
        raise _from_sys(e)


def unlink(path: String) raises IoError:
    """Removes the file or link `path` (a link is not followed): `fs::remove_file`."""
    try:
        unlinkat(at_cwd(), path, False)
    except e:
        raise _from_sys(e)


def mkdir(path: String, mode: Int = 0o777) raises IoError:
    """Makes the directory `path`, whose parent is there, with `mode` less the umask: `fs::create_dir`, which refuses one
    that exists (`AlreadyExists`)."""
    var made: MkdirAnswer
    try:
        made = mkdirat(at_cwd(), path, mode)
    except e:
        raise _from_sys(e)
    if made == MkdirAnswer.EXISTS:
        raise IoError.os(17)


def _is_dir(path: String) -> Bool:
    """Whether `path` is a directory, or a link to one: `Path::is_dir`."""
    try:
        _ = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
        return True
    except:
        return False


def mkdir_p(path: String) raises IoError:
    """Makes the directory `path` and the ones above it that are missing: `fs::create_dir_all`."""
    if _is_dir(path):
        return
    var parts = _split(path)
    if parts[0] != path and parts[0] != "." and parts[0] != "/":
        mkdir_p(parts[0])
    try:
        mkdir(path)
    except e:
        if not _is_dir(path):
            raise e.copy()


def chmod(path: String, mode: Int) raises IoError:
    """Sets the permission bits of `path` (a link is followed) to exactly `mode`, whatever the umask: `fs::set_permissions`."""
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise _from_sys(e)


def list_names(dir: String) raises IoError -> List[String]:
    """The names in the directory `dir`, in byte order: `fs::read_dir` sorted."""
    var names = List[String]()
    try:
        var entries = list_dir(dir)
        for i in range(len(entries)):
            names.append(entries[i].path.copy())
    except e:
        raise _from_text(String(e))
    return names^


def list_entries(dir: String) raises IoError -> List[DirEntry]:
    """The entries of the directory `dir`, each with the facts `lstat` gives of it (a link described, not followed), in byte
    order of their names: `fs::read_dir` and `fs::symlink_metadata` of each."""
    try:
        return list_dir(dir)
    except e:
        raise _from_text(String(e))


def write_atomic(dir: String, name: String, data: Span[UInt8, _]) raises IoError:
    """Writes `data` to `<dir>/<name>` durably: a temporary file `<name>.tmp` made with the default mode (0666 and the
    umask), fsync, rename over the file, directory fsync."""
    var tmp = join(dir, name + ".tmp")
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE)
    write_fd(fd, data, tmp)
    fsync_fd(fd)
    _ = fd^
    rename(tmp, join(dir, name))
    fsync_dir(dir)
