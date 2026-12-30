# =============================================================================
# watchers.mojo -- the post-success watchers the daemon runs (design section 6.4).
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/watchers.rs: `verify` again every `retry_after_secs` (30 seconds when the hook
# gives none, at most 3600) until it succeeds without `promotion_pending`, the promotion ceiling passes, or `verify` fails. The
# watcher is the step runner's (`StepRunner.run()` of an update whose record is in it): it never runs `rollback`, and its
# ceiling is measured from the record's `watching` stamp.
#
# Each watcher runs on a thread the daemon owns, one per service at most. It holds no lock between its runs of `verify`. A new
# order of the service stops it before the order's runner reads the record (`Ctx.runner`): the watcher's sleep and its next
# launch see the stop at once, a `verify` under way ends first, and the order's run then stops that `verify`'s unit by name and
# goes on (the runner's own behaviour for a watcher a new order replaces). The daemon stops and waits for every watcher when it
# ends (`Watchers.end_all`, called by the daemon's `_StopOnDrop`).
#
# Deviations from the Rust:
#   * `Watchers` is a handle (copies share one table), NOT generic: the thread is a komira `NamedThread` that is detached, and
#     its end is a result cell the table keeps (an `ArcPointer` over a `SpinMutex`), where Rust keeps the `JoinHandle`. A wait
#     for a watcher polls its cell with 1 ms sleeps (no `Condvar`, SPEC S7 R16). `Drop for Watchers` is `end_all`, which the
#     daemon's `_StopOnDrop` calls: a thread body never holds the `Daemon` (R18), so the watchers are ended by the one place
#     that knows the last copy of the daemon is gone.
#   * `WatchEnd` is a struct (a finished update, or the runner's error), `Supervise` is a trait where Rust boxes a `FnOnce`. A
#     `Supervise` must be Copyable too: a thread that cannot start still owes the supervisor the end it is given.
#   * The hooks `on_stop` and `on_end` are `Notice[String]` (the production leaf of `signal`): the service name is sent to the
#     test.
#   * `Yielding` and `SlicedClock` are generic over the daemon's launcher and clock (handles whose copies share state). Their
#     stop flag is the dead-man's `StopFlag`.
#   * A watcher thread that cannot start ends at once with `RunError.LAUNCH` (`LaunchError.LAUNCHER`, "the watcher thread could
#     not start: ..."), which `supervise` is given, so it is an alert; Rust's `thread::spawn` panics instead.
#   * `Watchers.named` gives the threads another name, so that a test can make the platform refuse it (over 15 bytes) and the
#     start of a thread fail; `Watchers()` names them `hk-watch`.
#   * `WatchEnd`'s text shows a `RunError` as its Display, where Rust's Debug of the result shows the variant.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_config.names import ServiceName
from hostkeeper_steps.clock import BootId, BootIdError, StepClock
from hostkeeper_steps.deadman import StopFlag
from hostkeeper_steps.launcher import (
    AdditiveCall,
    LaunchError,
    StepCall,
    StepExit,
    StepLauncher,
    ToolCall,
    ToolExit,
    no_additive,
    no_tool,
)
from hostkeeper_steps.order import RunError, UpdateOrder
from hostkeeper_steps.record import Finished
from hostkeeper_steps.runner import StepRunner
from hostkeeper_steps.switch import NoBuiltin, NoSwitch

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.signal import Notice

comptime STOPPED = "the post-success watcher was stopped by a new order or by the daemon's end"
"""What a stopped watcher's launcher answers (`LaunchError.LAUNCHER`): the run is not started."""

comptime _THREAD_NAME = "hk-watch"
"""The name of a watcher's thread (at most 15 bytes)."""


struct WatchEnd(Copyable, Movable, Writable):
    """What a watcher's thread ends with: the runner's verdict, or why it stopped without one (Rust's `Result<Finished, RunError>`)."""

    var finished: Optional[Finished]
    """The verdict, when the runner reached one."""
    var error: Optional[RunError]
    """Why the runner stopped without one."""

    def __init__(out self, var finished: Optional[Finished], var error: Optional[RunError]):
        self.finished = finished^
        self.error = error^

    @staticmethod
    def ok(var finished: Finished) -> Self:
        """`Ok(finished)`."""
        return Self(Optional[Finished](finished^), Optional[RunError]())

    @staticmethod
    def failed(var error: RunError) -> Self:
        """`Err(error)`."""
        return Self(Optional[Finished](), Optional[RunError](error^))

    def is_ok(self) -> Bool:
        """Whether the runner reached a verdict."""
        return Bool(self.finished)

    def write_to(self, mut writer: Some[Writer]):
        """`Ok(<Finished>)` or `Err(<RunError>)`."""
        if self.finished:
            writer.write("Ok(", self.finished.value(), ")")
        else:
            writer.write("Err(", self.error.value(), ")")


trait Supervise(Copyable, Deinitable, Movable):
    """What the daemon does on the watcher's thread with how it ended, before the thread ends (Rust's `Box<dyn FnOnce(&WatchEnd)>`)."""

    def end(self, end: WatchEnd):
        """Called once, on the watcher's thread, with how the watcher ended."""
        ...


struct Yielding[L: StepLauncher](StepLauncher, Copyable, Movable):
    """The launcher of a watcher: the daemon's, except that once the watcher is stopped no run starts. A stop of a unit is always
    passed on."""

    var inner: Self.L
    """The daemon's launcher."""
    var stop_flag: StopFlag
    """Set when the watcher is stopped."""

    def __init__(out self, var inner: Self.L, stop_flag: StopFlag):
        self.inner = inner^
        self.stop_flag = stop_flag.copy()

    def run(self, call: StepCall) raises LaunchError -> StepExit:
        if self.stop_flag.is_set():
            raise LaunchError.launcher(String(STOPPED))
        return self.inner.run(call)

    def stop(self, unit: String) raises LaunchError:
        self.inner.stop(unit)

    def run_additive(self, call: AdditiveCall) raises LaunchError -> StepExit:
        """A watcher never runs an additive step: the trait default."""
        raise no_additive(call)

    def run_tool(self, call: ToolCall) raises LaunchError -> ToolExit:
        """A watcher never runs a tool: the trait default."""
        raise no_tool(call)


struct SlicedClock[C: StepClock](StepClock, Copyable, Movable):
    """The clock of a watcher: the daemon's, except that a wait is made of one-second waits and ends as soon as the watcher is
    stopped, so a stop never waits out a poll of up to an hour."""

    var inner: Self.C
    """The daemon's clock."""
    var stop_flag: StopFlag
    """Set when the watcher is stopped."""

    def __init__(out self, var inner: Self.C, stop_flag: StopFlag):
        self.inner = inner^
        self.stop_flag = stop_flag.copy()

    def mono_secs(self) -> UInt64:
        return self.inner.mono_secs()

    def boot_id(self) raises BootIdError -> BootId:
        return self.inner.boot_id()

    def sleep_secs(self, secs: UInt64):
        var left = secs
        while left > UInt64(0) and not self.stop_flag.is_set():
            self.inner.sleep_secs(UInt64(1))
            left -= UInt64(1)


struct _Cell(Movable):
    """What a watcher's thread leaves: it is finished once its thread has done everything, `end` is what it ended with."""

    var lock: SpinMutex
    var finished: Bool
    var end: Optional[WatchEnd]

    def __init__(out self):
        self.lock = SpinMutex()
        self.finished = False
        self.end = Optional[WatchEnd]()


def _is_finished(cell: ArcPointer[_Cell]) -> Bool:
    cell[].lock.lock()
    var done = cell[].finished
    cell[].lock.unlock()
    return done


def _finish(cell: ArcPointer[_Cell], var end: WatchEnd):
    """The thread is over: its end is kept, then the cell says so."""
    cell[].lock.lock()
    cell[].end = Optional[WatchEnd](end^)
    cell[].finished = True
    cell[].lock.unlock()


def _wait_end(cell: ArcPointer[_Cell]) -> Optional[WatchEnd]:
    """Waits (polling) for the thread to be over: what it ended with."""
    while True:
        cell[].lock.lock()
        var done = cell[].finished
        var end = Optional[WatchEnd]()
        if done:
            end = cell[].end.copy()
        cell[].lock.unlock()
        if done:
            return end^
        sleep_ms(1)


struct _Watcher(Copyable, Movable):
    var stop_flag: StopFlag
    var cell: ArcPointer[_Cell]

    def __init__(out self, stop_flag: StopFlag, cell: ArcPointer[_Cell]):
        self.stop_flag = stop_flag.copy()
        self.cell = cell.copy()


struct _Table(Movable):
    """The watchers by service name (two parallel lists, as the service locks are)."""

    var lock: SpinMutex
    var names: List[String]
    var watchers: List[_Watcher]

    def __init__(out self):
        self.lock = SpinMutex()
        self.names = List[String]()
        self.watchers = List[_Watcher]()

    def find(self, service: String) -> Int:
        for i in range(len(self.names)):
            if self.names[i] == service:
                return i
        return -1


struct _Hooks(Movable):
    """Told of each watcher a caller of `stop` has told to stop (`on_stop`), and of each watcher whose thread is about to end
    (`on_end`)."""

    var lock: SpinMutex
    var on_stop: Optional[Notice[String]]
    var on_end: Optional[Notice[String]]

    def __init__(out self):
        self.lock = SpinMutex()
        self.on_stop = Optional[Notice[String]]()
        self.on_end = Optional[Notice[String]]()


def _tell(hooks: ArcPointer[_Hooks], stop: Bool, service: String):
    """Sends `service` to the hook, when one is set, outside the hooks' lock."""
    hooks[].lock.lock()
    var notice = Optional[Notice[String]]()
    if stop:
        notice = hooks[].on_stop.copy()
    else:
        notice = hooks[].on_end.copy()
    hooks[].lock.unlock()
    if notice:
        notice.value().send(service.copy())


struct _WatchBody[L: StepLauncher, C: StepClock, B: Supervise](ThreadBody, Movable):
    """What a watcher's thread runs: the runner, the order, and what to do when it has ended. It holds no `Daemon` and no `Ctx`."""

    var runner: StepRunner[Yielding[Self.L], SlicedClock[Self.C], NoSwitch, NoBuiltin]
    var order: UpdateOrder
    var supervise: Self.B
    var service: String
    var hooks: ArcPointer[_Hooks]
    var cell: ArcPointer[_Cell]

    def __init__(
        out self,
        var runner: StepRunner[Yielding[Self.L], SlicedClock[Self.C], NoSwitch, NoBuiltin],
        var order: UpdateOrder,
        var supervise: Self.B,
        service: String,
        hooks: ArcPointer[_Hooks],
        cell: ArcPointer[_Cell],
    ):
        self.runner = runner^
        self.order = order^
        self.supervise = supervise^
        self.service = service.copy()
        self.hooks = hooks.copy()
        self.cell = cell.copy()

    def _end(self) -> WatchEnd:
        try:
            return WatchEnd.ok(self.runner.run(self.order))
        except e:
            return WatchEnd.failed(e.copy())

    def run(mut self) raises:
        var end = self._end()
        self.supervise.end(end)
        _tell(self.hooks, False, self.service)
        _finish(self.cell, end^)


struct Watchers(Copyable, Movable):
    """The daemon's watchers, by service. A handle: its copies are one table."""

    var _table: ArcPointer[_Table]
    var _hooks: ArcPointer[_Hooks]
    var _thread: String
    """The name a watcher's thread is given."""

    def __init__(out self):
        self._table = ArcPointer[_Table](_Table())
        self._hooks = ArcPointer[_Hooks](_Hooks())
        self._thread = String(_THREAD_NAME)

    @staticmethod
    def named(thread: String) -> Self:
        """Watchers whose threads are named `thread`: a name the platform refuses (over 15 bytes) is a watcher whose thread cannot
        start, which ends at once with the launcher's error."""
        var made = Self()
        made._thread = thread.copy()
        return made^

    def start[
        L: StepLauncher, C: StepClock, B: Supervise
    ](
        self,
        service: ServiceName,
        var runner: StepRunner[Yielding[L], SlicedClock[C], NoSwitch, NoBuiltin],
        var order: UpdateOrder,
        stop: StopFlag,
        var supervise: B,
    ) -> Bool:
        """Starts the watcher of `service`, `order` run by `runner` on a thread of its own, and `supervise` given how it ended;
        `stop` must be the flag `runner`'s launcher and clock were made with (`Yielding`, `SlicedClock`). `False`, and nothing
        started, while a watcher of the service runs. Only the start pass and the verbs start watchers."""
        var name = service.as_str()
        self._table[].lock.lock()
        var at = self._table[].find(name)
        if at >= 0 and not _is_finished(self._table[].watchers[at].cell):
            self._table[].lock.unlock()
            return False
        var cell = ArcPointer[_Cell](_Cell())
        var failure = Optional[String]()
        try:
            var body = _WatchBody[L, C, B](runner^, order^, supervise.copy(), name, self._hooks, cell)
            var thread = NamedThread[_WatchBody[L, C, B]](self._thread.copy(), body^)
            # Detached: it ends with its cell, which the table keeps.
            _ = thread^
        except e:
            failure = Optional[String](String(e))
        var entry = _Watcher(stop, cell)
        # A watcher that had ended is replaced; what it ended with was already reported.
        if at >= 0:
            self._table[].watchers[at] = entry^
        else:
            self._table[].names.append(name.copy())
            self._table[].watchers.append(entry^)
        self._table[].lock.unlock()
        if failure:
            var end = WatchEnd.failed(
                RunError.from_launch(
                    LaunchError.launcher("the watcher thread could not start: " + failure.value())
                )
            )
            supervise.end(end)
            _finish(cell, end^)
        return True

    def running(self, service: ServiceName) -> Bool:
        """Whether a watcher of `service` is running."""
        self._table[].lock.lock()
        var at = self._table[].find(service.as_str())
        var alive = at >= 0 and not _is_finished(self._table[].watchers[at].cell)
        self._table[].lock.unlock()
        return alive

    def stop(self, service: ServiceName) -> Optional[WatchEnd]:
        """Stops the watcher of `service` and waits for it to end: what it ended with, none when there was no watcher."""
        var name = service.as_str()
        self._table[].lock.lock()
        var at = self._table[].find(name)
        if at < 0:
            self._table[].lock.unlock()
            return Optional[WatchEnd]()
        var watcher = self._table[].watchers[at].copy()
        _ = self._table[].names.pop(at)
        _ = self._table[].watchers.pop(at)
        # Set while the table is held: once `running` says no, the watcher is told.
        watcher.stop_flag.request()
        self._table[].lock.unlock()
        _tell(self._hooks, True, name)
        return _wait_end(watcher.cell)

    def wait(self, service: ServiceName) -> Optional[WatchEnd]:
        """Waits for the watcher of `service` to end by itself: what it ended with, none when there was no watcher."""
        self._table[].lock.lock()
        var at = self._table[].find(service.as_str())
        if at < 0:
            self._table[].lock.unlock()
            return Optional[WatchEnd]()
        var watcher = self._table[].watchers[at].copy()
        _ = self._table[].names.pop(at)
        _ = self._table[].watchers.pop(at)
        self._table[].lock.unlock()
        return _wait_end(watcher.cell)

    def on_stop(self, notice: Notice[String]):
        """Sends `notice` the service each time `stop` has told a watcher to stop, before it waits for it, in place of any hook
        set before: what a test watches for to know that an order is stopping a watcher."""
        self._hooks[].lock.lock()
        self._hooks[].on_stop = Optional[Notice[String]](notice.copy())
        self._hooks[].lock.unlock()

    def on_end(self, notice: Notice[String]):
        """Sends `notice` the service on a watcher's thread as it ends, after the daemon has been given how it ended, in place
        of any hook set before; watchers started before are told too."""
        self._hooks[].lock.lock()
        self._hooks[].on_end = Optional[Notice[String]](notice.copy())
        self._hooks[].lock.unlock()

    def end_all(self):
        """The daemon ends: every watcher is told to stop, then waited for. Safe to call again."""
        self._table[].lock.lock()
        var all = self._table[].watchers.copy()
        self._table[].names.clear()
        self._table[].watchers.clear()
        for i in range(len(all)):
            all[i].stop_flag.request()
        self._table[].lock.unlock()
        for i in range(len(all)):
            _ = _wait_end(all[i].cell)
