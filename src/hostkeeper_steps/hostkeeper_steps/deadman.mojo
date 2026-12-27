# =============================================================================
# deadman.mojo -- the dead-man: the bound of the running step, enforced from a lane
# of its own.
# =============================================================================
#
# The port of crates/hostkeeper-steps/src/deadman.rs (`Watch`, `DeadMan`).
#
# The runner arms the watch with the unit it is about to start and the second (on the monotonic clock) the step must end
# by, and disarms it when the step has ended. The dead-man looks at the watch and, when the second has passed with the step
# still armed, stops its unit. It does not wait for the runner, which is blocked in the launcher for as long as the step
# lives. The step that was stopped ends without an exit code, which the runner reads as a failure and runs `rollback` for.
#
# The runner arms every step it launches (a `prepare` whose manifest timeout is 0 with the updater's ceiling, a `verify` with
# the earlier of its bound and the end of the verify window); a run given `Bound.unbounded()` by another caller is not armed.
#
# A stop that fails is tried again at every tick, and kept on the arming: when the step ends before a stop has worked,
# `Watch.disarm` gives the runner the error, and the runner stops with `RunError.unstopped` rather than read a step that ran
# past its bound. A stop under way is part of the arming (`Watch.stopping`): a step that ends while the dead-man is stopping
# it is not disarmed until that stop has ended, so its outcome reaches the runner either way. The launcher's `stop` therefore
# never disarms the watch itself: it would wait for its own end.
#
# The protocol (which the tests pin): `arm` replaces any arming and gives it a new number; `tick` marks the due arming as
# stopping under the lock, calls `StepLauncher.stop` WITHOUT the lock (it may block for long, and may itself arm), then marks
# only the arming of that number (a re-arm during the stop has a new number and is left as it is) as no longer stopping, and
# as stopped when the stop worked, keeps the error of a failed one on it, and signals `settled`.
#
# Deviations from the Rust:
#   * `Watch` is a Copyable handle: its state sits behind an `ArcPointer`, guarded by komira's `SpinMutex`, where Rust has an
#     `Arc<Watch>` with a `Mutex`; the copies share one watch. A `SpinMutex` does not poison, so there is nothing to ignore.
#   * The wait of `disarm` for a stop under way uses komira's `Condvar` (`settled`), whose wait needs a `Clock` and a deadline:
#     it waits in slices of one millisecond against komira's `MonotonicClock` and looks at the state again after each, and
#     leaves only when no stop is under way, so no timeout decides the result and no signal can be lost.
#   * `DeadMan` has no `spawn`: komira has no thread handle at this commit, so the caller provides the thread (the daemon runs
#     `run` on its dead-man lane; the tests run it on the test's own thread, or with komira's `fork_join`). `run` takes the
#     flag that ends it as a `StopFlag`, a shared atomic flag handle where Rust has an `Arc<AtomicBool>`.
#   * The errors are `LaunchError` values, not `Arc<LaunchError>`: the watch and the tick each hold a copy.
#   * `DeadMan` is generic over its launcher and its clock (`StepLauncher`, `StepClock` handles whose copies share state) where
#     Rust holds `Arc<dyn ...>`.
# =============================================================================

from std.memory import ArcPointer

from atomic_alias import AtomicI32
from clock import MonotonicClock
from sync import Condvar, SpinMutex

from hostkeeper_steps.clock import StepClock
from hostkeeper_steps.launcher import LaunchError, StepLauncher


# How long `disarm` waits for the signal at a time before it looks at the state again.
comptime _SLICE_NS = UInt64(1_000_000)


struct _FlagCell(Movable):
    var flag: AtomicI32

    def __init__(out self):
        self.flag = AtomicI32(Int32(0))


struct StopFlag(Copyable, Movable):
    """A flag one thread sets to end the dead-man's `run` on another. A handle: its copies share the flag."""

    var _cell: ArcPointer[_FlagCell]

    def __init__(out self):
        """A flag that is not set."""
        self._cell = ArcPointer[_FlagCell](_FlagCell())

    def request(self):
        """Sets the flag, for every copy of it."""
        self._cell[].flag.store(Int32(1))

    def is_set(self) -> Bool:
        """Whether the flag is set."""
        return self._cell[].flag.load() != Int32(0)


struct _Active(Copyable, Movable):
    var arm: UInt64
    """Which arming this is: the unit name repeats for the next try of a step."""
    var unit: String
    var deadline_secs: UInt64
    var stopped: Bool
    var stopping: Bool
    """The dead-man is in `StepLauncher.stop` for this arming."""
    var stop_error: Optional[LaunchError]
    """The error of the last try to stop this arming, none once a stop worked."""

    def __init__(out self, arm: UInt64, unit: String, deadline_secs: UInt64):
        self.arm = arm
        self.unit = unit.copy()
        self.deadline_secs = deadline_secs
        self.stopped = False
        self.stopping = False
        self.stop_error = None


struct _Due(Copyable, Movable):
    var unit: String
    var arm: UInt64

    def __init__(out self, unit: String, arm: UInt64):
        self.unit = unit.copy()
        self.arm = arm


struct _WatchState(Movable):
    var lock: SpinMutex
    var settled: Condvar
    """Signalled when a stop under way has ended."""
    var armed: UInt64
    var active: Optional[_Active]
    var last_error: Optional[LaunchError]
    var disarming: Int
    """Disarms waiting for a stop under way."""

    def __init__(out self):
        self.lock = SpinMutex()
        self.settled = Condvar()
        self.armed = 0
        self.active = None
        self.last_error = None
        self.disarming = 0


