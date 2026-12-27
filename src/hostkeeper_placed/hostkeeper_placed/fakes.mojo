# =============================================================================
# fakes.mojo -- the fakes of this crate, for its own tests and for the tests of its callers.
# =============================================================================
#
# The port of crates/hostkeeper-placed/src/testing.rs:
#
# - `FaultFs`: the real filesystem under a root, recording every write in a `Log` and failing the n-th write and every one
#   after it, as a crash there would leave the disk;
# - `FakeUnitControl`: a `UnitControl` that records each call in the same `Log`, so that a test reads the order of writes and
#   calls in one list, and keeps which units are active (a test puts the calls of its own fakes among them with
#   `Event.mark`);
# - `FakeLauncher`: a `CommandLauncher` that records each argument vector.
#
# None of them runs a program, opens a socket or reads a clock. Each is a handle: its copies share what it holds (the log, the
# counters, the active units, the runs), as the Rust ones do behind `Arc`, through std's `ArcPointer`. An event writes the text
# of the Rust `Debug` of the enum: `Write("/x")`, `SyncFile("/x")`, `SyncDir("/x")`, `Rename { from: "/a", to: "/b" }`,
# `Symlink { target: "t", link: "l" }`, `Remove("/x")`, `RemoveDir("/x")`, `CreateDirs("/x")`; `DaemonReload`,
# `Stop("a.service")`, `Start("a.service")`, `IsActive("a.service")`; `Fs(Remove("/x"))`, `Unit(DaemonReload)`,
# `Mark("hook")`.
#
# Deviations from the Rust: a fake keeps its state in an `ArcPointer` with no lock (a test runs on one thread); the units a
# `FakeUnitControl` holds active are a sorted list (`active()` gives it); `FaultFs.failing_read` is a method that gives the
# same filesystem (it shares the counters) with the read fault set.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_config import debug_str

from hostkeeper_placed._sys import IoError
from hostkeeper_placed.fs import FileKind, Fs, RealFs
from hostkeeper_placed.unit_control import CommandLauncher, LaunchError, UnitControl, UnitControlError


struct FsWrite(Copyable, Movable, Writable):
    """One write of a `FaultFs`, with the paths as the host names them."""

    comptime WRITE: Int = 0
    comptime SYNC_FILE: Int = 1
    comptime SYNC_DIR: Int = 2
    comptime RENAME: Int = 3
    comptime SYMLINK: Int = 4
    comptime REMOVE: Int = 5
    comptime REMOVE_DIR: Int = 6
    comptime CREATE_DIRS: Int = 7
    var kind: Int
    """Which write this is."""
    var first: String
    """The path of every write but `RENAME` (its source) and `SYMLINK` (its target)."""
    var second: String
    """The destination of `RENAME` and the link of `SYMLINK`."""

    def __init__(out self, kind: Int, first: String, second: String):
        self.kind = kind
        self.first = first.copy()
        self.second = second.copy()

    @staticmethod
    def write(path: String) -> Self:
        return Self(Self.WRITE, path, String())

    @staticmethod
    def sync_file(path: String) -> Self:
        return Self(Self.SYNC_FILE, path, String())

    @staticmethod
    def sync_dir(path: String) -> Self:
        return Self(Self.SYNC_DIR, path, String())

    @staticmethod
    def rename(src: String, dst: String) -> Self:
        return Self(Self.RENAME, src, dst)

    @staticmethod
    def symlink(target: String, link: String) -> Self:
        return Self(Self.SYMLINK, target, link)

    @staticmethod
    def remove(path: String) -> Self:
        return Self(Self.REMOVE, path, String())

    @staticmethod
    def remove_dir(path: String) -> Self:
        return Self(Self.REMOVE_DIR, path, String())

    @staticmethod
    def create_dirs(path: String) -> Self:
        return Self(Self.CREATE_DIRS, path, String())

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind and self.first == other.first and self.second == other.second

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.RENAME:
            writer.write("Rename { from: ", debug_str(self.first), ", to: ", debug_str(self.second), " }")
        elif self.kind == Self.SYMLINK:
            writer.write("Symlink { target: ", debug_str(self.first), ", link: ", debug_str(self.second), " }")
        else:
            var name = "Write"
            if self.kind == Self.SYNC_FILE:
                name = "SyncFile"
            elif self.kind == Self.SYNC_DIR:
                name = "SyncDir"
            elif self.kind == Self.REMOVE:
                name = "Remove"
            elif self.kind == Self.REMOVE_DIR:
                name = "RemoveDir"
            elif self.kind == Self.CREATE_DIRS:
                name = "CreateDirs"
            writer.write(name, "(", debug_str(self.first), ")")


