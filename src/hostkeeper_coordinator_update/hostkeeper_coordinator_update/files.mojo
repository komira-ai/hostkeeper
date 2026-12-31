# =============================================================================
# files.mojo -- the file operations of the updater and of `db-backup`, each
# failing with the operation it was.
# =============================================================================
#
# The port of what crates/xtask/src/coordinator_update and db_backup.rs do
# with `std::fs`, and of `file_sha256` of crates/xtask/src/release/files.rs.
# Each failure is an `IoError` that writes `<what>: <why>`, as xtask's
# `release::Error::Io` does; `why` is the text Mojo's standard library or
# komira gives, where Rust gives its `io::Error` text.
# =============================================================================

from std.os import listdir, lstat, mkdir, remove, rmdir, stat
from std.os.path import exists, isdir, islink, realpath

from crypto import Sha256, hex_lower_array_32
from libc.posix_io import RawWriteFd, fsync_dir, fsync_path

from hostkeeper_coordinator_update._posix import chmod_path, rename_path

comptime _HASH_CHUNK_BYTES: Int = 1 << 16
"""How many bytes a streaming hash reads at a time."""

comptime S_IFMT: Int = 0o170000
"""The file-type bits of a mode."""
comptime S_IFDIR: Int = 0o040000
"""The file type of a directory."""
comptime S_IFREG: Int = 0o100000
"""The file type of a regular file."""


struct IoError(Copyable, Equatable, Movable, Writable):
    """A file operation that failed: what it was and why."""

    var what: String
    """The operation (`read <path>`, `make <dir>`)."""
    var why: String
    """Why it failed."""

    def __init__(out self, what: String, why: String):
        self.what = what.copy()
        self.why = why.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.what == other.what and self.why == other.why

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.what, ": ", self.why)


@fieldwise_init
struct Meta(Copyable, Movable):
    """What `lstat` or `stat` says of a path."""

    var mode: Int
    """The whole `st_mode`: the type bits and the permission bits."""
    var uid: Int
    """The owner."""
    var size: Int
    """The size in bytes."""

    def is_dir(self) -> Bool:
        return (self.mode & S_IFMT) == S_IFDIR

    def is_file(self) -> Bool:
        return (self.mode & S_IFMT) == S_IFREG

    def permissions(self) -> Int:
        """The permission bits, `mode & 0o7777`."""
        return self.mode & 0o7777


def link_meta(path: String) raises IoError -> Meta:
    """`lstat` of `path`: a link is described, not followed."""
    try:
        var s = lstat(path)
        return Meta(Int(s.st_mode), Int(s.st_uid), Int(s.st_size))
    except e:
        raise IoError(path, String(e))


def meta(path: String) raises IoError -> Meta:
    """`stat` of `path`: a link is followed."""
    try:
        var s = stat(path)
        return Meta(Int(s.st_mode), Int(s.st_uid), Int(s.st_size))
    except e:
        raise IoError(path, String(e))


def is_dir(path: String) -> Bool:
    """Whether `path` is a directory, a link to one included."""
    return isdir(path)


def path_exists(path: String) -> Bool:
    """Whether something is at `path` (a link to nothing is not)."""
    return exists(path)


def join(dir: String, name: String) -> String:
    """`<dir>/<name>`."""
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def read_bytes(path: String) raises IoError -> List[UInt8]:
    """The bytes of the file `path`; the error names `read <path>`."""
    try:
        with open(path, "r") as f:
            return f.read_bytes()
    except e:
        raise IoError("read " + path, String(e))


def read_text(path: String) raises IoError -> String:
    """The text of the file `path`; the error names `read <path>`."""
    try:
        with open(path, "r") as f:
            return f.read()
    except e:
        raise IoError("read " + path, String(e))


def write_new(path: String, data: Span[UInt8, _], what: String) raises IoError:
    """Writes `data` to the new file `path`, which must not exist; the error
    names `what`."""
    try:
        var fd = RawWriteFd.open_create_exclusive(path)
        fd.write_bytes(data)
        fd.close()
    except e:
        raise IoError(what, String(e))


