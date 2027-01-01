# =============================================================================
# waits.mojo -- the slots of the held waits of a coordinator, and why a wait is refused.
# =============================================================================
#
# The port of `MAX_WAIT_SECS`, `MAX_WAITS`, `WaitRefused`, `Waits` and `Held` of crates/hostkeeper-coordinator/src/wait.rs: the
# signal that something may have changed, the stop, and one slot per held wait, which the core (core.mojo) holds and wait.mojo
# reads.
#
# Differences from the Rust: `MAX_WAITS` is the number 16 the Rust takes from the listener's `MAX_STREAMS`, which is not ported
# yet; a `Held` holds the service's definition by value, where the Rust borrows it from the coordinator; the Rust's tokio
# `watch` channels are counters under a lock, which a parker (wait.mojo) reads.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_decide.services import ServiceDef

from hostkeeper_coordinator_fleet.group_converge import Scope

comptime MAX_WAIT_SECS: Int = 1800
"""The longest a caller may ask a wait to be held: 30 minutes, the default budget of `set-desired.yml`'s wait."""

comptime MAX_WAITS: Int = 16
"""The most waits a coordinator holds at once: as many calls as one HTTP/2 connection may carry (the listener's
`MAX_STREAMS`), a small share of a listener's connections."""


struct WaitRefused(Copyable, Equatable, Movable, Writable):
    """Why a wait was not held."""

    comptime UNKNOWN_SERVICE = 0
    """The coordinator manages no such service."""
    comptime TOO_MANY = 1
    """`MAX_WAITS` waits are held already."""
    comptime NOT_IN_HOST_GROUP = 2
    """The host group named is not held or does not list the service."""

    var kind: Int

    def __init__(out self, kind: Int):
        self.kind = kind

    def __eq__(self, other: Self) -> Bool:
        return self.kind == other.kind

    def __ne__(self, other: Self) -> Bool:
        return self.kind != other.kind

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.UNKNOWN_SERVICE:
            writer.write("no such service")
        elif self.kind == Self.TOO_MANY:
            writer.write("too many waits are held")
        else:
            writer.write("the service is not in the host group")


struct WaitsCell(Movable):
    var mutex: SpinMutex
    var changes: UInt64
    var stopping: Bool
    var held: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.changes = 0
        self.stopping = False
        self.held = 0


struct Waits(Copyable, Movable):
    """The waits of one coordinator: the signal that something may have changed, the stop, and the slots. A copy is another
    handle to the same."""

    var _cell: ArcPointer[WaitsCell]

    def __init__(out self):
        self._cell = ArcPointer[WaitsCell](WaitsCell())

    def changed(self):
        """Tells every held wait to read its convergence again."""
        self._cell[].mutex.lock()
        self._cell[].changes += 1
        self._cell[].mutex.unlock()

    def changes(self) -> UInt64:
        """How many requests have been answered: a held wait reads again at every count."""
        self._cell[].mutex.lock()
        var out = self._cell[].changes
        self._cell[].mutex.unlock()
        return out

    def stop(self):
        """Ends every held wait, and every wait held from now on, as its deadline would: one more read, answered `DEADLINE`
        unless that read ends the wait. Called by the stop, once the drain delay is over."""
        self._cell[].mutex.lock()
        self._cell[].stopping = True
        self._cell[].mutex.unlock()

    def is_stopping(self) -> Bool:
        """Whether the coordinator stops: it only moves from `False` to `True`."""
        self._cell[].mutex.lock()
        var out = self._cell[].stopping
        self._cell[].mutex.unlock()
        return out

    def held(self) -> Int:
        """How many waits are held."""
        self._cell[].mutex.lock()
        var out = self._cell[].held
        self._cell[].mutex.unlock()
        return out

    def take_slot(self) -> Bool:
        self._cell[].mutex.lock()
        var ok = self._cell[].held < MAX_WAITS
        if ok:
            self._cell[].held += 1
        self._cell[].mutex.unlock()
        return ok

    def give_slot(self):
        self._cell[].mutex.lock()
        self._cell[].held -= 1
        self._cell[].mutex.unlock()


struct Held(Movable):
    """A wait the coordinator holds: what it waits on and its slot, given back when it is destroyed or released."""

    var _waits: Waits
    var _held: Bool
    var service: Optional[ServiceDef]
    """The service of the rollout file it waits on."""
    var package: String
    """The package in the groups `scope` reaches, which a `Put` may change while the wait is held."""
    var scope: Scope

    def __init__(out self, var waits: Waits, var service: Optional[ServiceDef], var package: String, var scope: Scope):
        self._waits = waits^
        self._held = True
        self.service = service^
        self.package = package^
        self.scope = scope^

    def release(mut self):
        """Gives the slot back now; a wait released gives nothing back when it is destroyed."""
        if self._held:
            self._held = False
            self._waits.give_slot()

    def __del__(deinit self):
        if self._held:
            self._waits.give_slot()


