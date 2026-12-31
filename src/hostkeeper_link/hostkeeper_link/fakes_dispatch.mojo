# =============================================================================
# fakes_dispatch.mojo -- the manual dispatcher, the bundle of the fakes as the
# loop's ports, and the world a test builds the loop over.
# =============================================================================
#
# The port of `ManualDispatch`, `Ports`-from-fakes and `World` of
# crates/hostkeeper-link/src/testing.rs, and of the `Rig` of tests/heartbeat/main.rs.
#
# `FakePorts` is the one type `Heartbeater[P: LoopPorts]` is given in a test: a bundle
# of handles to the fakes of `fakes` and `fakes_ports`, which conforms to every trait
# of the loop by handing each call to its fake. `World` keeps the other copy of each
# handle, so a test reads what the loop did through the world's `link`, `log`,
# `dispatch` and the rest, as Rust reads the `Arc`s of its `World`.
#
# Deviations from the Rust: the jobs a `ManualDispatch` holds are `OrderJob`s (data), run
# by `run_job` on the executor it was given (`run_next`), or abandoned as a worker that
# died would (`drop_next`); the optional ports of the loop (the repository configuration,
# the facts file) are present once the world says so (`managing_repositories`,
# `keeping_facts`); the ports not ported are not in the world. A `Rig` is built over a
# scratch directory below a base the test gives (`runtime_paths.test_tmpdir`), since a
# library module does not import it.
# =============================================================================

from std.memory import ArcPointer
from sync import SpinMutex

from hostkeeper_config import ServiceName, Version
from hostkeeper_steps._sys import IoError, chmod, join, mkdir_p
from hostkeeper_steps.fakes import scratch

from hostkeeper_link.beat import Heartbeat, Platform, Renewal, TrustedRootFacts
from hostkeeper_link.fakes import (
    FakeCerts,
    FakeClock,
    FakeLink,
    JobCount,
    RecordingLog,
    identity,
)
from hostkeeper_link.fakes_ports import (
    FakeFacts,
    FakeHalts,
    FakeObserver,
    FakeRecords,
    FakeRenewal,
    FakeRepositories,
    FakeSink,
    FakeTrustedRoot,
    recorded,
    version,
)
from hostkeeper_link.heartbeater import DEFAULT_HEARTBEAT_SECS, Heartbeater, LoopConfig
from hostkeeper_link.host_facts import PushedFacts
from hostkeeper_link.order import Order, OrderRef, Reply
from hostkeeper_link.order_job import OrderJob, run_job
from hostkeeper_link.port_traits import Dispatch, LoopPorts, Sleeper
from hostkeeper_link.ports import (
    CertState,
    ClientIdentity,
    HeldHalt,
    LinkError,
    Log,
    Observation,
    OrderSink,
    RecordedService,
    Tick,
)
from hostkeeper_link.repositories import PushedSet, RepositoriesReport

comptime START_UNIX: UInt64 = 2_000_000_000
"""The unix second the world's clock starts at."""
comptime START_MONO: UInt64 = 7
"""The monotonic second the world's clock starts at."""


struct _JobsState(Movable):
    var lock: SpinMutex
    var jobs: List[OrderJob]

    def __init__(out self):
        self.lock = SpinMutex()
        self.jobs = List[OrderJob]()


