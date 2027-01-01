# =============================================================================
# _sys.mojo -- the package's file layer: what the Rust crate does with `std::fs`
# and `rustix`, over komira's `libc`.
# =============================================================================
#
# Every function raises an `IoError` (hostkeeper_steps', the Rust `io::Error`): the
# operating system's errno when there is one, its `ErrorKind`, and the text Rust prints
# (`<strerror text> (os error <n>)`). The functions are the ones the modules of the crate
# use: opening and looking at a path or a name below an open directory, the durable
# calls (`fsync`), the lock of a file (`flock`), the names of a directory, and the
# random digits of a staging directory's name.
#
# Deviations from the Rust: komira's `path_calls` and `dir_walk` raise a plain `Error`
# whose text ends `(errno <n>)`; the errno is read back from it (`from_text`). The names
# of a directory are listed through its descriptor's entry in `/proc/self/fd` (on a Mac,
# whose `/dev/fd/<n>` of a directory cannot be listed, by the directory's path), where
# rustix reads the descriptor itself, and a name that is not UTF-8 is an error where Rust
# lists it.
#
# FFI-BOUNDARY: this module (below, and at each call).
#
# This module is the one owner of the `fsync`, `flock`, `dup` and `mkfifo` external calls of this
# package (one declaration per symbol; `fsync` is declared the same way by the
# `_sys` of hostkeeper_steps). The first three are fixed-arity libc calls that take integers
# only: no pointer crosses, and nothing is owned or freed by the call; `mkfifo` (the scripted package manager
# of the tests only) takes a NUL-terminated path that outlives the call. Everything else
# is komira's `libc` (`openat`, `fstatat`, `fchownat`, `mkdirat`, `renameat`, `unlinkat`, `fchmod`,
# `fchown`, `flock_try`, `list_dir`, `readlink`) and komira's `crypto` (`system_entropy`).
# =============================================================================

from crypto import system_entropy
from libc.at_calls import (
    MkdirAnswer,
    OpenFlags,
    at_cwd,
    fchmodat,
    fchownat,
    fstatat,
    mkdirat,
    openat,
    renameat,
    symlinkat,
    unlinkat,
)
from libc.dir_walk import DirEntry, list_dir
from libc.fd_calls import FlockAnswer, FlockMode, flock_try, flock_unlock
from libc.fd_write_all import write_all_fd
from libc.file_calls import fchmod, fchown, fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, readlink as _readlink
from libc.sys_error import SysError
from std.ffi import external_call, get_errno
from std.io import RawFileDescriptor
from std.sys.info import CompilationTarget

from hostkeeper_steps._sys import IoError
from hostkeeper_steps._sys import stat_follow as steps_stat_follow

comptime LOCK_EXCLUSIVE: Int32 = 2
"""`flock(2)`'s `LOCK_EX`, the same number on Linux and on a Mac."""


def from_sys(e: SysError) -> IoError:
    """The `IoError` of a failed libc call."""
    return IoError.os(Int(e.code))


def from_text(text: String) -> IoError:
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


def open_path(path: String, flags: OpenFlags, mode: Int = 0o666) raises IoError -> OwnedFd:
    """`openat` of `path` from the current directory."""
    try:
        return openat(at_cwd(), path, flags, mode)
    except e:
        raise from_sys(e)


def open_in(dir: OwnedFd, name: String, flags: OpenFlags, mode: Int = 0o600) raises IoError -> OwnedFd:
    """`openat` of `name` in the open directory `dir`."""
    try:
        return openat(dir.raw(), name, flags, mode)
    except e:
        raise from_sys(e)


def lstat(path: String) raises IoError -> Optional[FileStat]:
    """What is at `path`, a link described and not followed: `fs::symlink_metadata`, with a missing path `None` where Rust
    raises `NotFound`."""
    try:
        return fstatat(at_cwd(), path)
    except e:
        raise from_sys(e)


def lstat_in(dir: OwnedFd, name: String) raises IoError -> Optional[FileStat]:
    """What is at `name` in the open directory `dir`, a link described and not followed; `None` when nothing is there."""
    try:
        return fstatat(dir.raw(), name)
    except e:
        raise from_sys(e)


def readlink(path: String) raises IoError -> String:
    """Where the link `path` leads, as it is stored: `fs::read_link`."""
    try:
        return _readlink(path)
    except e:
        raise from_text(String(e))


def unlink(path: String) raises IoError:
    """Removes the file or link `path` (a link is not followed): `fs::remove_file`."""
    try:
        unlinkat(at_cwd(), path, False)
    except e:
        raise from_sys(e)


