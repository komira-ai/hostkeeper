# =============================================================================
# files.mojo -- a config file written only when it is absent.
# =============================================================================
#
# The port of crates/hostkeeper-bootstrap/src/files.rs: the rule of `hostkeeper_daemon::mac_config` (docs/design/mac-bootstrap.md, section
# 6), "a reinstall never changes a Mac's trust root".
#
# A file that is there as a regular file is kept as it is. Anything else at the path (a link, a directory) is refused and left. Otherwise a
# new temporary file in the same directory, with the file's mode and synced, is hard-linked to the path, which fails when the file appeared
# meanwhile (that file is kept), and the temporary file is removed, with no copy left behind on any failure.
#
# A private file (`write_private`, the update-account file) is written the same way with mode 0600, and one that is there is kept only when it
# is a regular file of the trusted owner with mode 0600 exactly, what the daemon's reader requires; any other file there is refused and left.
#
# Deviations from the Rust: the hook that runs between the temporary file and the link (`write_if_absent_with`) is a `Between` trait where the
# Rust takes a `&dyn Fn()`; `FileError` is one struct with a `kind` where the Rust has four variants.
#
# Not ported: nothing.
# =============================================================================

from libc.at_calls import OpenFlags
from libc.path_calls import FileKind, FileStat, LinkAnswer, link_create_only

from hostkeeper_install._sys import from_text, lstat, mkdir_p, open_path, fsync, unlink, write_fd
from hostkeeper_package._sys import getpid
from hostkeeper_steps._sys import IoError, join


struct Written(Equatable, ImplicitlyCopyable, Movable, Writable):
    """What `write_if_absent` did: `MADE` the file, or `KEPT` the file that was there, unchanged."""

    var _made: Bool

    comptime MADE = Written(True)
    comptime KEPT = Written(False)

    def __init__(out self, made: Bool):
        self._made = made

    def __eq__(self, other: Self) -> Bool:
        return self._made == other._made

    def __ne__(self, other: Self) -> Bool:
        return self._made != other._made

    def write_to(self, mut writer: Some[Writer]):
        if self._made:
            writer.write("Made")
        else:
            writer.write("Kept")


struct FileError(Copyable, Movable, Writable):
    """Why a file was not written."""

    comptime NOT_A_FILE: Int = 0
    """Something other than a regular file is at the path."""
    comptime WRITABLE: Int = 1
    """A file that is there is writable by its group or others, so it is not trusted as it is."""
    comptime NOT_PRIVATE: Int = 2
    """A private file that is there has another owner or another mode than 0600."""
    comptime IO: Int = 3
    """A call failed."""
    var kind: Int
    var path: String
    var uid: UInt32
    var mode: Int
    var owner: UInt32
    var io: Optional[IoError]

    def __init__(out self, kind: Int, path: String):
        self.kind = kind
        self.path = path.copy()
        self.uid = 0
        self.mode = 0
        self.owner = 0
        self.io = Optional[IoError]()

    @staticmethod
    def at(path: String, io: IoError) -> Self:
        """The error of a call that failed at `path`."""
        var out = Self(Self.IO, path)
        out.io = Optional[IoError](io.copy())
        return out^

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.NOT_A_FILE:
            writer.write(self.path, " is there but is not a regular file; it is not replaced")
        elif self.kind == Self.WRITABLE:
            writer.write(self.path, " is writable by its group or others; it is not trusted")
        elif self.kind == Self.NOT_PRIVATE:
            writer.write(
                self.path,
                " is owned by uid ",
                self.uid,
                " with mode ",
                _octal4(self.mode),
                ", not by uid ",
                self.owner,
                " with mode 0600; it is not replaced",
            )
        else:
            writer.write(self.path, ": ", self.io.value())


def _octal4(mode: Int) -> String:
    """`mode` in octal, at least four digits: `{:04o}`."""
    var digits = String()
    var n = mode
    while n > 0:
        var prefixed = String(chr(ord("0") + n % 8)) + digits
        digits = prefixed^
        n //= 8
    while digits.byte_length() < 4:
        var prefixed = "0" + digits
        digits = prefixed^
    return digits^


trait Between:
    """What runs after the temporary file is written and before it is linked to the path, where a file can appear."""

    def between(self):
        ...


struct _Nothing(Between):
    def __init__(out self):
        pass

    def between(self):
        pass


def _existing(path: String) raises FileError -> Optional[Written]:
    """What is at `path`: nothing, or `KEPT` for a regular file."""
    var stat: Optional[FileStat]
    try:
        stat = lstat(path)
    except e:
        raise FileError.at(path, e)
    if not stat:
        return Optional[Written]()
    var found = stat.value()
    if found.kind == FileKind.REGULAR and found.mode & 0o022 != 0:
        raise FileError(FileError.WRITABLE, path)
    if found.kind == FileKind.REGULAR:
        return Optional[Written](Written.KEPT)
    raise FileError(FileError.NOT_A_FILE, path)


def write_if_absent(path: String, text: String, mode: Int) raises FileError -> Written:
    """Writes `text` to `path` with `mode` unless a regular file is there."""
    return write_if_absent_with(path, text, mode, _Nothing())


def write_private(path: String, text: String, owner: UInt32) raises FileError -> Written:
    """Writes `text` to `path` with mode 0600 unless a regular file is there; one that is there must be owned by `owner` with mode 0600, or it
    is refused and left."""
    var stat = Optional[FileStat]()
    try:
        stat = lstat(path)
    except:
        pass
    if stat:
        var found = stat.value()
        if found.kind == FileKind.REGULAR and (found.uid != owner or found.mode != 0o600):
            var error = FileError(FileError.NOT_PRIVATE, path)
            error.uid = found.uid
            error.mode = found.mode
            error.owner = owner
            raise error^
    return write_if_absent(path, text, 0o600)


def _remove(path: String):
    """Removes `path`, whether or not it is there."""
    try:
        unlink(path)
    except:
        pass


def _parent_and_name(path: String) -> Tuple[String, String]:
    """The directory and the name of `path`: `Path::parent` and `file_name`, `.` for a bare name."""
    var cut = path.rfind("/").or_else(-1)
    var parent = String(path[byte=:cut]) if cut > 0 else (String("/") if cut == 0 else String("."))
    return (parent^, String(path[byte = cut + 1 :]))


def _make(temporary: String, text: String, mode: Int) raises IoError:
    var fd = open_path(temporary, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE, mode)
    write_fd(fd, text.as_bytes(), temporary)
    fsync(fd)


def write_if_absent_with[
    B: Between
](path: String, text: String, mode: Int, between: B) raises FileError -> Written:
    """`write_if_absent`, with `between` run after the temporary file is written and before it is linked to `path`, where a file can appear."""
    var there = _existing(path)
    if there:
        return there.value()
    var parts = _parent_and_name(path)
    try:
        mkdir_p(parts[0], 0o755)
    except e:
        raise FileError.at(parts[0], e)
    var temporary = join(parts[0], "." + parts[1] + ".bootstrap-" + String(getpid()))
    _remove(temporary)
    try:
        _make(temporary, text, mode)
    except e:
        _remove(temporary)
        raise FileError.at(temporary, e)
    between.between()
    var answer = LinkAnswer.LINKED
    try:
        answer = link_create_only(temporary, path)
    except e:
        _remove(temporary)
        raise FileError.at(path, from_text(String(e)))
    _remove(temporary)
    if answer == LinkAnswer.LINKED:
        return Written.MADE
    var now = _existing(path)
    if now:
        return now.value()
    return Written.KEPT
