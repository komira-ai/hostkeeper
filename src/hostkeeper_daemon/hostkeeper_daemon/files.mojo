# =============================================================================
# files.mojo -- the daemon's own directories and small files: made closed to
# group and others, written durably.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/files.rs: `make_private`, `WriteStep`,
# `write_atomic` and `crossed`.
#
# Deviations from the Rust:
#   * The closure `&dyn Fn(WriteStep) -> bool` that stops a write at a step is
#     `WriteGate`, a value that names the one step it stops at (or none).
#   * `write_atomic` asks its gate once for each step before it writes, as the
#     gate is data: the stops are handed to `_sys.write_atomic_gated`, which
#     ends the write there with `stopped at <step>`.
#   * `make_private`'s parents are made with mode 0755 (less the umask) one at
#     a time, a part that is already there being left as it is.
# =============================================================================

from libc.path_calls import FileKind

from hostkeeper_steps._sys import IoError, chmod, lstat

from hostkeeper_daemon._sys import mkdir_mode, write_atomic_gated


@fieldwise_init
struct WriteStep(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Where a durable write is, for a test that stops the daemon there."""

    var kind: Int
    """Which: `BEFORE_RENAME` or `AFTER_RENAME`."""

    comptime BEFORE_RENAME = WriteStep(0)
    """The temporary file is written and fsynced; the rename has not happened."""
    comptime AFTER_RENAME = WriteStep(1)
    """The rename and the directory's fsync have happened."""

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        """As Rust's `Debug` writes it: `BeforeRename` or `AfterRename`."""
        if self.kind == 0:
            writer.write("BeforeRename")
        else:
            writer.write("AfterRename")


struct WriteGate(Copyable, Movable):
    """Which step of a durable write, if any, a test stops at: the data form of the Rust `&dyn Fn(WriteStep) -> bool`."""

    var _stops: Optional[WriteStep]

    def __init__(out self, stops: Optional[WriteStep]):
        self._stops = stops

    @staticmethod
    def never() -> Self:
        """The gate nothing stops at: the daemon's own."""
        return Self(Optional[WriteStep]())

    @staticmethod
    def at(step: WriteStep) -> Self:
        """The gate that stops at `step`."""
        return Self(Optional[WriteStep](step))

    def stops(self, step: WriteStep) -> Bool:
        """Whether a write stops at `step`."""
        if not self._stops:
            return False
        return self._stops.value() == step


def _create_all(path: String, mode: Int) raises IoError:
    """Makes the directory `path` and the ones above it that are missing, each with `mode` less the umask (`DirBuilder::recursive`); a part that is there is left as it is."""
    if path == "" or path == "/" or path == ".":
        return
    try:
        _ = mkdir_mode(path, mode)
    except e:
        if e.kind != IoError.NOT_FOUND:
            raise e.copy()
        var cut = path.rfind("/")
        if cut <= 0:
            raise e.copy()
        _create_all(String(path[byte=:cut]), mode)
        _ = mkdir_mode(path, mode)


def _parent_of(path: String) -> String:
    """The directory above `path` (`Path::parent`, which `make_private` falls back from to `path` itself): `path` when it has none."""
    var cut = path.rfind("/")
    if cut < 0:
        return path.copy()
    if cut == 0:
        return String("/")
    return String(path[byte=:cut])


def make_private(dir: String) raises IoError:
    """Makes `dir` mode 0700 (its missing parents 0755, so that what lies beside it stays reachable), or sets an existing one to 0700. Something at `dir` that is not a directory (a link included) is an error."""
    _create_all(_parent_of(dir), 0o755)
    _ = mkdir_mode(dir, 0o700)
    var meta = lstat(dir)
    if meta and meta.value().kind == FileKind.DIRECTORY:
        chmod(dir, 0o700)
        return
    if not meta:
        raise IoError.os(2)
    raise IoError.own(IoError.ALREADY_EXISTS, dir + " is not a directory")


def write_atomic(dir: String, name: String, bytes: Span[UInt8, _], gate: WriteGate) raises IoError:
    """Writes `bytes` to `dir/name`, mode 0600: a temporary file, fsync, rename, directory fsync. `gate` stops the write at a `WriteStep` with an error, as a crash would."""
    write_atomic_gated(
        dir, name, bytes, gate.stops(WriteStep.BEFORE_RENAME), gate.stops(WriteStep.AFTER_RENAME)
    )


def crossed(gate: WriteGate, step: WriteStep) raises IoError:
    """Raises `stopped at <step>` when `gate` stops there, as a crash at that step would."""
    if gate.stops(step):
        raise IoError.other("stopped at " + String(step))
