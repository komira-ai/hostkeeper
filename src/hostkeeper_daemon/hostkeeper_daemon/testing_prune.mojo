# =============================================================================
# testing_prune.mojo -- the prunes and the force lock point of the daemon's tests.
# =============================================================================
#
# The port of `NoPrune` and `RecordingPrune` of crates/hostkeeper-daemon/src/testing.rs, and of the `Racer` lock point of
# tests/prune.rs.
#
#   * `NoPrune` deletes nothing: the prune of the tests that do not look at pruning.
#   * `RecordingPrune` is the host's prune (`hostkeeper_steps.prune.prune_with`) that records the service of each call and the
#     versions each was told to protect, and fails a call when told: `fail_next` makes the whole next call fail and delete
#     nothing; `fault_next` makes each point of the deletion of the next call whose `PruneStep.kind` is the one given fail, as a
#     failed removal there would. `noting` makes each call first note how many launches of a step the launcher has seen (the
#     `Probe` of tests/prune.rs).
#   * `TestPrune` is the one prune type of `TestPorts`: it is `NoPrune`, the production `LayoutPrune` or a `RecordingPrune`, so
#     that every prune a test wants is the same `Daemon[TestPorts[H]]`.
#   * `TestLockPoint` is the force lock point of the tests: it does nothing until `park_next` arms it, and then the next force
#     that reaches it is parked until the test releases the gate, with the service's lock held.
#
# Deviations from the Rust: a handle's copies share one state (`ArcPointer` over a `SpinMutex`); the closure of `fault_next` is
# the kind of the points that fail; the `Racer`, which runs a second prune from inside the lock point, is the test's own thread
# while the force is parked; `RecordingPrune.noting` takes the launcher's `LaunchCount` where the Rust `Probe` held the launcher.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_steps._sys import IoError
from hostkeeper_steps.layout import Layout
from hostkeeper_steps.prune import PruneHook, PruneReport, PruneStep, Protected, prune_with
from sync import SpinMutex

from hostkeeper_daemon.locks import ServiceGuard
from hostkeeper_daemon.prune import ForceLockPoint, LayoutPrune, Prune
from hostkeeper_daemon.signal import Gate
from hostkeeper_daemon.testing_launcher_script import LaunchCount


struct NoPrune(Prune, Copyable, Movable):
    """A prune that deletes nothing."""

    def __init__(out self):
        pass

    def prune(self, layout: Layout, protect: Protected, held: ServiceGuard) raises IoError -> PruneReport:
        return PruneReport()


struct _Call(Copyable, Movable):
    var service: String
    var protect: Protected

    def __init__(out self, service: String, protect: Protected):
        self.service = service.copy()
        self.protect = protect.copy()


struct _Fault(Copyable, Movable):
    """A fault the next call of a `RecordingPrune` puts in: the whole call fails with `why`, or each point of the deletion of
    the `kind` fails."""

    var whole: Bool
    var why: String
    var kind: Int

    def __init__(out self, whole: Bool, why: String, kind: Int):
        self.whole = whole
        self.why = why.copy()
        self.kind = kind


struct _RecordingState(Movable):
    var lock: SpinMutex
    var calls: List[_Call]
    var faults: List[_Fault]
    var count: Optional[LaunchCount]
    var noted: List[Int]

    def __init__(out self):
        self.lock = SpinMutex()
        self.calls = List[_Call]()
        self.faults = List[_Fault]()
        self.count = Optional[LaunchCount]()
        self.noted = List[Int]()


