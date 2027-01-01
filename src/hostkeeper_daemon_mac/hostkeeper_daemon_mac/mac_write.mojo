# =============================================================================
# mac_write.mojo -- how the Mac's start writes a file it renders from managed preferences.
# =============================================================================
#
# The port of `write_new` (and its `Temporary`) of crates/hostkeeper-daemon/src/mac_config.rs and of `replace` of
# crates/hostkeeper-daemon/src/mac_files.rs.
#
#   * `write_new` writes a file only when none is there: a temporary file in the file's directory (made 0755 when it is not
#     there), mode 0600, written and synced, hard-linked to the path, which fails when a file appeared meanwhile (that file is
#     kept), and removed; the directory is synced. No copy is left behind on any failure.
#   * `replace` writes a file with mode 0644 and the bytes it is given: a file there that is the same bytes, of the owner, mode 0644,
#     is untouched; another regular file is replaced by renaming a synced temporary file over it; a link or a directory is refused.
#
# Deviations from the Rust:
#   * The hook that runs between the temporary file and the link (`mac_config_with`'s `between`) is a `Between` trait.
#   * A temporary file is given its mode by `fchmod` after it is made, so the umask does not change it.
#   * The error of `replace` is `ReplaceError`, a struct with a `not_a_file` flag and the `IoError`.
# Not ported: nothing.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind, FileStat, LinkAnswer, link_create_only

from hostkeeper_install._sys import chmod_fd, from_text, fsync, fsync_path, lstat, mkdir_p, open_path, read_file, unlink, write_fd
from hostkeeper_package._sys import getpid
from hostkeeper_steps._sys import IoError, join, rename


struct Configured(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `write_new` did: `WRITTEN` the file, or found one `KEPT` that appeared meanwhile."""

    comptime WRITTEN = Configured(True)
    comptime KEPT = Configured(False)

    var written: Bool

    def __init__(out self, written: Bool):
        self.written = written

    def __eq__(self, other: Self) -> Bool:
        return self.written == other.written

    def __ne__(self, other: Self) -> Bool:
        return self.written != other.written

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Written" if self.written else "Kept")


struct Rendered(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `replace` did, and what a render of a managed domain came to."""

    comptime ABSENT = Rendered(0)
    """The managed file is not there: nothing changed."""
    comptime UNCHANGED = Rendered(1)
    """The target is as it should be: nothing changed."""
    comptime WRITTEN = Rendered(2)
    """The target was written."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == 0:
            writer.write("Absent")
        elif self.kind == 1:
            writer.write("Unchanged")
        else:
            writer.write("Written")


trait Between(Copyable, Deinitable, Movable):
    """What runs after the temporary file is written and before it is linked, where a file can appear."""

    def between(self):
        ...


struct NoBetween(Between, Copyable, Movable):
    """Nothing."""

    def __init__(out self):
        pass

    def between(self):
        pass


struct ReplaceError(Copyable, Movable, Writable):
    """Why `replace` did not write."""

    var not_a_file: Bool
    """A link or a directory is at the target."""
    var io: Optional[IoError]

    def __init__(out self, not_a_file: Bool, var io: Optional[IoError]):
        self.not_a_file = not_a_file
        self.io = io^

    def write_to(self, mut writer: Some[Writer]):
        if self.not_a_file:
            writer.write("not a regular file")
        else:
            writer.write(self.io.value())


def parent_and_name(path: String) -> Tuple[String, String]:
    """The directory and the name of `path`: `.` for a bare name."""
    var cut = path.rfind("/").or_else(-1)
    var parent = String(path[byte=:cut]) if cut > 0 else (String("/") if cut == 0 else String("."))
    return (parent^, String(path[byte = cut + 1 :]))


def _remove(path: String):
    """Removes `path`, whether or not it is there."""
    try:
        unlink(path)
    except:
        pass


def _make(path: String, bytes: Span[UInt8, _], mode: Int) raises IoError:
    """A new file at `path` with `mode`, holding `bytes`, synced."""
    var fd = open_path(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, mode)
    chmod_fd(fd, mode)
    write_fd(fd, bytes, path)
    fsync(fd)


def write_new[B: Between](config: String, text: String, between: B) raises IoError -> Configured:
    """Writes `text` to `config` unless a file is there by the time it is linked: a temporary file in the directory, linked to the
    path (which fails when a file appeared; that one is kept), then removed, the directory synced."""
    var parts = parent_and_name(config)
    mkdir_p(parts[0], 0o755)
    var temporary = join(parts[0], ".hostkeeper-mac-config." + String(getpid()) + ".tmp")
    try:
        _make(temporary, text.as_bytes(), 0o600)
        between.between()
    except e:
        _remove(temporary)
        raise e^
    var answer = LinkAnswer.LINKED
    try:
        answer = link_create_only(temporary, config)
    except e:
        _remove(temporary)
        raise from_text(String(e))
    _remove(temporary)
    fsync_path(parts[0])
    if answer == LinkAnswer.LINKED:
        return Configured.WRITTEN
    return Configured.KEPT


def _same(left: List[UInt8], right: Span[UInt8, _]) -> Bool:
    if len(left) != len(right):
        return False
    for i in range(len(left)):
        if left[i] != right[i]:
            return False
    return True


def replace(target: String, bytes: Span[UInt8, _], owner: UInt32, temporary: String) raises ReplaceError -> Rendered:
    """Makes `target` a regular file of mode 0644 holding `bytes`, owned by `owner`: untouched when it is that already, else a
    temporary file named after `temporary` renamed over it."""
    var found: Optional[FileStat]
    var same = False
    try:
        found = lstat(target)
        if found and found.value().kind == FileKind.REGULAR:
            var sound = found.value().uid == owner and found.value().mode == 0o644
            same = sound and _same(read_file(target), bytes)
    except e:
        raise ReplaceError(False, Optional[IoError](e^))
    if found and found.value().kind != FileKind.REGULAR:
        raise ReplaceError(True, Optional[IoError]())
    if same:
        return Rendered.UNCHANGED
    var parts = parent_and_name(target)
    var path = join(parts[0], "." + temporary + "." + String(getpid()) + ".tmp")
    try:
        mkdir_p(parts[0], 0o755)
        _remove(path)
        _make(path, bytes, 0o644)
        rename(path, target)
        fsync_path(parts[0])
    except e:
        _remove(path)
        raise ReplaceError(False, Optional[IoError](e^))
    return Rendered.WRITTEN
