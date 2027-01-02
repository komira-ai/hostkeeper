# =============================================================================
# stream_lane.mojo -- the upgraded streams of the coordinator: the lane `hk-stream` that runs a console stream or the UI's terminal to its end.
# =============================================================================
#
# The "Console" row of the lane table (docs/design/mojo-hostkeeper.md, section 3.2). A connection the connection lane (conn_lane.mojo) served up to a `101` with an
# `Upgrade` becomes a `StreamWork`: the stream, the upgrade it carries, the bytes the reader took past the request, whether the `101` could be written, the
# held_open that counts the connection open and the socket that keeps its descriptor. A thread of the `StreamLane` takes it and drives it as `run_upgrade` of the api
# package does (`_drive_console`, `_drive_terminal`), with the `Api` locked for one step at a time (`SharedApi`): the stream is started from its ticket, stepped
# until it is over, its console swept every `SWEEP_EVERY_SECS` of the coordinator's clock (a terminal also gives the tunnels their `ssh_tick`), and the held_open is
# given back when it is over. A `101` that could not be written ends what the route attached (`SharedApi.finish_not_upgraded`) and runs nothing.
#
# `StreamWork` is generic over the stream `P` (`PollStream`), so the lane is tested over the fleet's in-memory `DuplexConn`; the program's lane is over `TlsStream`.
# The stream's socket is not part of the stream, so the work carries it (`socket`) and its descriptor (`fd`): the lane waits on `fd` between two steps. A stream with
# no descriptor (`fd` below 0: a test's) is waited for with a short sleep.
#
# The lane is `FixedLane[StreamWork]` of komira: `streams` threads named `hk-stream`, made at the start and never grown, and a queue of the smallest power of two
# that holds `streams`. A full queue hands the work back (`StreamLane.submit`): the caller ends the attach and closes the stream.
#
# Differences from the Rust, stated:
#   * The Rust runs a task per stream on the runtime; here a stream holds one thread of the lane until it is over (two per session in the design's sizing:
#     the stream's own and the tool's; the tool of this port is a step of the run, so the lane is sized by `--console-max-sessions` and `--ssh-max-tunnels`).
#   * A step of a stream does not say whether it moved anything, so the lane waits between two steps for the socket to be readable for at most `IDLE_WAIT_MS`
#     (the device's output reaches the client within one such wait), except after a step that changed the phase of the run, which is stepped again at once.
#   * `StreamLane(0)` is refused by `FixedLane` ("threads must be at least 1"): a program that serves no stream still makes one thread, or makes no lane.
# =============================================================================

from std.memory import ArcPointer
from std.time import sleep

from async_rt.reactor.socket_setup import wait_readable
from async_rt.runtime.fixed_lane import FixedLane
from async_rt.runtime.io_lane import IoWork
from hostkeeper_coordinator_console.console import SWEEP_EVERY_SECS
from hostkeeper_coordinator_fleet.stream_port import PollStream
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_oidc import Clock, KeySource, SpentJtis
from sync import SpinMutex

from hostkeeper_coordinator_api.accept import Accepted
from hostkeeper_coordinator_api.enrolling import Enrolling
from hostkeeper_coordinator_api.graceful import Open
from hostkeeper_coordinator_api.run_upgrade import TUNNEL_BUDGET
from hostkeeper_coordinator_api.types import Upgrade

from hostkeeper_coordinator.shared_api import SharedApi

comptime STREAM_LANE_NAME = "hk-stream"
"""The name every thread of the stream lane carries."""

comptime IDLE_WAIT_MS: Int = 50
"""How long the lane waits for a stream's socket to be readable between two steps that changed nothing: the timers of the run still step every such wait."""

comptime IDLE_SLEEP_SECS = 0.001
"""What a stream with no descriptor waits between two steps, in seconds."""


comptime MIN_QUEUE = 2
"""The smallest queue a lane is given: komira's `FixedLane` queue is a ring of sequence numbers (`channel.mpsc`), and a ring of one slot takes
the slot it just filled for a free one, so a second work would overwrite the first instead of being handed back."""


def queue_capacity(at_least: Int) -> Int:
    """The smallest power of two that is at least `at_least` and at least `MIN_QUEUE`: the capacity of a lane's queue."""
    var capacity = MIN_QUEUE
    while capacity < at_least:
        capacity *= 2
    return capacity