struct UnitCall(Copyable, Movable, Writable):
    """One call of a `FakeUnitControl`."""

    comptime DAEMON_RELOAD: Int = 0
    comptime STOP: Int = 1
    comptime START: Int = 2
    comptime IS_ACTIVE: Int = 3
    var kind: Int
    """Which call this is."""
    var unit: String
    """The unit of `STOP`, `START` and `IS_ACTIVE`."""

    def __init__(out self, kind: Int, unit: String):
        self.kind = kind
        self.unit = unit.copy()

    @staticmethod
    def daemon_reload() -> Self:
        return Self(Self.DAEMON_RELOAD, String())

    @staticmethod
    def stop(unit: String) -> Self:
        return Self(Self.STOP, unit)

    @staticmethod
    def start(unit: String) -> Self:
        return Self(Self.START, unit)

    @staticmethod
    def is_active(unit: String) -> Self:
        return Self(Self.IS_ACTIVE, unit)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.DAEMON_RELOAD:
            writer.write("DaemonReload")
        else:
            var name = "Stop"
            if self.kind == Self.START:
                name = "Start"
            elif self.kind == Self.IS_ACTIVE:
                name = "IsActive"
            writer.write(name, "(", debug_str(self.unit), ")")


struct Event(Copyable, Movable, Writable):
    """One event of a `Log`."""

    comptime FS: Int = 0
    comptime UNIT: Int = 1
    comptime MARK: Int = 2
    var kind: Int
    """Which event this is."""
    var write: FsWrite
    """The write of `FS`."""
    var call: UnitCall
    """The call of `UNIT`."""
    var text: String
    """What a test wrote to the log itself, for `MARK`: the call of another fake, put in its place among these."""

    def __init__(out self, kind: Int, write: FsWrite, call: UnitCall, text: String):
        self.kind = kind
        self.write = write.copy()
        self.call = call.copy()
        self.text = text.copy()

    @staticmethod
    def fs(write: FsWrite) -> Self:
        return Self(Self.FS, write, UnitCall.daemon_reload(), String())

    @staticmethod
    def unit(call: UnitCall) -> Self:
        return Self(Self.UNIT, FsWrite.write(String()), call, String())

    @staticmethod
    def mark(text: String) -> Self:
        return Self(Self.MARK, FsWrite.write(String()), UnitCall.daemon_reload(), text)

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.FS:
            writer.write("Fs(", self.write, ")")
        elif self.kind == Self.UNIT:
            writer.write("Unit(", self.call, ")")
        else:
            writer.write("Mark(", debug_str(self.text), ")")


struct Log(Copyable, Movable):
    """The events of the fakes that share it, in the order they happened."""

    var _events: ArcPointer[List[Event]]

    def __init__(out self):
        self._events = ArcPointer[List[Event]](List[Event]())

    def push(self, event: Event):
        """Appends `event`."""
        self._events[].append(event.copy())

    def events(self) -> List[Event]:
        """Every event so far."""
        return self._events[].copy()

    def clear(self):
        """Forgets every event so far."""
        self._events[].clear()


struct _Counts(Movable):
    var writes: UInt64
    var reads: UInt64

    def __init__(out self):
        self.writes = 0
        self.reads = 0


