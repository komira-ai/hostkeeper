# =============================================================================
# account_store.mojo -- the operator users and API tokens, and the commit of a change to them.
# =============================================================================
#
# The port of `AccountStore` of crates/hostkeeper-coordinator/src/accounts.rs over `hostkeeper_coordinator_store.accounts.Accounts`
# (the data) and the backend's `Scope.ACCOUNTS` commit, in the shape of hostkeeper_coordinator_groups.layout_store.LayoutStore.
# FOUNDATION SHELL: the struct and its constructor are the contract the `Api` is built over (api.mojo); the accounts work
# of this step adds `snapshot`, `change` (with an `AccountsEdit` trait like `LayoutEdit`), the builders `with_user`,
# `with_token`, `without_token`, `with_user_edited`, `with_enabled`, `without_user`, and `acting_owner`, and keeps every name here.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.backend import Backend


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
