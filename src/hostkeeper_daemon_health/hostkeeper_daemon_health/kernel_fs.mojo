# =============================================================================
# kernel_fs.mojo -- the questions the kernel readers ask of the file system: what is at a path (links followed), when it was
# written, the names in a directory.
# =============================================================================
#
# Not a port of one Rust file: `Path::is_dir`, `Path::is_file`, `fs::metadata(..).modified()` and the `listed` of
# crates/hostkeeper-daemon/src/kernel_sources.rs, over komira's `libc` and `hostkeeper_steps._sys`.
#
# Deviations from the Rust:
#   * A path is looked at by opening it (without waiting for a writer) and reading the facts of what is open, so a path that
#     cannot be opened for reading answers as one that is not there; Rust's `metadata` needs no read access. The kernel's
#     files this reads are readable by the daemon, which runs as root.
#   * `mtime_secs` is 0 for a time before the epoch (Rust: `duration_since` fails and the time is 0).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind, FileStat
from libc.sys_error import SysError

from hostkeeper_steps._sys import IoError, list_names


def is_dir(path: String) -> Bool:
    """Whether `path` is a directory, or a link to one: `Path::is_dir`."""
    try:
        _ = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.DIRECTORY)
        return True
    except:
        return False


def _stat_open(fd: OwnedFd) raises SysError -> FileStat:
    """The facts of the file open as `fd`; the descriptor stays open until the answer is made."""
    return fstat(fd.raw())


def stat_of(path: String) -> Optional[FileStat]:
    """The facts of what `path` names, a link followed: `fs::metadata(path).ok()`."""
    try:
        var fd = openat(at_cwd(), path, OpenFlags.READ_ONLY | OpenFlags.NONBLOCK)
        return Optional[FileStat](_stat_open(fd))
    except:
        return Optional[FileStat]()


def is_file(path: String) -> Bool:
    """Whether `path` is a regular file, or a link to one: `Path::is_file`."""
    var facts = stat_of(path)
    return Bool(facts) and facts.value().kind == FileKind.REGULAR


def mtime_secs(path: String) -> UInt64:
    """The modification time of `path`, Unix seconds; 0 when it cannot be read."""
    var facts = stat_of(path)
    if not facts or facts.value().mtime_ns < 0:
        return 0
    return UInt64(facts.value().mtime_ns) // 1_000_000_000


def listed(dir: String) raises IoError -> List[String]:
    """The names in `dir`, sorted; none when it is not there."""
    try:
        return list_names(dir)
    except e:
        if e.kind == IoError.NOT_FOUND:
            return List[String]()
        raise e.copy()
