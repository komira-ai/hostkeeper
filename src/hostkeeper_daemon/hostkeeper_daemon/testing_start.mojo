# =============================================================================
# testing_start.mojo -- what the tests of the daemon's start-up, its watchers, its serving and its notices stand on: the party of a
# watcher that has ended, the signal of a watcher told to stop, serve loops that record what they were asked, and a datagram
# socket that reads the notices sent to it.
# =============================================================================
#
# The port of `watcher_stops` and `watcher_ends` of crates/hostkeeper-daemon/src/testing.rs (lines 668-693), of the `Counted`
# probe and the idle links of tests/serve_health.rs (`FakeLoops`), and of the `UnixDatagram` sockets of tests/boot_steps.rs and
# tests/watchdog.rs (`DatagramReceiver`). It is library code because a Mojo test cannot share a helper file with another test;
# no production module imports it.
#
# Deviations from the Rust:
#   * `watcher_ends` gives a `WatchEndText`, a `Party` of its own, in place of the `Ending` of `testing_signal`: a `Watchers` hook
#     (`on_end`) sends the service to a `Notice`, which cannot call `Ending.over`, so the party reads the signal itself. It is over
#     with `the watcher of <service> ended` once a watcher has ended (the first one's text stays), and is shared by its copies.
#   * `FakeLoops` is the `ServeLoops` of `serve_until`'s tests: it counts the calls (`started`, `judged`, `stopped`) and writes
#     `start`, `judge` and `stop` to `order`, in the order they were made. Rust asserts the same with the stop handle of its `Links`
#     and the probe's count.
#   * `DatagramReceiver.try_recv` is the Rust `set_nonblocking(true)` read that answers `None` when nothing was sent: there is no
#     non-blocking receive in komira, so it sends one marker datagram to its own socket and reads up to it (a datagram sent to a
#     local socket is queued before `send` returns, so every datagram sent before the marker is read before it). The datagrams
#     read behind the first one are kept for the next calls. The marker is a datagram no notice is equal to (it starts with a NUL).
#     `recv` blocks until a datagram is there, as Rust's `recv` on a blocking socket does.
#   * The socket is closed when the last copy of the receiver is gone; the file of a path socket is left to the test's scratch
#     directory, as in Rust.
# =============================================================================

from std.memory import ArcPointer
from std.sys.info import CompilationTarget

from libc.owned_fd import OwnedFd
from libc.unix_datagram import UnixAddress, unix_datagram_bind
from libc.unix_socket import recv_frame
from sync import SpinMutex

from hostkeeper_steps._sys import join, unlink_if_there
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon._sys import send_datagram
from hostkeeper_daemon.executor import Daemon
from hostkeeper_daemon.ports import DaemonPorts
from hostkeeper_daemon.serve import ServeLoops
from hostkeeper_daemon.signal import Party, Signal
from hostkeeper_daemon.watchers import Watchers

comptime _RECV_BYTES: Int = 4096
"""The most a datagram read here may hold."""


def _bind_errno(path: String) -> Int:
    """The error number of a bind of a datagram socket at `path` (0 when it works, the file made then removed)."""
    try:
        var fd = unix_datagram_bind(UnixAddress.path(path))
        _ = fd^
    except e:
        return Int(e.code)
    try:
        unlink_if_there(path)
    except:
        pass
    return 0


def bind_refused_here(test: String, path: String) -> Bool:
    """True, after saying so on standard output, when this build is for macOS and the host refuses to bind a socket at `path` (a
    sibling of it is tried) with `EPERM`, as the build workers' sandbox does: the case that needs the socket says so, as a skip
    does, and does not run. Always False on Linux, and False on a Mac for a bind that works or fails any other way, so the case runs
    and its own bind names that failure."""
    comptime if CompilationTarget.is_macos():
        if _bind_errno(path + ".probe") != 1:
            return False
        print("skipped: " + test + ": this macOS host refuses to bind a Unix socket path (bind(2) fails with EPERM)")
        return True
    else:
        return False