struct FaultFs(Fs, Copyable, Movable):
    """`RealFs` under `root`, recording each write that happened in its `Log`. Built with `FaultFs.failing_at`, the n-th write
    (counted from 1) and every later one fail with an error and change nothing, as if the process had died before it. With
    `failing_read`, a read fails once or from then on."""

    var _inner: RealFs
    var _log: Log
    var _fail_at: Optional[UInt64]
    var _counts: ArcPointer[_Counts]
    var _read_fault: Optional[UInt64]
    """The read that fails."""
    var _persistent: Bool
    """Whether every read after the failing one fails too."""

    def __init__(out self, root: String, log: Log):
        self._inner = RealFs(root)
        self._log = log.copy()
        self._fail_at = None
        self._counts = ArcPointer[_Counts](_Counts())
        self._read_fault = None
        self._persistent = False

    @staticmethod
    def new(root: String, log: Log) -> Self:
        """A filesystem under `root` that never fails."""
        return Self(root, log)

    @staticmethod
    def failing_at(root: String, n: UInt64, log: Log) -> Self:
        """A filesystem under `root` whose `n`-th write and every later one fail."""
        var out = Self(root, log)
        out._fail_at = Optional[UInt64](n)
        return out^

    def failing_read(self, n: UInt64, persistent: Bool) -> Self:
        """The same filesystem, whose `n`-th read (`read`, `kind`, `read_link` or `list`, counted from 1) fails; with
        `persistent`, every later read fails too, else only that one."""
        var out = self.copy()
        out._read_fault = Optional[UInt64](n)
        out._persistent = persistent
        return out^

    def reads(self) -> UInt64:
        """How many reads were attempted, failed ones included."""
        return self._counts[].reads

    def writes(self) -> UInt64:
        """How many writes were attempted, failed ones included."""
        return self._counts[].writes

    def _read_op(self) raises IoError:
        """Counts a read, and fails it when it is a failing one."""
        self._counts[].reads += 1
        var n = self._counts[].reads
        if self._read_fault:
            var at = self._read_fault.value()
            if n == at or (self._persistent and n > at):
                raise IoError.other("injected failure of read " + String(n))

    def _write_op(self) raises IoError:
        """Counts a write, and fails it when it is the failing one or later."""
        self._counts[].writes += 1
        var n = self._counts[].writes
        if self._fail_at and n >= self._fail_at.value():
            raise IoError.other("injected failure of write " + String(n))

    def _logged(self, event: FsWrite):
        self._log.push(Event.fs(event))

    def host_path(self, path: String) -> String:
        return self._inner.host_path(path)

    def read(self, path: String) raises IoError -> List[UInt8]:
        self._read_op()
        return self._inner.read(path)

    def kind(self, path: String) raises IoError -> Optional[FileKind]:
        self._read_op()
        return self._inner.kind(path)

    def read_link(self, path: String) raises IoError -> String:
        self._read_op()
        return self._inner.read_link(path)

    def list(self, dir: String) raises IoError -> List[String]:
        self._read_op()
        return self._inner.list(dir)

    def write(self, path: String, bytes: List[UInt8]) raises IoError:
        var event = FsWrite.write(path)
        self._write_op()
        self._inner.write(path, bytes)
        self._logged(event)

    def sync_file(self, path: String) raises IoError:
        var event = FsWrite.sync_file(path)
        self._write_op()
        self._inner.sync_file(path)
        self._logged(event)

    def sync_dir(self, dir: String) raises IoError:
        var event = FsWrite.sync_dir(dir)
        self._write_op()
        self._inner.sync_dir(dir)
        self._logged(event)

    def rename(self, src: String, dst: String) raises IoError:
        var event = FsWrite.rename(src, dst)
        self._write_op()
        self._inner.rename(src, dst)
        self._logged(event)

    def symlink(self, target: String, link: String) raises IoError:
        var event = FsWrite.symlink(target, link)
        self._write_op()
        self._inner.symlink(target, link)
        self._logged(event)

    def remove_file(self, path: String) raises IoError:
        var event = FsWrite.remove(path)
        self._write_op()
        self._inner.remove_file(path)
        self._logged(event)

    def remove_dir(self, dir: String) raises IoError:
        var event = FsWrite.remove_dir(dir)
        self._write_op()
        self._inner.remove_dir(dir)
        self._logged(event)

    def create_dirs(self, dir: String) raises IoError:
        var event = FsWrite.create_dirs(dir)
        self._write_op()
        self._inner.create_dirs(dir)
        self._logged(event)


struct _Units(Movable):
    """What a `FakeUnitControl` holds besides its log: the units active now, and the faults a test asked for."""

    var active: List[String]
    """The units active now, sorted."""
    var late_units: List[String]
    var late_asks: List[Int]
    """For a unit: how many more times `is_active` answers `false` once it is started."""
    var fail_reload: Bool
    var fail_start: List[String]
    var fail_stop: List[String]

    def __init__(out self):
        self.active = List[String]()
        self.late_units = List[String]()
        self.late_asks = List[Int]()
        self.fail_reload = False
        self.fail_start = List[String]()
        self.fail_stop = List[String]()


def _has(items: List[String], item: String) -> Bool:
    for known in items:
        if known == item:
            return True
    return False


def _remove(mut items: List[String], item: String):
    for i in range(len(items)):
        if items[i] == item:
            _ = items.pop(i)
            return


def _add_sorted(mut items: List[String], item: String):
    if _has(items, item):
        return
    var at = len(items)
    while at > 0 and items[at - 1] > item:
        at -= 1
    items.insert(at, item.copy())


