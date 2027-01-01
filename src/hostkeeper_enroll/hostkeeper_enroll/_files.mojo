# =============================================================================
# _files.mojo -- the file layer of the pki directory: what store.rs does with
# `std::fs` and `rustix`, over hostkeeper_steps' file layer and komira's `libc`.
# =============================================================================
#
# This package declares no external call of its own (`hostkeeper_steps._sys` owns
# `fsync`, and everything else is komira's `libc`), so there is no FFI here.
#
#   * `write_durable`: a temporary file made with the file's mode, fsync, rename,
#     the fault of the tests, directory fsync (store.rs `write_durable`);
#   * the lock: `open_lock` (the file, mode 0600, never truncated) and
#     `take_lock` (`flock` exclusive and not waited for);
#   * `hard_link` (`fs::hard_link`) and `make_dir_0700` (`DirBuilder` at 0700);
#   * `exists` and `is_file` (`fs::exists`, `Path::is_file`: both follow a link),
#     `parent_of`, `parse_u64` (`str::parse::<u64>`);
#   * the same calls as `StoreError`s (`as_store`, `read_file_s`, ...) for the
#     store's methods that raise that.
#
# `cross` is the fault gate of the tests: a crossing is recorded and, where the
# gate says so, fails as `io::Error::other("<Fault> failed")`.
# =============================================================================

from libc.at_calls import MkdirAnswer, OpenFlags, at_cwd, mkdirat
from libc.fd_calls import FlockAnswer, FlockMode, flock_try
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat, LinkAnswer, link_create_only
from std.sys.info import CompilationTarget

from hostkeeper_steps._sys import (
    IoError,
    _from_sys,
    _from_text,
    _fsync,
    _open,
    _write_all,
    fsync_dir,
    join,
    lstat,
    read_file,
    real_path,
    rename,
    unlink_if_there,
)

from hostkeeper_enroll.store_types import Fault, FaultGate, StoreError, tmp_name


def cross(gate: Optional[FaultGate], fault: Fault) raises IoError:
    """The crossing of `fault`: recorded when there is a gate, and failed when the gate says so."""
    if gate:
        if gate.value().crossed(fault):
            raise IoError.other(fault.name() + " failed")


def write_durable(
    dir: String,
    name: String,
    bytes: Span[UInt8, _],
    mode: Int,
    gate: Optional[FaultGate],
    after_rename: Optional[Fault],
) raises IoError:
    """Writes `bytes` to `<dir>/<name>`: a temporary file created with `mode` (so a key is never readable by others, even
    for a moment), fsync, rename, `after_rename` crossed, directory fsync."""
    var tmp = join(dir, tmp_name(name))
    _ = unlink_if_there(tmp)
    var fd = _open(tmp, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, mode)
    _write_all(fd, bytes, tmp)
    _fsync(fd)
    _ = fd^
    rename(tmp, join(dir, name))
    if after_rename:
        cross(gate, after_rename.value())
    fsync_dir(dir)


def open_lock(path: String) raises IoError -> OwnedFd:
    """Opens the lock file `path` for writing, creating it with mode 0600, without truncating it."""
    return _open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE, 0o600)


def take_lock(fd: OwnedFd) raises StoreError:
    """Takes the exclusive `flock` on `fd` without waiting. Another holder is the error `Locked` with the system's
    `Resource temporarily unavailable (os error 11)` (on a Mac, 35); any other failure is `Locked` too, with komira's text."""
    var answer: FlockAnswer
    try:
        answer = flock_try(fd.raw(), FlockMode.EXCLUSIVE)
    except e:
        raise StoreError.locked(IoError.other(String(e)))
    if answer == FlockAnswer.HELD:
        comptime if CompilationTarget.is_macos():
            raise StoreError.locked(IoError.os(35))
        else:
            raise StoreError.locked(IoError.os(11))


def hard_link(source: String, destination: String) raises IoError:
    """Gives the file `source` the second name `destination`, which must not exist: `fs::hard_link`."""
    var answer: LinkAnswer
    try:
        answer = link_create_only(source, destination)
    except e:
        raise _from_text(String(e))
    if answer == LinkAnswer.EXISTS:
        raise IoError.os(17)


def make_dir_0700(path: String) raises IoError:
    """Makes the directory `path` at mode 0700 (less the umask), whose parent is there: `DirBuilder::mode(0o700).create`,
    which refuses a name that exists (`AlreadyExists`)."""
    var made: MkdirAnswer
    try:
        made = mkdirat(at_cwd(), path, 0o700)
    except e:
        raise _from_sys(e)
    if made == MkdirAnswer.EXISTS:
        raise IoError.os(17)


def exists(path: String) raises IoError -> Bool:
    """Whether anything is at `path`, a link followed: `fs::exists`. A dangling link is nothing; any failure but a missing
    path is an error."""
    try:
        _ = real_path(path)
        return True
    except e:
        if e.kind == IoError.NOT_FOUND:
            return False
        raise e.copy()


def is_file(path: String) -> Bool:
    """Whether `path` is a regular file, a link followed: `Path::is_file`, which is false for any failure."""
    try:
        var real = real_path(path)
        var found = lstat(real)
        return Bool(found) and found.value().kind == FileKind.REGULAR
    except:
        return False


def parent_of(path: String) -> String:
    """The directory part of `path`: `/` for a name at the root, `.` for a bare name."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=:cut])


def parse_u64(text: String) -> Optional[UInt64]:
    """What `str::parse::<u64>` reads: an optional `+`, then decimal digits that fit a u64; nothing else (no space)."""
    var bytes = text.as_bytes()
    var at = 0
    if len(bytes) > 0 and bytes[0] == UInt8(ord("+")):
        at = 1
    if at >= len(bytes):
        return Optional[UInt64]()
    var value = UInt64(0)
    for i in range(at, len(bytes)):
        var c = bytes[i]
        if c < UInt8(ord("0")) or c > UInt8(ord("9")):
            return Optional[UInt64]()
        var d = UInt64(c - UInt8(ord("0")))
        if value > (UInt64.max - d) // 10:
            return Optional[UInt64]()
        value = value * 10 + d
    return Optional[UInt64](value)


def as_store(e: IoError) -> StoreError:
    """An I/O error as the store's: `StoreError::Io`, which `#[from]` makes of `?`."""
    return StoreError.from_io(e)


def lstat_s(path: String) raises StoreError -> Optional[FileStat]:
    """`lstat` (a link described, not followed; a missing path is `None`), its failure a `StoreError`."""
    try:
        return lstat(path)
    except e:
        raise as_store(e)


def exists_s(path: String) raises StoreError -> Bool:
    """`exists`, its failure a `StoreError`."""
    try:
        return exists(path)
    except e:
        raise as_store(e)


def read_file_s(path: String) raises StoreError -> List[UInt8]:
    """`read_file`, its failure a `StoreError`."""
    try:
        return read_file(path)
    except e:
        raise as_store(e)


def fsync_dir_s(dir: String) raises StoreError:
    """`fsync_dir`, its failure a `StoreError`."""
    try:
        fsync_dir(dir)
    except e:
        raise as_store(e)


def sorted_ascending(var values: List[UInt64]) -> List[UInt64]:
    """`values`, smallest first: an insertion sort, for the handful of generations a pki directory holds."""
    for i in range(1, len(values)):
        var at = i
        while at > 0 and values[at - 1] > values[at]:
            var held = values[at]
            values[at] = values[at - 1]
            values[at - 1] = held
            at -= 1
    return values^
