# =============================================================================
# serial_baseline_files.mojo -- a file made to hold given bytes, at mode 0644 and a given owner, by renaming a new file over it.
# =============================================================================
#
# The port of `replace` of crates/hostkeeper-daemon/src/mac_files.rs, the part the serial console baseline writes its two files
# with. The Mac's own files are written by `hostkeeper_daemon_mac.mac_files`, and the daemon's copy of this function is
# `hostkeeper_daemon.file_replace` (step H20), both in packages above this one, which this one must not import: this is the few
# lines the baseline needs, kept here so the package stands below them.
#
# `replace(target, bytes, owner, temporary)` makes `target` hold `bytes`, owned by `owner` with mode 0644: a target that is
# already a regular file of that owner and mode with those bytes is left alone (`False`); something that is not a regular file (a
# link, a directory) is refused and left as it is; otherwise a new file `.<temporary>.<pid>.tmp` in the target's directory (made
# when missing) is written, synced and renamed over the target, and the directory is synced. A temporary file of the same name an
# earlier run left is removed first (a failure of that removal fails the write), and none is left when the write or the rename
# fails (a failure of that removal is ignored, and the write's own error is the one raised).
#
# Deviations from the Rust:
#   * `Rendered` and `Replace` are gone: the answer is a `Bool` (written), and both of Rust's failures (a filesystem call, and
#     something that is not a file at the target) are an `IoError`, the second with the text `something other than a file is at
#     its path`. The baseline only says that the write failed.
#   * The temporary file is `fchmod`ed to 0644 after it is made, so the result is the same under any umask. A directory made for
#     the target is made at 0777 less the umask (`hostkeeper_steps._sys.mkdir_p`), where Rust makes it 0755 less the umask.
#   * The file's data is flushed with `fsync` of `hostkeeper_steps._sys`, as Rust's `sync_all`.
#   * The pid of the temporary file's name is read, on Linux, from the link `/proc/self` (komira has no `getpid`, and this package
#     makes no FFI); 0 when the link cannot be read. A Mac has no `/proc`: its pid is `hostkeeper_package._sys.getpid`, as in
#     `hostkeeper_daemon._sys.getpid`.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind
from std.sys.info import CompilationTarget

from hostkeeper_package._sys import getpid as package_getpid
from hostkeeper_steps._sys import (
    IoError,
    _fchmod,
    _fsync,
    _open,
    _write_all,
    fsync_dir,
    join,
    lstat,
    mkdir_p,
    read_file,
    readlink,
    rename,
    unlink_if_there,
)

comptime FILE_MODE: Int = 0o644
"""The mode the file is made with."""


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


def process_id() -> Int:
    """This process's id: on Linux the number the link `/proc/self` names, 0 when it cannot be read; on a Mac, which has no `/proc`,
    `hostkeeper_package._sys.getpid`."""
    comptime if CompilationTarget.is_macos():
        return package_getpid()
    else:
        return pid_named_by("/proc/self")


def parent_of(path: String) -> String:
    """The directory `path` is in: `Path::parent`, with an empty one (a bare file name) made `.`."""
    var bytes = path.as_bytes()
    var end = len(bytes)
    while end > 1 and bytes[end - 1] == UInt8(ord("/")):
        end -= 1
    var at = end - 1
    while at >= 0 and bytes[at] != UInt8(ord("/")):
        at -= 1
    if at < 0:
        return "."
    if at == 0:
        return "/"
    return String(path[byte=:at])


def _same(a: List[UInt8], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def _write_new(path: String, bytes: Span[UInt8, _]) raises IoError:
    """Makes the file `path`, which must not exist, at mode 0644, writes `bytes` to it and flushes it."""
    var fd = _open(
        path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE | OpenFlags.NO_FOLLOW, FILE_MODE
    )
    _fchmod(fd, FILE_MODE)
    _write_all(fd, bytes, path)
    _fsync(fd)


def replace(target: String, bytes: Span[UInt8, _], owner: UInt32, temporary: String) raises IoError -> Bool:
    """Makes `target` hold `bytes`, owned by `owner` with mode 0644, through a temporary file in its directory named after
    `temporary` and the process (`.<temporary>.<pid>.tmp`); `True` when it was written, `False` when it held them already."""
    var found = lstat(target)
    if found:
        var meta = found.value()
        if meta.kind != FileKind.REGULAR:
            raise IoError.other("something other than a file is at its path")
        if meta.uid == owner and meta.mode == FILE_MODE and _same(read_file(target), bytes):
            return False
    var parent = parent_of(target)
    mkdir_p(parent)
    var path = join(parent, "." + temporary + "." + String(process_id()) + ".tmp")
    _ = unlink_if_there(path)
    try:
        _write_new(path, bytes)
        rename(path, target)
    except e:
        try:
            _ = unlink_if_there(path)
        except:
            pass  # the removal is a courtesy, as Rust's `let _ = remove_file`: the write's own error is the one to give
        raise e.copy()
    fsync_dir(parent)
    return True