struct ManualDispatch[O: OrderSink, G: Log](Dispatch, Copyable, Movable):
    """A dispatcher that keeps the jobs until the test runs them, on the test's own thread, on the executor `orders`; an abort's
    answer is logged to `log`."""

    var _state: ArcPointer[_JobsState]
    var _orders: Self.O
    var _log: Self.G
    var _count: JobCount

    def __init__(out self, var orders: Self.O, var log: Self.G, count: JobCount):
        self._state = ArcPointer[_JobsState](_JobsState())
        self._orders = orders^
        self._log = log^
        self._count = count.copy()

    def run_next(self) -> Bool:
        """Runs the oldest job; false when there is none."""
        var job = self._pop()
        if not job:
            return False
        var orders = self._orders.copy()
        run_job(orders, self._log, job.value())
        return True

    def drop_next(self) -> Bool:
        """Drops the oldest job without running it, as a worker that died would; false when there is none."""
        var job = self._pop()
        if not job:
            return False
        job.value().abandon()
        return True

    def pending(self) -> Int:
        """How many jobs wait."""
        self._state[].lock.lock()
        var n = len(self._state[].jobs)
        self._state[].lock.unlock()
        return n

    def _pop(self) -> Optional[OrderJob]:
        self._state[].lock.lock()
        var job = Optional[OrderJob]()
        if len(self._state[].jobs) > 0:
            job = Optional[OrderJob](self._state[].jobs.pop(0))
        self._count.set(len(self._state[].jobs))
        self._state[].lock.unlock()
        return job^

    def start(mut self, var job: OrderJob):
        self._state[].lock.lock()
        self._state[].jobs.append(job^)
        self._count.set(len(self._state[].jobs))
        self._state[].lock.unlock()


comptime FakeDispatch = ManualDispatch[FakeSink, RecordingLog]
"""The dispatcher of a world."""


struct FakePorts(LoopPorts, Copyable, Movable):
    """Every port of the loop, over the fakes of a world."""

    var link: FakeLink
    var certs: FakeCerts
    var records: FakeRecords
    var observer: FakeObserver
    var dispatch: FakeDispatch
    var halts: FakeHalts
    var renewal_source: FakeRenewal
    var root: FakeTrustedRoot
    var clock: FakeClock
    var log: RecordingLog
    var repositories: FakeRepositories
    var facts: FakeFacts

    def __init__(
        out self,
        var link: FakeLink,
        var certs: FakeCerts,
        var records: FakeRecords,
        var observer: FakeObserver,
        var dispatch: FakeDispatch,
        var halts: FakeHalts,
        var renewal_source: FakeRenewal,
        var root: FakeTrustedRoot,
        var clock: FakeClock,
        var log: RecordingLog,
        var repositories: FakeRepositories,
        var facts: FakeFacts,
    ):
        self.link = link^
        self.certs = certs^
        self.records = records^
        self.observer = observer^
        self.dispatch = dispatch^
        self.halts = halts^
        self.renewal_source = renewal_source^
        self.root = root^
        self.clock = clock^
        self.log = log^
        self.repositories = repositories^
        self.facts = facts^

    def heartbeat(mut self, identity: ClientIdentity, beat: Heartbeat) raises LinkError -> Reply:
        return self.link.heartbeat(identity, beat)

    def current(mut self) -> CertState:
        return self.certs.current()

    def line(self, text: String):
        self.log.line(text)

    def unix_secs(self) -> UInt64:
        return self.clock.unix_secs()

    def installed(mut self) raises IoError -> List[RecordedService]:
        return self.records.installed()

    def acknowledged(mut self, service: ServiceName, order: OrderRef) raises IoError:
        self.records.acknowledged(service, order)

    def observe(mut self, service: ServiceName) -> Observation:
        return self.observer.observe(service)

    def start(mut self, var job: OrderJob):
        self.dispatch.start(job^)

    def heard(mut self, service: ServiceName, before: Optional[UInt64], generation: UInt64) raises IoError:
        self.halts.heard(service, before, generation)

    def holding(mut self, service: ServiceName) -> Optional[HeldHalt]:
        return self.halts.holding(service)

    def renewal(mut self) -> Renewal:
        return self.renewal_source.renewal()

    def trusted_root(mut self) -> Optional[TrustedRootFacts]:
        return self.root.trusted_root()

    def repositories_present(self) -> Bool:
        return self.repositories.repositories_present()

    def report_repositories(mut self) -> RepositoriesReport:
        return self.repositories.report_repositories()

    def apply_repositories(mut self, set: PushedSet):
        self.repositories.apply_repositories(set)

    def installers(mut self) -> List[String]:
        return self.repositories.installers()

    def facts_present(self) -> Bool:
        return self.facts.facts_present()

    def generation(mut self) -> Optional[UInt64]:
        return self.facts.generation()

    def apply_facts(mut self, facts: PushedFacts) -> Bool:
        return self.facts.apply_facts(facts)


