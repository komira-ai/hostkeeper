# =============================================================================
# locks.mojo -- the daemon's locks: one per service, and one step lock for the host.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/locks.rs (docs/design/hostkeeper-design.md, sections 8.1 and 8.7).
#
# One lock per service, taken for the whole of an order (or of a `clear_halt` or a `clear_record`) and never waited for, and one
# step lock for the host, held while a step runs. A `force` takes its service's lock only, never the step lock; an `abort`
# takes neither, and waits for the order it stops to let go of the service's lock (`ServiceLocks.wait_let_go`).
#
# The order is service, then step: the step lock is taken only through `ServiceGuard.step` (`StepLock` has no public way to be
# taken), so no verb holds it without holding a service's lock first.
#
# Deviations from the Rust:
#   * `ServiceLocks` and `StepLock` are handles: their copies share one state behind an `ArcPointer`, guarded by komira's
#     `SpinMutex`, where Rust has `Arc<Mutex<..>>` and clones. A `SpinMutex` does not poison, so there is nothing to ignore.
#   * There is no `Condvar` (SPEC S7 R16): `wait_let_go` and `ServiceGuard.step` look at the state again after a one
#     millisecond sleep (`_sys.sleep_ms`), and no timeout decides a result.
#   * The Rust guards borrow their lock (`ServiceGuard<'a>`, `StepGuard<'s>`); the Mojo ones hold a copy of the handle, so a
#     `StepGuard` is not tied to the `ServiceGuard` it was taken through. The discipline is that `ServiceGuard.step` is the only
#     way the verbs take the step lock.
#   * Mojo ends a value after its last use, not at the end of the scope: a verb ends a guard explicitly (`guard^.release()`,
#     `guard^.keep()`), and the destructor of a guard that was not ended releases it (the net of an early return). `keep` and
#     `release` take `self` consumed and do not run the destructor.
#   * The hook `on_wait` is a `Notice[String]` of `signal` (told the service name), where Rust holds a closure.
#   * `Holder` is one struct with a `kind` and the `Package` of the `PACKAGE` kind; one constructor per Rust variant
#     (`of_package`, `uninstall`, `clear_halt`, `clear_record`, `own_activate`). `Held` writes as `Held { holder: <the holder's
#     text>, stuck: <bool> }`, it being the error `take` raises.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_config.names import ServiceName, Version

from hostkeeper_daemon._sys import sleep_ms
from hostkeeper_daemon.order_types import HookedVerb, PackageDigest
from hostkeeper_daemon.signal import Notice


struct Package(Copyable, Equatable, Movable):
    """What a service's lock is held for: the verb and the package of the order."""

    var verb: HookedVerb
    var version: Version
    var digest: PackageDigest

    def __init__(out self, verb: HookedVerb, version: Version, digest: PackageDigest):
        self.verb = verb
        self.version = version.copy()
        self.digest = digest.copy()

    def __eq__(self, other: Self) -> Bool:
        return self.verb == other.verb and self.version == other.version and self.digest == other.digest

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


struct Holder(Copyable, Equatable, Movable, Writable):
    """What a service's lock is held for: an order of a package, the service's uninstall, or the clearing of its halt or of its
    corrupt step record."""

    comptime PACKAGE: Int = 0
    """An order of a package (`package`)."""
    comptime UNINSTALL: Int = 1
    """The service's uninstall."""
    comptime CLEAR_HALT: Int = 2
    """The clearing of its halt."""
    comptime CLEAR_RECORD: Int = 3
    """The clearing of its corrupt step record."""
    comptime OWN_ACTIVATE: Int = 4
    """The `activate` of hostkeeper's own package after its new binary confirmed itself, tried again by the daemon while it
    defers."""

    var kind: Int
    var package: Optional[Package]
    """The package of the `PACKAGE` kind; none for every other."""

    def __init__(out self, kind: Int, var package: Optional[Package]):
        self.kind = kind
        self.package = package^

    @staticmethod
    def of_package(package: Package) -> Self:
        """`Holder::Package(package)`."""
        return Holder(Holder.PACKAGE, Optional[Package](package.copy()))

    @staticmethod
    def uninstall() -> Self:
        """`Holder::Uninstall`."""
        return Holder(Holder.UNINSTALL, None)

    @staticmethod
    def clear_halt() -> Self:
        """`Holder::ClearHalt`."""
        return Holder(Holder.CLEAR_HALT, None)

    @staticmethod
    def clear_record() -> Self:
        """`Holder::ClearRecord`."""
        return Holder(Holder.CLEAR_RECORD, None)

    @staticmethod
    def own_activate() -> Self:
        """`Holder::OwnActivate`."""
        return Holder(Holder.OWN_ACTIVATE, None)

    def __eq__(self, other: Self) -> Bool:
        if self.kind != other.kind:
            return False
        if self.package is not None and other.package is not None:
            return self.package.value() == other.package.value()
        return self.package is None and other.package is None

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        """`an order to update it to 2.0.0`, `an order to uninstall it`."""
        if self.kind == Self.PACKAGE and self.package:
            ref package = self.package.value()
            writer.write("an order to ", package.verb.name(), " it to ", package.version.as_str())
        elif self.kind == Self.UNINSTALL:
            writer.write("an order to uninstall it")
        elif self.kind == Self.CLEAR_HALT:
            writer.write("a `clear_halt`")
        elif self.kind == Self.CLEAR_RECORD:
            writer.write("a `clear_record`")
        else:
            writer.write("the activate of its own package")


