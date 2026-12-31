# =============================================================================
# fakes_ports.mojo -- fakes of the loop's ports that hold state of the host: the
# step records, the observer, the executor, the halts, the renewal and root
# sources, the repository configuration and the facts file; and the words the
# tests build orders and verdicts from.
# =============================================================================
#
# The port of the second part of crates/hostkeeper-link/src/testing.rs and of
# `tests/heartbeat/main.rs`'s helpers. Handles, as `fakes`: copies share one state.
#
# Deviations from the Rust:
#
#   * the closure a `FakeSink` answers with is a list of `SinkRule`s, data: the
#     first rule an order matches (its verb, its try, whether it is forced, the
#     version it names) gives the verdict; with no rule the order succeeds;
#   * `io::ErrorKind` of a failing fake is an `IoError` the test gives (`denied()`
#     is the permission error the Rust tests use);
#   * a facts file counts the jobs of the dispatcher through a `JobCount` it
#     shares with it;
#   * the helpers of `main.rs` (`service`, `version`, `update`, ...) are here, since
#     a library module is the one place both the loop's tests and the daemon's can
#     reach; they raise the grammar's refusal where Rust `expect`s.
# =============================================================================

from std.memory import ArcPointer
from std.os import abort
from sync import SpinMutex

from hostkeeper_config import ServiceName, Version
from hostkeeper_hook import Phase
from hostkeeper_steps._sys import IoError

from hostkeeper_link.beat import Renewal, TrustedRootFacts
from hostkeeper_link.book import SortedMap
from hostkeeper_link.fakes import JobCount
from hostkeeper_link.host_facts import PushedFacts
from hostkeeper_link.names import OrderId, PackageDigest, Reason
from hostkeeper_link.order import Order, OrderRef, OrderResult, Outcome, Reply, Target, Verb
from hostkeeper_link.port_traits import (
    FactsSink,
    HeldHalts,
    RenewalSource,
    RepositorySink,
    ServiceObserver,
    ServiceRecords,
    TrustedRootSource,
)
from hostkeeper_link.ports import HeldHalt, Observation, OrderSink, RecordedService
from hostkeeper_link.repositories import PushedSet, RepositoriesReport
from hostkeeper_link.words import Feature, Health, Liveness


# =============================================================================
# The words of a test: names, orders, verdicts, records and replies.
# =============================================================================


def service(name: String) raises -> ServiceName:
    """A service name; the grammar's refusal where Rust `expect`s one."""
    return ServiceName.parse(name)


def version(text: String) raises -> Version:
    """A version; the grammar's refusal where Rust `expect`s one."""
    return Version.parse(text)


def digest() raises -> PackageDigest:
    """The package digest `0a` repeated."""
    return PackageDigest.new(String("0a") * 32)


def order_id(id: String) raises -> OrderId:
    return OrderId.new(id)


def reason(text: String) raises -> Reason:
    return Reason.new(text)


def reference(id: String, order_try: UInt64) raises -> OrderRef:
    return OrderRef(order_id(id), order_try)


def target(name: String, to: String) raises -> Target:
    return Target(service(name), version(to), digest())


def update(id: String, order_try: UInt64, name: String, to: String) raises -> Order:
    """`update <name> <to>`, order `id`, try `order_try`."""
    return Order(order_id(id), order_try, Verb.update(target(name, to)))


def forced(id: String, order_try: UInt64, name: String, to: String) raises -> Order:
    """The forced update of `name` to `to`."""
    return Order(order_id(id), order_try, Verb.force(target(name, to)))


def force_rollback(id: String, order_try: UInt64, name: String, to: String) raises -> Order:
    """The hooked update of `name` to a version below the one it runs."""
    return Order(order_id(id), order_try, Verb.force_rollback(target(name, to)))


def install(id: String, order_try: UInt64, name: String, to: String) raises -> Order:
    """The install of `name` at `to`."""
    return Order(order_id(id), order_try, Verb.install(target(name, to)))


def uninstall(id: String, order_try: UInt64, name: String) raises -> Order:
    """The uninstall of `name`."""
    return Order(order_id(id), order_try, Verb.uninstall(service(name)))


def abort_of(id: String, name: String) raises -> Order:
    """The abort of what runs for `name`."""
    return Order(order_id(id), 1, Verb.abort(service(name)))