def mkdir_p(path: String, mode: Int = 0o777) raises IoError:
    """Makes the directory `path` and the ones above it that are missing, each with `mode` less the umask:
    `fs::DirBuilder::recursive(true).mode(mode)`."""
    if lstat(path):
        return
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        mkdir_p(String(path[byte=:cut]), mode)
    try:
        _ = mkdirat(at_cwd(), path, mode)
    except e:
        raise from_sys(e)


def rmdir(path: String) raises IoError:
    """Removes the empty directory `path`: `fs::remove_dir`."""
    try:
        unlinkat(at_cwd(), path, True)
    except e:
        raise from_sys(e)


def unlink_in(dir: OwnedFd, name: String, directory: Bool) raises IoError:
    """Removes `name` in the open directory `dir`: an empty directory when `directory`, any other entry (a link, not followed)
    otherwise."""
    try:
        unlinkat(dir.raw(), name, directory)
    except e:
        raise from_sys(e)


def mkdir_in(dir: OwnedFd, name: String, mode: Int) raises IoError -> Bool:
    """Makes the directory `name` in the open directory `dir`; `False` when something of that name is there already."""
    try:
        return mkdirat(dir.raw(), name, mode) == MkdirAnswer.MADE
    except e:
        raise from_sys(e)


def rename_in(from_dir: OwnedFd, from_name: String, to_dir: OwnedFd, to_name: String) raises IoError:
    """Moves `from_name` of `from_dir` to `to_name` of `to_dir`, replacing a file there: `renameat`."""
    try:
        renameat(from_dir.raw(), from_name, to_dir.raw(), to_name)
    except e:
        raise from_sys(e)


def chmod_path(path: String, mode: Int) raises IoError:
    """Sets the permission bits of `path` (a link is followed) to exactly `mode`, whatever the umask: `fs::set_permissions`."""
    try:
        fchmodat(at_cwd(), path, mode)
    except e:
        raise from_sys(e)


def chmod_fd(fd: OwnedFd, mode: Int) raises IoError:
    """Sets the permission bits of the file open as `fd` to exactly `mode`, whatever the umask: `File::set_permissions`."""
    try:
        fchmod(fd.raw(), mode)
    except e:
        raise from_sys(e)


def lchown(path: String, uid: UInt32, gid: UInt32) raises IoError:
    """Gives `path` to `uid` and `gid`, a link changed itself and not followed: `std::os::unix::fs::lchown`."""
    try:
        fchownat(at_cwd(), path, uid, gid)
    except e:
        raise from_sys(e)


def chown_fd(fd: OwnedFd, uid: UInt32, gid: UInt32) raises IoError:
    """Gives the file open as `fd` to `uid` and `gid`: `fchown`."""
    try:
        fchown(fd.raw(), uid, gid)
    except e:
        raise from_sys(e)


def write_fd(fd: OwnedFd, data: Span[UInt8, _], path: String) raises IoError:
    """Writes all of `data` to `fd`; `path` names the file in the error."""
    try:
        _ = write_all_fd(fd.raw(), data, "write " + path)
    except e:
        raise from_text(String(e))


def fsync(fd: OwnedFd) raises IoError:
    """Flushes the file of `fd` to disk (fsync(2)): `File::sync_all`."""
    # FFI-BOUNDARY: fsync(2) takes the descriptor by value and returns an int; no pointer crosses and nothing is owned or freed.
    var rc = external_call["fsync", Int32](fd.raw())
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def fsync_path(path: String) raises IoError:
    """Flushes the file or directory at `path` to disk: `File::open(path)?.sync_all()`."""
    var fd = open_path(path, OpenFlags.READ_ONLY)
    fsync(fd)


def lock_wait(fd: OwnedFd) raises IoError:
    """Takes the exclusive `flock(2)` lock of the open file `fd`, waiting for it: `File::lock`."""
    # FFI-BOUNDARY: flock(2) takes the descriptor and the operation by value and returns an int; no pointer crosses and
    # nothing is owned or freed.
    var rc = external_call["flock", Int32](fd.raw(), LOCK_EXCLUSIVE)
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))


def lock_try(fd: OwnedFd) raises IoError -> Bool:
    """Takes the exclusive `flock(2)` lock of the open file `fd` if no other open file holds it: `False` when one does."""
    try:
        return flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN
    except e:
        raise from_text(String(e))


def unlock(fd: OwnedFd) -> None:
    """Releases the `flock(2)` lock of `fd`; closing the last descriptor of the open file would release it too, so a failure
    leaves nothing to do."""
    try:
        flock_unlock(fd.raw())
    except:
        pass


