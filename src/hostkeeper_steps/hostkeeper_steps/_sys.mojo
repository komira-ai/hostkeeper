# =============================================================================
# _sys.mojo -- the package's file layer: what the Rust crate does with
# `std::fs` and `rustix`, over komira's `libc`.
# =============================================================================
#
# Every function raises an `IoError`, the Rust `io::Error`: the operating
# system's errno when there is one, its `ErrorKind`, and the text Rust prints
# (`<strerror text> (os error <n>)`; an error of the package's own is its
# message). The functions are the ones the modules of the crate use:
#
#   * reading: `read_file` (bytes), `read_text` (UTF-8, as `read_to_string`);
#   * durable writes: `write_atomic` (record.rs: a temporary file `<name>.tmp`,
#     fsync, rename, directory fsync), `write_private` (bad.rs: the same at mode
#     0600), `copy_new_file` (selfupdate.rs: a new file with a mode, copied from
#     another), `fsync_dir`;
#   * names: `lstat` (a link is described, not followed), `stat_follow` (a link is followed), `readlink`, `symlink`,
#     `rename`, `unlink`, `unlink_if_there`, `mkdir`, `mkdir_p`, `chmod`,
#     `list_names` (sorted), `remove_tree` (selfupdate.rs);
#   * the tree of a release (artifact.rs, seal.rs): `list_entries` (a directory with the facts of each entry),
#     `real_path`, `open_nofollow`, `read_some`, `fstat_fd`, `mkfifo`;
#   * the process: `geteuid`, `sleep_secs`.
#
# Deviations from the Rust: komira's `path_calls` and `dir_walk` raise a plain
# `Error` whose text ends `(errno <n>)`; the errno is read back from it. A
# short or failed `write` names no errno (komira's `write_all_fd` raises text),
# so that error is the package's own, of kind `OTHER`, and says what komira says.
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `fsync`, `usleep` and `mkfifo` external calls of
# this package (one declaration per symbol; `usleep` is declared the same way
# by komira's `sync`). `fsync` and `usleep` are fixed-arity libc calls that take integers
# only: no pointer crosses; `mkfifo` takes a NUL-terminated path that outlives the call. Everything else is komira's `libc` (`openat`,
# `renameat`, `symlinkat`, `unlinkat`, `mkdirat`, `fchmodat`, `fstatat`,
# `list_dir`, `readlink`, `geteuid`) and the one read of the descriptor of
# komira's `hostkeeper_hook._ffi` (`_read_up_to`, which answers -errno).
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
from libc.path_calls import FileKind, FileStat, readlink as _readlink
from libc.process_calls import geteuid as _geteuid
from libc.sys_error import Errno, SysError
from std.ffi import ErrNo, external_call, get_errno
from std.sys.info import CompilationTarget

from hostkeeper_hook._ffi import _read_up_to
from hostkeeper_hook.link import real_path as _real_path

from hostkeeper_steps._text import is_utf8

comptime _CHUNK: Int = 65536
"""How many bytes a copy or a read takes at a time."""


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
    comptime INVALID_FILENAME: Int = 5
    """`ErrorKind::InvalidFilename`."""
    comptime IS_A_DIRECTORY: Int = 6
    """`ErrorKind::IsADirectory`."""
    comptime NOT_A_DIRECTORY: Int = 7
    """`ErrorKind::NotADirectory`."""
    comptime OTHER: Int = 8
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
        """Whether this is `ELOOP`, which `O_NOFOLLOW` answers for a path that ends in a link: `rustix::io::Errno::LOOP`."""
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


def _fsync(fd: OwnedFd) raises IoError:
    """Flushes the file of `fd` to disk (fsync(2)): `File::sync_all`."""
    # FFI-BOUNDARY: fsync(2) takes the descriptor by value and returns an int;
    # no pointer crosses and nothing is owned or freed.
    var rc = external_call["fsync", Int32](fd.raw())
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def _fchmod(fd: OwnedFd, mode: Int) raises IoError:
    """Sets the permission bits of the file open as `fd` to exactly `mode`, whatever the umask: `File::set_permissions`."""
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise _from_sys(e)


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
    if not is_utf8(Span(bytes)):
        raise IoError.own(IoError.INVALID_DATA, "stream did not contain valid UTF-8")
    return String(unsafe_from_utf8=Span(bytes))