struct World(Copyable, Movable):
    """One fake of every port: an enrolled host (pair `a`), no installed service, an executor under which every order succeeds,
    and a manual dispatcher."""

    var link: FakeLink
    var certs: FakeCerts
    var records: FakeRecords
    var observer: FakeObserver
    var orders: FakeSink
    var dispatch: FakeDispatch
    var halts: FakeHalts
    var renewal: FakeRenewal
    var trusted_root: FakeTrustedRoot
    var clock: FakeClock
    var log: RecordingLog
    var repositories: FakeRepositories
    """The host's repository configuration; the ports hold it only after `managing_repositories`."""
    var facts: FakeFacts
    """The host's facts file, which counts the jobs of `dispatch`; the ports hold it only after `keeping_facts`."""

    def __init__(out self):
        """The world whose executor succeeds every order."""
        self = Self(FakeSink.succeeding())

    def __init__(out self, var orders: FakeSink):
        """The world with `orders` as its executor."""
        var jobs = JobCount()
        var log = RecordingLog()
        self.link = FakeLink()
        self.certs = FakeCerts(CertState.enrolled(identity("a")))
        self.records = FakeRecords()
        self.observer = FakeObserver()
        self.orders = orders.copy()
        self.dispatch = FakeDispatch(orders^, log.copy(), jobs)
        self.halts = FakeHalts()
        self.renewal = FakeRenewal()
        self.trusted_root = FakeTrustedRoot()
        self.clock = FakeClock(START_UNIX, START_MONO)
        self.log = log^
        self.repositories = FakeRepositories()
        self.facts = FakeFacts(jobs)

    @staticmethod
    def with_orders(var orders: FakeSink) -> Self:
        return Self(orders^)

    def managing_repositories(var self) -> Self:
        """The world of a host that manages its repository configuration: its ports hold `repositories`, and it announces
        `repositories-v1`."""
        self.repositories.manage()
        return self^

    def keeping_facts(var self) -> Self:
        """The world of a host that keeps a facts file: its ports hold `facts`, and it announces `facts-v1`."""
        self.facts.keep()
        return self^

    def ports(self) -> FakePorts:
        """The ports over these fakes."""
        return FakePorts(
            self.link.copy(),
            self.certs.copy(),
            self.records.copy(),
            self.observer.copy(),
            self.dispatch.copy(),
            self.halts.copy(),
            self.renewal.copy(),
            self.trusted_root.copy(),
            self.clock.copy(),
            self.log.copy(),
            self.repositories.copy(),
            self.facts.copy(),
        )

    def heartbeater(self, state_dir: String, var agent_version: Version) -> Heartbeater[FakePorts]:
        """A loop over these fakes, for a daemon of version `agent_version` on Linux x86-64 whose state directory is
        `state_dir`, beating every 15 seconds."""
        return Heartbeater[FakePorts](
            LoopConfig(Platform.LINUX_X86_64, agent_version^, state_dir, DEFAULT_HEARTBEAT_SECS, List[String]()),
            self.ports(),
        )


