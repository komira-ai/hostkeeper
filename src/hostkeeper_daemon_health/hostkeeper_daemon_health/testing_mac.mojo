# =============================================================================
# testing_mac.mojo -- what the tests of a Mac's hardware sources share: the fixtures, a report directory in memory, scripted
# programs, a keeper over a scratch state directory, and whole records.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/tests/mac_health.rs, mac_disk.rs and mac_thermal.rs (`fixture`, `FakeReports`, `Mac`,
# `mac`, `record`, `state`, `ok`) over this package's `ScriptedRunner`. Production modules never import this one.
#
# Deviations from the Rust:
#   * The scripted programs are one `ScriptedRunner` whose argv carries the program, where the Rust has one `FakeLaunchctl` for
#     each program; an answer is `CommandOutput`, a program that did not run is a `RunError`.
#   * A report directory is `FakeReports`, a handle over one shared state (the Rust `Arc<Mutex<Dir>>`).
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal

from sync import SpinMutex

from hostkeeper_observe.ports import CommandOutput
from hostkeeper_proto.host_health import (
    HardwareComponent,
    HardwareEvent,
    HardwareEventState,
    HardwareSeverity,
    HostHealth,
    SourceState,
    SourceStatus,
)
from hostkeeper_steps._sys import IoError, read_file, read_text
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.host_health import BootFacts
from hostkeeper_daemon_health.mac_health import ReportDir, ReportFile
from hostkeeper_daemon_health.testing_core import Keeper, start
from hostkeeper_daemon_health.shutdown_probe import GoingDown
from hostkeeper_daemon_health.testing_smart import ScriptedRunner, describe

comptime NOW: UInt64 = 1_795_662_000
"""The second the tests read at: after every fixture's panic."""

comptime BOOT_BEFORE: UInt64 = 1_795_000_000
"""When the boot before began: before every fixture's panic."""

comptime BOOT: UInt64 = 1_795_660_000
"""When the boot the daemon runs in began: after every fixture's panic."""

comptime MODIFIED: UInt64 = 1_795_100_000
"""When the fixture reports' files were last modified."""


def fixture_bytes(name: String) raises -> List[UInt8]:
    """The bytes of the fixture `name` of `tests/fixtures/mac_health`, staged at `fixtures/mac_health`."""
    return read_file("fixtures/mac_health/" + name)


def fixture_text(name: String) raises -> String:
    """The text of the fixture `name`."""
    return read_text("fixtures/mac_health/" + name)


def signalled() -> CommandOutput:
    """What a program ended by a signal printed: nothing, and no exit code."""
    return CommandOutput(Optional[Int32](), List[UInt8](), False)


def printed(text: String) -> CommandOutput:
    """What a program that exited 0 printed."""
    return CommandOutput(Optional[Int32](Int32(0)), List[UInt8](text.as_bytes()), False)


def exited(code: Int, text: String = "") -> CommandOutput:
    """What a program that exited `code` printed."""
    return CommandOutput(Optional[Int32](Int32(code)), List[UInt8](text.as_bytes()), False)


def words(first: String, second: String = "", third: String = "", fourth: String = "") -> List[String]:
    """The words given, the empty ones left out."""
    var out = List[String]()
    out.append(first.copy())
    for word in [second, third, fourth]:
        if word.byte_length() > 0:
            out.append(word.copy())
    return out^


def argv_text(argv: List[String]) -> String:
    """An argument list as one text."""
    var out = String()
    for i in range(len(argv)):
        if i > 0:
            out += " "
        out += argv[i]
    return out^


struct _Dir(Movable):
    var lock: SpinMutex
    var names: List[String]
    var bodies: List[List[UInt8]]
    var modified: List[UInt64]
    var list_error: Optional[IoError]
    var refused: List[String]
    var reads: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.names = List[String]()
        self.bodies = List[List[UInt8]]()
        self.modified = List[UInt64]()
        self.list_error = Optional[IoError]()
        self.refused = List[String]()
        self.reads = List[String]()


