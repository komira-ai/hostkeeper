# =============================================================================
# _sys.mojo -- the package's file layer: what the Rust crate does with `std::fs`, `libc` and `rustix`, over komira's `libc`.
# =============================================================================
#
# Every function raises an `IoError`, the Rust `io::Error`: the operating system's errno when there is one, its `ErrorKind`,
# and the text Rust prints (`<strerror text> (os error <n>)`; an error of the package's own is its message). The functions
# are the ones the modules of the crate and its tests use:
#
#   * reading: `read_file` (bytes), `read_text` (UTF-8, as `read_to_string`), `lstat`, `readlink`, `list_names` (sorted);
#   * writing: `write_nofollow` (a file made or truncated at mode 0644 that never follows a link), `fsync_path`, `rename`,
#     `symlink`, `unlink`, `rmdir`, `mkdir`, `mkdir_p`, `chmod`, `remove_tree`, `mkfifo`;
#   * the lock of `placed.json`: `open_lock` (mode 0600, never through a link), `try_lock`, `unlock`, `dup_fd`;
#   * the process: `umask`.
#
# Deviations from the Rust: komira's `path_calls` and `dir_walk` raise a plain `Error` whose text ends `(errno <n>)`; the
# errno is read back from it. A short or failed `write` names no errno (komira's `write_all_fd` raises text), so that error
# is the package's own, of kind `OTHER`, and says what komira says. A name that is not UTF-8 cannot be listed.
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `fsync`, `dup`, `umask` and `mkfifo` external calls of this package (one declaration
# per symbol). `fsync`, `dup` and `umask` are fixed-arity libc calls that take integers only: no pointer crosses; `mkfifo`
# takes a NUL-terminated path that outlives the call. Everything else is komira's `libc` (`openat`, `renameat`, `symlinkat`,
# `unlinkat`, `mkdirat`, `fchmodat`, `fstatat`, `list_dir`, `readlink`, `flock_try`, `flock_unlock`) and the one read of the
# descriptor of komira's `hostkeeper_hook._ffi` (`_read_up_to`, which answers -errno).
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
from libc.dir_walk import list_dir
from libc.fd_calls import FlockAnswer, FlockMode, flock_try, flock_unlock
from libc.fd_write_all import write_all_fd
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, readlink as _readlink
from libc.sys_error import Errno, SysError
from std.ffi import ErrNo, external_call, get_errno

from hostkeeper_hook._ffi import _read_up_to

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
    comptime IS_A_DIRECTORY: Int = 6
    """`ErrorKind::IsADirectory`."""
    comptime NOT_A_DIRECTORY: Int = 7
    """`ErrorKind::NotADirectory`."""
    comptime OTHER: Int = 8
    """`ErrorKind::Other`, and every errno that has no kind of its own here."""
    comptime WOULD_BLOCK: Int = 9
    """`ErrorKind::WouldBlock`."""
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


def _fsync(fd: OwnedFd) raises IoError:
    """Flushes the file of `fd` to disk (fsync(2)): `File::sync_all`."""
    # FFI-BOUNDARY: fsync(2) takes the descriptor by value and returns an int;
    # no pointer crosses and nothing is owned or freed.
    var rc = external_call["fsync", Int32](fd.raw())
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def _write_all(fd: OwnedFd, data: Span[UInt8, _], path: String) raises IoError:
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


def _is_utf8(bytes: Span[UInt8, _]) -> Bool:
    """Whether `bytes` are well-formed UTF-8 (the decoder of the Unicode standard, which Rust's `str::from_utf8` is)."""
    var n = len(bytes)
    var i = 0
    while i < n:
        var c = Int(bytes[i])
        if c < 0x80:
            i += 1
            continue
        var need = 0
        var lo = 0x80
        var hi = 0xBF
        if c >= 0xC2 and c <= 0xDF:
            need = 1
        elif c == 0xE0:
            need = 2
            lo = 0xA0
        elif c == 0xED:
            need = 2
            hi = 0x9F
        elif c >= 0xE1 and c <= 0xEF:
            need = 2
        elif c == 0xF0:
            need = 3
            lo = 0x90
        elif c == 0xF4:
            need = 3
            hi = 0x8F
        elif c >= 0xF1 and c <= 0xF3:
            need = 3
        if need == 0 or i + need >= n:
            return False
        for k in range(need):
            var next = Int(bytes[i + 1 + k])
            var low = lo if k == 0 else 0x80
            var high = hi if k == 0 else 0xBF
            if next < low or next > high:
                return False
        i += 1 + need
    return True


def read_file(path: String) raises IoError -> List[UInt8]:
    """The bytes of the file `path`: `fs::read`."""
    var fd = _open(path, OpenFlags.READ_ONLY)
    var out = List[UInt8]()
    var chunk = List[UInt8]()
    while True:
        var n = _read_up_to(fd.raw(), _CHUNK, chunk)
        if n < 0:
            raise IoError.os(-n)
        if n == 0:
            break
        out.extend(Span(chunk))
    return out^


def read_text(path: String) raises IoError -> String:
    """The text of the file `path`: `fs::read_to_string`, which refuses a file that is not UTF-8 (`InvalidData`)."""
    var bytes = read_file(path)
    if not _is_utf8(Span(bytes)):
        raise IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    return String(unsafe_from_utf8=Span(bytes))


def write_nofollow(path: String, data: Span[UInt8, _]) raises IoError:
    """Makes or truncates the file `path` at mode 0644 (less the umask), never through a link at it (`O_NOFOLLOW`), and
    writes `data` to it."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE | OpenFlags.NO_FOLLOW, 0o644)
    _write_all(fd, data, path)


def fsync_path(path: String) raises IoError:
    """Flushes the file or directory `path` to disk: `File::open(path)?.sync_all()`."""
    var fd = _open(path, OpenFlags.READ_ONLY)
    _fsync(fd)


def lstat(path: String) raises IoError -> Optional[FileStat]:
    """What is at `path`, a link described and not followed: `fs::symlink_metadata`, with a missing path `None` where Rust raises `NotFound`."""
    try:
        return fstatat(at_cwd(), path)
    except e:
        raise _from_sys(e)


def readlink(path: String) raises IoError -> String:
    """Where the link `path` leads, as it is stored: `fs::read_link`."""
    try:
        return _readlink(path)
    except e:
        raise _from_text(String(e))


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


def rmdir(path: String) raises IoError:
    """Removes the empty directory `path`: `fs::remove_dir`."""
    try:
        unlinkat(at_cwd(), path, True)
    except e:
        raise _from_sys(e)


def mkdir(path: String) raises IoError:
    """Makes the directory `path`, whose parent is there: `fs::create_dir`, which refuses one that exists (`AlreadyExists`)."""
    var made: MkdirAnswer
    try:
        made = mkdirat(at_cwd(), path, 0o777)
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


def remove_tree(path: String) raises IoError:
    """Removes `path` and everything below it, never following a link; nothing there is fine. A directory is opened to its
    owner first, so that a read-only tree (0555) can be emptied."""
    var found = lstat(path)
    if not found:
        return
    if found.value().kind != FileKind.DIRECTORY:
        unlink(path)
        return
    chmod(path, 0o700)
    for name in list_names(path):
        remove_tree(join(path, name))
    rmdir(path)


def mkfifo(path: String, mode: Int) raises IoError:
    """Makes a FIFO at `path` with the permission bits `mode` less the umask: mkfifo(3)."""
    var p = path.copy()
    # FFI-BOUNDARY: mkfifo(3) takes the NUL-terminated path and the mode by value.
    # SAFETY: `p` owns the NUL-terminated buffer and outlives the synchronous call, which keeps no pointer.
    var rc = external_call["mkfifo", Int32](p.as_c_string_span().ptr(), UInt32(mode))
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def umask(mask: Int) -> Int:
    """Sets the process's file creation mask to `mask` and answers the mask it replaced: umask(2)."""
    # FFI-BOUNDARY: umask(2) takes the mask by value and returns the old one; no pointer crosses.
    return Int(external_call["umask", UInt32](UInt32(mask)))


def open_lock(path: String) raises IoError -> OwnedFd:
    """Opens the lock file `path` for reading and writing, making it at mode 0600 when it is not there, without following a
    link at it (`O_NOFOLLOW`; a link is `ELOOP`)."""
    return _open(path, OpenFlags.READ_WRITE | OpenFlags.CREATE | OpenFlags.NO_FOLLOW, 0o600)


def try_lock(fd: OwnedFd) raises IoError -> Bool:
    """Takes the exclusive `flock` on the open file `fd` without waiting: `True` when taken, `False` when another open file
    holds it. Any other failure raises."""
    try:
        return flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN
    except e:
        raise IoError.other(String(e))


def unlock(fd: OwnedFd):
    """Releases the `flock` the open file `fd` holds (it is released by the last close too; there is nothing more to do when
    this fails)."""
    try:
        flock_unlock(fd.raw())
    except:
        pass


def dup_fd(fd: OwnedFd) raises IoError -> OwnedFd:
    """A second descriptor of the open file `fd` names (dup(2)): it shares the file's `flock` and keeps it held while open."""
    # FFI-BOUNDARY: dup(2) takes the descriptor by value and returns a new one, which the caller owns and closes (an
    # `OwnedFd` does); no pointer crosses.
    var copy = external_call["dup", Int32](fd.raw())
    if Int(copy) < 0:
        raise IoError.os(Int(get_errno().value))
    return OwnedFd(copy)
