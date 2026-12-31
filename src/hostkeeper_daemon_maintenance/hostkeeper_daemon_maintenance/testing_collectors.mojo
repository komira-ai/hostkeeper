# =============================================================================
# testing_collectors.mojo -- the collectors, the dispatchers and the rig of the look tests.
# =============================================================================
#
# `ScriptedCollector` (the `Scripted` of maintenance_facts_tests.rs: an answer the test can change behind a handle, and a
# record of its calls), its two kinds `updating` (`Updating`: the package updates the look says are due) and `slow` (`Slow`:
# takes seconds of the clock, then fails `the lock was held`), `ScriptedSet` (the `Vec<Box<dyn Collector>>` of the tests; one
# closed type serves every kind, so a set holds any mix), `ManualDispatch` (the `ManualDispatch` of hostkeeper_link::testing),
# `ProbeJob` (a job that records that it ran or was abandoned, for the dispatcher tests), `FailingJob` (a job that records that
# it ran and then raises) and `Rig`/`rig`/`simple` (the sink and the fakes it was given).
#
# Deviation, `ManualDispatch`: the Rust one keeps boxed closures and runs them on the test's thread; a Mojo `Dispatch.start` is
# generic over the job type, which a queue cannot hold, so each job runs on a real `NamedThread` (`hk-test-look`) parked on a
# per-job gate: `run_next` releases the oldest gate and WAITS until the job ended (a flag the body sets; polling `yield_now`,
# no sleep, no timing asserted), so the look is over when it returns; `drop_next` releases the oldest with an abandon flag (the
# body calls `job.abandon()` and does not run); `pending` counts jobs started and not yet released. The died-worker half of the
# Rust test is not ported (a collector cannot kill the worker).
#
# Beyond the list the API gave: `FailingJob` and `ManualDispatch.errors` kept the text a job raised, so the arm of the parked
# body that catches a raising job is run by a test.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort

from sync import SpinMutex
from async_rt.runtime.named_thread import NamedThread, ThreadBody

from hostkeeper_steps._sys import yield_now
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_maintenance.collect import Collector, CollectorSet, Look, Section, linux_item
from hostkeeper_daemon_maintenance.facts import MaintenanceFacts
from hostkeeper_daemon_maintenance.linux_scope import LinuxScope
from hostkeeper_daemon_maintenance.look_ports import Dispatch, LookJob
from hostkeeper_daemon_maintenance.unix_source import UnixSource
from hostkeeper_daemon_maintenance.testing_look import FixedOwn, RecordingLog, START


comptime WAIT_POLLS: Int = 200_000_000
"""How many times a wait looks before it gives up and aborts (a count of looks, not a time)."""

comptime TEST_THREAD: String = "hk-test-look"
"""The name of the threads a `ManualDispatch` starts (12 bytes)."""


struct Found(Copyable, Movable):
    """A package update the `updating` collector finds."""

    var package: String
    var security: Bool
    var kernel: Bool

    def __init__(out self, package: String, security: Bool, kernel: Bool):
        self.package = package.copy()
        self.security = security
        self.kernel = kernel


struct _AnswerCell(Movable):
    var lock: SpinMutex
    var section: Section
    var error: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.section = Section.empty()
        self.error = None


