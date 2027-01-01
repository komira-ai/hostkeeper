# =============================================================================
# testing_store.mojo -- what the tests of the Xcode store and its partial uploads stand on.
# =============================================================================
#
# A scratch directory per test, the file calls a test makes on one (write, read, list, age, remove), the archives the tests store,
# the stores over a scratch directory (over the real file calls and over `FaultyFs`), and `FaultyFs`: the real file calls with the
# faults a real directory cannot make on demand. Some make a call fail (`list_fails_after`: every listing after so many, `stat_fails_for`:
# the stat of one path, `sync_dir_fails`), one refuses the write over the start of a file (`refuse_write_at_start`: a
# file the writer may not write, which root always may), the other makes what another coordinator of the directory does between
# two calls of one lock's making (`after_read`: once, right after the first read of `hook_path`, the file is replaced by a fresh
# text, or removed). More: a stat that answers first and then fails (`stat_ok_first`) or says the file is gone
# (`stat_fails_not_found`) or answers for a file that is not there (`stat_answers_for`), a link that fails (`link_fails`), a lock
# that vanishes as the link finds its name taken (`vanish_on_taken`), a removal that fails (`remove_fails_for`), a block read that
# fails (`read_block_fails`), a file opened to append that cannot be written or synced (`append_path_only`), and a directory sync
# that fails after so many (`sync_dir_ok_first`).
#
# The Rust tests' `scratch`, `now`, `written_ago`, `sha`, `archive`, `put` and `names`, and the clock that runs a closure
# (`store_with_hook`) as `FaultyFs.after_read`.
# =============================================================================

from std.tempfile import mkdtemp

from byte_buffer.file_identity import set_file_mtime_ns
from libc.at_calls import OpenFlags, at_cwd, fstatat, mkdirat, openat, symlinkat, unlinkat
from libc.dir_walk import list_dir
from libc.path_calls import FileKind

from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_coordinator_xcode.xcode_fs import FsEntry, FsError, FsStat, RealFs, StoreFile, StoreFs
from hostkeeper_coordinator_xcode.xcode_partial import LockError, UploadLock, lock_upload
from hostkeeper_coordinator_xcode.xcode_store import Archive, XcodeStore, bytes_of
from hostkeeper_coordinator_xcode.xcode_version import XcodeId, XcodeVersion

comptime START: UInt64 = 1_800_000_000
"""The second the clock of the tests starts at, and the time the sweeps of the tests run at."""


struct Scratch(Movable):
    """A directory of one test's files."""

    var path: String
    """The directory."""

    def __init__(out self) raises:
        self.path = mkdtemp()

    def at(self, name: String) -> String:
        """The path of `name` in the directory."""
        return self.path + "/" + name


def sha(digit: String) -> String:
    """A SHA-256 of 64 copies of `digit`: a name the store takes, whatever the bytes under it."""
    var out = String()
    for _ in range(64):
        out += digit
    return out^


def archive(version: String, build: String, digit: String) raises -> Archive:
    """The archive of `version` and `build` named by `sha(digit)`."""
    return Archive(sha(digit), XcodeId(XcodeVersion.parse(version), build), 5, "ci-ops", 1_800_000_000)


def write_text(path: String, text: String) raises:
    """Writes `text` to the file `path`, replacing it."""
    with open(path, "w") as file:
        file.write(text)


def read_text(path: String) raises -> String:
    """The text of the file `path`."""
    var text: String
    with open(path, "r") as file:
        text = file.read()
    return text^


def make_dir(path: String) raises:
    """Makes the directory `path`."""
    _ = mkdirat(at_cwd(), path, 0o755)


def remove_file(path: String) raises:
    """Removes the file `path`."""
    unlinkat(at_cwd(), path, False)


def remove_dir(path: String) raises:
    """Removes the empty directory `path`."""
    unlinkat(at_cwd(), path, True)


def remove_tree(path: String) raises:
    """Removes the directory `path` and all it holds."""
    var entries = list_dir(path)
    for i in range(len(entries)):
        var child = path + "/" + entries[i].path
        if entries[i].stat.kind == FileKind.DIRECTORY:
            remove_tree(child)
        else:
            unlinkat(at_cwd(), child, False)
    unlinkat(at_cwd(), path, True)


def link_to_itself(path: String) raises:
    """Makes `path` a symbolic link to itself."""
    symlinkat(path, at_cwd(), path)


def exists(path: String) raises -> Bool:
    """Whether a name (a link not followed) is at `path`."""
    return Bool(fstatat(at_cwd(), path))