struct Held(Copyable, Equatable, Movable, Writable):
    """Who holds a service's lock."""

    var holder: Holder
    var stuck: Bool
    """The order's step could not be stopped: the lock stays held until `abort` clears it."""

    def __init__(out self, var holder: Holder, stuck: Bool):
        self.holder = holder^
        self.stuck = stuck

    def is_force(self) -> Bool:
        """Whether the lock is held for a `force`."""
        return self.holder.kind == Holder.PACKAGE and self.holder.package.value().verb == HookedVerb.FORCE

    def __eq__(self, other: Self) -> Bool:
        return self.holder == other.holder and self.stuck == other.stuck

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Held { holder: ", self.holder, ", stuck: ")
        if self.stuck:
            writer.write("true }")
        else:
            writer.write("false }")


struct _LockTable(Movable):
    var mutex: SpinMutex
    var names: List[String]
    """The services held, parallel to `held`."""
    var held: List[Held]
    var on_wait: Optional[Notice[String]]

    def __init__(out self):
        self.mutex = SpinMutex()
        self.names = List[String]()
        self.held = List[Held]()
        self.on_wait = None

    def find(self, service: String) -> Int:
        """Where `service` is in the table, -1 when it is not (the mutex is held)."""
        for i in range(len(self.names)):
            if self.names[i] == service:
                return i
        return -1


struct ServiceLocks(Copyable, Movable):
    """One lock per service, made when a service's first order comes. A copy shares the locks: a post-success watcher's thread
    keeps a service locked through it."""

    var _table: ArcPointer[_LockTable]

    def __init__(out self):
        self._table = ArcPointer[_LockTable](_LockTable())

    def take(self, service: ServiceName, package: Package) raises Held -> ServiceGuard:
        """Takes the lock of `service` for `package`; never waits. The error says who holds it."""
        return self.take_for(service, Holder.of_package(package))

    def take_for(self, service: ServiceName, holder: Holder) raises Held -> ServiceGuard:
        """Takes the lock of `service` for `holder`; never waits. The error says who holds it."""
        var name = service.as_str()
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        if at >= 0:
            var seen = self._table[].held[at].copy()
            self._table[].mutex.unlock()
            raise seen^
        self._table[].names.append(name.copy())
        self._table[].held.append(Held(holder.copy(), False))
        self._table[].mutex.unlock()
        return ServiceGuard(self.copy(), name.copy())

    def take_over(self, service: ServiceName, package: Package) raises Held -> ServiceGuard:
        """Takes the lock of `service` for `package` when it is free, or when it is held for good by a step that could not be
        stopped (`ServiceGuard.keep`): a `force` that stopped that step's unit takes the lock over (design section 5.6, steps 4
        to 7). Never waits; the error says who holds it otherwise."""
        var name = service.as_str()
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        if at >= 0:
            if not self._table[].held[at].stuck:
                var seen = self._table[].held[at].copy()
                self._table[].mutex.unlock()
                raise seen^
            self._table[].held[at] = Held(Holder.of_package(package), False)
        else:
            self._table[].names.append(name.copy())
            self._table[].held.append(Held(Holder.of_package(package), False))
        self._table[].mutex.unlock()
        return ServiceGuard(self.copy(), name.copy())

    def release_stuck(self, service: ServiceName):
        """Lets go of the lock of `service` when a step that could not be stopped holds it for good (`ServiceGuard.keep`):
        `abort` has closed that step's record. A lock held otherwise is left as it is."""
        var name = service.as_str()
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        if at >= 0 and self._table[].held[at].stuck:
            _ = self._table[].names.pop(at)
            _ = self._table[].held.pop(at)
        self._table[].mutex.unlock()

    def wait_let_go(self, service: ServiceName):
        """Waits until the lock of `service` is free, or held for good by a step that could not be stopped: the order holding
        it has ended."""
        var name = service.as_str()
        # The hook is called once the table's mutex is let go of, so the hook never runs under it.
        self._table[].mutex.lock()
        var hook = self._table[].on_wait.copy()
        self._table[].mutex.unlock()
        if hook:
            hook.value().send(name.copy())
        while True:
            self._table[].mutex.lock()
            var at = self._table[].find(name)
            var blocked = at >= 0 and not self._table[].held[at].stuck
            self._table[].mutex.unlock()
            if not blocked:
                return
            sleep_ms(1)

    def on_wait(self, notice: Notice[String]):
        """Tells `notice` the service each time a caller begins to wait in `wait_let_go`, in place of any hook set before: what
        a test watches for to know that an abort has asked its runner and waits for the order."""
        self._table[].mutex.lock()
        self._table[].on_wait = Optional[Notice[String]](notice.copy())
        self._table[].mutex.unlock()

    def holder(self, service: ServiceName) -> Optional[Held]:
        """Who holds the lock of `service` now, none when nobody does."""
        var name = service.as_str()
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        var out = Optional[Held]()
        if at >= 0:
            out = Optional[Held](self._table[].held[at].copy())
        self._table[].mutex.unlock()
        return out^

    def _let_go(self, name: String):
        """Removes the entry of `name`, whatever it is (a guard that was not kept)."""
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        if at >= 0:
            _ = self._table[].names.pop(at)
            _ = self._table[].held.pop(at)
        self._table[].mutex.unlock()

    def _make_stuck(self, name: String):
        """Marks the entry of `name` stuck."""
        self._table[].mutex.lock()
        var at = self._table[].find(name)
        if at >= 0:
            self._table[].held[at].stuck = True
        self._table[].mutex.unlock()


struct ServiceGuard(Movable):
    """A service's lock, held until the guard is ended (`release`), dropped, or kept for good (`keep`)."""

    var _locks: ServiceLocks
    var _service: String

    def __init__(out self, var locks: ServiceLocks, var service: String):
        self._locks = locks^
        self._service = service^

    def step(self, lock: StepLock) -> StepGuard:
        """Takes the host's step lock, waiting for it. Only a service guard takes it, so the lock order is always service then
        step."""
        while not lock._try_take():
            sleep_ms(1)
        return StepGuard(lock.copy())

    def keep(deinit self):
        """Leaves the lock held, marked stuck, after this guard is gone: the order's step could not be stopped, and the service
        takes no other order until `abort` clears it."""
        self._locks._make_stuck(self._service)

    def release(deinit self):
        """Lets go of the lock (the explicit end of a guard)."""
        self._locks._let_go(self._service)

    def __deinit__(deinit self):
        """A guard that was neither released nor kept lets go of the lock: an early return."""
        self._locks._let_go(self._service)


struct _StepState(Movable):
    var mutex: SpinMutex
    var held: Bool

    def __init__(out self):
        self.mutex = SpinMutex()
        self.held = False


struct StepLock(Copyable, Movable):
    """The host's step lock: one step runs at a time. A handle: its copies are the one lock. A free lock is `StepLock()`; the
    only way to take it is `ServiceGuard.step`."""

    var _state: ArcPointer[_StepState]

    def __init__(out self):
        self._state = ArcPointer[_StepState](_StepState())

    def _try_take(self) -> Bool:
        """Takes the lock if it is free; `True` when this call took it."""
        self._state[].mutex.lock()
        var free = not self._state[].held
        if free:
            self._state[].held = True
        self._state[].mutex.unlock()
        return free

    def _free(self):
        """Lets go of the lock."""
        self._state[].mutex.lock()
        self._state[].held = False
        self._state[].mutex.unlock()


struct StepGuard(Movable):
    """The step lock, held while a step runs: hold it to the end of the step."""

    var _lock: StepLock

    def __init__(out self, var lock: StepLock):
        self._lock = lock^

    def release(deinit self):
        """Lets go of the lock (the explicit end of a guard)."""
        self._lock._free()

    def __deinit__(deinit self):
        """A guard that was not released lets go of the lock."""
        self._lock._free()