struct Rig(Movable):
    """A world of fakes and the state directory of its daemon, with one step-record directory per installed service."""

    var world: World
    var dir: String

    def __init__(out self, var world: World, dir: String):
        self.world = world^
        self.dir = dir.copy()

    @staticmethod
    def new(base: String, name: String) raises IoError -> Rig:
        """A rig over a fresh state directory `name` below `base`."""
        return Rig(World(), scratch(base, name))

    @staticmethod
    def with_world(base: String, name: String, var world: World) raises IoError -> Rig:
        """A rig over `world` and a fresh state directory `name` below `base`."""
        return Rig(world^, scratch(base, name))

    def state(self) -> String:
        """The state directory."""
        return self.dir.copy()

    def service_dir(self, name: String) -> String:
        """The step-record directory of `name`."""
        return join(self.dir, name)

    def make_service_dir(self, name: String) raises IoError:
        """The step-record directory of `name`, as the daemon makes it: owner only."""
        var path = self.service_dir(name)
        mkdir_p(path)
        chmod(path, 0o700)

    def install(self, var services: List[RecordedService]) raises IoError:
        """Installs `services`: their records, and their step-record directories."""
        for recorded in services:
            self.make_service_dir(String(recorded.name.as_str()))
        self.world.records.set(services^)

    def heartbeater(self) raises -> Heartbeater[FakePorts]:
        """A loop over the rig, for a daemon of version 0.9.0."""
        return self.world.heartbeater(self.dir, version("0.9.0"))


struct Then(Copyable, Equatable, ImplicitlyCopyable, Movable):
    """What a `PlayedSleeper` does in one wait, after noting how long it was asked to wait."""

    var _kind: Int

    comptime PASSES = Then(0)
    """The wait passes and nothing ends in it."""
    comptime ORDER_ENDS = Then(1)
    """The order on the worker ends in the wait with its verdict, and the executor's step record lists service `x` at 2.0, as
    an install leaves it."""
    comptime WORKER_DIES = Then(2)
    """The worker of the order dies in the wait, with no verdict."""
    comptime STOPS = Then(3)
    """The loop is stopped."""

    def __init__(out self, kind: Int):
        self._kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self._kind == other._kind

    def __ne__(self, other: Self) -> Bool:
        return self._kind != other._kind


struct _PlayedState(Movable):
    var lock: SpinMutex
    var script: List[Then]
    var next: Int
    var waits: List[UInt64]
    var ran: Int
    """How many times a step the script asked for found no job to run."""

    def __init__(out self, var script: List[Then]):
        self.lock = SpinMutex()
        self.script = script^
        self.next = 0
        self.waits = List[UInt64]()
        self.ran = 0


struct PlayedSleeper(Sleeper, Copyable, Movable):
    """A sleeper that plays a script, one `Then` per wait, and stops the loop once it is out. It acts on the world's
    dispatcher and step records, as the order on a worker would end in the wait."""

    var _state: ArcPointer[_PlayedState]
    var _dispatch: FakeDispatch
    var _records: FakeRecords

    def __init__(out self, world: World, var script: List[Then]):
        self._state = ArcPointer[_PlayedState](_PlayedState(script^))
        self._dispatch = world.dispatch.copy()
        self._records = world.records.copy()

    def waits(self) -> List[UInt64]:
        """The waits asked of it, in seconds."""
        self._state[].lock.lock()
        var out = self._state[].waits.copy()
        self._state[].lock.unlock()
        return out^

    def missed(self) -> Int:
        """How many times the script asked it to end or drop an order and none was there."""
        return self._state[].ran

    def sleep(mut self, secs: UInt64) -> Tick:
        self._state[].lock.lock()
        self._state[].waits.append(secs)
        var then = Then.STOPS
        if self._state[].next < len(self._state[].script):
            then = self._state[].script[self._state[].next]
            self._state[].next += 1
        self._state[].lock.unlock()
        if then == Then.PASSES:
            return Tick.BEAT
        if then == Then.ORDER_ENDS:
            if not self._dispatch.run_next():
                self._miss()
            try:
                self._records.set([recorded("x", "2.0")])
            except:
                self._miss()
            return Tick.BEAT
        if then == Then.WORKER_DIES:
            if not self._dispatch.drop_next():
                self._miss()
            return Tick.BEAT
        return Tick.STOP

    def _miss(self):
        self._state[].lock.lock()
        self._state[].ran += 1
        self._state[].lock.unlock()
