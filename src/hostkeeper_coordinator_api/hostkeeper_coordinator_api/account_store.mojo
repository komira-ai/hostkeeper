# =============================================================================
# account_store.mojo -- the operator users and API tokens, and the commit of a change to them.
# =============================================================================
#
# The port of `AccountStore` of crates/hostkeeper-coordinator/src/accounts.rs over `hostkeeper_coordinator_store.accounts.Accounts`
# (the data) and the backend's `Scope.ACCOUNTS` commit, in the shape of hostkeeper_coordinator_groups.layout_store.LayoutStore. A change
# is committed to the backend before it is in memory, and a change that leaves the accounts as they were writes nothing. The builders
# of the changes are in account_builders.mojo.
#
# Differences from the Rust: the closure `change` takes is the trait `AccountsEdit`, whose `apply` makes the next accounts of the held
# ones and keeps what the caller wants of the change in the edit itself; `apply` is called more than once for one change (the operator's
# call judges it on a snapshot before it audits it, `change` judges it again under the lock), so it must give the same answer for the
# same accounts. The store is generic over its backend and shares it behind an `ArcPointer`; a copy of the store shares its state.
# =============================================================================

from std.memory import ArcPointer

from log import ArgStr, Field, warn

from sync import SpinMutex

from hostkeeper_coordinator_store.accounts import Accounts, User
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit, Pair
from hostkeeper_coordinator_store.edit import Edit, Part, Scope
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.via import Via


trait AccountsEdit(Deinitable):
    """A change of the accounts: the accounts it makes of the ones held."""

    def apply(mut self, held: Accounts) raises AccountsError -> Accounts:
        """The accounts this change makes of `held`. Raises the `AccountsError` of the rule the result breaks."""
        ...


def accounts_error(var why: BackendError) -> AccountsError:
    """The backend's error as the accounts' own."""
    if why.kind == BackendError.ACCOUNTS:
        return why.accounts.copy()
    return AccountsError.io(why^.into_store())


struct AccountsCell(Movable):
    """What the copies of an `AccountStore` share."""

    var mutex: SpinMutex
    var held: Accounts

    def __init__(out self, var held: Accounts):
        self.mutex = SpinMutex()
        self.held = held^


struct AccountStore[B: Backend](Movable):
    """The accounts held, and the backend a change of them is committed to."""

    var _backend: ArcPointer[Self.B]
    var _cell: ArcPointer[AccountsCell]

    def __init__(out self, var backend: Self.B, var held: Accounts):
        self._backend = ArcPointer[Self.B](backend^)
        self._cell = ArcPointer[AccountsCell](AccountsCell(held^))

    def snapshot(self) -> Accounts:
        """The accounts as they are now."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.copy()
        self._cell[].mutex.unlock()
        return out^

    def user(self, name: String) -> Optional[User]:
        """The user `name`, as the accounts are now."""
        self._cell[].mutex.lock()
        var out = self._cell[].held.user(name)
        self._cell[].mutex.unlock()
        return out^

    def change[E: AccountsEdit](self, mut edit: E) raises AccountsError:
        """Makes the accounts `edit` makes of the ones held, durable, and then the ones held. A change that leaves the accounts as they
        were writes nothing. Raises `AccountsError`: `edit` refused, or the backend did not take the change; nothing changed in memory."""
        self._cell[].mutex.lock()
        try:
            self._change_locked(edit)
        except e:
            self._cell[].mutex.unlock()
            raise e^
        self._cell[].mutex.unlock()

    def _change_locked[E: AccountsEdit](self, mut edit: E) raises AccountsError:
        var opened = self._begin()
        var next = edit.apply(self._cell[].held)
        self._commit_change(opened^, next^)

    def _begin(self) raises AccountsError -> Edit[Self.B.Txn]:
        """Begins the edit of a change of the accounts (`Scope.ACCOUNTS`), and takes into memory what it read afresh. The caller holds the
        lock of the cell. Raises the `IO` kind of `AccountsError` when no edit can be begun now; nothing changed."""
        try:
            var opened = self._backend[].begin(Scope.ACCOUNTS)
            var fresh = opened.take_accounts()
            if fresh:
                self._cell[].held = fresh.take()
            return opened^
        except e:
            raise accounts_error(e^)

    def _commit_change(self, var opened: Edit[Self.B.Txn], var next: Accounts) raises AccountsError:
        """Commits `next`, the result of an edit of the accounts held, through `opened`, and puts it in memory."""
        if next == self._cell[].held:
            return
        var change = Commit()
        change.accounts = Optional[Pair[Accounts]](Pair[Accounts](self._cell[].held.copy(), next.copy()))
        var via = Via[Self.B](self._backend.copy())
        try:
            opened^.commit_or(change, via)
        except e:
            raise accounts_error(e^)
        self._cell[].held = next^

    def stale(self) -> List[Part]:
        """The parts whose rows moved on since this coordinator's copy of them was read."""
        return self._backend[].stale()

    def refresh(self):
        """Reads the accounts again when the backend's rows moved on since memory's copy was read; not while a change holds them, which
        reads them afresh itself."""
        if not self._cell[].mutex.try_lock():
            return
        try:
            var fresh = self._backend[].reload(Part.ACCOUNTS)
            if fresh.accounts:
                self._cell[].held = fresh.accounts.take()
        except e:
            warn["the accounts could not be read again", "hostkeeper_coordinator_api.account_store"](
                Field("why", ArgStr(String(e)))
            )
        self._cell[].mutex.unlock()
