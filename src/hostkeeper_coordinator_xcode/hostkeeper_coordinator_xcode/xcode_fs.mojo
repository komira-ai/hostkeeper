# =============================================================================
# xcode_fs.mojo -- the file calls of the Xcode store, behind one trait.
# =============================================================================
#
# What the Rust store does with `std::fs` (crates/hostkeeper-coordinator/src/xcode_store.rs, xcode_partial.rs and the `write_whole`
# and `sync_dir` of desired.rs): list a directory with the time of each name's last write, read at most so many bytes of a file,
# examine a file (following a link), make a file that must not exist (mode 0600), open one to append (made at mode 0600), write
# over the start of a file, rename, remove, link a name that must not exist, and sync a directory. `StoreFs` is those calls;
# `RealFs` is komira's `libc` (`openat`, `renameat`, `unlinkat`, `list_dir`, `link_create_only`, `fstat`, `write_all_fd`) and
# `hostkeeper_hook`'s read and fsync; a test's fake (testing_store.mojo) wraps `RealFs` and injects the failure or the race a real
# directory cannot make (a write that is refused though the test runs as root, a lock replaced between the read of it and its
# judgement).
#
# The write over the start of a file (the refresh of a lock, xcode_partial.mojo) is `openat` of the file for writing with neither
# `TRUNCATE` nor `APPEND`, whose descriptor starts at offset 0, and one `write_all_fd` of the same length as the text there: what
# the Rust does with `write_all_at(.., 0)`. One write of a few dozen bytes into a regular file is seen by a reader whole or not at all
# (the inode is locked for it), and the text never changes length, so a reader never reads a torn lock; the lock's reader also
# judges a text that is no lock's stale, which makes a torn one safe in any case.
#
# Differences from the Rust: an `io::Error` is an `FsError` (its kind as far as the store tells kinds apart, its errno and the text
# Rust prints: `<strerror text> (os error <n>)`); the file an upload is written to is a `StoreFile` (a descriptor that closes when
# it is dropped) and not a `fs::File`; `write_whole` is a function over the trait, its failures `FsError`s of kind `OTHER` whose
# text says the file, as the Rust's `desired::StoreError` does when the store wraps it in `io::Error::other`.
#
# Not here: the store itself (xcode_store.mojo) and the partial uploads (xcode_partial.mojo).
# =============================================================================

from std.io import FileHandle

from libc.at_calls import OpenFlags, at_cwd, openat, renameat, unlinkat
from libc.dir_walk import DirEntry, list_dir as _list_dir
from libc.fd_write_all import write_all_fd
from libc.file_calls import fstat
from libc.owned_fd import OwnedFd
from libc.path_calls import LinkAnswer, link_create_only
from libc.sys_error import Errno, SysError
from std.ffi import ErrNo

from hostkeeper_hook._ffi import _read_up_to, _sync_all

comptime _CHUNK: Int = 65536
"""How many bytes a read of a file takes at a time."""


struct FsError(Copyable, Equatable, Movable, Writable):
    """The Rust `io::Error`: an error of the operating system with its errno, or an error of the store's own."""

    comptime NOT_FOUND: UInt8 = 0
    """`ErrorKind::NotFound`."""
    comptime ALREADY_EXISTS: UInt8 = 1
    """`ErrorKind::AlreadyExists`."""
    comptime INVALID_DATA: UInt8 = 2
    """`ErrorKind::InvalidData`: a record that is not one."""
    comptime OTHER: UInt8 = 3
    """`ErrorKind::Other`, and every errno that has no kind of its own here."""
    var kind: UInt8
    """`NOT_FOUND`, `ALREADY_EXISTS`, `INVALID_DATA` or `OTHER`."""
    var errno: Int
    """The operating system's error number; 0 when the error is the store's own."""
    var message: String
    """What the error writes: `<strerror text> (os error <n>)` for an error of the system, the text given for the store's own."""

    def __init__(out self, kind: UInt8, errno: Int, message: String):
        self.kind = kind
        self.errno = errno
        self.message = message.copy()

    @staticmethod
    def os(code: Int) -> Self:
        """The error of the operating-system error number `code`."""
        var kind = Self.OTHER
        var errno = SysError(String(), Int32(code)).errno
        if errno == Errno.ENOENT:
            kind = Self.NOT_FOUND
        elif errno == Errno.EEXIST:
            kind = Self.ALREADY_EXISTS
        return Self(kind, code, String(ErrNo(code)) + " (os error " + String(code) + ")")

    @staticmethod
    def other(message: String) -> Self:
        """`io::Error::other(message)`."""
        return Self(Self.OTHER, 0, message)

    @staticmethod
    def invalid_data(message: String) -> Self:
        """`io::Error::new(ErrorKind::InvalidData, message)`."""
        return Self(Self.INVALID_DATA, 0, message)

    @staticmethod
    def from_sys(failed: SysError) -> Self:
        """The error of a failed call of komira's `libc` that raises a `SysError`."""
        return Self.os(Int(failed.code))

    @staticmethod
    def from_text(text: String) -> Self:
        """The error of a failed call of komira's `libc` that raises text ending `(errno <n>)`; any other text is the store's own
        error."""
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
                    return Self.os(code)
        return Self.other(text)

    def is_not_found(self) -> Bool:
        """Whether this is `ErrorKind::NotFound`."""
        return self.kind == Self.NOT_FOUND

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.errno == other.errno and self.message == other.message

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.message)