def clear_record(id: String, name: String) raises -> Order:
    """The `clear_record` of `name`'s step record, order `id`."""
    return Order(order_id(id), 1, Verb.clear_record(service(name)))


def recorded(name: String, at: String) raises -> RecordedService:
    """A service whose record says it runs `at`, with no update running and no verdict kept."""
    return RecordedService(service(name), version(at))


def reply_of(var order: Optional[Order], features: List[Feature]) -> Reply:
    """A reply with `order` and `features`, and nothing else."""
    var out = Reply()
    out.order = order^
    out.features = features.copy()
    return out^


def reply_with(order: Order, *features: Feature) -> Reply:
    """A reply with `order` and the `features`, and nothing else."""
    var list = List[Feature]()
    for feature in features:
        list.append(feature)
    return reply_of(Optional[Order](order.copy()), list)


def reply_without_order(*features: Feature) -> Reply:
    """A reply with no order and the `features`, and nothing else."""
    var list = List[Feature]()
    for feature in features:
        list.append(feature)
    return reply_of(Optional[Order](), list)


def verdict(order: Order, target: Version, outcome: Outcome) -> OrderResult:
    """The verdict of `order` with `outcome`, naming `target`, and nothing else reported."""
    var result = OrderResult(order.reference(), target.copy(), outcome)
    result.forced = order.is_forced()
    return result^


def verdict_of(order: Order, outcome: Outcome) raises -> OrderResult:
    """The verdict of `order`, which names a version, with `outcome`, naming that version."""
    var named = order.target()
    if not named:
        raise Error("an order that names a version")
    return verdict(order, named.value().version, outcome)


def denied() -> IoError:
    """The error of `io::ErrorKind::PermissionDenied`: `permission denied`."""
    return IoError.own(IoError.PERMISSION_DENIED, "permission denied")


def no_such_file() -> IoError:
    """The error of `io::ErrorKind::NotFound`: `entity not found`."""
    return IoError.own(IoError.NOT_FOUND, "entity not found")


# =============================================================================
# The step records.
# =============================================================================


struct _RecordsState(Movable):
    var lock: SpinMutex
    var services: List[RecordedService]
    var failing: Optional[IoError]
    var acknowledged: List[Tuple[ServiceName, OrderRef]]
    var unkept: Optional[IoError]

    def __init__(out self):
        self.lock = SpinMutex()
        self.services = List[RecordedService]()
        self.failing = None
        self.acknowledged = List[Tuple[ServiceName, OrderRef]]()
        self.unkept = None


struct FakeRecords(ServiceRecords, Copyable, Movable):
    """Step records the test writes, as the daemon's executor writes its own."""

    var _state: ArcPointer[_RecordsState]

    def __init__(out self):
        self._state = ArcPointer[_RecordsState](_RecordsState())

    def set(self, var services: List[RecordedService]):
        self._state[].lock.lock()
        self._state[].services = services^
        self._state[].lock.unlock()

    def fail(self, error: IoError):
        """From now on the records cannot be read, with `error`."""
        self._state[].lock.lock()
        self._state[].failing = Optional[IoError](error.copy())
        self._state[].lock.unlock()

    def heal(self):
        """The records can be read again."""
        self._state[].lock.lock()
        self._state[].failing = None
        self._state[].lock.unlock()

    def fail_acknowledged(self, error: IoError):
        """From now on an acknowledgement cannot be kept, with `error`."""
        self._state[].lock.lock()
        self._state[].unkept = Optional[IoError](error.copy())
        self._state[].lock.unlock()

    def heal_acknowledged(self):
        """An acknowledgement is kept again."""
        self._state[].lock.lock()
        self._state[].unkept = None
        self._state[].lock.unlock()

    def acknowledged_calls(self) -> List[Tuple[ServiceName, OrderRef]]:
        """Every acknowledgement the loop passed on, in order, kept or not."""
        self._state[].lock.lock()
        var out = self._state[].acknowledged.copy()
        self._state[].lock.unlock()
        return out^

    def installed(mut self) raises IoError -> List[RecordedService]:
        self._state[].lock.lock()
        var failing = self._state[].failing.copy()
        var out = self._state[].services.copy()
        self._state[].lock.unlock()
        if failing:
            raise failing.value().copy()
        return out^

    def acknowledged(mut self, service: ServiceName, order: OrderRef) raises IoError:
        self._state[].lock.lock()
        self._state[].acknowledged.append((service.copy(), order.copy()))
        var unkept = self._state[].unkept.copy()
        self._state[].lock.unlock()
        if unkept:
            raise unkept.value().copy()


