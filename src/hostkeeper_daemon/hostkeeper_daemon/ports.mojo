# =============================================================================
# ports.mojo -- what the daemon runs on: the ports of everything privileged, where its links and records are, and the test
# seam on the record stores.
# =============================================================================
#
# The port of the head of crates/hostkeeper-daemon/src/executor.rs (lines 57 to 120): `StoreSeam`, `Ports` (here the trait
# `DaemonPorts`), `Placement` and `Dirs`, with `FileChange` and `HostParts`, which the Rust spreads over the tests' support code
# and `cli.rs`.
#
#   * `DaemonPorts` is the bundle of ports the daemon is generic over: one `comptime` per port and one accessor per port. A
#     port value is a handle (copies share state), so an accessor gives a copy that is the port the daemon runs on.
#   * `Placement` is where the daemon's links and `placed.json` are (design section 4.7) and the filesystem every path goes
#     through. `Dirs` is where it keeps and finds things: the state, the packages and the facts file.
#   * `StoreSeam` is a test's way to change every step record store the daemon makes, as it is made: to stop the daemon at a
#     write, to fail one, to count the writes of one service, or to change a file when a service's store is made.
#   * `HostParts` is what both Linux platforms get from the host's files: the announcement and the repository installer's
#     ports. `cli.host_parts` makes it; `SystemdPorts.host()` and `OpenrcPorts.host()` take it.
#
# Deviations from the Rust:
#   * `Ports` (a struct of `Arc<dyn Trait>`) is the trait `DaemonPorts` with associated types (API_core decision D1), and the
#     four ports of the observer are four more associated types; `own_job` (Mac) is absent until step H29. The package source
#     is the member `Fetch` and the filesystem `Files`, never `Packages`/`Fs`, which are the bound traits.
#   * `StoreSeam` (an `Arc<dyn Fn(&ServiceName, RecordStore) -> RecordStore>`) is data: a `kind` and the field of each. It
#     has the kinds the tests of the Rust crate build: `crashing` (one gate on every store), `faulting`, `watching` (a gate on
#     one service's store), `on_made` (a file changed at the nth store made for a service) and `parking`. A kind `AFTER_TEXT` of
#     the API is not here: `CrashGate.after_text` is a gate, and `crashing` takes it.
#   * `parking` keeps its data but does not hold the write yet: a `CrashGate` of `hostkeeper_steps` has no hook that runs code
#     at a point (only stops and counts), and the hold of the first write of a store needs one. Until `hostkeeper_steps` gets
#     it (`CrashGate.hooked`, see the notes of the step that wrote this file) `apply` gives the store back as it is made.
#   * `FileChange.open_up_dir` is a `Bool`: when set, `on_made` first adds the owner's rwx to every directory of the version
#     that holds the file (the part of the path before `/tree/`, else the file's own directory), as `open_up` of the Rust
#     support code does with the version's directory, so a sealed tree may be written to.
# =============================================================================

from libc.path_calls import FileKind
from std.memory import ArcPointer

from hostkeeper_config.debug_text import debug_str
from hostkeeper_config.names import ServiceName
from hostkeeper_install.announce import Announcement
from hostkeeper_observe.observer import Observer
from hostkeeper_observe.ports import ExpectedExe, HealthClient, ProcessProbe, ServiceManager
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.roots import Roots
from hostkeeper_placed.unit_control import UnitControl
from hostkeeper_steps._sys import chmod, list_names, lstat
from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.fakes import Notes
from hostkeeper_steps.launcher import StepLauncher
from hostkeeper_steps.record_store import CrashGate, RecordStore, WriteFault
from sync import SpinMutex

from hostkeeper_daemon._sys import write_plain, write_stderr
from hostkeeper_daemon.packages import Packages
from hostkeeper_daemon.prune import ForceLockPoint, Prune
from hostkeeper_daemon.repository_ports import RepositoryPorts, parent_path
from hostkeeper_daemon.signal import Gate

comptime _TREE = "/tree/"
"""Where a version's tree begins in the path of a file of it."""


struct Placement[F: Fs](Copyable, Movable):
    """Where the daemon's links and `placed.json` are (design section 4.7): the directories as the host names them, and the
    filesystem every path is read and written through. The packages directory of `roots`, as `fs` reaches it, is
    `Dirs.packages`."""

    var roots: Roots
    """The state, unit and packages directories."""
    var fs: Self.F
    """The filesystem the placement goes through."""

    def __init__(out self, var roots: Roots, var fs: Self.F):
        self.roots = roots^
        self.fs = fs^


