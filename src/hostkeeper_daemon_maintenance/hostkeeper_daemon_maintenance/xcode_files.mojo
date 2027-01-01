# =============================================================================
# xcode_files.mojo -- the files of the `xcode` kind's staging and apply: trusted directories, removal without following, the archive's
# hash and the file a fetch writes to.
# =============================================================================
#
# The small file helpers of crates/hostkeeper-daemon/src/maintenance_hook/xcode/stage.rs (`trusted`, `remove`, `make_dir`,
# `staging_failed`, the hash of `check_archive` and the open of `fetch`), which the stage, the apply and the probe's archive check
# share.
#
# Deviations from the Rust:
#   * `is_real_dir` does not follow a link (the Rust's `is_dir` does); a link named `Xcode.app` or `<name>.app` that leads to a
#     directory is passed over as not a directory, which only makes the stage fetch again or refuse the expansion;
#   * a file is opened by komira's `RawWriteFd` (`open_create_exclusive` or `open_existing_append`, then `ftruncate_size`), whose
#     error text is komira's, not the operating system's `(os error N)` text.
#
# Not ported: nothing of the file.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from libc.at_calls import MkdirAnswer, at_cwd, mkdirat
from libc.path_calls import FileKind
from libc.posix_io import RawWriteFd

from hostkeeper_steps._sys import IoError, geteuid, lstat, open_nofollow, read_some, remove_tree, unlink

from hostkeeper_daemon_maintenance.hook_kind import KindError
from hostkeeper_daemon_maintenance.xcode_store import ChunkSink

comptime HASH_CHUNK: Int = 1 << 20
"""The size of one read when the archive is hashed."""
comptime REASON_STAGING_FAILED = "xcode_staging_failed"
"""A file of the staging directory that could not be read, written or removed."""


def staging_failed(path: String, what: String, why: String) -> KindError:
    """The deferral of a file of the staging directory that could not be read or written."""
    return KindError.deferred(String(REASON_STAGING_FAILED), "cannot " + what + " " + path + ": " + why)


def is_real_dir(path: String) -> Bool:
    """Whether `path` is a directory, not a link to one."""
    try:
        var found = lstat(path)
        return Bool(found) and found.value().kind == FileKind.DIRECTORY
    except:
        return False


def is_trusted(path: String) -> Bool:
    """Whether `path` is a directory (not a link to one) that this process's user owns and nobody else can read or write: what an
    admin of the Mac (`/Applications` is theirs to write) cannot have put in its place. A path that is not there is not trusted."""
    try:
        var found = lstat(path)
        if not found:
            return False
        var stat = found.value()
        return stat.kind == FileKind.DIRECTORY and stat.uid == geteuid() and (stat.mode & 0o077) == 0
    except:
        return False


def remove_path(path: String) raises KindError:
    """Removes the file or the directory `path`, when it is there, never following a link."""
    try:
        var found = lstat(path)
        if not found:
            return
        if found.value().kind == FileKind.DIRECTORY:
            remove_tree(path)
        else:
            unlink(path)
    except e:
        raise staging_failed(path, "remove", e.message)


def make_dir(path: String) raises KindError:
    """Makes the directory `path`, mode 0700, when it is not there."""
    try:
        _ = mkdirat(at_cwd(), path, 0o700)
    except e:
        raise staging_failed(path, "make", String(e))


struct FileSink(ChunkSink, Movable):
    """The file a fetch writes to: each chunk appended, and how many bytes of this read it was given."""

    var fd: RawWriteFd
    var given: UInt64

    def __init__(out self, var fd: RawWriteFd):
        self.fd = fd^
        self.given = 0

    def put(mut self, chunk: List[UInt8]) raises IoError:
        try:
            self.fd.write_bytes(Span(chunk))
        except e:
            raise IoError.other(String(e))
        self.given += UInt64(len(chunk))

    def sync(mut self) raises IoError:
        """Flushes the file to disk."""
        try:
            self.fd.fsync()
        except e:
            raise IoError.other(String(e))


def open_archive(path: String, have: UInt64) raises KindError -> FileSink:
    """The archive at `path` open to be appended to from its byte `have` on: made when it is not there, and cut to `have` bytes
    otherwise."""
    var exists = False
    try:
        exists = Bool(lstat(path))
    except e:
        raise staging_failed(path, "open", e.message)
    try:
        var fd: RawWriteFd
        if exists:
            fd = RawWriteFd.open_existing_append(path)
        else:
            fd = RawWriteFd.open_create_exclusive(path)
        fd.ftruncate_size(Int(have))
        return FileSink(fd^)
    except e:
        raise staging_failed(path, "open", String(e))


struct Hashed(Movable):
    """What the archive holds: its size and the SHA-256 of its bytes in lower-case hex."""

    var size: UInt64
    var digest: String

    def __init__(out self, size: UInt64, digest: String):
        self.size = size
        self.digest = digest.copy()


def hash_file(path: String) raises KindError -> Hashed:
    """The size and the SHA-256 of the file `path`, read a megabyte at a time."""
    try:
        var fd = open_nofollow(path, False)
        var hash = Sha256()
        var size: UInt64 = 0
        var chunk = List[UInt8]()
        while True:
            var n = read_some(fd, chunk, HASH_CHUNK)
            if n == 0:
                break
            hash.update(Span(chunk)[:n])
            size += UInt64(n)
        var digest = Array[UInt8, 32](fill=0)
        hash.finalize_into(digest)
        return Hashed(size, hex_lower_array_32(digest))
    except e:
        raise staging_failed(path, "read", e.message)


def head_of(path: String, count: Int) raises KindError -> List[UInt8]:
    """The first `count` bytes of the file `path` (fewer for a shorter file)."""
    try:
        var fd = open_nofollow(path, False)
        var chunk = List[UInt8]()
        var n = read_some(fd, chunk, count)
        var out = List[UInt8]()
        for i in range(n):
            out.append(chunk[i])
        return out^
    except e:
        raise staging_failed(path, "read", e.message)