# =============================================================================
# The observer.
# =============================================================================


struct _ObserverState(Movable):
    var lock: SpinMutex
    var seen: SortedMap[Observation]

    def __init__(out self):
        self.lock = SpinMutex()
        self.seen = SortedMap[Observation]()


struct FakeObserver(ServiceObserver, Copyable, Movable):
    """An observer that sees what the test set, and a running, healthy service otherwise."""

    var _state: ArcPointer[_ObserverState]

    def __init__(out self):
        self._state = ArcPointer[_ObserverState](_ObserverState())

    def set(self, service: ServiceName, var observation: Observation):
        self._state[].lock.lock()
        self._state[].seen.put(String(service.as_str()), observation^)
        self._state[].lock.unlock()

    def observe(mut self, service: ServiceName) -> Observation:
        self._state[].lock.lock()
        var found = self._state[].seen.get(String(service.as_str()))
        self._state[].lock.unlock()
        if found:
            return found.value().copy()
        return Observation(Liveness.RUNNING, Health.HEALTHY)


# =============================================================================
# The executor.
# =============================================================================


struct SinkRule(Copyable, Movable):
    """One line of what a `FakeSink` answers: the orders it matches, and the verdict it gives them."""

    var verb: Int
    """The `Verb` kind it matches; -1 for any."""
    var min_try: UInt64
    """The least try it matches."""
    var max_try: UInt64
    """The greatest try it matches."""
    var forced: Int
    """-1 for any order, 1 for a forced one only, 0 for one that is not."""
    var version: String
    """The text of the version the verdict names it matches; empty for any."""
    var outcome: Outcome
    """How the order ends."""
    var reason: Optional[String]
    """The verdict's reason."""
    var detail: Optional[String]
    """The verdict's detail."""
    var halt: Bool
    """Whether the verdict is in the halt phase."""

    def __init__(out self, outcome: Outcome):
        """A rule for every order: it ends with `outcome`."""
        self.verb = -1
        self.min_try = 0
        self.max_try = 0xFFFFFFFFFFFFFFFF
        self.forced = -1
        self.version = String()
        self.outcome = outcome
        self.reason = None
        self.detail = None
        self.halt = False

    def for_verb(var self, verb: Int) -> Self:
        self.verb = verb
        return self^

    def from_try(var self, order_try: UInt64) -> Self:
        self.min_try = order_try
        return self^

    def to_try(var self, order_try: UInt64) -> Self:
        self.max_try = order_try
        return self^

    def only_forced(var self, forced: Bool) -> Self:
        if forced:
            self.forced = 1
        else:
            self.forced = 0
        return self^

    def for_version(var self, version: String) -> Self:
        self.version = version.copy()
        return self^

    def because(var self, reason: String) -> Self:
        self.reason = Optional[String](reason.copy())
        return self^

    def saying(var self, detail: String) -> Self:
        self.detail = Optional[String](detail.copy())
        return self^

    def halting(var self) -> Self:
        self.halt = True
        return self^

    def matches(self, order: Order, target: Version) -> Bool:
        if self.verb >= 0 and order.verb.kind != self.verb:
            return False
        if order.order_try < self.min_try or order.order_try > self.max_try:
            return False
        if self.forced == 1 and not order.is_forced():
            return False
        if self.forced == 0 and order.is_forced():
            return False
        return self.version.byte_length() == 0 or String(target.as_str()) == self.version


struct _SinkState(Movable):
    var lock: SpinMutex
    var rules: List[SinkRule]
    var orders: List[Order]
    var targets: List[Version]

    def __init__(out self):
        self.lock = SpinMutex()
        self.rules = List[SinkRule]()
        self.orders = List[Order]()
        self.targets = List[Version]()


