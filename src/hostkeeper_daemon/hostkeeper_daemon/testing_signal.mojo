# =============================================================================
# testing_signal.mojo -- the threads a test runs, and the parties a wait names.
# =============================================================================
#
# The port of the rest of crates/hostkeeper-daemon/src/testing/signal.rs (`Ending`, `Spawned`, `spawn`) and of `lock_waits` of
# testing.rs. `Party`, `Missed`, `Signal`, `Notice` and `Gate` are in `signal` (a production leaf).
#
# An `Ending` is a party something declares over; a `Spawned` is the party of a thread a test runs, over when the thread has
# set its `Slot`: its value, or the error it raised. Both are handles (copies share one state behind an `ArcPointer`, under a
# komira `SpinMutex`).
#
# Deviations from the Rust:
#   * Rust parks a waiter on a channel and calls it when the party is over (`when_over`); a party here is asked `is_over()`
#     and every wait polls with 1 ms sleeps (SPEC S7 R16). The text of a finished `Spawned` is computed when it is asked
#     (`{name} returned {value}`, or `{name} raised {error}` where Rust has `{name} panicked`: a body that raises is the
#     panic), so it needs no `Ending`.
#   * `Spawned.result()` raises when the thread raised (Rust's `join` is `Err` after a panic), and `Spawned` carries no
#     `thread::JoinHandle`: the thread is detached (komira's `NamedThread` dropped without `join`), the slot is the result.
#   * There is no `Spawned.settle` or any wait with a timeout (T10).
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.locks import ServiceLocks
from hostkeeper_daemon.signal import Missed, Party, Signal


struct _EndingState(Movable):
    var lock: SpinMutex
    var over: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.over = None


struct Ending(Party, Copyable, Movable):
    """A party something declares over (a clock seen slept on, a watcher ended): `over` says what ended. A handle."""

    var _state: ArcPointer[_EndingState]

    def __init__(out self):
        self._state = ArcPointer[_EndingState](_EndingState())

    def over(self, ended: String):
        """The party is over: `ended` says what ended. Every wait that names it, now or later, ends with it; a second `over`
        changes nothing."""
        self._state[].lock.lock()
        if not self._state[].over:
            self._state[].over = Optional[String](ended.copy())
        self._state[].lock.unlock()

    def is_over(self) -> Optional[String]:
        """What ended, once `over` was called; `None` before."""
        self._state[].lock.lock()
        var out = self._state[].over.copy()
        self._state[].lock.unlock()
        return out^

    def wait[B: Party](self, by: B) raises Missed:
        """Waits until this ending is over, or `by` is: `Missed` with what `by` ended as when it is first."""
        while True:
            var other = by.is_over()
            if self.is_over():
                return
            if other:
                raise Missed(other.value())
            sleep_ms(1)


struct _SlotState[T: Copyable & Deinitable & Movable](Movable):
    var lock: SpinMutex
    var value: Optional[Self.T]
    var error: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.value = None
        self.error = None


struct Slot[T: Copyable & Deinitable & Movable](Copyable, Movable):
    """The result cell of a spawned job: set once, with a value or with the text of the error the job raised. A handle."""

    var _state: ArcPointer[_SlotState[Self.T]]

    def __init__(out self):
        self._state = ArcPointer[_SlotState[Self.T]](_SlotState[Self.T]())

    def set(self, var value: Self.T):
        """The job returned `value`. The first outcome stands."""
        self._state[].lock.lock()
        if not self._state[].value and not self._state[].error:
            self._state[].value = Optional[Self.T](value^)
        self._state[].lock.unlock()

    def fail(self, error: String):
        """The job raised `error`. The first outcome stands."""
        self._state[].lock.lock()
        if not self._state[].value and not self._state[].error:
            self._state[].error = Optional[String](error.copy())
        self._state[].lock.unlock()

    def is_set(self) -> Bool:
        """Whether the job has ended, with a value or an error."""
        self._state[].lock.lock()
        var done = Bool(self._state[].value) or Bool(self._state[].error)
        self._state[].lock.unlock()
        return done

    def take(self) raises -> Self.T:
        """The value the job returned; raises the job's error text, or says the job has not ended."""
        self._state[].lock.lock()
        var error = self._state[].error.copy()
        var value = self._state[].value.copy()
        self._state[].lock.unlock()
        if error:
            raise Error(error.value())
        if not value:
            raise Error("the job has not ended")
        return value.take()

    def peek(self) -> Optional[Self.T]:
        """A copy of the value the job returned; none while it runs, and none for a job that raised."""
        self._state[].lock.lock()
        var value = self._state[].value.copy()
        self._state[].lock.unlock()
        return value^

    def error(self) -> Optional[String]:
        """The error the job raised, if it did."""
        self._state[].lock.lock()
        var error = self._state[].error.copy()
        self._state[].lock.unlock()
        return error^


struct Spawned[T: Copyable & Deinitable & Movable & Writable](Party, Copyable, Movable):
    """A thread a test runs (an order, an abort): the party of the signals it sends, over when it has ended."""

    var _slot: Slot[Self.T]
    var _name: String

    def __init__(out self, slot: Slot[Self.T], name: String):
        self._slot = slot.copy()
        self._name = name.copy()

    def is_over(self) -> Optional[String]:
        """`{name} returned {value}` once the job returned, `{name} raised {error}` once it raised; `None` while it runs."""
        if not self._slot.is_set():
            return None
        var error = self._slot.error()
        if error:
            return Optional[String](self._name + " raised " + error.value())
        var value = self._slot.peek()
        return Optional[String](self._name + " returned " + String(value.value()))

    def result(self) raises -> Self.T:
        """Waits (polling) until the job has ended, and gives its value; raises what the job raised."""
        while not self._slot.is_set():
            sleep_ms(1)
        return self._slot.take()

    def join(self) raises -> Self.T:
        """As `result`."""
        return self.result()


def lock_waits(locks: ServiceLocks) -> Signal[String]:
    """A signal of the service each time a caller begins to wait for it in `ServiceLocks.wait_let_go` (what an abort does when
    it asks a runner to stop and waits for the order): in place of any hook set before."""
    var signal = Signal[String]()
    locks.on_wait(signal.notice())
    return signal^
