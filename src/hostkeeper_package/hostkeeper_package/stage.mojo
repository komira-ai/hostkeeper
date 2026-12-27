# =============================================================================
# stage.mojo -- the staging file and the one download loop that fills it.
# =============================================================================
#
# The port of crates/hostkeeper-package/src/stage.rs. A staging file is `packages/<service>/.fetch-<pid>-<n>`: created
# exclusively (an existing name, a link included, is never opened), never through a link, mode 0600, and removed when its
# `TempFile` is destroyed, so every path that does not hand it on leaves nothing behind. The bytes are counted and hashed in
# the pass that writes them. `remove_orphan_fetches` removes the staging files a fetch that did not end left.
#
# Deviations from the Rust: a Rust value that is removed when it is dropped is removed when it is destroyed (`_ = value^`
# says so where a test means it); the writer the staging file is written through (`OpenWriter`, a function that makes a
# `Box<dyn Write>`) is a `StageWriter`, a trait with `PlainWriter` the file itself; a trait object is a type parameter
# (`Job[F, C]`, `download[F, C, W]`); a sink's `Err(Stop)` is a raised `Stop`; `Fault` is raised, and the staging file is
# removed when the raise leaves `download`; the `<n>` of a name is a random number (Mojo has no static to count with), so
# no two names of one process repeat but by chance of 2^-64, and `create` takes the first name that does not exist anyway.
#
# FFI-BOUNDARY: none of its own; `_sys` owns the package's calls, and `crypto.rng` the entropy.
# =============================================================================

from crypto import Sha256, hex_lower_array_32
from crypto.rng import system_entropy
from libc.owned_fd import OwnedFd
from libc.path_calls import FileKind
from std.memory import ArcPointer

from hostkeeper_config.names import ServiceName
from hostkeeper_package._sys import (
    IoError,
    chmod,
    fchmod_fd,
    fsync_fd,
    getpid,
    join,
    list_entries,
    lstat,
    mkdir,
    open_new,
    unlink,
    write_fd,
)
from hostkeeper_package.ports import Fetcher, Got, Limit, NetError, Request, Sink, Stop, remaining_secs
from hostkeeper_steps.clock import Stamp, StepClock

comptime PREFIX = ".fetch-"
"""The prefix of every staging file's name."""
comptime CONNECT_TIMEOUT_SECS: UInt64 = 30
"""The longest a fetch waits to connect, in seconds (design section 5.5, row "1 Download")."""
comptime NAME_TRIES: Int = 16
"""How many names a staging file is tried under before the fetch gives up."""
comptime SERVICE_DIR_MODE: Int = 0o711
"""The mode of a service directory of the package store that `make_dir` makes: passed through by every user, listed by root
alone (`hostkeeper_install.version.SERVICE_MODE`, which this package does not depend on). A download in it is 0600, root's
alone."""
comptime _ENOSPC: Int = 28


struct _TempState(Movable):
    var path: String

    def __init__(out self, path: String):
        self.path = path.copy()

    def __deinit__(deinit self):
        # A file that cannot be removed now is an orphan: `remove_orphan_fetches` removes it before the next fetch of the
        # service and at start.
        try:
            unlink(self.path)
        except:
            pass


struct TempFile(Copyable, Movable):
    """A file this package made, removed when the last copy of the value is destroyed."""

    var _state: ArcPointer[_TempState]

    def __init__(out self, path: String):
        self._state = ArcPointer[_TempState](_TempState(path))

    def path(self) -> String:
        """The file's path."""
        return self._state[].path.copy()


struct _FileState(Movable):
    var fd: OwnedFd
    var path: String

    def __init__(out self, var fd: OwnedFd, path: String):
        self.fd = fd^
        self.path = path.copy()


struct StagingFile(Copyable, Movable):
    """The staging file, open for writing: a handle, whose copies share the one descriptor, closed with the last."""

    var _state: ArcPointer[_FileState]

    def __init__(out self, var fd: OwnedFd, path: String):
        self._state = ArcPointer[_FileState](_FileState(fd^, path))

    def write_all(self, bytes: List[UInt8]) raises IoError:
        """Writes all of `bytes` at the end of what the file holds."""
        if len(bytes) == 0:
            return
        write_fd(self._state[].fd, Span(bytes), self._state[].path)

    def sync_all(self) raises IoError:
        """Flushes the file to disk."""
        fsync_fd(self._state[].fd)


struct Made(Copyable, Movable):
    """What `create` makes: the open file and the value that removes it."""

    var file: StagingFile
    """The file, open for writing."""
    var temp: TempFile
    """The file's name, which removes it when destroyed."""

    def __init__(out self, var file: StagingFile, var temp: TempFile):
        self.file = file^
        self.temp = temp^


def _is_dir_mode(mode: Int) -> Bool:
    """Whether the mode lets group or others write."""
    return mode & 0o022 != 0