struct FakeSink(OrderSink, Copyable, Movable):
    """An executor that answers by the first of its rules an order matches, and records every order it was given, with the
    version its verdict names."""

    var _state: ArcPointer[_SinkState]

    def __init__(out self):
        """An executor under which every order succeeds."""
        self._state = ArcPointer[_SinkState](_SinkState())

    @staticmethod
    def succeeding() -> Self:
        return Self()

    @staticmethod
    def answering(var rule: SinkRule) -> Self:
        """An executor with the one rule `rule`."""
        var sink = Self()
        sink.add(rule^)
        return sink^

    def add(self, var rule: SinkRule):
        """Adds `rule` after the rules it has."""
        self._state[].lock.lock()
        self._state[].rules.append(rule^)
        self._state[].lock.unlock()

    def orders(self) -> List[Order]:
        """The orders it ran, in order."""
        self._state[].lock.lock()
        var out = self._state[].orders.copy()
        self._state[].lock.unlock()
        return out^

    def targets(self) -> List[Version]:
        """The versions the loop gave with the orders it ran, in order."""
        self._state[].lock.lock()
        var out = self._state[].targets.copy()
        self._state[].lock.unlock()
        return out^

    def execute(mut self, order: Order, target: Version) -> OrderResult:
        self._state[].lock.lock()
        self._state[].orders.append(order.copy())
        self._state[].targets.append(target.copy())
        var matched = Optional[SinkRule]()
        for i in range(len(self._state[].rules)):
            if self._state[].rules[i].matches(order, target):
                matched = Optional[SinkRule](self._state[].rules[i].copy())
                break
        self._state[].lock.unlock()
        if not matched:
            return verdict(order, target, Outcome.succeeded())
        ref rule = matched.value()
        var result = verdict(order, target, rule.outcome)
        if rule.reason:
            try:
                result.reason = Optional[Reason](Reason.new(rule.reason.value()))
            except e:
                # `OrderSink.execute` does not raise, so a rule whose reason is no reason (a test's own mistake) stops the test here.
                abort(String("a rule of a test names a reason that is no reason: ") + String(e))
        result.detail = rule.detail.copy()
        if rule.halt:
            result.phase = Optional[Phase](Phase.HALT)
        return result^


# =============================================================================
# The halts the host holds.
# =============================================================================


struct HeardCall(Copyable, Equatable, Movable):
    """A generation the loop handed over: the service, the one the reply before named, and the one heard."""

    var service: String
    var before: Optional[UInt64]
    var generation: UInt64

    def __init__(out self, service: String, var before: Optional[UInt64], generation: UInt64):
        self.service = service.copy()
        self.before = before^
        self.generation = generation

    def __eq__(self, other: Self) -> Bool:
        if self.service != other.service or self.generation != other.generation:
            return False
        if self.before and other.before:
            return self.before.value() == other.before.value()
        return not self.before and not other.before

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct _HaltsState(Movable):
    var lock: SpinMutex
    var held: SortedMap[UInt64]
    var heard: List[HeardCall]
    var failing: Bool
    var halts: SortedMap[HeldHalt]
    var asked: Int

    def __init__(out self):
        self.lock = SpinMutex()
        self.held = SortedMap[UInt64]()
        self.heard = List[HeardCall]()
        self.failing = False
        self.halts = SortedMap[HeldHalt]()
        self.asked = 0


