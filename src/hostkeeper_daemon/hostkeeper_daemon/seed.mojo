# =============================================================================
# seed.mojo -- the first binary of the binary directory of hostkeeper's own update.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/seed.rs (design section 6.6): the binary directory the unit starts through `current`
# (`<state-dir>/hostkeeper/bin/current`, `selfupdate_consts.binary_dir`): a host that has never updated hostkeeper has no `current`
# yet, and its first start needs one. The packaged start of `hostkeeper daemon` seeds it with the binary the package installed
# before it execs `current` (`packaged`).
#
# When `current` starts a binary (an executable file, or a runnable directory whose program is one: `hostkeeper_steps.runnable`), the seed writes nothing and takes no lock: after the first start, and after every
# self-update, `current` is the update's, and the seed never moves it. Otherwise, under the state directory's lock (a running
# daemon holds it, and the seed then writes nothing and fails with `EXIT_LOCKED`):
#
#   1. the state directory of the service `hostkeeper` and the binary directory are made, mode 0700;
#   2. a `current` that is there and starts nothing (a link to a version that is gone, or to what is not an executable file) is
#      removed;
#   3. `binary` is staged as the version of this binary, `versions/<version>`, unless a binary that starts is there already: as
#      a file (`Layout.stage`), or, when the image has a directory `lib/` beside it (a program built as a runnable directory,
#      which loads its libraries from there: docs/design/mojo-hostkeeper.md, step H33), as a runnable directory of the image and
#      the files of that `lib/` (`Layout.stage_runnable`);
#   4. `current` is pointed at it (`Layout.switch`).
#
# Each step can run again, so a seed a crash cut short is finished by the next start. It is an error, with the status
# `SeedError.exit_code` gives (`EXIT_FAILED` unless the lock is held), when it could not make `current` start a binary (the binary
# cannot be read, which is checked before anything is changed; the version is the one `previous` names but its file is gone).
#
# Deviations from the Rust:
#   * `SeedError` is a struct with a `kind`; the member of the kind not in use holds a placeholder. `exit_code` is an `Int`, as
#     `StartError.exit_code` is. Paths are Strings.
#   * The lock is released explicitly after the last step (`lock^.release()`): Mojo ends a value at its last use.
#   * `image_libs` lists `lib/` with `hostkeeper_steps._sys.list_entries` (sorted by name, each entry described without following a
#     link), and follows a link to a file as `fs::metadata` does.
#   * "The binary can be read" is `_sys.open_read_check` (opens it and closes it again).
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, join, list_names, lstat, unlink
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.runnable import LIBS, PROGRAM

from hostkeeper_daemon._sys import open_read_check, stat_follow
from hostkeeper_daemon.files import make_private
from hostkeeper_daemon.order_types import SELF_SERVICE
from hostkeeper_daemon.selfupdate_consts import binary_dir
from hostkeeper_daemon.settings import EXIT_FAILED
from hostkeeper_daemon.start_error import StartError
from hostkeeper_daemon.state_lock import StateLock, lock_state_dir