def is_dir(dir: String) raises IoError -> Bool:
    """Whether `dir` is a directory: false when nothing is there, an error when it is anything but a directory (a link to one
    included) or when it is writable by its group or by others (anyone who can write there can replace a staging file by
    name)."""
    var found = lstat(dir)
    if not found:
        return False
    var meta = found.value()
    if meta.kind == FileKind.DIRECTORY:
        if _is_dir_mode(meta.mode):
            raise IoError.other(dir + " is writable by group or others")
        return True
    raise IoError.other(dir + " is not a directory")


def make_dir(dir: String) raises IoError:
    """Makes `dir` (one level, mode `SERVICE_DIR_MODE`, whatever the umask) unless it exists, and checks that it is a
    directory and not a link."""
    if not is_dir(dir):
        mkdir(dir, SERVICE_DIR_MODE)
        chmod(dir, SERVICE_DIR_MODE)
    _ = is_dir(dir)


def names() raises IoError -> List[String]:
    """The names a staging file is tried under, in order. Every name begins with `PREFIX`, which is what the orphan sweep
    looks for."""
    var pid = getpid()
    var out = List[String]()
    for _ in range(NAME_TRIES):
        var bytes = List[UInt8](length=8, fill=0)
        try:
            system_entropy(Span(bytes))
        except e:
            raise IoError.other(String(e))
        var number = UInt64(0)
        for k in range(8):
            number = (number << 8) | UInt64(bytes[k])
        out.append(String(PREFIX) + String(pid) + "-" + String(number))
    return out^


def remove_orphan_fetches(packages_root: String, service: ServiceName) raises IoError:
    """Removes the staging files (`.fetch-*`) left in `packages_root/<service>/` by a fetch that did not end: regular files,
    and links, which are unlinked and never followed. Directories and everything else are left, and so is every other name. A
    service with no directory has nothing to remove.

    `entry.fetch_pinned` calls it before each fetch, and the daemon's start for each service, to remove what a fetch of an
    earlier release left. The caller holds the service's lock: a sweep while another fetch of the same service runs would
    remove that fetch's staging file."""
    var dir = join(packages_root, service.as_str())
    if not is_dir(dir):
        return
    var entries = list_entries(dir)
    for i in range(len(entries)):
        var ours = entries[i].path.startswith(PREFIX)
        var kind = entries[i].stat.kind
        if ours and (kind == FileKind.REGULAR or kind == FileKind.SYMLINK):
            unlink(join(dir, entries[i].path))


def create(dir: String, names: List[String]) raises IoError -> Made:
    """Creates the first of `names` that does not exist in `dir`, exclusively and without following a link, mode 0600. A name
    that exists in any form is skipped; when every name exists the error is `AlreadyExists`, and nothing was opened."""
    var last = IoError.own(IoError.ALREADY_EXISTS, "entity already exists")
    for i in range(len(names)):
        var path = join(dir, names[i])
        var fd: OwnedFd
        try:
            fd = open_new(path, 0o600)
        except e:
            if e.kind == IoError.ALREADY_EXISTS:
                last = e.copy()
                continue
            raise e^
        var temp = TempFile(path)
        # The mode is exact whatever the umask.
        fchmod_fd(fd, 0o600)
        return Made(StagingFile(fd^, path), temp^)
    raise last^


struct Fault(Copyable, Movable, Writable):
    """Why a download did not produce a file."""

    comptime TOO_LARGE: Int = 0
    """The announced length or the bytes received passed the cap."""
    comptime DEADLINE: Int = 1
    """The deadline passed."""
    comptime NET: Int = 2
    """The network failed."""
    comptime STORAGE: Int = 3
    """The staging file could not be made or written."""
    comptime UNEXPLAINED: Int = 4
    """The adapter said the sink stopped it, and the sink did not."""
    var kind: Int
    """Which fault this is."""
    var io: IoError
    """For `STORAGE`: why."""

    def __init__(out self, kind: Int, var io: IoError):
        self.kind = kind
        self.io = io^

    @staticmethod
    def plain(kind: Int) -> Self:
        return Self(kind, IoError.other(String()))

    @staticmethod
    def storage(io: IoError) -> Self:
        return Self(Self.STORAGE, io.copy())

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == Self.TOO_LARGE:
            writer.write("TooLarge")
        elif self.kind == Self.DEADLINE:
            writer.write("Deadline")
        elif self.kind == Self.NET:
            writer.write("Net")
        elif self.kind == Self.STORAGE:
            writer.write("Storage(", self.io, ")")
        else:
            writer.write("Unexplained")