struct FakeHalts(HeldHalts, Copyable, Movable):
    """A held-halt store in memory, judged as the daemon's is: a halt held under no generation is held under the generation the
    reply before named (the one heard when none came before), or lifted when the one heard is above it; one held under a
    generation is lifted by a greater one; and a service with no halt keeps no generation; with every generation the loop
    handed over recorded, with the one before it."""

    var _state: ArcPointer[_HaltsState]

    def __init__(out self):
        self._state = ArcPointer[_HaltsState](_HaltsState())

    def fail(self, failing: Bool):
        """From now on a generation is not taken, or is again."""
        self._state[].lock.lock()
        self._state[].failing = failing
        self._state[].lock.unlock()

    def heard_calls(self) -> List[HeardCall]:
        """The generations the loop handed over, by service name, with the one the reply before named, in order."""
        self._state[].lock.lock()
        var out = self._state[].heard.copy()
        self._state[].lock.unlock()
        return out^

    def held(self, service: ServiceName) -> Optional[UInt64]:
        """The generation `service` is held under; none when none is kept."""
        self._state[].lock.lock()
        var out = self._state[].held.get(String(service.as_str()))
        self._state[].lock.unlock()
        return out^

    def halt(self, service: ServiceName, var halt: HeldHalt):
        """`service` holds a halt from now on, under `halt.generation`, or under none yet when it is 0 (a halt no reply has named a
        generation for)."""
        var name = String(service.as_str())
        self._state[].lock.lock()
        if halt.generation == 0:
            _ = self._state[].held.remove(name)
        else:
            self._state[].held.put(name, halt.generation)
        self._state[].halts.put(name, halt^)
        self._state[].lock.unlock()

    def asked(self) -> Int:
        """How many times the loop asked which halt a service holds."""
        self._state[].lock.lock()
        var out = self._state[].asked
        self._state[].lock.unlock()
        return out

    def heard(mut self, service: ServiceName, before: Optional[UInt64], generation: UInt64) raises IoError:
        var name = String(service.as_str())
        self._state[].lock.lock()
        self._state[].heard.append(HeardCall(name, before.copy(), generation))
        if self._state[].failing:
            self._state[].lock.unlock()
            raise denied()
        var at = self._state[].halts.find(name)
        if at < 0:
            _ = self._state[].held.remove(name)
            self._state[].lock.unlock()
            return
        var kept = self._state[].held.get(name)
        var bar = kept.copy()
        if not bar:
            bar = before.copy()
        if bar and generation > bar.value():
            _ = self._state[].halts.remove(name)
            _ = self._state[].held.remove(name)
        elif not kept:
            var chosen = generation
            if bar:
                chosen = bar.value()
            self._state[].halts.values[at].generation = chosen
            self._state[].held.put(name, chosen)
        self._state[].lock.unlock()

    def holding(mut self, service: ServiceName) -> Optional[HeldHalt]:
        self._state[].lock.lock()
        self._state[].asked += 1
        var out = self._state[].halts.get(String(service.as_str()))
        self._state[].lock.unlock()
        return out^


# =============================================================================
# The certificate's word, the trusted root, the repository configuration, the facts.
# =============================================================================


struct _RenewalState(Movable):
    var lock: SpinMutex
    var renewal: Renewal
    var root: Optional[TrustedRootFacts]

    def __init__(out self):
        self.lock = SpinMutex()
        self.renewal = Renewal()
        self.root = None


struct FakeRenewal(RenewalSource, Copyable, Movable):
    """The enrollment loop's word on the certificate, as a test sets it: none until it does."""

    var _state: ArcPointer[_RenewalState]

    def __init__(out self):
        self._state = ArcPointer[_RenewalState](_RenewalState())

    def set(self, var renewal: Renewal):
        self._state[].lock.lock()
        self._state[].renewal = renewal^
        self._state[].lock.unlock()

    def renewal(mut self) -> Renewal:
        self._state[].lock.lock()
        var out = self._state[].renewal.copy()
        self._state[].lock.unlock()
        return out^


struct FakeTrustedRoot(TrustedRootSource, Copyable, Movable):
    """The daemon's report of its trusted root, as a test sets it: none until it does."""

    var _state: ArcPointer[_RenewalState]

    def __init__(out self):
        self._state = ArcPointer[_RenewalState](_RenewalState())

    def set(self, var root: Optional[TrustedRootFacts]):
        self._state[].lock.lock()
        self._state[].root = root^
        self._state[].lock.unlock()

    def trusted_root(mut self) -> Optional[TrustedRootFacts]:
        self._state[].lock.lock()
        var out = self._state[].root.copy()
        self._state[].lock.unlock()
        return out^


struct _RepositoriesState(Movable):
    var lock: SpinMutex
    var report: RepositoriesReport
    var applied: List[PushedSet]
    var installers: List[String]
    var managed: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.report = RepositoriesReport()
        self.applied = List[PushedSet]()
        self.installers = List[String]()
        self.managed = False