struct Seeded(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What the seed did."""

    comptime IN_PLACE = Seeded(0)
    """`current` started an executable file already: nothing was written."""
    comptime SEEDED = Seeded(1)
    """The binary was put in as the version of this binary, and `current` points at it."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it."""
        if self.kind == 0:
            writer.write("InPlace")
        else:
            writer.write("Seeded")


struct SeedError(Copyable, Movable, Writable):
    """Why the seed could not give `current` a binary to start."""

    comptime LOCK: Int = 0
    """The state directory's lock is held by a daemon, or cannot be taken."""
    comptime IO: Int = 1
    """A directory or the binary could not be read or written."""

    var kind: Int
    var lock: StartError
    """`LOCK`: the cause."""
    var path: String
    """`IO`: the path that failed."""
    var source: IoError
    """`IO`: why."""

    def __init__(out self, kind: Int, var lock: StartError, path: String, var source: IoError):
        self.kind = kind
        self.lock = lock^
        self.path = path.copy()
        self.source = source^

    @staticmethod
    def of_lock(e: StartError) -> Self:
        """`SeedError::Lock(e)`."""
        return Self(Self.LOCK, e.copy(), String(), IoError.other(String()))

    @staticmethod
    def io(path: String, source: IoError) -> Self:
        """`SeedError::Io { path, source }`."""
        return Self(Self.IO, StartError.no_notify_socket(), path, source.copy())

    def exit_code(self) -> Int:
        """The exit status of the start for this error: that of the lock error, `EXIT_FAILED` for the others."""
        if self.kind == Self.LOCK:
            return self.lock.exit_code()
        return EXIT_FAILED

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Display` writes it: the lock error's text, or `{path}: {source}`."""
        if self.kind == Self.LOCK:
            writer.write(self.lock)
        else:
            writer.write(self.path, ": ", self.source)


def _file_starts(path: String) -> Bool:
    """Whether `path`, followed through its links, is a file with an execute bit."""
    try:
        var meta = stat_follow(path)
        return Bool(meta) and meta.value().kind == FileKind.REGULAR and (meta.value().mode & 0o111) != 0
    except:
        return False


def _starts(path: String) -> Bool:
    """Whether `path`, followed through its links, starts a binary: it is a file with an execute bit, or a directory whose
    program (`PROGRAM`) is one."""
    return _file_starts(path) or _file_starts(join(path, String(PROGRAM)))


def _sibling_lib(binary: String) -> String:
    """`binary.with_file_name(LIBS)`: the `lib/` beside `binary`."""
    var end = binary.byte_length()
    while end > 1 and binary.as_bytes()[end - 1] == UInt8(ord("/")):
        end -= 1
    var cut = end
    while cut > 0 and binary.as_bytes()[cut - 1] != UInt8(ord("/")):
        cut -= 1
    return String(binary[byte=0:cut]) + String(LIBS)


def _image_libs(lib: String) raises IoError -> List[String]:
    """The libraries of the image when it is a runnable directory: the entries of `lib/` (`lib`, the directory beside the
    image), in name order; none when it has no `lib/` (a program of one file). An entry that is not a regular file is
    `InvalidData`."""
    var libs = List[String]()
    var there = stat_follow(lib)
    if not there or there.value().kind != FileKind.DIRECTORY:
        return libs^
    for name in list_names(lib):
        var path = join(lib, name)
        var meta = stat_follow(path)
        if not meta:
            raise IoError.os(2)
        if meta.value().kind != FileKind.REGULAR:
            raise IoError.own(IoError.INVALID_DATA, "the lib/ beside the image holds what is not a file")
        libs.append(path^)
    return libs^


def seed(state_dir: String, binary: String, version: String) raises SeedError -> Seeded:
    """Seeds the binary directory under `state_dir` with `binary` as version `version` (the module's steps), when its `current`
    starts nothing."""
    var layout = Layout.new(binary_dir(state_dir))
    if _starts(layout.current_path()):
        return Seeded.IN_PLACE
    var lock: StateLock
    try:
        lock = lock_state_dir(state_dir)
    except locked:
        raise SeedError.of_lock(locked)
    # The binary is read before anything is changed, so that one that is not there is named.
    try:
        open_read_check(binary)
    except e:
        raise SeedError.io(binary, e)
    var service = join(state_dir, String(SELF_SERVICE))
    try:
        make_private(service)
    except e:
        raise SeedError.io(service, e)
    try:
        make_private(layout.dir())
    except e:
        raise SeedError.io(layout.dir(), e)
    var current = layout.current_path()
    var there = False
    try:
        there = Bool(lstat(current))
    except:
        there = False
    if there:
        try:
            unlink(current)
        except e:
            raise SeedError.io(current, e)
    var staged = layout.version_path(version)
    if not _starts(staged):
        var lib = _sibling_lib(binary)
        var libs: List[String]
        try:
            libs = _image_libs(lib)
        except e:
            raise SeedError.io(lib, e)
        try:
            if len(libs) == 0:
                layout.stage(version, binary)
            else:
                layout.stage_runnable(version, binary, libs)
        except e:
            raise SeedError.io(staged, e)
    try:
        layout.switch(version)
    except e:
        raise SeedError.io(current, e)
    lock^.release()
    return Seeded.SEEDED