def mode_of(path: String) raises -> Int:
    """The permission bits of the file at `path`."""
    return fstatat(at_cwd(), path).value().mode & 0o777


def names(dir: String) raises -> List[String]:
    """The names in `dir`, in byte order."""
    var entries = list_dir(dir)
    var out = List[String]()
    for i in range(len(entries)):
        out.append(entries[i].path.copy())
    return out^


def joined(items: List[String]) -> String:
    """`items` joined by `,`."""
    var out = String()
    for i in range(len(items)):
        if i > 0:
            out += ","
        out += items[i]
    return out^


def written_ago(path: String, age: UInt64) raises:
    """Makes the last write of `path` `age` seconds before `START`."""
    if not set_file_mtime_ns(path, (Int(START) - Int(age)) * 1_000_000_000):
        raise Error("the time of " + path + " could not be set")


def show(archives: List[Archive]) -> String:
    """`archives` as text, one after another."""
    var out = String()
    for i in range(len(archives)):
        out += String(archives[i]) + ";"
    return out^


def open_real(dir: String) raises -> XcodeStore[RealFs]:
    """A store taking archives of at most 1024 bytes in `dir`, opened at `START`."""
    return XcodeStore[RealFs].open(RealFs(), dir, 1024, START)


def store_over(dir: String, clock: UnixClock) raises -> XcodeStore[RealFs]:
    """A store over `dir` whose locks are judged by `clock`."""
    return XcodeStore[RealFs].open(RealFs(), dir, 1024, 0).with_clock(clock.copy())


def put[F: StoreFs](mut store: XcodeStore[F], archive: Archive) raises:
    """Stores `archive` with the bytes `hello`, as an upload does."""
    var made = store.upload_file(archive.sha256)
    made.file.write_all(bytes_of("hello"))
    _ = store.changing()
    store.commit(made.path, archive)
    store.done_changing()