struct StreamWork[
    P: PollStream & Deinitable, B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock
](IoWork):
    """One upgraded connection for a thread of the stream lane: the stream `stream`, the upgrade it carries and what the listener read past the request."""

    var stream: Optional[Self.P]
    """The stream; taken by `run`."""
    var upgrade: Upgrade
    """What the route made ready for it: the ticket of a console stream or of a terminal."""
    var ahead: List[UInt8]
    """The bytes read past the request: the client's first frames."""
    var written: Bool
    """Whether the `101` could be written; when it could not, the work runs nothing and ends what the route attached."""
    var held_open: Optional[Open]
    """Counts the connection open until the work is over."""
    var socket: Optional[Accepted]
    """Keeps the descriptor of the stream open, when the stream is a TLS stream on an accepted socket; none for a test's stream."""
    var fd: Int32
    """The descriptor to wait on between two steps; below 0: none."""
    var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C]

    def __init__(
        out self,
        var stream: Self.P,
        upgrade: Upgrade,
        var ahead: List[UInt8],
        written: Bool,
        var held_open: Optional[Open],
        var socket: Optional[Accepted],
        fd: Int32,
        var shared: SharedApi[Self.B, Self.E, Self.K, Self.S, Self.C],
    ):
        self.stream = Optional[Self.P](stream^)
        self.upgrade = upgrade.copy()
        self.ahead = ahead^
        self.written = written
        self.held_open = held_open^
        self.socket = socket^
        self.fd = fd
        self.shared = shared^

    def run(mut self) raises:
        """Runs the stream to its end and lets go of the connection: the stream first, then its socket, then the count."""
        var stream = self.stream.take()
        if not self.written:
            self.shared.finish_not_upgraded(self.upgrade)
            stream.close()
            _ = stream^
        elif self.upgrade.kind == Upgrade.CONSOLE:
            self._console(stream^)
        else:
            self._terminal(stream^)
        self._release()

    def refuse(mut self):
        """The lane had no room: ends what the route attached for this upgrade, closes the stream and lets go of the connection."""
        self.shared.finish_not_upgraded(self.upgrade)
        if self.stream:
            var stream = self.stream.take()
            stream.close()
            _ = stream^
        self._release()

    def _release(mut self):
        self.socket = Optional[Accepted]()
        self.held_open = Optional[Open]()

    def _idle(self):
        """Waits for the stream's socket to be readable, at most `IDLE_WAIT_MS`; with no socket (or one that cannot be waited on) a short sleep."""
        if self.fd >= 0:
            try:
                _ = wait_readable(self.fd, Int32(-1), IDLE_WAIT_MS)
                return
            except:
                pass
        sleep(IDLE_SLEEP_SECS)

    def _console(mut self, var stream: Self.P):
        var ahead = self.ahead.copy()
        self.ahead = List[UInt8]()
        var run = self.shared.start_console[Self.P](self.upgrade.ticket, stream^, ahead^)
        if not run:
            return
        var next = self.shared.now()
        while True:
            var phase = run.value().phase
            if self.shared.console_step(run.value()):
                return
            var now = self.shared.now()
            if now >= next:
                self.shared.sweep_console()
                next = now + UInt64(SWEEP_EVERY_SECS)
            if run.value().phase == phase:
                self._idle()

    def _terminal(mut self, var stream: Self.P):
        var ahead = self.ahead.copy()
        self.ahead = List[UInt8]()
        var terminal = self.shared.start_terminal[Self.P](self.upgrade.ticket, stream^, ahead^)
        if not terminal:
            return
        while True:
            var phase = terminal.value().phase
            if not self.shared.terminal_step(terminal.value()):
                return
            _ = self.shared.ssh_tick(TUNNEL_BUDGET)
            if terminal.value().phase == phase:
                self._idle()


struct _StreamCell[P: PollStream & Deinitable, B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](Movable):
    var lock: SpinMutex
    var lane: FixedLane[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]]

    def __init__(out self, var lane: FixedLane[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]]):
        self.lock = SpinMutex()
        self.lane = lane^


struct StreamLane[P: PollStream & Deinitable, B: Backend, E: Enrolling, K: KeySource, S: SpentJtis, C: Clock](
    Copyable, Movable
):
    """The stream lane: a handle (its copies are the one lane) over `FixedLane` of `streams` threads named `hk-stream`. Many threads submit, so the lane is behind a lock."""

    var _cell: ArcPointer[_StreamCell[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]]

    def __init__(out self, streams: Int) raises:
        """Starts the lane's `streams` threads and returns once they run. Raises (naming the lane) for fewer than one thread."""
        var lane = FixedLane[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]](
            String(STREAM_LANE_NAME), streams, queue_capacity(streams)
        )
        self._cell = ArcPointer[_StreamCell[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]](
            _StreamCell[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C](lane^)
        )

    def thread_count(self) -> Int:
        """The threads the lane runs: the number it was made with, for as long as it lives."""
        return self._cell[].lane.thread_count()

    def submit(self, var work: StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]) -> Optional[
        StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]
    ]:
        """Queues `work` for the next free thread: none when the lane took it, the work itself when the queue is full."""
        self._cell[].lock.lock()
        var submitted = self._cell[].lane.submit(work^, UInt64(0))
        self._cell[].lock.unlock()
        if submitted.accepted():
            return Optional[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]]()
        try:
            return Optional[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]](submitted.take_work())
        except:
            # Unreachable: a refused submission always holds its work.
            return Optional[StreamWork[Self.P, Self.B, Self.E, Self.K, Self.S, Self.C]]()