def fsync_dir(dir: String) raises IoError:
    """Flushes the directory `dir` to disk: `File::open(dir)?.sync_all()`."""
    var fd = _open(dir, OpenFlags.READ_ONLY)
    _fsync(fd)


comptime _MAX_LINKS: Int = 40
"""The links a path may lead through before it is a loop (`ELOOP`), the limit of Linux's own resolution."""


def lstat(path: String) raises IoError -> Optional[FileStat]:
    """What is at `path`, a link described and not followed: `fs::symlink_metadata`, with a missing path `None` where Rust raises `NotFound`."""
    try:
        return fstatat(at_cwd(), path)
    except e:
        raise _from_sys(e)


def _stat_by_links(path: String) raises IoError -> Optional[FileStat]:
    """What `path` leads to on a Mac, by `lstat` alone: a link is read and the link it names is described in turn, so no file is
    opened and a link to a file nobody may read is described, as `stat` does. A chain of more than `_MAX_LINKS` links is `ELOOP`."""
    var here = path
    for _ in range(_MAX_LINKS):
        var facts = lstat(here)
        if not facts or facts.value().kind != FileKind.SYMLINK:
            return facts
        var to = readlink(here)
        var cut = here.rfind("/").or_else(-1)
        if to.startswith("/") or cut < 0:
            here = to^
        else:
            here = String(here[byte=: cut + 1]) + to
    raise IoError.os(62)  # ELOOP on a Mac


def stat_follow(path: String) raises IoError -> Optional[FileStat]:
    """What `path` leads to, a link followed: `fs::metadata`, with a missing path `None` where Rust raises `NotFound`. On Linux it
    is read through a path-only descriptor, so a file nobody may read is described too. A Mac has no such descriptor and komira's
    `libc` has no `stat` that follows a link: a Mac reads each link of the chain with `readlink` and describes what it names with
    `lstat` (`_stat_by_links`), which opens nothing and needs no right on the file, as `stat` needs none."""
    comptime if CompilationTarget.is_macos():
        return _stat_by_links(path)
    else:
        var fd: OwnedFd
        try:
            fd = _open(path, OpenFlags.PATH)
        except e:
            if e.kind == IoError.NOT_FOUND:
                return None
            raise e^
        var facts = fstat_fd(fd)
        _ = fd^  # held to here: the descriptor is closed only after the fstat has run on it
        return Optional[FileStat](facts^)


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


def unlink_if_there(path: String) raises IoError -> Bool:
    """Removes the file or link `path`; one that is not there is fine (`False`), any other failure is not (a directory there is an error)."""
    try:
        unlinkat(at_cwd(), path, False)
        return True
    except e:
        if e.errno == Errno.ENOENT:
            return False
        raise _from_sys(e)


def _rmdir(path: String) raises IoError:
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
    """Removes `path` and everything below it, never following a link; nothing there is fine. A directory is opened to its owner first, so that a read-only tree (0555) can be emptied. As `remove_tree` of selfupdate.rs: what cannot be looked at is left alone."""
    var found: Optional[FileStat]
    try:
        found = lstat(path)
    except:
        return
    if not found:
        return
    if found.value().kind != FileKind.DIRECTORY:
        unlink(path)
        return
    chmod(path, 0o700)
    for name in list_names(path):
        remove_tree(join(path, name))
    _rmdir(path)


def write_atomic(dir: String, name: String, data: Span[UInt8, _]) raises IoError:
    """Writes `data` to `<dir>/<name>` durably, as `write_atomic` of record.rs: a temporary file `<name>.tmp` made with the default mode (0666 and the umask), fsync, rename over the file, directory fsync."""
    var tmp = join(dir, name + ".tmp")
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE)
    _write_all(fd, data, tmp)
    _fsync(fd)
    _ = fd^
    rename(tmp, join(dir, name))
    fsync_dir(dir)