struct FakeRepositories(RepositorySink, Copyable, Movable):
    """The host's repository configuration, as a test sets it: it holds the report a test gives it, records every set it is
    given, and lists the installers a test gives it. It is a port the loop has only once `manage` says so (`present`)."""

    var _state: ArcPointer[_RepositoriesState]

    def __init__(out self):
        self._state = ArcPointer[_RepositoriesState](_RepositoriesState())

    def manage(self):
        """The host manages its repository configuration from now on: the sink is present."""
        self._state[].lock.lock()
        self._state[].managed = True
        self._state[].lock.unlock()

    def set_report(self, var report: RepositoriesReport):
        """Sets the report every heartbeat sends."""
        self._state[].lock.lock()
        self._state[].report = report^
        self._state[].lock.unlock()

    def set_installers(self, installers: List[String]):
        """Sets the installers every heartbeat lists."""
        self._state[].lock.lock()
        self._state[].installers = installers.copy()
        self._state[].lock.unlock()

    def applied(self) -> List[PushedSet]:
        """Every set the loop gave it, in order."""
        self._state[].lock.lock()
        var out = self._state[].applied.copy()
        self._state[].lock.unlock()
        return out^

    def repositories_present(self) -> Bool:
        self._state[].lock.lock()
        var out = self._state[].managed
        self._state[].lock.unlock()
        return out

    def report_repositories(mut self) -> RepositoriesReport:
        self._state[].lock.lock()
        var out = self._state[].report.copy()
        self._state[].lock.unlock()
        return out^

    def apply_repositories(mut self, set: PushedSet):
        self._state[].lock.lock()
        self._state[].applied.append(set.copy())
        self._state[].lock.unlock()

    def installers(mut self) -> List[String]:
        self._state[].lock.lock()
        var out = self._state[].installers.copy()
        self._state[].lock.unlock()
        return out^


struct Written(Copyable, Movable):
    """Facts the loop gave the facts file, with how many jobs the dispatcher held at that moment."""

    var facts: PushedFacts
    var jobs: Int

    def __init__(out self, var facts: PushedFacts, jobs: Int):
        self.facts = facts^
        self.jobs = jobs


struct _FactsState(Movable):
    var lock: SpinMutex
    var held: Optional[UInt64]
    var applied: List[Written]
    var failing: Bool
    var kept: Bool

    def __init__(out self):
        self.lock = SpinMutex()
        self.held = None
        self.applied = List[Written]()
        self.failing = False
        self.kept = False


struct FakeFacts(FactsSink, Copyable, Movable):
    """The host's facts file, as a test sets it: it records every facts it is given, with how many jobs the dispatcher held at
    that moment (so a test sees what came first), holds the generation of the last facts it took, and fails every write while a
    test says so. It is a port the loop has only once `keep` says so (`present`)."""

    var _state: ArcPointer[_FactsState]
    var _jobs: JobCount

    def __init__(out self, jobs: JobCount):
        """A facts file that counts the jobs of the dispatcher `jobs` belongs to at each write."""
        self._state = ArcPointer[_FactsState](_FactsState())
        self._jobs = jobs.copy()

    def keep(self):
        """The host keeps a facts file from now on: the sink is present."""
        self._state[].lock.lock()
        self._state[].kept = True
        self._state[].lock.unlock()

    def set_failing(self, failing: Bool):
        """Makes every later write fail (`True`) or succeed (`False`)."""
        self._state[].lock.lock()
        self._state[].failing = failing
        self._state[].lock.unlock()

    def set_generation(self, generation: Optional[UInt64]):
        """Sets the generation the file holds, as one written before."""
        self._state[].lock.lock()
        self._state[].held = generation.copy()
        self._state[].lock.unlock()

    def applied(self) -> List[Written]:
        """Every facts the loop gave it, in order, each with the jobs the dispatcher held then."""
        self._state[].lock.lock()
        var out = self._state[].applied.copy()
        self._state[].lock.unlock()
        return out^

    def facts_present(self) -> Bool:
        self._state[].lock.lock()
        var out = self._state[].kept
        self._state[].lock.unlock()
        return out

    def generation(mut self) -> Optional[UInt64]:
        self._state[].lock.lock()
        var out = self._state[].held.copy()
        self._state[].lock.unlock()
        return out^

    def apply_facts(mut self, facts: PushedFacts) -> Bool:
        var jobs = self._jobs.get()
        self._state[].lock.lock()
        self._state[].applied.append(Written(facts.copy(), jobs))
        var failing = self._state[].failing
        if not failing:
            self._state[].held = Optional[UInt64](facts.generation)
        self._state[].lock.unlock()
        return not failing
