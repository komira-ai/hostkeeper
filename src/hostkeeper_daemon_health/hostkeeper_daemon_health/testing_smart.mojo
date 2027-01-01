# =============================================================================
# testing_smart.mojo -- what the tests of the SMART source share: a scripted `smartctl`, a scratch host, and whole records.
# =============================================================================
#
# The port of the helpers of crates/hostkeeper-daemon/tests/smart.rs (`Host`, `read`, `record`, `status`, `answer`) and of the
# `FakeLaunchctl` of crates/hostkeeper-launchd/src/fake.rs, as the SMART tests use it: a fake that answers per exact argument
# list, once per queued answer and then what is always said, and records every call. A test helper: no production module imports
# it, and the tests of the `hwmon` group take their records from `testing_smart_hwmon`.
#
# Deviations from the Rust: the argv of a call carries the program (`CommandRunner`); a call also records its deadline; a call
# with no answer fails with `RunError.empty()` (`there is no program to run`); the records are compared through `describe`, as
# the generated `HardwareEvent` has no equality; the fixtures are `testing_smart_fixtures`'s functions, not files.
# =============================================================================

from std.memory import ArcPointer
from std.testing import assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_observe.error import RunError
from hostkeeper_observe.fake_io import RunCall
from hostkeeper_observe.ports import CommandOutput, CommandRunner

from hostkeeper_proto.host_health import HardwareComponent, HardwareEvent, HardwareEventState, HardwareSeverity

from hostkeeper_steps._sys import join, mkdir_p, remove_tree, write_private

from hostkeeper_daemon_health.hardware_source import SourceRead
from hostkeeper_daemon_health.smart import SMARTCTL_DEADLINE_MS, SOURCE, SmartSource, smartctl_args
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime NOW: UInt64 = 1_795_662_000
"""The second the tests read at."""

comptime SATA_KEY = "bc2d504f35703933"
comptime NVME_KEY = "3d4971c77e66e84b"
comptime SAS_KEY = "c53d737596037395"
"""The keys of the fixtures' disks: the first 8 bytes of the SHA-256 of their serials, in hex."""

struct _Reply(Copyable, Movable):
    """One answer of the scripted `smartctl`: for the call with the argv `key`, an output or an error."""

    var key: String
    var output: Optional[CommandOutput]
    var error: Optional[RunError]

    def __init__(out self, key: String, output: Optional[CommandOutput], error: Optional[RunError]):
        self.key = key.copy()
        self.output = output.copy()
        self.error = error.copy()


struct _Script(Movable):
    """The script and the record of a `ScriptedRunner`."""

    var lock: SpinMutex
    var queued: List[_Reply]
    var steady: List[_Reply]
    var calls: List[RunCall]

    def __init__(out self):
        self.lock = SpinMutex()
        self.queued = List[_Reply]()
        self.steady = List[_Reply]()
        self.calls = List[RunCall]()


def _key(argv: List[String]) -> String:
    """The argument list as one text: its words, a space between them."""
    var out = String()
    for i in range(len(argv)):
        if i > 0:
            out += " "
        out += argv[i]
    return out^


struct ScriptedRunner(CommandRunner, Copyable, Movable):
    """A `smartctl` that answers what it is told, per exact argument list: the queued answers first, each once, in the order
    they were queued, then what is always said. Its copies share one script."""

    var _state: ArcPointer[_Script]

    def __init__(out self):
        self._state = ArcPointer[_Script](_Script())

    def always(self, argv: List[String], output: CommandOutput):
        """Every call with exactly `argv` answers `output` once the queued answers are used up."""
        var key = _key(argv)
        self._state[].lock.lock()
        var replaced = False
        for i in range(len(self._state[].steady)):
            if self._state[].steady[i].key == key:
                self._state[].steady[i] = _Reply(key, Optional[CommandOutput](output.copy()), Optional[RunError]())
                replaced = True
        if not replaced:
            self._state[].steady.append(_Reply(key, Optional[CommandOutput](output.copy()), Optional[RunError]()))
        self._state[].lock.unlock()

    def then(self, argv: List[String], output: CommandOutput):
        """The next call with exactly `argv` answers `output`, once (the Rust `FakeLaunchctl::then`, which the Mac's sources are
        tested with)."""
        self._state[].lock.lock()
        self._state[].queued.append(_Reply(_key(argv), Optional[CommandOutput](output.copy()), Optional[RunError]()))
        self._state[].lock.unlock()

    def then_error(self, argv: List[String], error: RunError):
        """The next call with exactly `argv` fails with `error`, once."""
        self._state[].lock.lock()
        self._state[].queued.append(_Reply(_key(argv), Optional[CommandOutput](), Optional[RunError](error.copy())))
        self._state[].lock.unlock()

    def calls(self) -> List[RunCall]:
        """Every call, in order: its argv and its deadline."""
        self._state[].lock.lock()
        var out = self._state[].calls.copy()
        self._state[].lock.unlock()
        return out^

    def run(self, argv: List[String], deadline_ms: UInt64) raises RunError -> CommandOutput:
        var key = _key(argv)
        self._state[].lock.lock()
        self._state[].calls.append(RunCall(argv.copy(), deadline_ms))
        var found = Optional[_Reply]()
        for i in range(len(self._state[].queued)):
            if self._state[].queued[i].key == key:
                found = Optional[_Reply](self._state[].queued[i].copy())
                _ = self._state[].queued.pop(i)
                break
        if not found:
            for i in range(len(self._state[].steady)):
                if self._state[].steady[i].key == key:
                    found = Optional[_Reply](self._state[].steady[i].copy())
        self._state[].lock.unlock()
        if not found:
            raise RunError.empty()
        var reply = found.take()
        if reply.error:
            raise reply.error.take()
        return reply.output.take()