struct ScriptedCollector(Collector, Copyable, Movable):
    """A collector whose answer a test can change; its copies share the answer and the calls."""

    comptime ANSWER: Int = 0
    """Gives the answer it holds."""
    comptime UPDATING: Int = 1
    """Gives the due items of its `Found` list that the look says are due, as `linux_item(package, "1", "2", security, kernel)`."""
    comptime SLOW: Int = 2
    """Advances its clock by `secs`, then fails `the lock was held`."""

    var kind: Int
    var _name: String
    var _calls: Notes
    var _found: List[Found]
    var _clock: UnixSource
    var _secs: UInt64
    var _cell: ArcPointer[_AnswerCell]

    def __init__(
        out self,
        name: String,
        kind: Int,
        calls: Notes,
        var found: List[Found],
        clock: UnixSource,
        secs: UInt64,
    ):
        self.kind = kind
        self._name = name.copy()
        self._calls = calls.copy()
        self._found = found^
        self._clock = clock.copy()
        self._secs = secs
        self._cell = ArcPointer[_AnswerCell](_AnswerCell())

    @staticmethod
    def answering(name: String, var section: Section, calls: Notes) -> Self:
        """A collector `name` that gives `section`."""
        var out = Self(name, Self.ANSWER, calls, List[Found](), UnixSource.manual(START), 0)
        out.succeed(section^)
        return out^

    @staticmethod
    def failing(name: String, why: String, calls: Notes) -> Self:
        """A collector `name` that fails with `why`."""
        var out = Self(name, Self.ANSWER, calls, List[Found](), UnixSource.manual(START), 0)
        out.fail(why)
        return out^

    @staticmethod
    def updating(var found: List[Found], calls: Notes) -> Self:
        """The collector `updating` that finds `found`."""
        return Self("updating", Self.UPDATING, calls, found^, UnixSource.manual(START), 0)

    @staticmethod
    def slow(clock: UnixSource, secs: UInt64, calls: Notes) -> Self:
        """The collector `slow`: it takes `secs` of `clock`, then fails."""
        return Self("slow", Self.SLOW, calls, List[Found](), clock, secs)

    def succeed(self, var section: Section):
        """From now on gives `section`."""
        self._cell[].lock.lock()
        self._cell[].section = section^
        self._cell[].error = None
        self._cell[].lock.unlock()

    def fail(self, why: String):
        """From now on fails with `why`."""
        self._cell[].lock.lock()
        self._cell[].error = Optional[String](why.copy())
        self._cell[].lock.unlock()

    def calls_made(self) -> Int:
        """How many times `collect` ran: the lines of this collector's name in the shared calls."""
        var count = 0
        var lines = self._calls.lines()
        for i in range(len(lines)):
            if lines[i] == self._name:
                count += 1
        return count

    def name(self) -> String:
        return self._name.copy()

    def collect(self, look: Look) raises String -> Section:
        self._calls.add(self._name)
        if self.kind == Self.UPDATING:
            var section = Section.empty()
            for i in range(len(self._found)):
                var found = self._found[i].copy()
                if look.due(found.package, found.security, found.kernel):
                    section.due.append(linux_item(found.package, "1", "2", found.security, found.kernel))
            return section^
        if self.kind == Self.SLOW:
            self._clock.advance(self._secs)
            raise String("the lock was held")
        self._cell[].lock.lock()
        var error = self._cell[].error.copy()
        var section = self._cell[].section.copy()
        self._cell[].lock.unlock()
        if error:
            raise error.value().copy()
        return section^


struct ScriptedSet(CollectorSet, Copyable, Movable):
    """The collectors of a rig, in order."""

    var collectors: List[ScriptedCollector]

    def __init__(out self):
        self.collectors = List[ScriptedCollector]()

    def __init__(out self, var collectors: List[ScriptedCollector]):
        self.collectors = collectors^

    @staticmethod
    def of(first: ScriptedCollector) -> Self:
        var all = List[ScriptedCollector]()
        all.append(first.copy())
        return Self(all^)

    @staticmethod
    def of2(first: ScriptedCollector, second: ScriptedCollector) -> Self:
        var all = List[ScriptedCollector]()
        all.append(first.copy())
        all.append(second.copy())
        return Self(all^)

    @staticmethod
    def of3(first: ScriptedCollector, second: ScriptedCollector, third: ScriptedCollector) -> Self:
        var all = List[ScriptedCollector]()
        all.append(first.copy())
        all.append(second.copy())
        all.append(third.copy())
        return Self(all^)

    def count(self) -> Int:
        return len(self.collectors)

    def name_at(self, i: Int) -> String:
        return self.collectors[i].name()

    def collect_at(self, i: Int, look: Look) raises String -> Section:
        if i < 0 or i >= len(self.collectors):
            raise "no collector " + String(i)
        return self.collectors[i].collect(look)


