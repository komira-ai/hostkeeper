# =============================================================================
# writers.mojo -- a store's writers' lock, which the one that holds it may take again.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/writers.rs (docs/design/coordinator-multi-instance.md, section
# 5.2). A store makes each change under its writers' lock and only then begins its edit, which may wait for the rollout
# gate. A heartbeat's deciding transaction holds the gate while the stores make the changes the decision names, so it
# takes the writers' locks of the stores it may change before it asks for the gate; the stores' own changes inside the
# decision take the same locks again, which this lock lets them do.
#
# Differences from the Rust. Mojo (and komira) give no readable thread id, and this package makes no FFI call for one:
# the holder is named by the caller, a `UInt64` it chooses for each thread of work (`who`), where the Rust reads
# `thread::current().id()`. The same `who` takes the lock again at once; another waits. The Rust guard (`Writing`, which
# frees the lock when dropped) is a pair of calls, `lock` or `try_lock` to take it and `unlock` to let one take go, and,
# for the operations store and the desired-state store, `Writing` (`hold`, `try_hold`): a guard that lets its take go
# when it is destroyed, or when `release` says so. A Mojo value is destroyed after its last use, not at the end of its
# scope, so a store that must hold the lock to the end of a call calls `release` at the end. A waiter polls the lock
# with a short nap where the Rust waits on a condition variable.
# =============================================================================

from std.memory import ArcPointer
from std.time import sleep

from sync import SpinMutex

comptime _NAP = 0.0005


struct _Cell(Movable):
    var mutex: SpinMutex
    var depth: Int
    """How many takes the holder has made: 0 when the lock is free."""
    var by: UInt64
    """The holder, when `depth` is above 0."""
    var waiting: Int

    def __init__(out self):
        self.mutex = SpinMutex()
        self.depth = 0
        self.by = 0
        self.waiting = 0


struct Writers(Copyable, Movable):
    """A writers' lock that its holder may take again. A copy of it is the same lock (a store and a decision hold it
    together)."""

    var _cell: ArcPointer[_Cell]

    def __init__(out self):
        self._cell = ArcPointer[_Cell](_Cell())

    def lock(self, who: UInt64):
        """Takes the lock for `who`, waiting while another holds it; at once when `who` does."""
        var counted = False
        self._cell[].mutex.lock()
        while self._cell[].depth > 0 and self._cell[].by != who:
            if not counted:
                self._cell[].waiting += 1
                counted = True
            self._cell[].mutex.unlock()
            sleep(_NAP)
            self._cell[].mutex.lock()
        if counted:
            self._cell[].waiting -= 1
        self._cell[].by = who
        self._cell[].depth += 1
        self._cell[].mutex.unlock()

    def try_lock(self, who: UInt64) -> Bool:
        """Takes the lock for `who` when no one holds it, `who` included: a store's read of its part again is skipped while any
        change holds the lock, and a change of `who` may be between its read and its commit. False when it is held."""
        self._cell[].mutex.lock()
        var free = self._cell[].depth == 0
        if free:
            self._cell[].by = who
            self._cell[].depth = 1
        self._cell[].mutex.unlock()
        return free

    def unlock(self, who: UInt64) -> Bool:
        """Lets one take of `who` go (the drop of a `Writing`): the lock is free when every take is let go. False, and
        nothing changes, when `who` holds no take."""
        self._cell[].mutex.lock()
        var held = self._cell[].depth > 0 and self._cell[].by == who
        if held:
            self._cell[].depth -= 1
        self._cell[].mutex.unlock()
        return held

    def waiting(self) -> Int:
        """How many threads wait for the lock."""
        self._cell[].mutex.lock()
        var n = self._cell[].waiting
        self._cell[].mutex.unlock()
        return n

    def hold(self, who: UInt64) -> Writing:
        """Takes the lock for `who`, waiting while another holds it, and answers the guard that lets it go."""
        self.lock(who)
        return Writing(self.copy(), who)

    def try_hold(self, who: UInt64) -> Optional[Writing]:
        """The guard of the lock taken for `who`, when no one held it; none when it is held."""
        if self.try_lock(who):
            return Optional[Writing](Writing(self.copy(), who))
        return Optional[Writing]()


struct Writing(Movable):
    """One take of a writers' lock, let go when the guard is destroyed or released (the Rust `Writing`)."""

    var _writers: Writers
    var _who: UInt64
    var _held: Bool

    def __init__(out self, var writers: Writers, who: UInt64):
        """The guard of a take of `writers` that `who` has made."""
        self._writers = writers^
        self._who = who
        self._held = True

    def release(mut self):
        """Lets the take go now; a guard released lets nothing go when it is destroyed."""
        if self._held:
            self._held = False
            _ = self._writers.unlock(self._who)

    def __del__(deinit self):
        if self._held:
            _ = self._writers.unlock(self._who)