def dup(fd: OwnedFd) raises IoError -> OwnedFd:
    """A second descriptor of the open file of `fd`: dup(2)."""
    # FFI-BOUNDARY: dup(2) takes the descriptor by value and returns a new one (or -1); the caller owns the new descriptor
    # and closes it (OwnedFd).
    var copy = external_call["dup", Int32](fd.raw())
    if copy < 0:
        raise IoError.os(Int(get_errno().value))
    return OwnedFd(copy)


def list_entries(dir: String) raises IoError -> List[DirEntry]:
    """The entries of the directory `dir` with the facts `lstat` gives of each (a link described, not followed), in byte order
    of their names. A name that is not UTF-8 is an error."""
    try:
        return list_dir(dir)
    except e:
        raise from_text(String(e))


def list_names(dir: String) raises IoError -> List[String]:
    """The names in the directory `dir`, in byte order: `fs::read_dir` sorted."""
    var names = List[String]()
    var entries = list_entries(dir)
    for i in range(len(entries)):
        names.append(entries[i].path.copy())
    return names^


def list_names_of(dir: OwnedFd, path: String) raises IoError -> List[String]:
    """The names in the open directory `dir` (not `.` and `..`), reached on Linux through the descriptor and not through any path
    that could be a link. A Mac's `/dev/fd/<n>` of a directory is not one that can be listed (ENOTDIR), so there the directory is
    listed by `path`, the path the caller opened `dir` by."""
    comptime if CompilationTarget.is_macos():
        return list_names(path)
    else:
        return list_names("/proc/self/fd/" + String(Int(dir.raw())))


def random_hex16() raises IoError -> String:
    """Sixteen random lower-case hexadecimal digits, from the operating system's entropy."""
    var bytes = List[UInt8](length=8, fill=UInt8(0))
    try:
        system_entropy(Span(bytes))
    except e:
        raise IoError.other(String(e))
    var digits = "0123456789abcdef".as_bytes()
    var out = String()
    for b in bytes:
        out += chr(Int(digits[Int(b) >> 4]))
        out += chr(Int(digits[Int(b) & 15]))
    return out^


comptime _CHUNK: Int = 65536
"""How many bytes a read takes at a time."""


def symlink(target: String, path: String) raises IoError:
    """Makes the link `path` to `target`: `os::unix::fs::symlink`."""
    try:
        symlinkat(target, at_cwd(), path)
    except e:
        raise from_sys(e)


def open_nofollow(path: String) raises IoError -> OwnedFd:
    """Opens the file `path` for reading without following a link at its end (the error `is_link_loop`) and without
    waiting on a pipe."""
    return open_path(path, OpenFlags.READ_ONLY | OpenFlags.NO_FOLLOW | OpenFlags.NONBLOCK)


def fstat_fd(fd: OwnedFd) raises IoError -> FileStat:
    """The facts of the file open as `fd`: `File::metadata`."""
    try:
        return fstat(fd.raw())
    except e:
        raise from_sys(e)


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
    """The bytes of the file `path`, a link followed: `fs::read`."""
    var fd = open_path(path, OpenFlags.READ_ONLY)
    return read_up_to(fd, 0xFFFFFFFFFFFFFFFF)


def stat_follow(path: String) raises IoError -> Optional[FileStat]:
    """What `path` leads to, a link followed (`fs::metadata`); `None` when nothing is there. A Mac has no `O_PATH`, so it is
    `hostkeeper_steps._sys.stat_follow`, which says what that comes to."""
    return steps_stat_follow(path)


def is_file(path: String) -> Bool:
    """Whether `path`, a link followed, is a regular file: `Path::is_file`. A path that cannot be looked at is not one."""
    try:
        var found = stat_follow(path)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def mkdir_mode(path: String, mode: Int) raises IoError -> Bool:
    """Makes the one directory `path`, whose parent is there, with `mode` less the umask: `DirBuilder::mode(mode).create`.
    `False` when something of that name is there already."""
    try:
        return mkdirat(at_cwd(), path, mode) == MkdirAnswer.MADE
    except e:
        raise from_sys(e)


def mkfifo(path: String, mode: Int) raises IoError:
    """Makes a FIFO at `path` with the permission bits `mode` less the umask: mkfifo(3). Only the scripted package manager of
    the tests makes one, to stand for the kind of entry a package's tree may hold that the seal cannot."""
    var p = path
    # FFI-BOUNDARY: mkfifo(3) takes the NUL-terminated path and the mode by value; `p` owns the path's buffer, which this
    # function frees, and the call keeps no pointer.
    # SAFETY: `p` owns the NUL-terminated buffer and outlives the synchronous call.
    var rc = external_call["mkfifo", Int32](p.as_c_string_span().ptr(), UInt32(mode))
    if Int(rc) != 0:
        raise IoError.os(Int(get_errno().value))