def write_private(path: String, data: Span[UInt8, _], what: String) raises IoError:
    """Writes `data` to the new file `path` with mode 0600: the file is made
    empty, made owner-only, and only then written, so its bytes are never
    readable by another user. The error names `what`."""
    try:
        var fd = RawWriteFd.open_create_exclusive(path)
        chmod_path(path, 0o600)
        fd.write_bytes(data)
        fd.close()
    except e:
        raise IoError(what, String(e))


def create_private(path: String, what: String) raises IoError:
    """Makes the new empty file `path` with mode 0600; it must not exist. The
    error names `what`."""
    try:
        var fd = RawWriteFd.open_create_exclusive(path)
        chmod_path(path, 0o600)
        fd.close()
    except e:
        raise IoError(what, String(e))


def write_file(path: String, text: String, what: String) raises IoError:
    """Writes `text` to `path`, replacing what is there; the error names
    `what`."""
    try:
        with open(path, "w") as f:
            f.write(text)
    except e:
        raise IoError(what, String(e))


def make_dir(path: String, what: String) raises IoError:
    """Makes the directory `path`; the error names `what`."""
    try:
        mkdir(path)
    except e:
        raise IoError(what, String(e))


def make_dirs(path: String, what: String) raises IoError:
    """Makes the directory `path` and its missing parents; one that is there
    is what is wanted. The error names `what`."""
    if isdir(path):
        return
    var cut = path.rfind("/").or_else(-1)
    if cut > 0:
        make_dirs(String(path[byte=:cut]), what)
    if isdir(path):
        return
    make_dir(path, what)


def remove_file(path: String, what: String) raises IoError:
    """Removes the file `path`; the error names `what`."""
    try:
        remove(path)
    except e:
        raise IoError(what, String(e))


def remove_if_there(path: String, what: String) raises IoError:
    """Removes the file `path`; one that is not there is what is wanted."""
    if not exists(path) and not islink(path):
        return
    remove_file(path, what)


def remove_tree(path: String, what: String) raises IoError:
    """Removes `path` and, for a directory, everything in it; a link is
    removed, never followed. The error names `what`."""
    try:
        _remove_tree(path)
    except e:
        raise IoError(what, String(e))


def _remove_tree(path: String) raises:
    if islink(path):
        remove(path)
    elif isdir(path):
        var names = listdir(path)
        for i in range(len(names)):
            _remove_tree(join(path, names[i]))
        rmdir(path)
    elif exists(path):
        remove(path)


def discard_tree(path: String):
    """`remove_tree`, where a failure changes nothing that matters: what is
    left is removed by a later run."""
    try:
        remove_tree(path, "remove " + path)
    except:
        pass


def list_names(dir: String, what: String) raises IoError -> List[String]:
    """The names in the directory `dir`, in no set order; the error names
    `what`."""
    try:
        return listdir(dir)
    except e:
        raise IoError(what, String(e))


def move(src: String, dst: String, what: String) raises IoError:
    """Moves `src` to `dst` on one filesystem (rename(2)); the error names
    `what`."""
    try:
        rename_path(src, dst)
    except e:
        raise IoError(what, String(e))


def sync_file(path: String) raises IoError:
    """Flushes the file `path` to disk."""
    try:
        fsync_path(path)
    except e:
        raise IoError(path, String(e))


def sync_dir(path: String) raises IoError:
    """Flushes the directory `path` to disk, so a rename in it lasts."""
    try:
        fsync_dir(path)
    except e:
        raise IoError(path, String(e))


def absolute(path: String) raises IoError -> String:
    """`path` made absolute against the working directory (its real path);
    `path` itself is not looked up."""
    if path.startswith("/"):
        return path.copy()
    try:
        return join(realpath("."), path)
    except e:
        raise IoError(path, String(e))


def file_sha256(path: String) raises IoError -> String:
    """The SHA-256 of the file at `path`, 64 lowercase hex digits, read in
    one streaming pass; the error names `read <path>`."""
    try:
        var hasher = Sha256()
        with open(path, "r") as f:
            while True:
                var chunk = f.read_bytes(_HASH_CHUNK_BYTES)
                if len(chunk) == 0:
                    break
                hasher.update(Span(chunk))
        var digest = Array[UInt8, 32](fill=0)
        hasher.finalize_into(digest)
        return hex_lower_array_32(digest)
    except e:
        raise IoError("read " + path, String(e))