struct _EndState(Movable):
    var lock: SpinMutex
    var over: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.over = Optional[String]()


struct WatchEndText(Party, Copyable, Movable):
    """A party that is over once a watcher has ended, saying whose: `the watcher of <service> ended` (the first end's text stays)."""

    var _ends: Signal[String]
    var _state: ArcPointer[_EndState]

    def __init__(out self, var ends: Signal[String]):
        self._ends = ends^
        self._state = ArcPointer[_EndState](_EndState())

    def is_over(self) -> Optional[String]:
        """The text, once a watcher has ended; `None` while none has."""
        self._state[].lock.lock()
        if not self._state[].over:
            var ended = self._ends.try_take()
            if ended:
                self._state[].over = Optional[String]("the watcher of " + ended.value() + " ended")
        var text = self._state[].over.copy()
        self._state[].lock.unlock()
        return text^


def watcher_stops(watchers: Watchers) -> Signal[String]:
    """A signal of the service of each watcher a caller has told to stop (`Watchers.stop`), such as an order that replaces a watcher;
    the daemon's own end stops its watchers without it. It takes the place of any `on_stop` hook set on `watchers` before."""
    var signal = Signal[String]()
    watchers.on_stop(signal.notice())
    return signal^


def watcher_ends(watchers: Watchers) -> WatchEndText:
    """A party over once a watcher has ended, saying whose: the party of a signal a watcher sends, such as a held `verify` entered, in
    a test whose watchers are of one service. It takes the place of any `on_end` hook set on `watchers` before."""
    var ends = Signal[String]()
    watchers.on_end(ends.notice())
    return WatchEndText(ends^)


struct FakeLoops(ServeLoops, Copyable, Movable):
    """The loops of a served daemon that run nothing and count what they were asked: copies share the counts."""

    var lock: ArcPointer[SpinMutex]
    """Held while a count or the order changes."""
    var started: ArcPointer[Int]
    """How often `start` was called."""
    var judged: ArcPointer[Int]
    """How often `judge_shutdown` was called."""
    var stopped: ArcPointer[Int]
    """How often `stop` was called."""
    var order: Notes
    """`start`, `judge` and `stop`, one line for each call, in the order of the calls."""

    def __init__(out self):
        self.lock = ArcPointer[SpinMutex](SpinMutex())
        self.started = ArcPointer[Int](0)
        self.judged = ArcPointer[Int](0)
        self.stopped = ArcPointer[Int](0)
        self.order = Notes()

    def start[P: DaemonPorts](self, daemon: Daemon[P]):
        """Counts the start and writes `start`."""
        self.lock[].lock()
        self.started[] += 1
        self.order.add("start")
        self.lock[].unlock()

    def judge_shutdown(self):
        """Counts the judgement and writes `judge`."""
        self.lock[].lock()
        self.judged[] += 1
        self.order.add("judge")
        self.lock[].unlock()

    def stop(self):
        """Counts the stop and writes `stop`."""
        self.lock[].lock()
        self.stopped[] += 1
        self.order.add("stop")
        self.lock[].unlock()

    def started_count(self) -> Int:
        """How often `start` was called."""
        self.lock[].lock()
        var n = self.started[]
        self.lock[].unlock()
        return n

    def judged_count(self) -> Int:
        """How often `judge_shutdown` was called."""
        self.lock[].lock()
        var n = self.judged[]
        self.lock[].unlock()
        return n

    def stopped_count(self) -> Int:
        """How often `stop` was called."""
        self.lock[].lock()
        var n = self.stopped[]
        self.lock[].unlock()
        return n

    def calls(self) -> List[String]:
        """`start`, `judge` and `stop`, in the order of the calls."""
        return self.order.lines()


