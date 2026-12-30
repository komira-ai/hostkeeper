# =============================================================================
# _sys.mojo -- the daemon's own libc layer, over komira (private to the package).
# =============================================================================
#
# What the modules of the daemon do with `std::fs`, `libc` and the datagram socket that `hostkeeper_steps._sys` does not
# offer: the state lock's file and its pid, a file made new at mode 0600, a durable write with the daemon's two stop
# points, a stat that follows links, the stderr write of the alert sink, the one datagram to the service manager's
# socket, and the poll sleep of every wait. The rest (`IoError`, `join`, `lstat`, `readlink`, `rename`, `fsync_dir`,
# `sleep_micros`) is `hostkeeper_steps._sys`, which this module uses and does not copy.
#
# Every function raises an `IoError`, the Rust `io::Error`, with the text Rust prints.
#
# Deviations from the Rust:
#   * There is no `ftruncate`, no `fsync` of a file and no `getpid` in komira, and the one FFI call of this package is `read_up_to`.
#     `write_pid` writes the FIXED-WIDTH text `{pid:010}\n` at offset 0 of the fresh descriptor, so a longer or shorter
#     pid text an earlier daemon left is covered whole (Rust's `trim().parse::<u32>()` reads leading zeros); `sync_fd` is
#     komira's `fdatasync`; `getpid` reads the link `/proc/self`, which is Linux only (the Mac is step H29).
#   * `try_lock_exclusive` and `write_pid` are two calls where Rust's `lock_state_dir` writes the pid with `set_len(0)`.
# =============================================================================

from std.ffi import external_call, get_errno

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat, openat
from libc.fd_calls import FlockAnswer, FlockMode, fdatasync, flock_try, flock_unlock
from libc.fd_write_all import write_all_fd as _komira_write_all
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileStat
from libc.sys_error import Errno, SysError
from libc.unix_datagram import UnixAddress, unix_datagram_send

from std.sys import CompilationTarget

from hostkeeper_package._sys import getpid as package_getpid
from hostkeeper_steps._sys import IoError, _fchmod, fsync_dir, readlink, rename, sleep_micros

comptime _SLEEP_SLICE_MS: Int = 500
"""The longest single `usleep` this module asks for: `usleep` refuses a second or more on some systems."""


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


def _open(path: String, flags: OpenFlags, mode: Int = 0o600) raises IoError -> OwnedFd:
    """`openat` of `path` from the current directory, its failure as an `IoError`."""
    try:
        return openat(at_cwd(), path, flags, mode)
    except e:
        raise _from_sys(e)


def open_state_lock(path: String) raises IoError -> OwnedFd:
    """Opens (and makes, mode 0600) the lock file `path` for reading and writing, without truncating it and never through a link at its end: `OpenOptions` with `O_NOFOLLOW` of `lock_state_dir`. The descriptor is close-on-exec."""
    return _open(path, OpenFlags.READ_WRITE | OpenFlags.CREATE | OpenFlags.NO_FOLLOW, 0o600)


def try_lock_exclusive(fd: OwnedFd) raises IoError -> Bool:
    """Takes the exclusive `flock(2)` lock of the open file `fd` without waiting: `False` when another open file holds it, an error for any other failure (`File::try_lock`)."""
    try:
        return flock_try(fd.raw(), FlockMode.EXCLUSIVE) == FlockAnswer.TAKEN
    except e:
        raise _from_text(String(e))


def unlock(fd: OwnedFd):
    """Releases the `flock(2)` lock of `fd`; closing the last descriptor of the file would release it too, so a failure leaves nothing to do."""
    try:
        flock_unlock(fd.raw())
    except:
        pass


def write_all_fd(fd: OwnedFd, data: Span[UInt8, _]) raises IoError:
    """Writes all of `data` to `fd`."""
    try:
        _ = _komira_write_all(fd.raw(), data, "write")
    except e:
        raise _from_text(String(e))


def sync_fd(fd: OwnedFd) raises IoError:
    """Flushes the data of the file open as `fd` to disk (`fdatasync(2)`): what komira offers where Rust has `sync_all`."""
    try:
        fdatasync(fd.raw())
    except e:
        raise _from_text(String(e))


def write_pid(fd: OwnedFd, pid: Int) raises IoError:
    """Writes the pid as the fixed-width text `{pid:010}\\n` (11 bytes) at offset 0 of `fd`, which is fresh from `open_state_lock`; the width covers what an earlier pid text held."""
    var digits = String(pid)
    var text = String()
    for _ in range(10 - digits.byte_length()):
        text += "0"
    text += digits
    text += "\n"
    write_all_fd(fd, text.as_bytes())


def getpid() -> Int:
    """This process's id: on Linux the number the link `/proc/self` names (komira has no `getpid`, and this package makes no FFI;
    0 when the link cannot be read); on macOS, which has no `/proc`, `hostkeeper_package._sys.getpid`."""
    comptime if CompilationTarget.is_macos():
        return package_getpid()
    else:
        return pid_named_by("/proc/self")


def pid_named_by(link: String) -> Int:
    """The number the link `link` leads to; 0 when the link cannot be read or leads to something that is not a number."""
    var target: String
    try:
        target = readlink(link)
    except:
        return 0
    try:
        return Int(target)
    except:
        return 0