struct FsEntry(Copyable, Movable):
    """One name of a directory, with what `lstat` says of it."""

    var name: String
    """The name, without its directory."""
    var mtime_ns: Int
    """The last write, in nanoseconds since the epoch."""

    def __init__(out self, name: String, mtime_ns: Int):
        self.name = name.copy()
        self.mtime_ns = mtime_ns


struct FsStat(Copyable, Movable):
    """What `fs::metadata` says of a file (a link followed): its size and the time of its last write."""

    var size: UInt64
    """The size in bytes."""
    var mtime_ns: Int
    """The last write, in nanoseconds since the epoch."""

    def __init__(out self, size: UInt64, mtime_ns: Int):
        self.size = size
        self.mtime_ns = mtime_ns


def join(dir: String, name: String) -> String:
    """`<dir>/<name>`, as `Path::join` for a relative `name`."""
    if dir.endswith("/"):
        return dir + name
    return dir + "/" + name


def dir_of(path: String) -> String:
    """The directory of `path`: what comes before its last `/` (`.` when there is none, `/` for a file of the root)."""
    var cut = path.rfind("/").or_else(-1)
    if cut < 0:
        return String(".")
    if cut == 0:
        return String("/")
    return String(path[byte=:cut])


trait ByteSink(Movable):
    """Where the bytes of an upload are written (a `tokio::io::AsyncWrite` of the Rust): a file of the store, or a test's that fails."""

    def write_all(mut self, bytes: List[UInt8]) raises FsError:
        """Writes all of `bytes` after what was written, or fails."""
        ...


struct StoreFile(ByteSink, Movable):
    """A file the store made for writing: its descriptor, closed when the file is dropped."""

    var _fd: OwnedFd

    def __init__(out self, var fd: OwnedFd):
        self._fd = fd^

    def write_all(mut self, bytes: List[UInt8]) raises FsError:
        """Writes all of `bytes` at the file's offset, which moves past them (`Write::write_all`)."""
        try:
            _ = write_all_fd(self._fd.raw(), Span(bytes), "write")
        except e:
            raise FsError.from_text(String(e))

    def sync(mut self) raises FsError:
        """Flushes the file to disk (`File::sync_all`)."""
        var rc = _sync_all(self._fd.raw())
        if rc < 0:
            raise FsError.os(-Int(rc))


trait StoreFs(Copyable, Deinitable, Movable):
    """The calls of the store on its directory: the Rust `std::fs` the Xcode store uses."""

    def list_dir(mut self, dir: String) raises FsError -> List[FsEntry]:
        """The names of the directory `dir` (not `.` and `..`), each with the time of its last write, in byte order of the names
        (`fs::read_dir` with `symlink_metadata` of each); a directory that cannot be read is an error."""
        ...

    def read_small(mut self, path: String, max: Int) raises FsError -> List[UInt8]:
        """The file `path`, at most `max` bytes of it; a missing file is an error of kind `NOT_FOUND`."""
        ...

    def read_block(mut self, path: String, offset: UInt64, max: Int) raises FsError -> List[UInt8]:
        """At most `max` bytes of the file `path` from byte `offset` of it; none once the offset is the end of the file. It reads a
        file of any size a block at a time (`hash_file` of the range upload)."""
        ...

    def stat(mut self, path: String) raises FsError -> FsStat:
        """The size and last write of `path`, a link followed (`fs::metadata`); a missing path is an error of kind `NOT_FOUND`."""
        ...

    def create_new(mut self, path: String) raises FsError -> StoreFile:
        """A new file at `path`, opened for writing at mode 0600; a name that is taken is an error of kind `ALREADY_EXISTS`."""
        ...

    def open_append(mut self, path: String) raises FsError -> StoreFile:
        """The file `path` opened to append, made at mode 0600 when it is not there."""
        ...

    def write_at_start(mut self, path: String, bytes: List[UInt8]) raises FsError:
        """Writes `bytes` over the first bytes of the existing file `path`, once and without truncating or appending."""
        ...

    def rename(mut self, from_path: String, to_path: String) raises FsError:
        """Moves `from_path` to `to_path`, replacing what is there (`fs::rename`)."""
        ...

    def remove(mut self, path: String) raises FsError:
        """Removes the file `path` (`fs::remove_file`): a link is not followed, a directory is an error."""
        ...

    def link_new(mut self, existing: String, new_path: String) raises FsError -> Bool:
        """Gives the file `existing` the second name `new_path` (`fs::hard_link`): True when the name is made, False when it is
        taken (and left as it was); any other failure is an error."""
        ...

    def sync_dir(mut self, dir: String) raises FsError:
        """Flushes the directory `dir` to disk (`File::open(dir)?.sync_all()`)."""
        ...


