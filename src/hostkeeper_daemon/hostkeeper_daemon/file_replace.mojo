# =============================================================================
# file_replace.mojo -- a file made to hold given bytes, at mode 0644 and a given owner, by renaming a new file over it.
# =============================================================================
#
# The port of `replace` of crates/hostkeeper-daemon/src/mac_files.rs (with `Rendered`, `Replace` and the temporary file's name),
# which the Mac's files (step H29) and the facts file (`facts_file`) both write through. The Mac's code is H29's; the part that is
# no Mac's is here, and H29 imports it.
#
# `replace(target, bytes, owner, temporary)` makes `target` hold `bytes`, owned by `owner` with mode 0644: a target that is
# already a regular file of that owner and mode with those bytes is left alone (`Rendered.UNCHANGED`); something that is not a
# regular file (a link, a directory) is refused and left as it is (`Replace.NOT_A_FILE`); otherwise a new file
# `.<temporary>.<pid>.tmp` in the target's directory (made, mode 0755, when missing) is written, synced and renamed over the
# target, and the directory is synced. A temporary file of the same name an earlier run left is removed first, and none is left on
# any error.
#
# Deviations from the Rust:
#   * Rust never changes a mode after creating the file, so its 0644 is the mode less the umask. Here the temporary file is
#     `fchmod`ed to 0644 and a directory made for the target to 0755 after it is made, so the result is the same under any umask
#     (a file of the wrong mode is replaced, and would be again if the umask had cut the new one).
#   * The file's data is flushed with komira's `fdatasync` where Rust has `sync_all` (komira has no `fsync` of a file).
#   * `Rendered` and `Replace` are structs with a `kind` and `comptime` constants, as the other enums are.
# =============================================================================

from libc.path_calls import FileKind, FileStat

from hostkeeper_steps._sys import IoError, _fchmod, chmod, fsync_dir, join, lstat, read_file, rename, unlink_if_there

from hostkeeper_daemon._sys import create_new_private, getpid, mkdir_mode, stat_follow, sync_fd, write_all_fd

comptime FILE_MODE: Int = 0o644
"""The mode the file is made with."""
comptime DIR_MODE: Int = 0o755
"""The mode a directory made for it is made with."""


struct Rendered(Copyable, Equatable, Movable):
    """What `replace` did."""

    comptime ABSENT: Int = 0
    """There is no source file; the target is as it was (the Mac's managed preferences use it; `replace` itself never answers it)."""
    comptime UNCHANGED: Int = 1
    """The target holds the bytes already and was not written."""
    comptime WRITTEN: Int = 2
    """The target was made or replaced."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind


struct Replace(Copyable, Equatable, Movable, Writable):
    """Why `replace` stopped."""

    comptime NOT_A_FILE: Int = 0
    """Something other than a regular file is at the path."""
    comptime IO: Int = 1
    """A filesystem call failed."""

    var kind: Int
    var error: IoError
    """`IO`: the failure; for `NOT_A_FILE` a placeholder."""

    def __init__(out self, kind: Int, var error: IoError):
        self.kind = kind
        self.error = error^

    @staticmethod
    def not_a_file() -> Self:
        """Something other than a regular file is at the target."""
        return Self(Self.NOT_A_FILE, IoError.other(String()))

    @staticmethod
    def io(error: IoError) -> Self:
        """A filesystem call failed with `error`."""
        return Self(Self.IO, error.copy())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and (self.kind == Self.NOT_A_FILE or self.error == other.error)

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_FILE:
            writer.write("something other than a file is at its path")
        else:
            writer.write(self.error)


def _parent(path: String) -> String:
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


def _make_dirs(path: String) raises IoError:
    """Makes `path` and the directories above it that are missing, each at `DIR_MODE` whatever the umask: `DirBuilder` with
    `recursive` and `mode(0o755)`."""
    var found = stat_follow(path)
    if found:
        if found.value().kind == FileKind.DIRECTORY:
            return
        raise IoError.os(17)
    var parent = _parent(path)
    if parent != path and parent != "." and parent != "/":
        _make_dirs(parent)
    if mkdir_mode(path, DIR_MODE):
        chmod(path, DIR_MODE)
        return
    var now = stat_follow(path)
    if not now or now.value().kind != FileKind.DIRECTORY:
        raise IoError.os(17)


def _write_new(path: String, bytes: Span[UInt8, _]) raises IoError:
    """Makes the file `path`, which must not exist, at mode 0644, writes `bytes` to it and flushes it."""
    var fd = create_new_private(path)
    _fchmod(fd, FILE_MODE)
    write_all_fd(fd, bytes)
    sync_fd(fd)


def _same(a: List[UInt8], b: Span[UInt8, _]) -> Bool:
    if len(a) != len(b):
        return False
    for i in range(len(a)):
        if a[i] != b[i]:
            return False
    return True


def replace(target: String, bytes: Span[UInt8, _], owner: UInt32, temporary: String) raises Replace -> Rendered:
    """Makes `target` hold `bytes`, owned by `owner` with mode 0644, through a temporary file in its directory named after
    `temporary` and the process (`.<temporary>.<pid>.tmp`); see the file header."""
    var done: Optional[Rendered]
    try:
        done = _replace(target, bytes, owner, temporary)
    except e:
        raise Replace.io(e)
    if not done:
        raise Replace.not_a_file()
    return done.value().copy()


def _replace(target: String, bytes: Span[UInt8, _], owner: UInt32, temporary: String) raises IoError -> Optional[Rendered]:
    """`replace`, a filesystem failure being the error and something that is not a file at `target` the answer `None`."""
    var found = lstat(target)
    if found:
        var meta = found.value()
        if meta.kind != FileKind.REGULAR:
            return None
        if meta.uid == owner and meta.mode == FILE_MODE:
            if _same(read_file(target), bytes):
                return Optional[Rendered](Rendered(Rendered.UNCHANGED))
    var parent = _parent(target)
    _make_dirs(parent)
    var path = join(parent, "." + temporary + "." + String(getpid()) + ".tmp")
    _ = unlink_if_there(path)
    try:
        _write_new(path, bytes)
        rename(path, target)
    except e:
        try:
            _ = unlink_if_there(path)
        except:
            pass
        raise e.copy()
    fsync_dir(parent)
    return Optional[Rendered](Rendered(Rendered.WRITTEN))
