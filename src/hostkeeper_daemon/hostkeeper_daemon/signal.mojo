# =============================================================================
# signal.mojo -- waits that end: the signal a fake sends and a test waits for.
# =============================================================================
#
# The port of the generic half of crates/hostkeeper-daemon/src/testing/signal.rs (`Party`, `Missed`, `Signal`, `Notice`) and
# of the `Gate` of testing.rs, as a production leaf: the service locks, the watchers and the ports need `Notice` and `Gate`,
# and no production module imports a `testing_*` module. `testing_signal` keeps `Ending`, `Slot`, `Spawned`.
#
# A test waits for a signal that a fake (or a hook of the daemon) sends when the daemon reaches a point: a held step
# entered, a unit stopped, a package asked for. Every wait names the `Party` that would send the signal, and it ends with
# the signal or, once that party is over without having sent it, with `Missed`, which says what ended. Nothing reads the
# wall clock: a party is over when its job ended, or when it has been seen past the point where it would have sent the
# signal.
#
# Deviations from the Rust:
#   * Rust parks a waiting thread on a channel and a party calls a `Tell` when it is over. Mojo has no condition variable
#     here (SPEC S7 R16): a wait polls the shared queue with 1 ms sleeps, and a `Party` is asked `is_over()`. The party is
#     asked BEFORE the queue is read, and a party sends its signals before it is over, so a signal sent comes first: a
#     signal sent before its party ended is taken (`Missed` only when the queue was empty after the party was seen over).
#   * `Signal` and `Notice` are two handles of one queue (copies share it) where Rust has a `(Notice, Signal)` pair.
#   * A `Gate` is NOT released when it is dropped (Mojo destroys a value after its last use, not at the end of its scope):
#     a test calls `release()`. A gate counts: each `release()` lets one parked call go, each `park()` is one entry, so a
#     gate used for two holds is released twice, as the Rust channel is sent twice. The fake's side (`park`, `enter`,
#     `wait_released`) is part of this struct, because the gate is one shared state; the test's side is `entered`,
#     `release` and `wait_parked`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.debug_text import debug_str

from hostkeeper_daemon._sys import sleep_ms


trait Party(Copyable, Movable, Deinitable):
    """What sends a signal a test waits for, and can be over without having sent it."""

    def is_over(self) -> Optional[String]:
        """What ended once this party is over (its outcome text), `None` while it runs. A party sends its signals before it is over."""
        ...


struct Missed(Copyable, Equatable, Movable, Writable):
    """A wait ended without its signal: its party was over first."""

    var over: String
    """What ended: the job and how it returned, or what was seen."""

    def __init__(out self, over: String):
        self.over = over.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.over == other.over

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """Rust's Debug text: `Missed { over: "..." }`."""
        writer.write("Missed { over: ", debug_str(self.over), " }")


struct _Queue[T: Copyable & Deinitable](Movable):
    var lock: SpinMutex
    var items: List[Self.T]

    def __init__(out self):
        self.lock = SpinMutex()
        self.items = List[Self.T]()


struct Notice[T: Copyable & Deinitable](Copyable, Movable):
    """The sending end of a `Signal`: what a fake, or a hook of the daemon, holds. A copy sends to the same signal."""

    var _queue: ArcPointer[_Queue[Self.T]]

    def __init__(out self, var queue: ArcPointer[_Queue[Self.T]]):
        self._queue = queue^

    def send(self, var value: Self.T):
        """Sends `value` to the test."""
        self._queue[].lock.lock()
        self._queue[].items.append(value^)
        self._queue[].lock.unlock()


struct Signal[T: Copyable & Deinitable](Copyable, Movable):
    """The test's end of a signal: each `wait` takes the next one, or fails once the party it names is over. A handle: its copies are one signal."""

    var _queue: ArcPointer[_Queue[Self.T]]

    def __init__(out self):
        self._queue = ArcPointer[_Queue[Self.T]](_Queue[Self.T]())

    def notice(self) -> Notice[Self.T]:
        """The sending end of this signal."""
        return Notice[Self.T](self._queue.copy())

    def try_take(self) -> Optional[Self.T]:
        """The next signal sent, if one is there."""
        self._queue[].lock.lock()
        var out = Optional[Self.T]()
        if len(self._queue[].items) > 0:
            out = Optional[Self.T](self._queue[].items.pop(0))
        self._queue[].lock.unlock()
        return out^

    def drain(self) -> List[Self.T]:
        """Every signal sent and not yet taken, in the order they were sent."""
        self._queue[].lock.lock()
        var out = List[Self.T]()
        while len(self._queue[].items) > 0:
            out.append(self._queue[].items.pop(0))
        self._queue[].lock.unlock()
        return out^

    def wait[B: Party](self, by: B) raises Missed -> Self.T:
        """The next signal; `Missed` when `by` is over before it comes. A signal already sent is taken first, however `by` ended."""
        while True:
            var over = by.is_over()
            var got = self.try_take()
            if got:
                return got.take()
            if over:
                raise Missed(over.value())
            sleep_ms(1)


struct _GateState(Movable):
    var lock: SpinMutex
    var entries: Int
    """How many times a held call has entered."""
    var seen: Int
    """How many entries `entered` has reported."""
    var releases: Int
    """How many times the test released the gate."""
    var passed: Int
    """How many releases a parked call has used."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.entries = 0
        self.seen = 0
        self.releases = 0
        self.passed = 0


struct Gate(Copyable, Movable):
    """A launch or a sleep held until the test releases it, and the test's end of it. A handle: its copies are one gate."""

    var _state: ArcPointer[_GateState]

    def __init__(out self):
        self._state = ArcPointer[_GateState](_GateState())

    def enter(self):
        """The fake's side: a held call has started."""
        self._state[].lock.lock()
        self._state[].entries += 1
        self._state[].lock.unlock()

    def wait_released(self):
        """The fake's side: waits (polling) for one release, and uses it."""
        while True:
            self._state[].lock.lock()
            var go = self._state[].releases > self._state[].passed
            if go:
                self._state[].passed += 1
            self._state[].lock.unlock()
            if go:
                return
            sleep_ms(1)

    def park(self):
        """The fake's side: tells the test the held call has started (`enter`), then holds it until the test releases the gate."""
        self.enter()
        self.wait_released()

    def entered[B: Party](self, by: B) raises Missed:
        """Waits until the held call is running, entered by `by`; `Missed` when `by` is over first."""
        while True:
            var over = by.is_over()
            self._state[].lock.lock()
            var there = self._state[].entries > self._state[].seen
            if there:
                self._state[].seen += 1
            self._state[].lock.unlock()
            if there:
                return
            if over:
                raise Missed(over.value())
            sleep_ms(1)

    def release(self):
        """Lets one held call end (the next, when none is parked yet)."""
        self._state[].lock.lock()
        self._state[].releases += 1
        self._state[].lock.unlock()

    def wait_parked(self):
        """Waits (polling, no party) until a held call has entered."""
        while True:
            self._state[].lock.lock()
            var there = self._state[].entries > 0
            self._state[].lock.unlock()
            if there:
                return
            sleep_ms(1)
