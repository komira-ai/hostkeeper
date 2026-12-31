# =============================================================================
# repository_swap.mojo -- the file-level helpers of the mirror and of the repository push: remove, exchange, swap,
# durable new files and directories, and the rule of a path under a prefix.
# =============================================================================
#
# The port of `remove_path`, `write_file`, `sync_dir`, `swap` and `exchange` of crates/hostkeeper-daemon/src/
# repository_push.rs and of `under`, `make_dir` and `make_dirs` of src/mirror.rs, which the two modules share here.
#
# Deviations from the Rust:
#   * `exchange` is NOT atomic. Rust calls `renameat2(RENAME_EXCHANGE)`, which komira has not and this package cannot add
#     (no FFI). It is three renames through the sibling `<b>.exchange`: `b` goes to `<b>.exchange`, `a` to `b`, then
#     `<b>.exchange` to `a`. For the moment between the first and the second rename `b` is absent; a failed step is undone
#     as far as it can be and its error returned. A leftover `<b>.exchange` of a crash is removed by the next exchange.
#   * `remove_path` on a directory removes the entries below it one by one and then the directory, as `fs::remove_dir_all`
#     does: a directory no one may write is an error (EACCES), it is not made writable first.
#   * `write_file` takes the mode where Rust has the module constant `FILE_MODE`; `make_dir` takes `DIR_MODE` likewise.
#     `make_dirs(path, mode)` makes every missing directory of `path` from its top, where Rust's
#     `make_dirs(base, relative)` makes the segments of `relative` below a `base` that is there; a caller passes
#     `base + "/" + relative`, and a segment of `base` that is there is left as it is.
#   * A file is synced with `fdatasync` (komira has no `fsync`).
# =============================================================================

from libc.at_calls import OpenFlags, at_cwd, openat, unlinkat
from libc.file_calls import fchmod
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, fsync_dir, list_names, lstat, rename, unlink

from hostkeeper_daemon._sys import mkdir_mode, stat_follow, sync_fd, write_all_fd

comptime _MAX_UNDER_BYTES: Int = 1024
"""The most bytes of a path `under` accepts."""

comptime _EXCHANGE_SUFFIX = ".exchange"
"""What `exchange` appends to the name it parks the second path under."""


def remove_path(path: String) raises IoError:
    """Removes what is at `path`, a directory with what it holds or any other file. Nothing there is an error (`NotFound`),
    which a caller that does not care ignores."""
    var found = lstat(path)
    if not found:
        raise IoError.os(2)
    if found.value().kind == FileKind.DIRECTORY:
        _remove_all(path)
        return
    unlink(path)


def _remove_all(path: String) raises IoError:
    """`fs::remove_dir_all` of the directory `path`: its entries, each by `remove_path`, then the directory."""
    for name in list_names(path):
        remove_path(path + "/" + name)
    try:
        unlinkat(at_cwd(), path, True)
    except e:
        raise IoError.os(Int(e.code))


def sync_dir(path: String) raises IoError:
    """Syncs the directory `path`."""
    fsync_dir(path)


def write_file(path: String, bytes: Span[UInt8, _], mode: Int) raises IoError:
    """Writes `bytes` to a new file at `path`, `mode` whatever the umask, and syncs it. A file already there is an error."""
    var fd: OwnedFd
    try:
        fd = openat(at_cwd(), path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, mode)
        fchmod(fd.raw(), mode)
    except e:
        raise IoError.os(Int(e.code))
    if len(bytes) > 0:
        write_all_fd(fd, bytes)
    sync_fd(fd)


def _parent_of(path: String) -> Optional[String]:
    """The directory above `path` (`Path::parent`); none for a path that has none (the root, or a name with no `/`)."""
    var trimmed = path
    while trimmed.byte_length() > 1 and trimmed.endswith("/"):
        var shorter = String(trimmed[byte = : trimmed.byte_length() - 1])
        trimmed = shorter^
    var cut = trimmed.rfind("/").or_else(-1)
    if cut < 0 or trimmed == "/":
        return Optional[String]()
    if cut == 0:
        return Optional[String](String("/"))
    return Optional[String](String(trimmed[byte=:cut]))