struct FakeUnitControl(UnitControl, Copyable, Movable):
    """A `UnitControl` that records each call in its `Log` and keeps which units are active: a start makes a unit active, a
    stop makes it inactive. Built with `FakeUnitControl.failing`, every call is recorded and then fails; `fail_reload`,
    `fail_start`, `fail_stop` and `active_after` fail or delay one kind of call."""

    var _log: Log
    var _failing: Bool
    var _units: ArcPointer[_Units]

    def __init__(out self, log: Log, failing: Bool):
        self._log = log.copy()
        self._failing = failing
        self._units = ArcPointer[_Units](_Units())

    @staticmethod
    def new(log: Log) -> Self:
        return Self(log, False)

    @staticmethod
    def failing(log: Log) -> Self:
        return Self(log, True)

    def fail_reload(self):
        """`daemon-reload` fails from now on; every other call works."""
        self._units[].fail_reload = True

    def fail_start(self, unit: String):
        """A start of `unit` fails from now on, and leaves it inactive."""
        self._units[].fail_start.append(unit.copy())

    def fail_stop(self, unit: String):
        """A stop of `unit` fails from now on, and leaves it as it was: a unit still active after its stop bound."""
        self._units[].fail_stop.append(unit.copy())

    def active_after(self, unit: String, asks: Int):
        """Once `unit` is started, `is_active` answers `false` for it `asks` times before it answers `true`."""
        for i in range(len(self._units[].late_units)):
            if self._units[].late_units[i] == unit:
                self._units[].late_asks[i] = asks
                return
        self._units[].late_units.append(unit.copy())
        self._units[].late_asks.append(asks)

    def set_active(self, unit: String):
        """`unit` is active, as if it had been started before the test."""
        _add_sorted(self._units[].active, unit)

    def active(self) -> List[String]:
        """The units active now, in the byte order of their names."""
        return self._units[].active.copy()

    def _call(self, call: UnitCall, fault: Bool) raises UnitControlError:
        """Records `call`, and fails it when the fake fails every call or `fault` says so."""
        var action = String(call)
        self._log.push(Event.unit(call))
        if self._failing:
            raise UnitControlError(action, "the fake fails every call")
        if fault:
            raise UnitControlError(action, "the fake fails this call")

    def daemon_reload(self) raises UnitControlError:
        self._call(UnitCall.daemon_reload(), self._units[].fail_reload)

    def stop_unit(self, unit: String) raises UnitControlError:
        self._call(UnitCall.stop(unit), _has(self._units[].fail_stop, unit))
        _remove(self._units[].active, unit)

    def start_unit(self, unit: String) raises UnitControlError:
        self._call(UnitCall.start(unit), _has(self._units[].fail_start, unit))
        _add_sorted(self._units[].active, unit)

    def is_active(self, unit: String) raises UnitControlError -> Bool:
        self._call(UnitCall.is_active(unit), False)
        if not _has(self._units[].active, unit):
            return False
        for i in range(len(self._units[].late_units)):
            if self._units[].late_units[i] == unit and self._units[].late_asks[i] > 0:
                self._units[].late_asks[i] -= 1
                return False
        return True


struct FakeLauncher(CommandLauncher, Copyable, Movable):
    """A `CommandLauncher` that records each argument vector; built with `FakeLauncher.failing` or
    `FakeLauncher.failing_with`, every run is recorded and then fails."""

    var _runs: ArcPointer[List[List[String]]]
    var _fault: Optional[LaunchError]

    def __init__(out self, fault: Optional[LaunchError]):
        self._runs = ArcPointer[List[List[String]]](List[List[String]]())
        self._fault = fault.copy()

    @staticmethod
    def new() -> Self:
        return Self(None)

    @staticmethod
    def failing() -> Self:
        """Every run exits 1."""
        return Self(Optional[LaunchError](LaunchError.exit(1)))

    @staticmethod
    def failing_with(error: LaunchError) -> Self:
        """Every run ends with `error`."""
        return Self(Optional[LaunchError](error.copy()))

    def runs(self) -> List[List[String]]:
        """Every argument vector run so far."""
        return self._runs[].copy()

    def runs_text(self) -> List[String]:
        """Every argument vector run so far, each as its words joined by one space."""
        var out = List[String]()
        for run in self._runs[]:
            out.append(" ".join(run))
        return out^

    def run(self, argv: List[String]) raises LaunchError:
        self._runs[].append(argv.copy())
        if self._fault:
            raise self._fault.value().copy()