struct FaultyFs(Copyable, Movable, StoreFs):
    """The real file calls, and the two faults a test sets (see the header of this module)."""

    comptime NO_HOOK: UInt8 = 0
    """`after_read` does nothing."""
    comptime REPLACE: UInt8 = 1
    """`after_read` replaces the file with `fresh`."""
    comptime REMOVE: UInt8 = 2
    """`after_read` removes the file."""
    var real: RealFs
    """What every call that is not faulty does."""
    var list_fails_after: Int
    """How many listings answer before every later one fails (`Input/output error`); less than 0: none fails."""
    var stat_fails_for: String
    """The path whose `stat` fails (`Input/output error`); empty: none."""
    var stat_ok_first: Int
    """How many stats of `stat_fails_for` answer before the failing ones."""
    var stat_fails_not_found: Bool
    """Whether the failing stat says the file is not there (`No such file or directory`) and not `Input/output error`."""
    var stat_answers_for: String
    """The path whose `stat` answers an empty file without looking at the disk; empty: none."""
    var sync_dir_fails: Bool
    """Whether `sync_dir` fails (`Input/output error`), after `sync_dir_ok_first` syncs that answer."""
    var sync_dir_ok_first: Int
    """How many directory syncs answer before the failing ones."""
    var link_fails: Bool
    """Whether `link_new` fails (`Input/output error`)."""
    var vanish_on_taken: Bool
    """Whether, once, the name a `link_new` finds taken is removed right after: the other writer's lock ended."""
    var vanished: Bool
    """Whether that removal has happened."""
    var remove_fails_for: String
    """The path whose `remove` fails (`Input/output error`); empty: none."""
    var read_block_fails: Bool
    """Whether `read_block` fails (`Input/output error`)."""
    var append_path_only: Bool
    """Whether `open_append` makes the file and answers a handle that can be neither written nor synced (`Bad file descriptor`)."""
    var refuse_write_at_start: Bool
    """Whether `write_at_start` is refused (`Permission denied`)."""
    var after_read: UInt8
    """What happens once right after the first read of `hook_path` while `armed`."""
    var hook_path: String
    """The file the hook is about."""
    var fresh: String
    """The text `REPLACE` makes the file."""
    var armed: Bool
    """Whether the hook may run."""
    var fired: Bool
    """Whether the hook has run."""

    def __init__(out self):
        self.real = RealFs()
        self.list_fails_after = -1
        self.stat_fails_for = String()
        self.stat_ok_first = 0
        self.stat_fails_not_found = False
        self.stat_answers_for = String()
        self.sync_dir_fails = False
        self.sync_dir_ok_first = 0
        self.link_fails = False
        self.vanish_on_taken = False
        self.vanished = False
        self.remove_fails_for = String()
        self.read_block_fails = False
        self.append_path_only = False
        self.refuse_write_at_start = False
        self.after_read = Self.NO_HOOK
        self.hook_path = String()
        self.fresh = String()
        self.armed = False
        self.fired = False

    def list_dir(mut self, dir: String) raises FsError -> List[FsEntry]:
        if self.list_fails_after == 0:
            raise FsError.os(5)
        if self.list_fails_after > 0:
            self.list_fails_after -= 1
        return self.real.list_dir(dir)

    def read_small(mut self, path: String, max: Int) raises FsError -> List[UInt8]:
        var got = self.real.read_small(path, max)
        if self.armed and not self.fired and path == self.hook_path:
            self.fired = True
            if self.after_read == Self.REPLACE:
                self.real.remove(path)
                var file = self.real.create_new(path)
                file.write_all(bytes_of(self.fresh))
            elif self.after_read == Self.REMOVE:
                self.real.remove(path)
        return got^

    def read_block(mut self, path: String, offset: UInt64, max: Int) raises FsError -> List[UInt8]:
        if self.read_block_fails:
            raise FsError.os(5)
        return self.real.read_block(path, offset, max)

    def stat(mut self, path: String) raises FsError -> FsStat:
        if path == self.stat_fails_for:
            if self.stat_ok_first > 0:
                self.stat_ok_first -= 1
            elif self.stat_fails_not_found:
                raise FsError.os(2)
            else:
                raise FsError.os(5)
        if path == self.stat_answers_for:
            return FsStat(0, 0)
        return self.real.stat(path)

    def create_new(mut self, path: String) raises FsError -> StoreFile:
        return self.real.create_new(path)

    def open_append(mut self, path: String) raises FsError -> StoreFile:
        if self.append_path_only:
            _ = self.real.open_append(path)
            try:
                return StoreFile(openat(at_cwd(), path, OpenFlags.PATH, 0o600))
            except e:
                raise FsError.from_sys(e)
        return self.real.open_append(path)

    def write_at_start(mut self, path: String, bytes: List[UInt8]) raises FsError:
        if self.refuse_write_at_start:
            raise FsError.os(13)
        self.real.write_at_start(path, bytes)

    def rename(mut self, from_path: String, to_path: String) raises FsError:
        self.real.rename(from_path, to_path)

    def remove(mut self, path: String) raises FsError:
        if path == self.remove_fails_for:
            raise FsError.os(5)
        self.real.remove(path)

    def link_new(mut self, existing: String, new_path: String) raises FsError -> Bool:
        if self.link_fails:
            raise FsError.os(5)
        var linked = self.real.link_new(existing, new_path)
        if not linked and self.vanish_on_taken and not self.vanished:
            self.vanished = True
            self.real.remove(new_path)
        return linked

    def sync_dir(mut self, dir: String) raises FsError:
        if self.sync_dir_fails:
            if self.sync_dir_ok_first > 0:
                self.sync_dir_ok_first -= 1
            else:
                raise FsError.os(5)
        self.real.sync_dir(dir)


def faulty_over(dir: String, clock: UnixClock) raises -> XcodeStore[FaultyFs]:
    """A store over `dir` and `FaultyFs` (no fault set yet) whose locks are judged by `clock`."""
    return XcodeStore[FaultyFs].open(FaultyFs(), dir, 1024, 0).with_clock(clock.copy())


struct Tried(Movable):
    """What `try_lock` made of an attempt to take a lock: the lock, or why not."""

    var lock: Optional[UploadLock]
    """The lock, when it was taken."""
    var failure: Optional[LockError]
    """Why not, when it was not."""

    def __init__(out self, var lock: Optional[UploadLock], var failure: Optional[LockError]):
        self.lock = lock^
        self.failure = failure^


def try_lock[F: StoreFs](mut store: XcodeStore[F], digest: String) -> Tried:
    """Takes the lock of the partial upload `digest`, or says why it could not be taken."""
    try:
        return Tried(Optional[UploadLock](lock_upload(store, digest)), Optional[LockError]())
    except e:
        return Tried(Optional[UploadLock](), Optional[LockError](e^))


def unlock[F: StoreFs](mut tried: Tried, mut store: XcodeStore[F]):
    """Releases the lock `try_lock` took (the attempt must have taken one)."""
    var lock = tried.lock.take()
    lock^.release(store)
