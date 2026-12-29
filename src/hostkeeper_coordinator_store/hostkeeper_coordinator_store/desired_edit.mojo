# =============================================================================
# desired_edit.mojo -- a change of the desired state that is made and not yet in memory: the `Staged` of the desired store.
# =============================================================================
#
# The port of `Staged` of crates/hostkeeper-coordinator/src/desired_edit.rs (docs/design/coordinator-multi-instance.md,
# section 6). A change of the desired state alone (CI's set, a rollback of a group's version) is staged under the writers'
# lock in an edit begun there (`Scope.DESIRED`): over Postgres the edit holds the gate and the part's row from the moment the
# change is staged, and what it read afresh is taken into memory before the change is made on it. A change staged to commit
# with the operations state's audit entries (a force, a group's set, a host group's or a repository's change) is staged on
# memory, and its edit (`Scope.DESIRED_AND_OPS`) is begun by the operations store once it holds its own writers' lock; when
# that edit finds the desired state's rows newer than memory, memory takes the rows and the change is refused
# (`Staged.stale`). The staging itself is `DesiredStore.stage` and the others (desired_store.mojo).
#
# Differences from the Rust code. (1) A `Staged` holds the desired store's writers' lock as a `Writing` guard, which lets it
# go when the `Staged` is destroyed or consumed: `finish`, `abandon`, `DesiredStore.commit_staged` and the operations store's
# `land_staged` consume it, each letting the lock go exactly once on every path. (2) The Rust `Staged<'a>` borrows the store;
# here it holds a handle to the store's memory (the `ArcPointer` of its cell) and to its backend, which is the same thing. (3)
# `DesiredStore::hold_writers`, `take_decided`, `copy` and `rewind` (the decision's seams) are in desired_store.mojo.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.desired import Held
from hostkeeper_coordinator_store.edit import Edit
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.writers import Writing


struct DesiredCell(Movable):
    """What the desired store keeps in memory, under a lock of its own that holds nothing else."""

    var mutex: SpinMutex
    var held: Held
    var next_who: UInt64
    """The next number a change names itself with, to take the writers' lock (`Writers`)."""

    def __init__(out self, var held: Held):
        self.mutex = SpinMutex()
        self.held = held^
        self.next_who = 1 << 32


struct Staged[B: Backend](Movable):
    """A desired state made and not yet in memory. It holds the desired store's writers' lock until `finish`, `abandon`, a
    commit or the operations store's `land_staged` consumes it, or it is destroyed."""

    var before: Held
    """The desired state in memory when the change was staged."""
    var after: Held
    """The desired state the change makes; the caller may edit it before it is committed."""
    var _cell: ArcPointer[DesiredCell]
    var _guard: Optional[Writing]
    var _edit: Optional[Edit[Self.B.Txn]]
    """The edit begun with the change (`Scope.DESIRED`); none for a change staged to commit with the operations state's."""
    var _begin_error: Optional[BackendError]
    """Why the edit could not be begun, when it could not."""

    def __init__(
        out self,
        var cell: ArcPointer[DesiredCell],
        var guard: Writing,
        var before: Held,
        var edit: Optional[Edit[Self.B.Txn]],
        var begin_error: Optional[BackendError],
    ):
        self.after = before.copy()
        self.before = before^
        self._cell = cell^
        self._guard = Optional[Writing](guard^)
        self._edit = edit^
        self._begin_error = begin_error^

    def part_changed(self) -> Bool:
        """Whether the change changes the desired state (`Staged::part().is_some()`)."""
        return self.before != self.after

    def take_edit(mut self) -> Optional[Edit[Self.B.Txn]]:
        """The edit begun with the change, once."""
        var out = Optional[Edit[Self.B.Txn]]()
        if self._edit:
            out = Optional[Edit[Self.B.Txn]](self._edit.take())
        return out^

    def take_begin_error(mut self) -> Optional[BackendError]:
        """Why the edit could not be begun, once."""
        var out = Optional[BackendError]()
        if self._begin_error:
            out = Optional[BackendError](self._begin_error.take())
        return out^

    def stale(self, var fresh: Held):
        """The desired state in memory is `fresh`, read again: the change was staged on an older one and is not made."""
        self._cell[].mutex.lock()
        self._cell[].held = fresh^
        self._cell[].mutex.unlock()

    def release_lock(mut self):
        """Lets the writers' lock go, now."""
        if self._guard:
            self._guard.value().release()

    def finish(var self):
        """The change is committed: memory takes `after`, and the lock is let go."""
        self._cell[].mutex.lock()
        self._cell[].held = self.after.copy()
        self._cell[].mutex.unlock()
        self.release_lock()

    def abandon(var self):
        """The change is not made: nothing changes, and the lock is let go."""
        self.release_lock()