struct _Waiting(Movable):
    var lock: SpinMutex
    var datagrams: List[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.datagrams = List[String]()


def _marker() -> List[UInt8]:
    """The datagram `try_recv` sends to its own socket to know that it has read what was there: it starts with a NUL byte."""
    var bytes = List[UInt8]()
    bytes.append(UInt8(0))
    bytes.extend("hostkeeper-test-marker".as_bytes())
    return bytes^


def _is_marker(buffer: List[UInt8], count: Int) -> Bool:
    """Whether the first `count` bytes of `buffer` are the marker."""
    var marker = _marker()
    if count != len(marker):
        return False
    for k in range(count):
        if buffer[k] != marker[k]:
            return False
    return True


struct DatagramReceiver(Copyable, Movable):
    """A datagram socket bound to a path or an abstract name, which reads what the daemon's notices send to it. Copies share the socket."""

    var _fd: ArcPointer[OwnedFd]
    var _target: String
    """Where a datagram is sent to reach the socket: the path, or `@` and the name."""
    var _waiting: ArcPointer[_Waiting]
    """The datagrams read already and not given out yet."""

    def __init__(out self, var fd: OwnedFd, var target: String):
        self._fd = ArcPointer[OwnedFd](fd^)
        self._target = target^
        self._waiting = ArcPointer[_Waiting](_Waiting())

    @staticmethod
    def bind_path(path: String) raises -> Self:
        """A socket bound to the file `path`; a file already there is an error."""
        var fd: OwnedFd
        try:
            fd = unix_datagram_bind(UnixAddress.path(path))
        except e:
            raise Error(String(e))
        return Self(fd^, path)

    @staticmethod
    def bind_abstract(name: String) raises -> Self:
        """A socket bound to the abstract name `name` (Linux)."""
        var fd: OwnedFd
        try:
            fd = unix_datagram_bind(UnixAddress.abstract_name(name))
        except e:
            raise Error(String(e))
        return Self(fd^, "@" + name)

    def target(self) -> String:
        """The address to send to, as the notify socket text of the service manager: the path, or `@` and the abstract name."""
        return self._target.copy()

    def _read(self) raises -> Tuple[String, Bool]:
        """Reads one datagram from the socket, waiting for it: its text, and whether it is the marker."""
        var buffer = List[UInt8](length=_RECV_BYTES, fill=0)
        var frame = recv_frame(self._fd[].raw(), Span(buffer))
        var is_marker = _is_marker(buffer, frame.byte_count)
        var text = String(unsafe_from_utf8=Span(buffer)[: frame.byte_count])
        return Tuple[String, Bool](text^, is_marker)

    def recv(self) raises -> String:
        """The next datagram, waiting until one is there."""
        self._waiting[].lock.lock()
        if len(self._waiting[].datagrams) > 0:
            var first = self._waiting[].datagrams.pop(0)
            self._waiting[].lock.unlock()
            return first^
        self._waiting[].lock.unlock()
        var read = self._read()
        while read[1]:
            read = self._read()
        return read[0].copy()

    def try_recv(self) raises -> Optional[String]:
        """The next datagram, or `None` when none was sent that has not been read: never waits for a sender."""
        self._waiting[].lock.lock()
        if len(self._waiting[].datagrams) > 0:
            var first = self._waiting[].datagrams.pop(0)
            self._waiting[].lock.unlock()
            return Optional[String](first^)
        self._waiting[].lock.unlock()
        var mark = _marker()
        try:
            send_datagram(self._target, Span(mark))
        except e:
            raise Error(String(e))
        var found = List[String]()
        while True:
            var read = self._read()
            if read[1]:
                break
            found.append(read[0].copy())
        if len(found) == 0:
            return Optional[String]()
        self._waiting[].lock.lock()
        for k in range(1, len(found)):
            self._waiting[].datagrams.append(found[k].copy())
        self._waiting[].lock.unlock()
        return Optional[String](found[0].copy())