struct Dirs(Copyable, Equatable, Movable, Writable):
    """Where the daemon keeps and finds things."""

    var state: String
    """A directory per service with its step record, params file and held halt generation; the lock file."""
    var packages: String
    """A directory per service with its version directories and the `current` and `previous` links."""
    var facts: String
    """The host's facts file, which the heartbeat loop writes (`facts_file`)."""

    def __init__(out self, state: String, packages: String, facts: String):
        self.state = state.copy()
        self.packages = packages.copy()
        self.facts = facts.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.state == other.state and self.packages == other.packages and self.facts == other.facts

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text of the struct, the paths quoted."""
        writer.write("Dirs { state: ", debug_str(self.state), ", packages: ", debug_str(self.packages), ", facts: ", debug_str(self.facts), " }")


struct FileChange(Copyable, Movable):
    """A change a test makes to a file when a service's record store is made (`StoreSeam.on_made`): the file takes `text`."""

    var path: String
    """The file."""
    var text: String
    """What the file holds after the change."""
    var open_up_dir: Bool
    """Whether the directories of the version that holds the file get the owner's rwx first (a sealed tree is closed)."""

    def __init__(out self, path: String, text: String, open_up_dir: Bool):
        self.path = path.copy()
        self.text = text.copy()
        self.open_up_dir = open_up_dir


def _open_up(dir: String):
    """Adds the owner's rwx to `dir` and to every directory below it: only the owner's bits, so a directory keeps the mode a sealed
    tree's digest holds. Nothing that is not a directory is touched."""
    try:
        var found = lstat(dir)
        if not found or found.value().kind != FileKind.DIRECTORY:
            return
        chmod(dir, found.value().mode | 0o700)
        for name in list_names(dir):
            _open_up(dir + "/" + name)
    except e:
        write_stderr("hostkeeper daemon: a test seam could not open up " + dir + ": " + String(e) + "\n")


def _version_root(path: String) -> String:
    """The version directory that holds `path`: what comes before `/tree/`, else the file's own directory."""
    var at = path.find(_TREE).or_else(-1)
    if at >= 0:
        return String(path[byte=:at])
    return parent_path(path)


def _change(change: FileChange):
    """Makes `change`: opens up the version when asked, writes the file."""
    if change.open_up_dir:
        _open_up(_version_root(change.path))
    try:
        write_plain(change.path, change.text.as_bytes())
    except e:
        write_stderr("hostkeeper daemon: a test seam could not change " + change.path + ": " + String(e) + "\n")


struct _Looks(Movable):
    var lock: SpinMutex
    var count: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.count = 0


struct StoreSeam(Copyable, Movable):
    """A test's way to change every step record store the daemon makes, as it is made: to stop the daemon at a write
    (`RecordStore.with_crash_gate`) or fail one (`RecordStore.with_write_fault`), or, for the self-update tests, to watch one
    service's writes, to change a file when a service's store is made, or to hold the first write of a service. It can only make
    a store fail. Data, not a closure; copies share the gates and the count of looks."""

    comptime NONE: Int = 0
    """Every store as it is made."""
    comptime CRASH: Int = 1
    """The one `gate` on every store."""
    comptime FAULT: Int = 2
    """The `fault` on every store."""
    comptime WATCHING: Int = 3
    """The `gate` on the store of `service` alone."""
    comptime ON_MADE: Int = 4
    """The `change` made at the `nth` store made for `service`."""
    comptime PARKING: Int = 5
    """The first write of the store of `service` held until the `first_write` gate is released."""

    var kind: Int
    """Which seam this is."""
    var gate: Optional[CrashGate]
    """`CRASH`, `WATCHING`: the gate."""
    var fault: Optional[WriteFault]
    """`FAULT`: the fault."""
    var service: String
    """`WATCHING`, `ON_MADE`, `PARKING`: the service."""
    var nth: Int
    """`ON_MADE`: which store made for the service (counted from 1) gets the change."""
    var change: Optional[FileChange]
    """`ON_MADE`: the change."""
    var looks: Optional[ArcPointer[_Looks]]
    """`ON_MADE`: the stores made for the service so far, shared by the copies of the seam."""
    var first_write: Optional[Gate]
    """`PARKING`: the gate the held write waits on."""
    var record_path: String
    """`PARKING`: the record file whose text is looked at after each write."""
    var log: Optional[Notes]
    """`PARKING`: where `awaiting` is noted after a write whose text holds `awaiting_restart`."""

    def __init__(out self, kind: Int):
        self.kind = kind
        self.gate = Optional[CrashGate]()
        self.fault = Optional[WriteFault]()
        self.service = String()
        self.nth = 0
        self.change = Optional[FileChange]()
        self.looks = Optional[ArcPointer[_Looks]]()
        self.first_write = Optional[Gate]()
        self.record_path = String()
        self.log = Optional[Notes]()

    @staticmethod
    def none() -> Self:
        """The seam that changes nothing."""
        return Self(Self.NONE)

    @staticmethod
    def crashing(gate: CrashGate) -> Self:
        """Every store gets the same gate handle, so writes are counted across stores."""
        var seam = Self(Self.CRASH)
        seam.gate = Optional[CrashGate](gate.copy())
        return seam^

    @staticmethod
    def faulting(fault: WriteFault) -> Self:
        """Every store fails its writes as `fault` says."""
        var seam = Self(Self.FAULT)
        seam.fault = Optional[WriteFault](fault.copy())
        return seam^

    @staticmethod
    def watching(service: ServiceName, gate: CrashGate) -> Self:
        """The gate only on that service's store; `CrashGate.never()` counts the writes of that service alone."""
        var seam = Self(Self.WATCHING)
        seam.service = service.as_str()
        seam.gate = Optional[CrashGate](gate.copy())
        return seam^

    @staticmethod
    def on_made(service: String, nth: Int, change: FileChange) -> Self:
        """At the `nth` look at `service` (the nth store made for it, counted from 1), `change` is made."""
        var seam = Self(Self.ON_MADE)
        seam.service = service.copy()
        seam.nth = nth
        seam.change = Optional[FileChange](change.copy())
        seam.looks = Optional[ArcPointer[_Looks]](ArcPointer[_Looks](_Looks()))
        return seam^

    @staticmethod
    def parking(service: ServiceName, first_write: Gate, record_path: String, log: Notes) -> Self:
        """Parks the first write of `service` until `first_write.release()`, and notes `awaiting` in `log` after a write of
        `record_path` whose text holds `awaiting_restart`. See the header: the hold needs a hook of `CrashGate`."""
        var seam = Self(Self.PARKING)
        seam.service = service.as_str()
        seam.first_write = Optional[Gate](first_write.copy())
        seam.record_path = record_path.copy()
        seam.log = Optional[Notes](log.copy())
        return seam^

    def apply(self, service: ServiceName, var store: RecordStore) -> RecordStore:
        """`store`, made for `service`, as this seam changes it."""
        if self.kind == Self.CRASH:
            return store^.with_crash_gate(self.gate.value())
        if self.kind == Self.FAULT:
            return store^.with_write_fault(self.fault.value())
        if self.kind == Self.WATCHING:
            if service.as_str() == self.service:
                return store^.with_crash_gate(self.gate.value())
            return store^
        if self.kind == Self.ON_MADE:
            if service.as_str() == self.service:
                var looks = self.looks.value()
                looks[].lock.lock()
                looks[].count += 1
                var here = looks[].count
                looks[].lock.unlock()
                if here == self.nth:
                    _change(self.change.value())
            return store^
        return store^


