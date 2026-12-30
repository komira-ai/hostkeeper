# =============================================================================
# serve_log.mojo -- the log of `serve`: one line per event, the unix seconds of the clock, a space, and the text.
# =============================================================================
#
# The port of crates/hostkeeper-pxe/src/serve/log.rs. The lines are the record of a run that the design's measurement
# reads (section 11, item N11): the first DISCOVER or REQUEST of a MAC, the offer sent, the seed fetched. Standard error on
# a host; a test reads the lines as they come, from a `Lines` buffer.
#
# Where this differs from the Rust: `Log` is one struct over two choices, where Rust holds two `Arc<dyn Fn>` closures. Its
# clock is the host's wall clock or a fixed second (`Log.at(...)`), and its sink is standard error or a shared `Lines` buffer.
# Mojo has no closure that crosses a thread, and a test has no other use for a closure than these two.
# =============================================================================

from clock import MonotonicClock, now_unix_ms
from std.io.file_descriptor import FileDescriptor
from std.memory import ArcPointer
from sync import Condvar, SpinMutex

comptime WAIT_GUARD_SECS: Int = 120
"""How long `Lines.wait_for` waits for a line before it gives up and raises. It is a guard against a run that never says the
line, not a bound a test measures: every line a test waits for is one the run makes."""


def system_now() -> UInt64:
    """The host's wall clock, in unix seconds: it only stamps the log lines, and nothing `serve` decides reads it."""
    var ms = now_unix_ms()
    if ms < 0:
        return 0
    return UInt64(ms // 1000)


struct _Buffer(Movable):
    var lock: SpinMutex
    var arrived: Condvar
    var lines: List[String]
    var closed: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.arrived = Condvar()
        self.lines = List[String]()
        self.closed = False


struct Lines(Copyable, Movable):
    """The lines a run wrote, shared by every copy of the handle: a test reads them while the run goes on."""

    var _cell: ArcPointer[_Buffer]

    def __init__(out self):
        """An empty buffer."""
        self._cell = ArcPointer[_Buffer](_Buffer())

    def push(self, text: String):
        """Adds one line and wakes the reader."""
        self._cell[].lock.lock()
        self._cell[].lines.append(text.copy())
        self._cell[].lock.unlock()
        self._cell[].arrived.notify()

    def close(self):
        """Says no line will come: a reader that waits for one is told, where it would wait out its guard."""
        self._cell[].lock.lock()
        self._cell[].closed = True
        self._cell[].lock.unlock()
        self._cell[].arrived.notify()

    def is_closed(self) -> Bool:
        """Whether `close` was called."""
        self._cell[].lock.lock()
        var closed = self._cell[].closed
        self._cell[].lock.unlock()
        return closed

    def all(self) -> List[String]:
        """Every line so far."""
        self._cell[].lock.lock()
        var out = self._cell[].lines.copy()
        self._cell[].lock.unlock()
        return out^

    def count(self) -> Int:
        """How many lines so far."""
        self._cell[].lock.lock()
        var n = len(self._cell[].lines)
        self._cell[].lock.unlock()
        return n

    def find_from(self, needle: String, start: Int) -> Int:
        """The index of the first line from `start` that holds `needle`; -1 when none."""
        self._cell[].lock.lock()
        var found = -1
        for i in range(start, len(self._cell[].lines)):
            if needle in self._cell[].lines[i]:
                found = i
                break
        self._cell[].lock.unlock()
        return found

    def wait_for(self, needle: String, start: Int = 0) raises -> Int:
        """The index of the first line from `start` that holds `needle`, waiting until one is written. Raises after
        `WAIT_GUARD_SECS` seconds, with the lines so far."""
        var clock = MonotonicClock()
        var deadline = clock.now_ns() + UInt64(WAIT_GUARD_SECS) * 1_000_000_000
        while True:
            var at = self.find_from(needle, start)
            if at >= 0:
                return at
            if clock.now_ns() >= deadline or self.is_closed():
                break
            # A signal ends the wait at once; the recheck at each turn also takes a line pushed between the search and the wait.
            _ = self._cell[].arrived.wait_until(clock, clock.now_ns() + 50_000_000)
        var seen = String()
        for line in self.all():
            seen += line + "\n"
        raise Error(String("no log line with ", String("\"", needle, "\""), "; the run ended or ", WAIT_GUARD_SECS, " s passed; the lines:\n", seen))


struct Log(Copyable, Movable):
    """The log of one run: a clock, and where each line goes."""

    var _fixed: Optional[UInt64]
    var _lines: Optional[Lines]

    def __init__(out self):
        """The log of a host: the wall clock, standard error."""
        self._fixed = None
        self._lines = None

    @staticmethod
    def to_lines(now: UInt64, lines: Lines) -> Log:
        """A log stamped with the fixed second `now`, written to `lines`."""
        var out = Log()
        out._fixed = Optional[UInt64](now)
        out._lines = Optional[Lines](lines.copy())
        return out^

    @staticmethod
    def stamped(now: UInt64) -> Log:
        """A log stamped with the fixed second `now`, written to standard error."""
        var out = Log()
        out._fixed = Optional[UInt64](now)
        return out^

    def stamp(self) -> UInt64:
        """The second a line written now is stamped with."""
        if self._fixed:
            return self._fixed.value()
        return system_now()

    def line(self, text: String):
        """Writes `text` as one line."""
        var said = String(self.stamp(), " ", text)
        if self._lines:
            self._lines.value().push(said)
        else:
            print(String("pxe serve: ", said), file=FileDescriptor(2))