def write_private(path: String, data: Span[UInt8, _]) raises IoError:
    """Writes `data` to `path` durably at mode 0600, as `write_private` of bad.rs: a temporary file beside it, `<name>.tmp`, its mode set again whatever a crash left there, fsync, rename, directory fsync."""
    var parts = _split(path)
    var tmp = join(parts[0], parts[1] + ".tmp")
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    _fchmod(fd, 0o600)
    _write_all(fd, data, tmp)
    _fsync(fd)
    _ = fd^
    rename(tmp, path)
    fsync_dir(parts[0])


def copy_new_file(src: String, dst: String, mode: Int) raises IoError:
    """Copies the file `src` to the new file `dst` (which must not exist) at exactly `mode`, and flushes it to disk, as the staging of a binary in selfupdate.rs."""
    var out = _open(dst, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, mode)
    var input = _open(src, OpenFlags.READ_ONLY)
    var chunk = List[UInt8]()
    while True:
        var n = _read_up_to(input.raw(), _CHUNK, chunk)
        if n < 0:
            raise IoError.os(-n)
        if n == 0:
            break
        _write_all(out, Span(chunk), dst)
    _fchmod(out, mode)
    _fsync(out)


def list_entries(dir: String) raises IoError -> List[DirEntry]:
    """The entries of the directory `dir`, each with the facts `lstat` gives of it (a link described, not followed), in byte
    order of their names: `fs::read_dir` and `fs::symlink_metadata` of each. A name that is not UTF-8 is an error."""
    try:
        return list_dir(dir)
    except e:
        raise _from_text(String(e))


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


def open_nofollow(path: String, nonblock: Bool) raises IoError -> OwnedFd:
    """Opens the file `path` for reading without following a link at its end (`O_NOFOLLOW`, the error `is_link_loop`); with
    `nonblock` the open of a FIFO does not wait for a writer."""
    if nonblock:
        return _open(path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)
    return _open(path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW)


def read_some(fd: OwnedFd, mut chunk: List[UInt8], cap: Int) raises IoError -> Int:
    """Reads at most `cap` bytes of `fd` into `chunk`, replacing what it held: how many it read (0 at the end of the
    file): `Read::read`."""
    var n = _read_up_to(fd.raw(), cap, chunk)
    if n < 0:
        raise IoError.os(-n)
    return n


def fstat_fd(fd: OwnedFd) raises IoError -> FileStat:
    """The facts of the file open as `fd`: `File::metadata`."""
    try:
        return fstat(fd.raw())
    except e:
        raise _from_sys(e)


def mkfifo(path: String, mode: Int) raises IoError:
    """Makes a FIFO at `path` with the permission bits `mode` less the umask: mkfifo(3)."""
    var p = path
    # FFI-BOUNDARY: mkfifo(3) takes the NUL-terminated path and the mode by value.
    # SAFETY: `p` owns the NUL-terminated buffer and outlives the synchronous call, which keeps no pointer.
    var rc = external_call["mkfifo", Int32](p.as_c_string_span().ptr(), UInt32(mode))
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def geteuid() -> UInt32:
    """The effective user id of this process: `rustix::process::geteuid`."""
    return _geteuid()


def sleep_micros(micros: UInt32):
    """Sleeps `micros` microseconds (usleep(3), less than a second); a signal ends it early."""
    # FFI-BOUNDARY: usleep(3) takes a count by value; no pointer crosses.
    _ = external_call["usleep", Int32](micros)


def yield_now():
    """Gives the processor to another thread (`std::thread::yield_now`, sched_yield(2)): a test that waits for another
    thread's progress yields between two looks at it, and never sleeps."""
    # FFI-BOUNDARY: sched_yield(2) takes nothing and returns an int; no pointer crosses.
    _ = external_call["sched_yield", Int32]()


def sleep_secs(secs: UInt64):
    """Sleeps `secs` seconds, a half second at a time: `thread::sleep(Duration::from_secs(secs))`."""
    for _ in range(Int(secs) * 2):
        sleep_micros(UInt32(500_000))