trait DaemonPorts(Copyable, Deinitable, Movable):
    """What the daemon runs on: the ports of everything privileged, and the clock (the Rust `Ports`). One comptime per port;
    each accessor gives the handle the daemon runs on (a copy shares its state with the bundle's own field)."""

    comptime Launcher: StepLauncher
    """Runs one step of a hook."""
    comptime Clock: StepClock
    """Monotonic seconds and the boot id; nothing the daemon decides reads the wall clock."""
    comptime Files: Fs
    """The filesystem placement goes through."""
    comptime Units: UnitControl
    """The service manager: the units a `force` stops, starts and asks after, and `daemon-reload`."""
    comptime Fetch: Packages
    """The package source (`NoPackages` on Linux): fetches the artifact of a `macos-pkg` entry by its pin."""
    comptime Pruner: Prune
    """The prune of the versions a confirmed switch leaves behind."""
    comptime Point: ForceLockPoint
    """The point of a `force` between its switch of `current` and its prune."""
    comptime Manager: ServiceManager
    """The observer's service manager."""
    comptime Process: ProcessProbe
    """The observer's process probe."""
    comptime Health: HealthClient
    """The observer's health client."""
    comptime Expected: ExpectedExe
    """The observer's sealed executables."""

    def launcher_port(self) -> Self.Launcher:
        ...

    def clock_port(self) -> Self.Clock:
        ...

    def placement_port(self) -> Placement[Self.Files]:
        """Where the daemon's links and `placed.json` are, and the filesystem they go through."""
        ...

    def units_port(self) -> Self.Units:
        ...

    def packages_port(self) -> Self.Fetch:
        ...

    def prune_port(self) -> Self.Pruner:
        ...

    def lock_point_port(self) -> Self.Point:
        ...

    def observer_port(self) -> Observer[Self.Manager, Self.Process, Self.Health, Self.Expected]:
        """Looks at how each installed service runs: what `Status` reports of it. A handle: copies share the digest cache."""
        ...

    def deadman_port(self) -> Optional[UInt64]:
        """How often each service's dead-man looks at its running step, in seconds; `None` starts none (a test that drives the
        bounds itself)."""
        ...

    def announcement_port(self) -> Announcement:
        """The installers the daemon announces, decided once at its start (`hostkeeper_install.announce`)."""
        ...

    def repository_port(self) -> RepositoryPorts:
        """What the repository installer works with: the host's repository entries, the packages directory a repository
        version is staged in, the work directories and the installer lock."""
        ...


struct HostParts(Copyable, Movable):
    """What both platforms get from the host's files: built by `cli.host_parts`, taken by `SystemdPorts.host()` and
    `OpenrcPorts.host()`."""

    var announcement: Announcement
    """The installers the daemon announces."""
    var repository: RepositoryPorts
    """What the repository installer works with."""

    def __init__(out self, var announcement: Announcement, var repository: RepositoryPorts):
        self.announcement = announcement^
        self.repository = repository^