def write_stderr(text: String):
    """Writes `text` to standard error; a failure is dropped, as `eprintln!` of an alert would."""
    try:
        _ = _komira_write_all(Int32(2), text.as_bytes(), "stderr")
    except:
        pass


def create_new_private(path: String) raises IoError -> OwnedFd:
    """Makes the file `path`, which must not exist, at mode 0600, open for writing and never through a link: `create_new(true).mode(0o600)` with `O_NOFOLLOW`."""
    return _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW, 0o600)


def mkdir_mode(path: String, mode: Int) raises IoError -> Bool:
    """Makes the directory `path` (its parent is there) with `mode` less the umask: `True` when it was made, `False` when something was already there (`AlreadyExists`)."""
    try:
        return mkdirat(at_cwd(), path, mode) == MkdirAnswer.MADE
    except e:
        raise _from_sys(e)


def write_plain(path: String, data: Span[UInt8, _]) raises IoError:
    """Writes `data` to `path`, made at mode 0666 less the umask or truncated, and not flushed: `fs::write`."""
    var fd = _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o666)
    write_all_fd(fd, data)


def write_atomic_gated(
    dir: String, name: String, data: Span[UInt8, _], stop_before_rename: Bool, stop_after_rename: Bool
) raises IoError:
    """Writes `data` to `<dir>/<name>` at mode 0600, durably: a temporary file `<name>.tmp`, its mode set again, the data synced, then the rename and the directory's fsync, as `files::write_atomic`. Each stop that is asked for ends the write there with `stopped at BeforeRename` or `stopped at AfterRename`, as a crash would."""
    var base = dir if dir.endswith("/") else dir + "/"
    var tmp = base + name + ".tmp"
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.TRUNCATE, 0o600)
    _fchmod(fd, 0o600)
    write_all_fd(fd, data)
    sync_fd(fd)
    _ = fd^
    if stop_before_rename:
        raise IoError.other("stopped at BeforeRename")
    rename(tmp, base + name)
    fsync_dir(dir)
    if stop_after_rename:
        raise IoError.other("stopped at AfterRename")


def stat_follow(path: String) raises IoError -> Optional[FileStat]:
    """The facts of what `path` leads to, a link followed (`fs::metadata`); `None` when nothing is there. Read through a path-only descriptor, so a file nobody may read is still described."""
    var fd: OwnedFd
    try:
        fd = openat(at_cwd(), path, OpenFlags.PATH, 0)
    except e:
        if e.errno == Errno.ENOENT:
            return None
        raise _from_sys(e)
    var facts = stat_fd(fd)
    _ = fd^  # held to here: the descriptor is closed only after the fstat has run on it
    return Optional[FileStat](facts^)


def stat_fd(fd: OwnedFd) raises IoError -> FileStat:
    """The facts of the open file `fd` (`fstat(2)`), its failure as an `IoError`."""
    try:
        return fstat(fd.raw())
    except e:
        raise _from_sys(e)


def open_read_check(path: String) raises IoError:
    """Opens `path` for reading and closes it again: whether the file can be read at all."""
    _ = _open(path, OpenFlags.READ_ONLY)


def send_datagram(address: String, data: Span[UInt8, _]) raises IoError:
    """Sends `data` as one datagram to the socket at `address`, never waiting (a full queue is an error): `@name` is the abstract name `name`, anything else a path."""
    var target = UnixAddress.path(address)
    if address.startswith("@"):
        target = UnixAddress.abstract_name(String(address[byte=1:]))
    try:
        _ = unix_datagram_send(target, data)
    except e:
        raise _from_sys(e)


def sleep_ms(ms: Int):
    """Sleeps `ms` milliseconds: the poll sleep of every wait of the daemon (there is no condition variable)."""
    var left = ms
    while left > 0:
        var slice = left if left < _SLEEP_SLICE_MS else _SLEEP_SLICE_MS
        sleep_micros(UInt32(slice * 1000))
        left -= slice


def read_up_to(fd: Int32, cap: Int, mut out: List[UInt8]) -> Int:
    """Reads at most `cap` bytes of descriptor `fd` into `out` (replacing what it held): the count read, 0 at the end, or the
    negated errno."""
    out.resize(cap, UInt8(0))
    # `readv` and not `read`: the standard library declares `read` with a signature of its own, and a second declaration of the
    # symbol does not compile. One `struct iovec` is two words, the buffer's address and its length.
    var vector = List[Int]()
    vector.append(Int(out.unsafe_ptr()))
    vector.append(cap)
    # FFI-BOUNDARY: readv(2) takes the descriptor, an array of one iovec and its count; the iovec and the buffer are `vector`'s
    # and `out`'s, used during the call only.
    # SAFETY: `out` holds `cap` bytes and `vector` the two words of one iovec over them, both alive for the synchronous call,
    # which keeps no pointer.
    var n = Int(external_call["readv", Int](fd, vector.unsafe_ptr(), Int32(1)))
    var err = Int(get_errno().value)
    out.resize(n if n > 0 else 0, UInt8(0))
    if n < 0:
        return -err
    return n