comptime Source = SmartSource[ScriptedRunner]
"""The source the tests read."""


def output(code: Int, text: String) -> CommandOutput:
    """What a `smartctl` that exits with `code` printed `text`."""
    return CommandOutput(Optional[Int32](Int32(code)), List[UInt8](text.as_bytes()), False)


struct Host(Movable):
    """A scratch host: its root, with `sys/block`, and an installed `smartctl`."""

    var dir: Scratch
    """The scratch directory, the host's root."""
    var runner: ScriptedRunner
    """The scripted `smartctl`."""

    def __init__(out self, var dir: Scratch, var runner: ScriptedRunner):
        self.dir = dir^
        self.runner = runner^

    @staticmethod
    def new(name: String) raises -> Self:
        """A host in a scratch directory `name`, with `sys/block` and an installed `smartctl`."""
        var dir = Scratch.new(name)
        mkdir_p(dir.join("sys/block"))
        write_private(dir.join("smartctl"), String("smartctl").as_bytes())
        return Self(dir^, ScriptedRunner())

    def root(self) -> String:
        """The host's root."""
        return self.dir.path.copy()

    def smartctl(self) -> String:
        """The installed `smartctl`."""
        return self.dir.join("smartctl")

    def argv(self, disk: String) -> List[String]:
        """The argv of a run of `smartctl` for `disk`."""
        var out = List[String]()
        out.append(self.smartctl())
        out.extend(smartctl_args(disk))
        return out^

    def disk(self, name: String) raises:
        """A physical disk `name`: a `device` entry, not removable."""
        var dir = self.dir.join("sys/block/" + name)
        mkdir_p(join(dir, "device"))
        write_private(join(dir, "removable"), String("0\n").as_bytes())

    def unplug(self, name: String) raises:
        """Removes the disk `name`."""
        remove_tree(self.dir.join("sys/block/" + name))

    def says(self, disk: String, code: Int, text: String):
        """Every read of `disk` answers `text` with the exit status `code`."""
        self.runner.always(self.argv(disk), output(code, text))

    def source(self) -> Source:
        """A source over the host."""
        return SmartSource(self.root(), self.smartctl(), self.runner.copy())


struct Judged(Movable):
    """A done, and the mark it keeps."""

    var result: SourceRead
    """The read."""
    var kept: String
    """The mark it kept."""

    def __init__(out self, var made: SourceRead, var kept: String):
        self.result = made^
        self.kept = kept^


def read_at(mut source: Source, mark: Optional[String], now: UInt64) raises -> Judged:
    """Reads `source` at `now` after `mark`, giving the read and its mark as kept."""
    var done = source.read(mark, now)
    assert_true(Bool(done.mark), "a read that keeps a mark")
    var kept = done.mark.value().copy()
    return Judged(done^, kept^)


def first_read(mut source: Source, now: UInt64) raises -> Judged:
    """The first read of `source`, at `now`."""
    return read_at(source, Optional[String](), now)


def then_read(mut source: Source, kept: String, now: UInt64) raises -> Judged:
    """The read of `source` at `now` after the one that kept `kept`."""
    return read_at(source, Optional[String](kept.copy()), now)