struct _Probe(Movable):
    var lock: SpinMutex
    var ran: Int
    var abandoned: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.ran = 0
        self.abandoned = 0


struct Probe(Copyable, Movable):
    """What a job reports to its test; its copies share the counts."""

    var _cell: ArcPointer[_Probe]

    def __init__(out self):
        self._cell = ArcPointer[_Probe](_Probe())

    def ran(self) -> Int:
        self._cell[].lock.lock()
        var out = self._cell[].ran
        self._cell[].lock.unlock()
        return out

    def abandoned(self) -> Int:
        self._cell[].lock.lock()
        var out = self._cell[].abandoned
        self._cell[].lock.unlock()
        return out

    def wait_ran(self, count: Int):
        """Polls `yield_now` until the job ran `count` times; after `WAIT_POLLS` looks (a count, not a clock) it aborts naming the run that never came."""
        var polls = 0
        while self.ran() < count:
            polls += 1
            if polls > WAIT_POLLS:
                abort("the job did not run " + String(count) + " times: it ran " + String(self.ran()))
            yield_now()

    def _run(self):
        self._cell[].lock.lock()
        self._cell[].ran += 1
        self._cell[].lock.unlock()

    def _abandon(self):
        self._cell[].lock.lock()
        self._cell[].abandoned += 1
        self._cell[].lock.unlock()


struct ProbeJob(LookJob, Copyable, Movable):
    """A job for the dispatcher tests: counts its run and its abandon on a shared probe."""

    var probe: Probe

    def __init__(out self, probe: Probe):
        self.probe = probe.copy()

    def run(mut self) raises:
        self.probe._run()

    def abandon(mut self):
        self.probe._abandon()


struct FailingJob(LookJob, Copyable, Movable):
    """A job that counts its run on a shared probe and then raises `the job failed`."""

    var probe: Probe

    def __init__(out self, probe: Probe):
        self.probe = probe.copy()

    def run(mut self) raises:
        self.probe._run()
        raise Error("the job failed")

    def abandon(mut self):
        self.probe._abandon()


struct _Gate(Movable):
    """What a parked job waits on: `mode` is 0 parked, 1 run, 2 abandon; `ended` once the job is over."""

    var lock: SpinMutex
    var mode: Int
    var ended: Bool
    var error: Optional[String]

    def __init__(out self):
        self.lock = SpinMutex()
        self.mode = 0
        self.ended = False
        self.error = None


struct _Parked[J: LookJob](ThreadBody, Movable):
    """The body of a manual dispatcher's thread: parked on its gate, then the job runs or is abandoned."""

    var job: Self.J
    var gate: ArcPointer[_Gate]

    def __init__(out self, var job: Self.J, gate: ArcPointer[_Gate]):
        self.job = job^
        self.gate = ArcPointer[_Gate](copy=gate)

    def run(mut self) raises:
        var mode = 0
        var polls = 0
        while True:
            self.gate[].lock.lock()
            mode = self.gate[].mode
            self.gate[].lock.unlock()
            if mode != 0:
                break
            polls += 1
            if polls > WAIT_POLLS:
                abort("the gate of the job was never released to run or to abandon it")
            yield_now()
        var failure = Optional[String]()
        if mode == 1:
            try:
                self.job.run()
            except e:
                failure = Optional[String](String(e))
        else:
            self.job.abandon()
        self.gate[].lock.lock()
        self.gate[].error = failure^
        self.gate[].ended = True
        self.gate[].lock.unlock()


struct _ManualState(Movable):
    var lock: SpinMutex
    var queue: List[ArcPointer[_Gate]]
    var errors: List[String]
    var name: String

    def __init__(out self, name: String):
        self.lock = SpinMutex()
        self.queue = List[ArcPointer[_Gate]]()
        self.errors = List[String]()
        self.name = name.copy()


