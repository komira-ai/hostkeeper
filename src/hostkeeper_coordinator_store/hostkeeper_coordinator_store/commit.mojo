# =============================================================================
# commit.mojo -- one change as a backend is given it, and what a commit of unknown outcome turned out to be.
# =============================================================================
#
# The port of `Commit` (crates/hostkeeper-coordinator/src/store/mod.rs) and of `Owned` and `Landing`
# (crates/hostkeeper-coordinator/src/store/postgres/mod.rs, as data: the `*_over` methods that lay a landed change over
# memory need the Postgres store's row converters and are that store's). `Commit` holds its parts owned, where the Rust
# one borrows them (`Option<(&Held, &Held)>`): Mojo has no borrowed field. It is here, below `edit.mojo` and
# `backend.mojo`, because the edit commits it and the backend takes it.
# =============================================================================

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AuditLine
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


@fieldwise_init
struct Pair[T: Copyable & Deinitable](Copyable, Movable):
    """A part of the state before a change and after it."""

    var before: Self.T
    var after: Self.T


struct Commit(Copyable, Movable):
    """The state before and after one change, and its audit lines. A part a change does not touch is none."""

    var desired: Optional[Pair[DesiredHeld]]
    """The desired state of every service, and the registry of each."""
    var ops: Optional[Pair[OpsState]]
    """The operations state, the halts and the plan positions among it."""
    var verdicts: Optional[Pair[VerdictsHeld]]
    """The verdicts acknowledged and counted."""
    var accounts: Optional[Pair[Accounts]]
    """The operator's users and API tokens."""
    var layout: Optional[Pair[Layout]]
    """The lab's layout."""
    var audit: List[AuditLine]
    """The audit lines of the change, in their order."""

    def __init__(out self):
        """A commit of nothing (`Commit::default()`)."""
        self.desired = Optional[Pair[DesiredHeld]]()
        self.ops = Optional[Pair[OpsState]]()
        self.verdicts = Optional[Pair[VerdictsHeld]]()
        self.accounts = Optional[Pair[Accounts]]()
        self.layout = Optional[Pair[Layout]]()
        self.audit = List[AuditLine]()

    def desired_alone(self) -> Bool:
        """Whether the commit changes nothing but the desired state: no operations state, verdicts, accounts, layout or
        audit line."""
        return (
            not self.ops
            and not self.verdicts
            and not self.accounts
            and not self.layout
            and len(self.audit) == 0
        )


struct Owned(Copyable, Movable):
    """A commit whose outcome was not known when its session was lost: its parts, owned (`postgres::Owned`)."""

    var desired: Optional[Pair[DesiredHeld]]
    var ops: Optional[Pair[OpsState]]
    var verdicts: Optional[Pair[VerdictsHeld]]
    var accounts: Optional[Pair[Accounts]]
    var layout: Optional[Pair[Layout]]
    var audit: List[AuditLine]

    def __init__(out self, change: Commit):
        """`Owned::of`: a copy of every part of `change`."""
        self.desired = change.desired.copy()
        self.ops = change.ops.copy()
        self.verdicts = change.verdicts.copy()
        self.accounts = change.accounts.copy()
        self.layout = change.layout.copy()
        self.audit = change.audit.copy()


struct Landing(Copyable, Movable):
    """What a commit of unknown outcome turned out to be, once the session was back: whether it landed, and the change it
    was, for the stores to take into memory when it did (`postgres::Landing`)."""

    var id: String
    """The transaction's id (its row of `tx_ledger`)."""
    var landed: Bool
    """Whether it landed."""
    var change: Optional[Owned]
    """The change, when it is known."""

    def __init__(out self, var id: String, landed: Bool, var change: Optional[Owned]):
        self.id = id^
        self.landed = landed
        self.change = change^

    def landed_change(self) -> Optional[Owned]:
        """The change, when it landed (`Landing::landed`): none when it did not, or when it is not known."""
        if self.landed:
            return self.change.copy()
        return Optional[Owned]()

    def lines(self) -> List[AuditLine]:
        """The audit lines of the change that landed: none when it did not."""
        var change = self.landed_change()
        if change:
            return change.value().audit.copy()
        return List[AuditLine]()