def record(
    event_id: String,
    subject: String,
    severity: HardwareSeverity,
    state: HardwareEventState,
    code: String,
    message: String,
    raw: String,
    about: String,
    time_unix: UInt64 = NOW,
) -> HardwareEvent:
    """A record of the source, as the tests compare it whole."""
    return HardwareEvent(
        event_id.copy(),
        time_unix,
        False,
        HardwareComponent(HardwareComponent.HARDWARE_COMPONENT_DISK),
        subject.copy(),
        severity,
        state,
        String(SOURCE),
        code.copy(),
        message.copy(),
        raw.copy(),
        about.copy(),
    )


def critical() -> HardwareSeverity:
    """`HardwareSeverity::Critical`."""
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_CRITICAL)


def warning() -> HardwareSeverity:
    """`HardwareSeverity::Warning`."""
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_WARNING)


def info() -> HardwareSeverity:
    """`HardwareSeverity::Info`."""
    return HardwareSeverity(HardwareSeverity.HARDWARE_SEVERITY_INFO)


def asserted() -> HardwareEventState:
    """`HardwareEventState::Asserted`."""
    return HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_ASSERTED)


def deasserted() -> HardwareEventState:
    """`HardwareEventState::Deasserted`."""
    return HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_DEASSERTED)


def plain_event() -> HardwareEventState:
    """`HardwareEventState::Event`."""
    return HardwareEventState(HardwareEventState.HARDWARE_EVENT_STATE_EVENT)


def describe(event: HardwareEvent) -> String:
    """Every field of `event` as one line, so that two records are equal when their lines are."""
    return (
        "id="
        + event.event_id
        + " time="
        + String(event.time_unix)
        + " previous="
        + String(event.of_previous_boot)
        + " component="
        + String(event.component.value)
        + " subject="
        + event.subject
        + " severity="
        + String(event.severity.value)
        + " state="
        + String(event.state.value)
        + " source="
        + event.source
        + " code="
        + event.code
        + " message="
        + event.message
        + " raw="
        + event.raw
        + " about="
        + event.about
    )


def _shown(events: List[HardwareEvent]) -> String:
    """The records, one a line, as a failure shows them."""
    var shown = String()
    for i in range(len(events)):
        shown += describe(events[i]) + "\n"
    return shown^


def assert_events(actual: List[HardwareEvent], expected: List[HardwareEvent]) raises:
    """`actual` holds the records of `expected`, whole, in order."""
    assert_equal(len(actual), len(expected), _shown(actual))
    for i in range(len(actual)):
        assert_equal(describe(actual[i]), describe(expected[i]))


def one(event: HardwareEvent) -> List[HardwareEvent]:
    """A list of this record alone."""
    var out = List[HardwareEvent]()
    out.append(event.copy())
    return out^


def two(first: HardwareEvent, second: HardwareEvent) -> List[HardwareEvent]:
    """A list of these two records."""
    var out = one(first)
    out.append(second.copy())
    return out^


def assert_status(result: SourceRead, status: Int, reason: String) raises:
    """The result's state is `status` with `reason`."""
    assert_equal(result.status.value, status)
    assert_equal(result.reason, reason)


def assert_no_events(result: SourceRead) raises:
    """The read made no record."""
    assert_equal(len(result.events), 0, _shown(result.events))


def assert_nothing_but(result: SourceRead, status: Int, reason: String) raises:
    """The read is only its state: no record, and no mark kept."""
    assert_status(result, status, reason)
    assert_no_events(result)
    assert_false(Bool(result.mark), "no mark is kept")


def event_id(key: String, kind: String, tail: String) -> String:
    """`smart:<key>:<kind>:<tail>`, a record's `event_id`."""
    return "smart:" + key + ":" + kind + ":" + tail


def repeat(text: String, count: Int) -> String:
    """`text` written `count` times."""
    var out = String()
    for _ in range(count):
        out += text
    return out^


def named(first: String, second: String = "", third: String = "") -> List[String]:
    """The names given, the empty ones left out."""
    var out = List[String]()
    out.append(first.copy())
    if second.byte_length() > 0:
        out.append(second.copy())
    if third.byte_length() > 0:
        out.append(third.copy())
    return out^


def assert_strings(actual: List[String], expected: List[String]) raises:
    """`actual` holds the strings of `expected`, in order."""
    assert_equal(len(actual), len(expected), String(len(actual)) + " strings")
    for i in range(len(actual)):
        assert_equal(actual[i], expected[i])


def assert_calls(host: Host, disks: List[String]) raises:
    """`smartctl` was run once for each of `disks`, in order, with its deadline."""
    var calls = host.runner.calls()
    assert_equal(len(calls), len(disks))
    for i in range(len(calls)):
        assert_strings(calls[i].argv, host.argv(disks[i]))
        assert_equal(calls[i].deadline_ms, SMARTCTL_DEADLINE_MS)