def _open(path: String, flags: OpenFlags) raises FsError -> OwnedFd:
    """`openat` of `path` from the current directory, at mode 0600 when it makes the file; its failure as an `FsError`."""
    try:
        return openat(at_cwd(), path, flags, 0o600)
    except e:
        raise FsError.from_sys(e)


struct RealFs(Copyable, Movable, StoreFs):
    """The store's calls on the real file system."""

    def __init__(out self):
        pass

    def list_dir(mut self, dir: String) raises FsError -> List[FsEntry]:
        var found: List[DirEntry]
        try:
            found = _list_dir(dir)
        except e:
            raise FsError.from_text(String(e))
        var out = List[FsEntry]()
        for i in range(len(found)):
            out.append(FsEntry(found[i].path, found[i].stat.mtime_ns))
        return out^

    def read_small(mut self, path: String, max: Int) raises FsError -> List[UInt8]:
        var fd = _open(path, OpenFlags.READ_ONLY)
        var out = List[UInt8]()
        var chunk = List[UInt8]()
        while len(out) < max:
            var ask = max - len(out)
            if ask > _CHUNK:
                ask = _CHUNK
            var n = _read_up_to(fd.raw(), ask, chunk)
            if n < 0:
                raise FsError.os(-n)
            if n == 0:
                break
            out.extend(Span(chunk))
        _ = fd^
        return out^

    def read_block(mut self, path: String, offset: UInt64, max: Int) raises FsError -> List[UInt8]:
        try:
            var file = FileHandle(path, "r")
            _ = file.seek(Int(offset), 0)
            return file.read_bytes(max)
        except e:
            raise FsError.from_text(String(e))

    def stat(mut self, path: String) raises FsError -> FsStat:
        var fd = _open(path, OpenFlags.READ_ONLY)
        try:
            var facts = fstat(fd.raw())
            _ = fd^
            return FsStat(UInt64(facts.size), facts.mtime_ns)
        except e:
            raise FsError.from_sys(e)

    def create_new(mut self, path: String) raises FsError -> StoreFile:
        return StoreFile(_open(path, OpenFlags.WRITE_ONLY | OpenFlags.CREATE | OpenFlags.EXCLUSIVE))

    def open_append(mut self, path: String) raises FsError -> StoreFile:
        return StoreFile(_open(path, OpenFlags.WRITE_ONLY | OpenFlags.APPEND | OpenFlags.CREATE))

    def write_at_start(mut self, path: String, bytes: List[UInt8]) raises FsError:
        var file = StoreFile(_open(path, OpenFlags.WRITE_ONLY))
        file.write_all(bytes)

    def rename(mut self, from_path: String, to_path: String) raises FsError:
        try:
            renameat(at_cwd(), from_path, at_cwd(), to_path)
        except e:
            raise FsError.from_sys(e)

    def remove(mut self, path: String) raises FsError:
        try:
            unlinkat(at_cwd(), path, False)
        except e:
            raise FsError.from_sys(e)

    def link_new(mut self, existing: String, new_path: String) raises FsError -> Bool:
        try:
            return link_create_only(existing, new_path) == LinkAnswer.LINKED
        except e:
            raise FsError.from_text(String(e))

    def sync_dir(mut self, dir: String) raises FsError:
        var fd = _open(dir, OpenFlags.READ_ONLY)
        var rc = _sync_all(fd.raw())
        _ = fd^
        if rc < 0:
            raise FsError.os(-Int(rc))


def write_whole[F: StoreFs](mut fs: F, path: String, bytes: List[UInt8]) raises FsError:
    """Writes `bytes` to `path` so that a reader sees the old file or the whole new one: a file of the name with `.new` added, made
    at mode 0600 (one a crash left is removed first), written and synced, renamed over `path`, and the directory synced
    (`desired::write_whole`). Every failure is an error of kind `OTHER` whose text says the file, and for the last step that the
    file is written but the directory was not synced."""
    var temp = path + ".new"
    try:
        fs.remove(temp)
    except e:
        if not e.is_not_found():
            raise FsError.other(temp + ": " + String(e))
    try:
        var file = fs.create_new(temp)
        file.write_all(bytes)
        file.sync()
    except e:
        raise FsError.other(temp + ": " + String(e))
    try:
        fs.rename(temp, path)
    except e:
        raise FsError.other(path + ": " + String(e))
    var dir = dir_of(path)
    try:
        fs.sync_dir(dir)
    except e:
        raise FsError.other(dir + ": written, but the directory was not synced: " + String(e))