struct ManualDispatch(Dispatch, Copyable, Movable):
    """A dispatcher that keeps each look until the test releases it; its copies share the queue of started jobs."""

    var _state: ArcPointer[_ManualState]

    def __init__(out self):
        self._state = ArcPointer[_ManualState](_ManualState(TEST_THREAD))

    @staticmethod
    def named(name: String) -> Self:
        """A dispatcher whose threads are named `name`; a name over 15 bytes cannot start, and the job is abandoned at `start`."""
        var out = Self()
        out._state[].name = name.copy()
        return out^

    def start[J: LookJob](self, var job: J):
        var spare = job.copy()
        var gate = ArcPointer[_Gate](_Gate())
        try:
            var thread = NamedThread[_Parked[J]](self._state[].name, _Parked[J](job^, gate))
            _ = thread^
        except:
            spare.abandon()
            return
        self._state[].lock.lock()
        self._state[].queue.append(ArcPointer[_Gate](copy=gate))
        self._state[].lock.unlock()

    def pending(self) -> Int:
        """Jobs started and not yet released."""
        self._state[].lock.lock()
        var out = len(self._state[].queue)
        self._state[].lock.unlock()
        return out

    def _release(self, mode: Int) -> Bool:
        self._state[].lock.lock()
        if len(self._state[].queue) == 0:
            self._state[].lock.unlock()
            return False
        var gate = self._state[].queue.pop(0)
        self._state[].lock.unlock()
        gate[].lock.lock()
        gate[].mode = mode
        gate[].lock.unlock()
        var polls = 0
        while True:
            gate[].lock.lock()
            var ended = gate[].ended
            var error = gate[].error.copy()
            gate[].lock.unlock()
            if ended:
                if error:
                    self._state[].lock.lock()
                    self._state[].errors.append(error.value().copy())
                    self._state[].lock.unlock()
                return True
            polls += 1
            if polls > WAIT_POLLS:
                abort("the released job did not end")
            yield_now()

    def run_next(self) -> Bool:
        """Releases the oldest job to run and waits until it ended; False when none is pending."""
        return self._release(1)

    def drop_next(self) -> Bool:
        """Releases the oldest job to be abandoned (not run) and waits until it ended; False when none is pending."""
        return self._release(2)

    def errors(self) -> List[String]:
        """The text each released job raised, in order."""
        self._state[].lock.lock()
        var out = self._state[].errors.copy()
        self._state[].lock.unlock()
        return out^


struct Rig(Copyable, Movable):
    """The sink and the fakes it was given."""

    var sink: MaintenanceFacts[ScriptedSet, FixedOwn, UnixSource, ManualDispatch, RecordingLog]
    var clock: UnixSource
    var dispatch: ManualDispatch
    var log: RecordingLog

    def __init__(
        out self,
        var sink: MaintenanceFacts[ScriptedSet, FixedOwn, UnixSource, ManualDispatch, RecordingLog],
        clock: UnixSource,
        dispatch: ManualDispatch,
        log: RecordingLog,
    ):
        self.sink = sink^
        self.clock = clock.copy()
        self.dispatch = dispatch.copy()
        self.log = log.copy()

    def run_look(self) raises String:
        """Runs the look that was started; raises `no look was started` when none was."""
        if not self.dispatch.run_next():
            raise String("no look was started")


def rig(var collectors: ScriptedSet, var own: FixedOwn, scope: LinuxScope) -> Rig:
    """A sink over `collectors` and `own` under `scope`, with a manual clock at `START`, a manual dispatcher and a log."""
    var clock = UnixSource.manual(START)
    var dispatch = ManualDispatch()
    var log = RecordingLog()
    var sink = MaintenanceFacts[ScriptedSet, FixedOwn, UnixSource, ManualDispatch, RecordingLog](
        collectors^, own^, scope, clock.copy(), dispatch.copy(), log.copy()
    )
    return Rig(sink^, clock, dispatch, log)


def simple(var collectors: ScriptedSet) -> Rig:
    """A sink over `collectors`, with no package of hostkeeper's own, under the scope security."""
    return rig(collectors^, FixedOwn.none(), LinuxScope(LinuxScope.SECURITY))


def calls_notes() -> Notes:
    """A fresh record the collectors of a test share."""
    return Notes()