struct Job[F: Fetcher, C: StepClock](Movable):
    """What one download is: from where, into which directory, how many bytes at most, by when."""

    var fetcher: Self.F
    """The network."""
    var clock: Self.C
    """The clock the deadline is on."""
    var dir: String
    """The directory the staging file is made in."""
    var request: Request
    """What is asked of the store."""
    var cap: UInt64
    """The most bytes."""
    var deadline: Stamp
    """When the download must have ended."""

    def __init__(
        out self,
        var fetcher: Self.F,
        var clock: Self.C,
        dir: String,
        var request: Request,
        cap: UInt64,
        var deadline: Stamp,
    ):
        self.fetcher = fetcher^
        self.clock = clock^
        self.dir = dir.copy()
        self.request = request^
        self.cap = cap
        self.deadline = deadline^


struct Download(Movable):
    """A downloaded file: its bytes' SHA-256 (lower-case hex) and count."""

    var file: TempFile
    """The staging file, removed when this is destroyed."""
    var sha256: String
    """The lower-case hex SHA-256 of the bytes."""
    var size: UInt64
    """How many bytes."""

    def __init__(out self, var file: TempFile, sha256: String, size: UInt64):
        self.file = file^
        self.sha256 = sha256.copy()
        self.size = size


trait StageWriter(Copyable, Deinitable, Movable):
    """How the staging file is written to: the file itself, or in a test a writer that fails."""

    def write_all(self, file: StagingFile, bytes: List[UInt8]) raises IoError:
        """Writes all of `bytes` to `file`."""
        ...


struct PlainWriter(StageWriter, Copyable, Movable):
    """The staging file itself."""

    def __init__(out self):
        pass

    def write_all(self, file: StagingFile, bytes: List[UInt8]) raises IoError:
        file.write_all(bytes)


struct _Staging[C: StepClock, W: StageWriter](Sink):
    """The sink of a download: counts, hashes and writes each chunk, and stops the transfer at the first chunk past the cap or
    the deadline, or the first write that fails. It keeps the first reason it stopped for."""

    var writer: Self.W
    var file: StagingFile
    var hasher: Sha256
    var count: UInt64
    var cap: UInt64
    var clock: Self.C
    var deadline: Stamp
    var fault: Optional[Fault]

    def __init__(
        out self,
        var writer: Self.W,
        var file: StagingFile,
        var clock: Self.C,
        var deadline: Stamp,
        cap: UInt64,
    ):
        self.writer = writer^
        self.file = file^
        self.hasher = Sha256()
        self.count = 0
        self.cap = cap
        self.clock = clock^
        self.deadline = deadline^
        self.fault = None

    def _stop(mut self, var fault: Fault) raises Stop:
        if not self.fault:
            self.fault = Optional[Fault](fault^)
        raise Stop()

    def begin(mut self, content_length: Optional[UInt64]) raises Stop:
        if content_length and content_length.value() > self.cap:
            self._stop(Fault.plain(Fault.TOO_LARGE))

    def chunk(mut self, bytes: List[UInt8]) raises Stop:
        if remaining_secs(self.deadline, self.clock) == 0:
            self._stop(Fault.plain(Fault.DEADLINE))
        var length = UInt64(len(bytes))
        if self.count + length < self.count:
            self.count = 0xFFFFFFFFFFFFFFFF
        else:
            self.count += length
        if self.count > self.cap:
            self._stop(Fault.plain(Fault.TOO_LARGE))
        self.hasher.update(Span(bytes))
        try:
            self.writer.write_all(self.file, bytes)
        except e:
            self._stop(Fault.storage(e))


def download[F: Fetcher, C: StepClock, W: StageWriter](job: Job[F, C], writer: W) raises Fault -> Download:
    """Downloads `job.request` into a new staging file in `job.dir`, written through `writer`. On any fault the staging file
    is removed before this returns."""
    var made: Made
    try:
        made = create(job.dir, names())
    except e:
        raise Fault.storage(e)
    var sink = _Staging[C, W](writer.copy(), made.file.copy(), job.clock.copy(), job.deadline.copy(), job.cap)
    var limit = Limit(CONNECT_TIMEOUT_SECS, job.deadline.copy())
    var stopped = False
    var failed = False
    try:
        var got = job.fetcher.get_request(job.request, sink, limit)
        stopped = got == Got.stopped()
    except:
        failed = True
    if sink.fault:
        raise sink.fault.take()
    if failed:
        raise Fault.plain(Fault.NET)
    if stopped:
        raise Fault.plain(Fault.UNEXPLAINED)
    try:
        sink.file.sync_all()
    except e:
        raise Fault.storage(e)
    # After the sync, which can take as long as the transfer: the file is only returned when there is time left to use it.
    if remaining_secs(job.deadline, job.clock) == 0:
        raise Fault.plain(Fault.DEADLINE)
    var digest = Array[UInt8, 32](fill=0)
    sink.hasher.finalize_into(digest)
    return Download(made.temp.copy(), hex_lower_array_32(digest), sink.count)


def is_full(e: IoError) -> Bool:
    """Whether `e` is a full disk (`ENOSPC`). A quota that is reached (`EDQUOT`) is not: it is `fetch_failed`, as the design
    names `ENOSPC` alone for `no_space`."""
    return e.errno == _ENOSPC