def _undo(steps: List[String]):
    """Renames, in order, each `steps[2k]` to `steps[2k + 1]`, as far as it can: the first rename that fails ends the undo, and its
    error is dropped (the error of the exchange step that made the undo needed is the one returned)."""
    try:
        for i in range(0, len(steps), 2):
            rename(steps[i], steps[i + 1])
    except:
        pass


def exchange(a: String, b: String) raises IoError:
    """Puts `a` where `b` is and `b` where `a` is (both must exist), through the name `<b>.exchange`: `b` moves there, `a`
    moves to `b`, and what was at `<b>.exchange` moves to `a`. Not atomic: `b` is absent between the first and second
    rename. A step that fails is undone as far as it can be, and its error is the one returned."""
    var parked = b + _EXCHANGE_SUFFIX
    try:
        remove_path(parked)
    except:
        pass
    rename(b, parked)
    try:
        rename(a, b)
    except e:
        var steps = List[String]()
        steps.append(parked)
        steps.append(b)
        _undo(steps)
        raise e.copy()
    try:
        rename(parked, a)
    except e:
        var steps = List[String]()
        steps.append(b)
        steps.append(a)
        steps.append(parked)
        steps.append(b)
        _undo(steps)
        raise e.copy()


def swap(staged: String, live: String) raises IoError:
    """Puts the staged directory at `live`: a rename when nothing is there, else an exchange, after which the old directory
    is at the staging path and is removed. The swap is done by then, so the removal and the sync of the parent that makes it
    durable are not errors of it: a leftover is removed by the next set."""
    # A live path that cannot be looked at is taken for absent: the rename says why when it is not.
    var present = True
    try:
        present = Bool(lstat(live))
    except:
        present = False
    if not present:
        rename(staged, live)
    else:
        exchange(staged, live)
        try:
            remove_path(staged)
        except:
            pass
    var parent = _parent_of(live)
    if parent:
        try:
            sync_dir(parent.value())
        except:
            pass


def make_dir(path: String, mode: Int) raises IoError:
    """Makes the directory `path` (its parent is there) at `mode` whatever the umask; one that is there is left as it is. Something
    else at `path` is an error (`AlreadyExists`)."""
    if mkdir_mode(path, mode):
        chmod(path, mode)
        return
    var found = stat_follow(path)
    if found and found.value().kind == FileKind.DIRECTORY:
        return
    raise IoError.os(17)


def make_dirs(path: String, mode: Int) raises IoError:
    """Makes every directory of `path` that is missing, from the top, each at `mode` by `make_dir`; one that is there is
    left as it is."""
    var made = String()
    if path.startswith("/"):
        made = String("/")
    var segments = path.split("/")
    for i in range(len(segments)):
        var segment = String(segments[i])
        if segment == "":
            continue
        if made == "" or made == "/":
            made += segment
        else:
            made += "/" + segment
        var found = stat_follow(made)
        if found and found.value().kind == FileKind.DIRECTORY:
            continue
        make_dir(made, mode)


def _is_graphic(b: UInt8) -> Bool:
    """Whether `b` is printable ASCII other than space (`u8::is_ascii_graphic`)."""
    return b >= 0x21 and b <= 0x7E


def under(path: String, prefix: String) -> Bool:
    """Whether `path` starts with `prefix` and is a plain relative path: at most 1024 bytes, segments of printable ASCII with
    no `%`, none empty, `.` or `..`."""
    if not path.startswith(prefix) or path.byte_length() > _MAX_UNDER_BYTES:
        return False
    var segment_start = 0
    var bytes = path.as_bytes()
    var n = len(bytes)
    var i = 0
    while i <= n:
        if i == n or bytes[i] == UInt8(ord("/")):
            var length = i - segment_start
            if length == 0:
                return False
            if length == 1 and bytes[segment_start] == UInt8(ord(".")):
                return False
            if length == 2 and bytes[segment_start] == UInt8(ord(".")) and bytes[segment_start + 1] == UInt8(ord(".")):
                return False
            segment_start = i + 1
        else:
            if not _is_graphic(bytes[i]) or bytes[i] == UInt8(ord("%")):
                return False
        i += 1
    return True
