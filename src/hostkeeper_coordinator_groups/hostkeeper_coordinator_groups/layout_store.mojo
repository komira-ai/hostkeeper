# =============================================================================
# layout_store.mojo -- the lab's layout, in memory over a backend, and the changes committed to it.
# =============================================================================
#
# The port of `LayoutStore` and `layout_error` of crates/hostkeeper-coordinator/src/layout.rs (`layout_path` and the files
# backend are not ported). A change is committed to the backend before it is in memory, and a change that leaves the layout as
# it was writes nothing.
#
# Differences from the Rust:
# - the store is generic over its backend, as `VerdictFile` is, and shares the backend behind an `ArcPointer`; `volatile` is a
#   store over a fresh `Fake`; `open(path)` is the files backend's (D5);
# - the closure `change` takes is the trait `LayoutEdit`: its `apply` makes the next layout of the held one and keeps what the
#   caller wants of the change in the edit itself. `apply` is called more than once for one change (the operator's call
#   judges it on a snapshot before it audits it, `change` judges it again under the lock), so it must give the same answer for
#   the same layout.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, warn

from sync import SpinMutex

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit, Landing, Pair
from hostkeeper_coordinator_store.edit import Edit, Part, Scope
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.errors_layout import LayoutError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.landing import layout_over
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.via import Via


trait LayoutEdit:
    """A change of the layout: the layout it makes of the one held."""

    def apply(mut self, held: Layout) raises LayoutError -> Layout:
        """The layout this change makes of `held`. Raises the `LayoutError` of the rule the result breaks."""
        ...


struct LayoutCell(Movable):
    """What the layout store keeps in memory, under a lock of its own that holds nothing else."""

    var mutex: SpinMutex
    var held: Layout

    def __init__(out self, var held: Layout):
        self.mutex = SpinMutex()
        self.held = held^


def layout_error(var why: BackendError) -> LayoutError:
    """The backend's error as the layout's own."""
    if why.kind == BackendError.LAYOUT:
        return why.layout.copy()
    return LayoutError.io(why^.into_store())


struct LayoutStore[B: Backend](Movable):
    """The layout stored, and the backend a change of it is committed to."""

    var _backend: ArcPointer[Self.B]
    var _cell: ArcPointer[LayoutCell]

    def __init__(out self, var backend: Self.B, var held: Layout):
        self._backend = ArcPointer[Self.B](backend^)
        self._cell = ArcPointer[LayoutCell](LayoutCell(held^))

    @staticmethod
    def over(var backend: Self.B, var held: Layout) -> Self:
        """The layout `held`, as loaded from `backend`, to which its changes are committed."""
        return Self(backend^, held^)

    def snapshot(self) -> Layout:
        """The layout as it is now."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def take_landed(self, landing: Landing):
        """Takes the layout of a commit of unknown outcome that `landing` found landed into memory, with what memory changed
        since laid over it."""
        self._cell[].mutex.lock()
        var taken = layout_over(landing, self._cell[].held)
        if taken:
            self._cell[].held = taken.take()
        self._cell[].mutex.unlock()

    def change[E: LayoutEdit](self, mut edit: E) raises LayoutError:
        """Makes the layout `edit` makes of the one held, durable, and then the one held. A change that leaves the layout as
        it was writes nothing. Raises `LayoutError`: `edit` refused, or the backend did not take the change; nothing changed
        in memory."""
        self._cell[].mutex.lock()
        try:
            self._change_locked(edit)
        except e:
            self._cell[].mutex.unlock()
            raise e^
        self._cell[].mutex.unlock()

    def _change_locked[E: LayoutEdit](self, mut edit: E) raises LayoutError:
        var opened = self._begin()
        var next = edit.apply(self._cell[].held)
        self._commit_change(opened^, next^)

    def _begin(self) raises LayoutError -> Edit[Self.B.Txn]:
        """Begins the edit of a change of the layout (`Scope.LAYOUT`), and takes into memory what it read afresh. The caller
        holds the lock of the cell. Raises the `IO` kind of `LayoutError` when no edit can be begun now; nothing changed."""
        try:
            var opened = self._backend[].begin(Scope.LAYOUT)
            var fresh = opened.take_layout()
            if fresh:
                self._cell[].held = fresh.take()
            return opened^
        except e:
            raise layout_error(e^)

    def _commit_change(self, var opened: Edit[Self.B.Txn], var next: Layout) raises LayoutError:
        """Commits `next`, the result of an edit of the layout held, through `opened`, and puts it in memory."""
        if next == self._cell[].held:
            return
        var change = Commit()
        change.layout = Optional[Pair[Layout]](Pair[Layout](self._cell[].held.copy(), next.copy()))
        var via = Via[Self.B](self._backend.copy())
        try:
            opened^.commit_or(change, via)
        except e:
            raise layout_error(e^)
        self._cell[].held = next^

    def refresh(self):
        """Reads the layout again when the backend's rows moved on since memory's copy was read; not while a change holds it,
        which reads the part afresh itself."""
        if not self._cell[].mutex.try_lock():
            return
        try:
            var fresh = self._backend[].reload(Part.LAYOUT)
            if fresh.layout:
                self._cell[].held = fresh.layout.take()
        except e:
            warn["the layout could not be read again", "hostkeeper_coordinator_groups.layout_store"](
                Field("why", ArgStr(String(e)))
            )
        self._cell[].mutex.unlock()


def volatile_layout() -> LayoutStore[Fake]:
    """A store that keeps the layout in memory only, for a coordinator with no state file: a fake backend, each write taken
    as done (`LayoutStore::volatile`)."""
    return LayoutStore[Fake].over(Fake(), Layout())