struct _Picks(PruneHook, Copyable, Movable):
    """The hook of a call that fails each point of the deletion of one kind: `-1` picks none."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def at(mut self, step: PruneStep) raises IoError:
        if step.kind == self.kind:
            raise IoError.other("the removal was refused")


def _service_of(layout: Layout) -> String:
    """The name of the package directory `layout` is: its last component."""
    var dir = layout.dir()
    while dir.byte_length() > 1 and dir.endswith("/"):
        var shorter = String(dir[byte=: dir.byte_length() - 1])
        dir = shorter^
    var at = dir.rfind("/").or_else(-1)
    if at < 0:
        return dir^
    return String(dir[byte=at + 1:])


struct RecordingPrune(Prune, Copyable, Movable):
    """The host's prune that records the service of each call and what it was told to protect, and fails a call when told. A
    handle: its copies share the record and the faults."""

    var _state: ArcPointer[_RecordingState]

    def __init__(out self):
        self._state = ArcPointer[_RecordingState](_RecordingState())

    @staticmethod
    def new() -> Self:
        """A prune with nothing recorded and no fault."""
        return Self()

    def calls(self) -> List[String]:
        """The service of each call, in order."""
        self._state[].lock.lock()
        var out = List[String]()
        for i in range(len(self._state[].calls)):
            out.append(self._state[].calls[i].service.copy())
        self._state[].lock.unlock()
        return out^

    def protected(self) -> List[Protected]:
        """What each call was told to protect, in order."""
        self._state[].lock.lock()
        var out = List[Protected]()
        for i in range(len(self._state[].calls)):
            out.append(self._state[].calls[i].protect.copy())
        self._state[].lock.unlock()
        return out^

    def fail_next(self, why: String):
        """The next call fails with `why` and deletes nothing."""
        self._state[].lock.lock()
        self._state[].faults.append(_Fault(True, why, -1))
        self._state[].lock.unlock()

    def fault_next(self, kind: Int):
        """In the next call, each point of the deletion whose `PruneStep.kind` is `kind` fails."""
        self._state[].lock.lock()
        self._state[].faults.append(_Fault(False, String(), kind))
        self._state[].lock.unlock()

    def noting(self, count: LaunchCount):
        """From now on each call first notes `count.count()`, then deletes."""
        self._state[].lock.lock()
        self._state[].count = Optional[LaunchCount](count.copy())
        self._state[].lock.unlock()

    def noted(self) -> List[Int]:
        """What `noting`'s count said at each call, in order."""
        self._state[].lock.lock()
        var out = self._state[].noted.copy()
        self._state[].lock.unlock()
        return out^

    def prune(self, layout: Layout, protect: Protected, held: ServiceGuard) raises IoError -> PruneReport:
        var service = _service_of(layout)
        self._state[].lock.lock()
        self._state[].calls.append(_Call(service, protect))
        var count = self._state[].count.copy()
        var fault = Optional[_Fault]()
        if len(self._state[].faults) > 0:
            fault = Optional[_Fault](self._state[].faults.pop(0))
        self._state[].lock.unlock()
        if count:
            var n = count.value().count()
            self._state[].lock.lock()
            self._state[].noted.append(n)
            self._state[].lock.unlock()
        var picks = _Picks(-1)
        if fault:
            if fault.value().whole:
                raise IoError.other(fault.value().why)
            picks = _Picks(fault.value().kind)
        return prune_with(layout, protect, picks)


struct TestPrune(Prune, Copyable, Movable):
    """The prune of `TestPorts`: nothing, the host's `LayoutPrune`, or a `RecordingPrune`."""

    comptime NONE: Int = 0
    comptime LAYOUT: Int = 1
    comptime RECORDING: Int = 2

    var kind: Int
    var _recorder: Optional[RecordingPrune]

    def __init__(out self, kind: Int, var recorder: Optional[RecordingPrune]):
        self.kind = kind
        self._recorder = recorder^

    @staticmethod
    def none() -> Self:
        """A prune that deletes nothing (`NoPrune`)."""
        return Self(Self.NONE, Optional[RecordingPrune]())

    @staticmethod
    def layout() -> Self:
        """The host's prune (`LayoutPrune`)."""
        return Self(Self.LAYOUT, Optional[RecordingPrune]())

    @staticmethod
    def recording(pruner: RecordingPrune) -> Self:
        """`pruner`: it deletes as the host's prune does and records each call."""
        return Self(Self.RECORDING, Optional[RecordingPrune](pruner.copy()))

    def prune(self, layout: Layout, protect: Protected, held: ServiceGuard) raises IoError -> PruneReport:
        if self.kind == Self.LAYOUT:
            return LayoutPrune().prune(layout, protect, held)
        if self.kind == Self.RECORDING:
            return self._recorder.value().prune(layout, protect, held)
        return PruneReport()


struct _PointState(Movable):
    var lock: SpinMutex
    var parked: Optional[Gate]

    def __init__(out self):
        self.lock = SpinMutex()
        self.parked = Optional[Gate]()


struct TestLockPoint(ForceLockPoint, Copyable, Movable):
    """The force lock point of the tests: it does nothing unless armed. A handle: its copies are one point."""

    var _state: ArcPointer[_PointState]

    def __init__(out self):
        self._state = ArcPointer[_PointState](_PointState())

    @staticmethod
    def new() -> Self:
        """A point that does nothing."""
        return Self()

    def park_next(self) -> Gate:
        """The next force that reaches the point is parked there, with the service's lock held, until the test releases the gate;
        `gate.entered(by)` returns once it is parked."""
        var gate = Gate()
        self._state[].lock.lock()
        self._state[].parked = Optional[Gate](gate.copy())
        self._state[].lock.unlock()
        return gate^

    def after_switch_before_prune(self):
        self._state[].lock.lock()
        var gate = self._state[].parked.copy()
        self._state[].parked = Optional[Gate]()
        self._state[].lock.unlock()
        if gate:
            gate.value().park()