struct Watch(Copyable, Movable):
    """What the runner tells the dead-man. A handle: its copies are one watch."""

    var _state: ArcPointer[_WatchState]

    def __init__(out self):
        self._state = ArcPointer[_WatchState](_WatchState())

    def arm(self, unit: String, deadline_secs: UInt64):
        """The step in `unit` must end by `deadline_secs` on the monotonic clock. It replaces any arming."""
        self._state[].lock.lock()
        self._state[].armed += 1
        var arm = self._state[].armed
        self._state[].active = Optional[_Active](_Active(arm, unit, deadline_secs))
        self._state[].lock.unlock()

    def _stopping_now(self) -> Bool:
        """Whether a stop is under way (the lock is held)."""
        if self._state[].active:
            return self._state[].active.value().stopping
        return False

    def disarm(self) -> Optional[LaunchError]:
        """The step ended. The error of the dead-man's stop when the step passed its bound and the dead-man could not stop it,
        none otherwise. A stop under way is waited for first, so that its outcome is not lost with the arming."""
        self._state[].lock.lock()
        self._state[].disarming += 1
        while self._stopping_now():
            self._state[].lock.unlock()
            # Signalled when the stop ends; a signal given before the wait is kept, and a slice ends without one, so the state
            # is looked at again either way.
            var clock = MonotonicClock()
            _ = self._state[].settled.wait_until(clock, clock.now_ns() + _SLICE_NS)
            self._state[].lock.lock()
        self._state[].disarming -= 1
        var taken = self._state[].active.copy()
        self._state[].active = None
        self._state[].lock.unlock()
        if taken:
            return taken.value().stop_error.copy()
        return None

    def disarm_waiting(self) -> Bool:
        """Whether a `disarm` is waiting for a stop under way now: what a test watches for before it lets the stop end, so
        that it knows the disarm came first."""
        self._state[].lock.lock()
        var waiting = self._state[].disarming > 0
        self._state[].lock.unlock()
        return waiting

    def stopping(self) -> Bool:
        """Whether the dead-man is stopping the armed step now."""
        self._state[].lock.lock()
        var now = self._stopping_now()
        self._state[].lock.unlock()
        return now

    def last_error(self) -> Optional[LaunchError]:
        """The last error of stopping a unit, none when the last stop worked. A tick that has nothing to stop leaves it as it
        is."""
        self._state[].lock.lock()
        var error = self._state[].last_error.copy()
        self._state[].lock.unlock()
        return error^

    def _begin_stop[C: StepClock](self, clock: C) -> Optional[_Due]:
        """Marks the armed step as being stopped when its second has passed (the clock is read with the lock held), and says
        which it is."""
        self._state[].lock.lock()
        var now = clock.mono_secs()
        var due = Optional[_Due]()
        if self._state[].active:
            var active = self._state[].active.value().copy()
            if not active.stopped and not active.stopping and now >= active.deadline_secs:
                active.stopping = True
                due = Optional[_Due](_Due(active.unit, active.arm))
                self._state[].active = Optional[_Active](active^)
        self._state[].lock.unlock()
        return due^

    def _end_stop(self, arm: UInt64, error: Optional[LaunchError]):
        """The stop of the arming numbered `arm` has ended with `error` (none when it worked): only that arming is marked, the
        next try of the step may be armed meanwhile. Signals the disarm waiting for it."""
        self._state[].lock.lock()
        if Bool(self._state[].active) and self._state[].active.value().arm == arm:
            var active = self._state[].active.value().copy()
            active.stopping = False
            active.stopped = not error
            active.stop_error = error.copy()
            self._state[].active = Optional[_Active](active^)
        self._state[].lock.unlock()
        self._state[].settled.notify()

    def _set_last_error(self, error: Optional[LaunchError]):
        self._state[].lock.lock()
        self._state[].last_error = error.copy()
        self._state[].lock.unlock()


struct DeadMan[L: StepLauncher, C: StepClock](Copyable, Movable):
    """Enforces the deadline of the armed step."""

    var _watch: Watch
    var _launcher: Self.L
    var _clock: Self.C

    def __init__(out self, watch: Watch, var launcher: Self.L, var clock: Self.C):
        self._watch = watch.copy()
        self._launcher = launcher^
        self._clock = clock^

    def tick(self) raises LaunchError -> Bool:
        """Looks at the watch once: stops the armed step if its second has passed. True when it stopped one; the error of the
        stop when it failed. A step is stopped once; a stop that failed is tried again at the next tick."""
        var due = self._watch._begin_stop(self._clock)
        if not due:
            return False
        var unit = due.value().unit.copy()
        var arm = due.value().arm
        var error = Optional[LaunchError]()
        try:
            self._launcher.stop(unit)
        except e:
            error = Optional[LaunchError](e.copy())
        self._watch._end_stop(arm, error)
        if error:
            raise error.value().copy()
        return True

    def run(self, stop: StopFlag, poll_secs: UInt64):
        """Ticks every `poll_secs` until `stop` is set, which is looked at before each tick. An error of stopping a unit is kept
        in the watch (`Watch.last_error`) until a stop works, and the next tick tries again."""
        while not stop.is_set():
            try:
                if self.tick():
                    self._watch._set_last_error(None)
            except e:
                self._watch._set_last_error(Optional[LaunchError](e.copy()))
            self._clock.sleep_secs(poll_secs)
