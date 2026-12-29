# =============================================================================
# testing_clock.mojo -- the clock of the daemon's tests: it moves only when told, and a test can see it slept on.
# =============================================================================
#
# The port of the `FakeClock` of crates/hostkeeper-daemon/src/testing.rs: `new` (a sleep moves the clock by its length at once),
# `frozen` (a sleep only yields; the clock moves when the test advances it: for a test with dead-men, which poll by sleeping),
# `sleeps` (a party over once the clock has been slept on that many times more), `park_next_sleep` (the next sleep waits for the
# test: it sees a waiter enter its wait), `advance`, `set_boot_id` and `lose_boot_id`.
#
# Deviations from the Rust (SPEC S7 R7(b)): `hostkeeper_steps.fakes.FakeClock` has no such extras and is not edited, so a
# `TestClock` WRAPS one (a copy of its handle: both read and move one time) and keeps the extras behind its own `ArcPointer`
# and `SpinMutex`. The boot id starts as the wrapped clock's `boot-a` (Rust's `boot-1`). A frozen clock records the sleep
# itself and yields with a 1 ms sleep where Rust calls `yield_now`. `Gate` is `signal.Gate` (the fake's side `park` and the
# test's `entered`/`release`): it is NOT released when dropped, a test calls `release()`.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.fakes import FakeClock

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.signal import Gate
from hostkeeper_daemon.testing_signal import Ending


struct _Extra(Movable):
    var lock: SpinMutex
    var parked: Optional[Gate]
    """The gate the next sleep waits at."""
    var slept: List[UInt64]
    """The seconds of every sleep, in order."""
    var due_at: List[Int]
    """For each party of `sleeps`, the sleep count it is over at."""
    var due: List[Ending]
    """The parties of `sleeps`, in step with `due_at`."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.parked = None
        self.slept = List[UInt64]()
        self.due_at = List[Int]()
        self.due = List[Ending]()


struct TestClock(StepClock, Copyable, Movable):
    """A clock that moves only when a test or a sleep moves it; it starts at second 1000. A handle: its copies are one clock."""

    var _inner: FakeClock
    var _extra: ArcPointer[_Extra]
    var _frozen: Bool

    def __init__(out self, frozen: Bool):
        self._inner = FakeClock()
        self._extra = ArcPointer[_Extra](_Extra())
        self._frozen = frozen

    @staticmethod
    def new() -> Self:
        """A sleep moves the clock by its length at once."""
        return Self(False)

    @staticmethod
    def frozen() -> Self:
        """A sleep only yields (and is recorded): the clock moves when the test advances it."""
        return Self(True)

    def sleeps(self, times: Int) -> Ending:
        """A party over once the clock has been slept on `times` times more than now, with the text `the clock was slept on
        {count} times`. A poller that ticks, then sleeps, has run a whole tick after this call once it has slept twice: what
        that tick would send comes before. Every sleep on the clock counts, so it is for a clock one poller sleeps on."""
        var ending = Ending()
        self._extra[].lock.lock()
        self._extra[].due_at.append(len(self._extra[].slept) + times)
        self._extra[].due.append(ending.copy())
        self._extra[].lock.unlock()
        return ending^

    def park_next_sleep(self) -> Gate:
        """Holds the next sleep on this clock until the test releases the gate: the test sees a waiter enter its wait."""
        var gate = Gate()
        self._extra[].lock.lock()
        self._extra[].parked = Optional[Gate](gate.copy())
        self._extra[].lock.unlock()
        return gate^

    def advance(self, secs: UInt64):
        """Moves the clock, and every copy of it, forward by `secs`."""
        self._inner.advance(secs)

    def reboot(self, id: String):
        """The host booted again: a new boot id."""
        self._inner.reboot(id)

    def set_boot_id(self, id: String):
        """As `reboot`."""
        self._inner.reboot(id)

    def lose_boot_id(self):
        """The boot id can no longer be read: `boot_id` raises `BootIdError` (`the fake clock`) until `set_boot_id` names one."""
        self._inner.reboot(String())

    def slept(self) -> List[UInt64]:
        """The seconds of every sleep, in order."""
        self._extra[].lock.lock()
        var out = self._extra[].slept.copy()
        self._extra[].lock.unlock()
        return out^

    def mono_secs(self) -> UInt64:
        return self._inner.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self._inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        """Waits at the gate when a sleep is parked, then moves the clock by `secs` (a frozen clock only yields), counts the
        sleep and ends the parties of `sleeps` whose count it has reached."""
        self._extra[].lock.lock()
        var gate = self._extra[].parked.copy()
        self._extra[].parked = None
        self._extra[].lock.unlock()
        if gate:
            gate.value().park()
        if self._frozen:
            sleep_ms(1)
        else:
            self._inner.sleep_secs(secs)
        self._extra[].lock.lock()
        self._extra[].slept.append(secs)
        var count = len(self._extra[].slept)
        var over = List[Ending]()
        var over_at = List[Int]()
        var keep_at = List[Int]()
        var keep = List[Ending]()
        for i in range(len(self._extra[].due)):
            if self._extra[].due_at[i] <= count:
                over.append(self._extra[].due[i].copy())
                over_at.append(self._extra[].due_at[i])
            else:
                keep.append(self._extra[].due[i].copy())
                keep_at.append(self._extra[].due_at[i])
        self._extra[].due = keep^
        self._extra[].due_at = keep_at^
        self._extra[].lock.unlock()
        for i in range(len(over)):
            over[i].over("the clock was slept on " + String(over_at[i]) + " times")