struct FakeReports(ReportDir, Copyable, Movable):
    """A report directory in memory; its copies share it."""

    var _dir: ArcPointer[_Dir]

    def __init__(out self):
        self._dir = ArcPointer[_Dir](_Dir())

    @staticmethod
    def with_files(names: List[String]) raises -> Self:
        """A directory holding the fixtures `names`, each last modified at `MODIFIED`."""
        var reports = Self()
        for i in range(len(names)):
            reports.add(names[i], Span(fixture_bytes(names[i])), MODIFIED)
        return reports^

    def add(self, name: String, bytes: Span[UInt8, _], modified: UInt64):
        """Puts the file `name` in the directory, in place of one of that name."""
        self._dir[].lock.lock()
        self._remove(name)
        self._dir[].names.append(name.copy())
        var body = List[UInt8]()
        body.extend(bytes)
        self._dir[].bodies.append(body^)
        self._dir[].modified.append(modified)
        self._dir[].lock.unlock()

    def _remove(self, name: String):
        for i in range(len(self._dir[].names)):
            if self._dir[].names[i] == name:
                _ = self._dir[].names.pop(i)
                _ = self._dir[].bodies.pop(i)
                _ = self._dir[].modified.pop(i)
                return

    def remove(self, name: String):
        """Takes the file `name` out of the directory."""
        self._dir[].lock.lock()
        self._remove(name)
        self._dir[].lock.unlock()

    def refuse_list(self, error: Optional[IoError]):
        """The listing fails with `error`, or works again when there is none."""
        self._dir[].lock.lock()
        self._dir[].list_error = error.copy()
        self._dir[].lock.unlock()

    def refuse_read(self, name: String, refused: Bool):
        """Reading the file `name` fails (or works again)."""
        self._dir[].lock.lock()
        var kept = List[String]()
        for i in range(len(self._dir[].refused)):
            if self._dir[].refused[i] != name:
                kept.append(self._dir[].refused[i].copy())
        if refused:
            kept.append(name.copy())
        self._dir[].refused = kept^
        self._dir[].lock.unlock()

    def reads(self) -> List[String]:
        """The names of the files read, in order."""
        self._dir[].lock.lock()
        var out = self._dir[].reads.copy()
        self._dir[].lock.unlock()
        return out^

    def list(self) raises IoError -> List[ReportFile]:
        self._dir[].lock.lock()
        var failed = self._dir[].list_error.copy()
        var out = List[ReportFile]()
        for i in range(len(self._dir[].names)):
            out.append(ReportFile(self._dir[].names[i], self._dir[].modified[i]))
        self._dir[].lock.unlock()
        if failed:
            raise failed.value().copy()
        return out^

    def read(self, name: String, max: Int) raises IoError -> List[UInt8]:
        if max != 256 * 1024:
            raise IoError.other("the read is not capped at 256 KiB")
        self._dir[].lock.lock()
        var refused = False
        for i in range(len(self._dir[].refused)):
            if self._dir[].refused[i] == name:
                refused = True
        var body = List[UInt8]()
        if not refused:
            self._dir[].reads.append(name.copy())
            for i in range(len(self._dir[].names)):
                if self._dir[].names[i] == name:
                    body = self._dir[].bodies[i].copy()
        self._dir[].lock.unlock()
        if refused:
            raise IoError.other("the read is refused")
        return body^


def mac_keeper(dir: String, boot_id: Optional[String], boot_unix: UInt64) -> Keeper:
    """The keeper of the state directory `dir` at a start in the boot `boot_id` that began at `boot_unix`; its probe never says
    the system goes down, so every start reads the boot before as unclean."""
    return start(dir, BootFacts(boot_id.copy(), boot_unix, String()), GoingDown.no("a test"), Notes())


def after_unclean_boot(dir: String) -> Keeper:
    """The keeper of a Mac whose boot before (`boot-1`) ended unclean, now in `boot-2`."""
    var before = mac_keeper(dir, Optional[String]("boot-1"), BOOT_BEFORE)
    _ = before^
    return mac_keeper(dir, Optional[String]("boot-2"), BOOT)


def state_of(health: HostHealth, name: String) -> Optional[SourceState]:
    """The state of the source `name` the health lists."""
    for i in range(len(health.sources)):
        if health.sources[i].source == name:
            return Optional[SourceState](health.sources[i].copy())
    return Optional[SourceState]()


def assert_state(health: HostHealth, name: String, status: Int, reason: String) raises:
    """The health lists the source `name` with `status` and `reason`."""
    var found = state_of(health, name)
    assert_equal(Bool(found), True, name + " has a state")
    assert_equal(found.value().status.value, status)
    assert_equal(found.value().reason, reason)


def ok_status() -> Int:
    """`SourceStatus::Ok`."""
    return SourceStatus.SOURCE_STATUS_OK


def unreadable_status() -> Int:
    """`SourceStatus::Unreadable`."""
    return SourceStatus.SOURCE_STATUS_UNREADABLE


def unsupported_status() -> Int:
    """`SourceStatus::Unsupported`."""
    return SourceStatus.SOURCE_STATUS_UNSUPPORTED


def same_events(actual: List[HardwareEvent], expected: List[HardwareEvent]) raises:
    """`actual` holds the records of `expected`, whole, in order."""
    assert_equal(len(actual), len(expected))
    for i in range(len(actual)):
        assert_equal(describe(actual[i]), describe(expected[i]))


def record(
    component: Int,
    subject: String,
    source: String,
    code: String,
    event_id: String,
    time_unix: UInt64,
    severity: Int,
    state: Int,
    message: String,
    raw: String,
    about: String,
    of_previous_boot: Bool = False,
) -> HardwareEvent:
    """A record, as the tests compare it whole."""
    return HardwareEvent(
        event_id.copy(),
        time_unix,
        of_previous_boot,
        HardwareComponent(component),
        subject.copy(),
        HardwareSeverity(severity),
        HardwareEventState(state),
        source.copy(),
        code.copy(),
        message.copy(),
        raw.copy(),
        about.copy(),
    )
