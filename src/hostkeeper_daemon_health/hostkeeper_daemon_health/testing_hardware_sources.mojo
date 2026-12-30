# =============================================================================
# testing_hardware_sources.mojo -- what the tests of `hardware_sources` share: a scripted source, a scripted sleeper, and
# dispatches that count the workers started or run each in place.
# =============================================================================
#
# The helpers of crates/hostkeeper-daemon/tests/hardware_sources.rs (`Scripted`, `keeper`) and of hostkeeper-link's `testing`
# (`ScriptedSleeper`, `ManualDispatch`). Production modules never import this one.
#
# Deviations from the Rust:
#   * Mojo has no boxed worker to hold until the test runs it: `CountingDispatch` drops each body and keeps the thread name it was
#     started under (the Rust test's `pending()`), and `InlineDispatch` runs each body in place, to its end, on the test's own
#     thread. So no test starts a thread that races it.
#   * `Scripted` keeps what it was asked in an `Asked` handle the test holds: its marks and the seconds, in order.
# =============================================================================

from async_rt.runtime.named_thread import ThreadBody
from std.memory import ArcPointer

from hostkeeper_proto.host_health import HardwareEvent
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.hardware_source import HardwareSource, SourceRead
from hostkeeper_daemon_health.hardware_sources import Dispatch
from hostkeeper_daemon_health.link_seam import Sleeper, Tick
from hostkeeper_daemon_health.testing_core import Keeper, start
from hostkeeper_daemon_health.shutdown_probe import GoingDown
from hostkeeper_daemon_health.host_health import BootFacts

comptime EVERY: UInt64 = 30
"""The period of the scripted source."""


def staying_keeper(dir: String) -> Keeper:
    """A keeper over the state directory `dir` of a host whose boot is not read, whose probe never says the system is going down."""
    return start(dir, BootFacts.unread(), GoingDown.no("the tests stay up"), Notes())


struct _Asked(Movable):
    var marks: List[Optional[String]]
    var nows: List[UInt64]

    def __init__(out self):
        self.marks = List[Optional[String]]()
        self.nows = List[UInt64]()


struct Asked(Copyable, Movable):
    """What a scripted source was asked: the mark and the second of each read. Its copies are one record."""

    var _cell: ArcPointer[_Asked]

    def __init__(out self):
        self._cell = ArcPointer[_Asked](_Asked())

    def count(self) -> Int:
        """How many reads were asked."""
        return len(self._cell[].nows)

    def mark(self, n: Int) -> Optional[String]:
        """The mark of read `n`."""
        return self._cell[].marks[n].copy()

    def now(self, n: Int) -> UInt64:
        """The second of read `n`."""
        return self._cell[].nows[n]

    def add(self, mark: Optional[String], now: UInt64):
        """Notes one read."""
        self._cell[].marks.append(mark.copy())
        self._cell[].nows.append(now)


struct Scripted(HardwareSource, Movable):
    """A source that answers its scripted reads in order, then reads `ok` with the mark `steady` and no record."""

    var token: String
    var reads: List[SourceRead]
    var next: Int
    var asked: Asked

    def __init__(out self, token: String, var reads: List[SourceRead], asked: Asked):
        self.token = token.copy()
        self.reads = reads^
        self.next = 0
        self.asked = asked.copy()

    def name(self) -> String:
        return self.token.copy()

    def every_secs(self) -> UInt64:
        return EVERY

    def read(mut self, mark: Optional[String], now_unix: UInt64) -> SourceRead:
        self.asked.add(mark, now_unix)
        if self.next < len(self.reads):
            self.next += 1
            return self.reads[self.next - 1].copy()
        return SourceRead.ok("steady", List[HardwareEvent]())


struct _Beats(Movable):
    var left: Int
    var waits: List[UInt64]

    def __init__(out self, beats: Int):
        self.left = beats
        self.waits = List[UInt64]()


struct ScriptedSleeper(Sleeper, Copyable, Movable):
    """A sleeper that lets the loop beat `beats` more times, then stops it, recording each wait. Its copies are one sleeper."""

    var _cell: ArcPointer[_Beats]

    def __init__(out self, beats: Int):
        self._cell = ArcPointer[_Beats](_Beats(beats))

    def waits(self) -> List[UInt64]:
        """The waits asked of it, in seconds."""
        return self._cell[].waits.copy()

    def sleep(self, secs: UInt64) -> Tick:
        self._cell[].waits.append(secs)
        if self._cell[].left == 0:
            return Tick.STOP
        self._cell[].left -= 1
        return Tick.BEAT


struct CountingDispatch(Dispatch, Copyable, Movable):
    """A dispatch that starts nothing: it keeps the thread name each body was started under. Its copies are one record."""

    var started: Notes

    def __init__(out self):
        self.started = Notes()

    def start[B: ThreadBody](self, name: String, var body: B):
        self.started.add(name)
        _ = body^

    def names(self) -> List[String]:
        """The thread names, in the order started."""
        return self.started.lines()


struct InlineDispatch(Dispatch, Copyable, Movable):
    """A dispatch that runs each body in place, to its end, on the caller's thread: its lines say `ran <name>`, or `failed
    <name>: <why>` for a body that raised. Its copies are one record."""

    var lines: Notes

    def __init__(out self):
        self.lines = Notes()

    def start[B: ThreadBody](self, name: String, var body: B):
        var running = body^
        try:
            running.run()
            self.lines.add("ran " + name)
        except error:
            self.lines.add("failed " + name + ": " + String(error))


struct FailingBody(ThreadBody, Movable):
    """A body whose run raises `it broke`."""

    def __init__(out self):
        pass

    def run(mut self) raises:
        raise Error("it broke")


struct QuietBody(ThreadBody, Movable):
    """A body whose run returns at once."""

    def __init__(out self):
        pass

    def run(mut self) raises:
        pass
