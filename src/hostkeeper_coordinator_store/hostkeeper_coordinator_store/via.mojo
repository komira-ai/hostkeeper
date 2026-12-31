# =============================================================================
# via.mojo -- the backend's own commit, as an edit that holds no transaction commits through it.
# =============================================================================
#
# The Rust `edit.commit_or(&commit, |commit| self.backend.commit(commit))` passes the commit of the store's backend as a
# closure. Mojo keeps no closure, so `Edit.commit_or` takes a `PassingCommit`, and this is the one the stores of this
# package give it: a handle to the store's backend (the stores hold it behind an `ArcPointer`) whose `commit` is the
# backend's.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.edit import PassingCommit
from hostkeeper_coordinator_store.errors_backend import BackendError


struct Via[B: Backend](PassingCommit):
    """The backend of a store, as the commit an edit that holds nothing makes."""

    var _backend: ArcPointer[Self.B]

    def __init__(out self, var backend: ArcPointer[Self.B]):
        self._backend = backend^

    def commit(mut self, change: Commit) raises BackendError:
        self._backend[].commit(change)
