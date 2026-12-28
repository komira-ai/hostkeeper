# =============================================================================
# edit.mojo -- one edit as one transaction: what a store's change locks, what it reads afresh, the handle it commits
# through.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/edit.rs (docs/design/coordinator-multi-instance.md, section 6):
# `Part` with its `name` and `decided`, `Wait`, `Scope` with its nine constants and `gated` and `locks`, `Lock`, `Facts`,
# `Fresh` and `Edit` with its `take_*` and `commit_or`.
#
# Differences from the Rust. The transaction an edit holds (`postgres::Open`, `decide::Joined`) is the Postgres store's;
# `Edit` is generic over a type that implements `OpenEdit`, which the Postgres store writes, and the one type
# serves for the `holding` and the `joined` form (a store that has two writes one type that is either). A backend with no
# transaction (the fake) uses `NoTxn`. A `Scope`'s parts are a bit mask in `Part` order (a `List` cannot be a `comptime`
# value), read with `Scope.parts()`. `Commit` is `commit.mojo`'s. `commit_or` takes the backend's own commit as a
# `PassingCommit` where the Rust takes a closure.
# =============================================================================

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

# =============================================================================
# Part, Wait.
# =============================================================================


struct Part(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A part of the state: the unit of lock, cache and version. The order of the parts is the order every transaction
    takes their rows in, after the gate and before the audit counter."""

    var index: Int

    comptime DESIRED = Part(0)
    """The desired state, its registries and the host groups' desired versions."""
    comptime OPS = Part(1)
    """The operations state: halts, holds, forces, plans, labels, and the ring of changes."""
    comptime ACCOUNTS = Part(2)
    """The users and API tokens."""
    comptime LAYOUT = Part(3)
    """The lab's layout."""
    comptime VERDICTS = Part(4)
    """The verdicts acknowledged and counted."""

    def __init__(out self, index: Int):
        self.index = index

    def name(self) -> StaticString:
        """The name of its row of `state_versions`."""
        if self.index == 0:
            return "desired"
        if self.index == 1:
            return "ops"
        if self.index == 2:
            return "accounts"
        if self.index == 3:
            return "layout"
        return "verdicts"

    def decided(self) -> Bool:
        """Whether a rollout decision reads it, so that an edit of it takes the gate first."""
        return self != Self.ACCOUNTS

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def __lt__(self, other: Self) -> Bool:
        return self.index < other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Part::", self.name())


def all_parts() -> List[Part]:
    """`Part::ALL`: every part, in the order of their locks."""
    var out = List[Part]()
    for i in range(5):
        out.append(Part(i))
    return out^


struct Wait(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """How an edit asks for the rollout gate."""

    var index: Int

    comptime OPERATOR = Wait(0)
    """An operator's edit, and anything not made inside a heartbeat: it queues for the gate, for at most
    `--operator-gate-wait-ms`, and is refused when that runs out."""
    comptime BEAT = Wait(1)
    """A heartbeat's own write: it asks for the gate without waiting (`SKIP LOCKED`), and a gate held, or asked for by a
    waiting edit, refuses it at once. The next heartbeat writes again."""

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Operator" if self.index == 0 else "Beat")


# =============================================================================
# Lock, Scope.
# =============================================================================


struct Lock(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """A row a transaction locks, in the one global order: the gate, the parts' rows of `state_versions` in `Part`'s
    order, the audit counter last."""

    comptime GATE: UInt8 = 0
    """The row of `rollout_gate`."""
    comptime PART: UInt8 = 1
    """A part's row of `state_versions`."""
    comptime AUDIT_COUNTER: UInt8 = 2
    """The row of `audit_counter`."""

    var kind: UInt8
    var part: Part
    """The part, of a `PART` lock; `Part.DESIRED` of the others, which it does not say."""

    def __init__(out self, kind: UInt8, part: Part):
        self.kind = kind
        self.part = part

    @staticmethod
    def gate() -> Self:
        return Self(Self.GATE, Part.DESIRED)

    @staticmethod
    def of_part(part: Part) -> Self:
        return Self(Self.PART, part)

    @staticmethod
    def audit_counter() -> Self:
        return Self(Self.AUDIT_COUNTER, Part.DESIRED)

    def order(self) -> Int:
        """Its place in the one lock order: the gate 0, the parts 1 to 5, the audit counter 6."""
        if self.kind == Self.GATE:
            return 0
        if self.kind == Self.PART:
            return 1 + self.part.index
        return 6

    def __eq__(self, other: Self) -> Bool:
        return self.order() == other.order()

    def __ne__(self, other: Self) -> Bool:
        return self.order() != other.order()

    def __lt__(self, other: Self) -> Bool:
        return self.order() < other.order()

    def write_to(self, mut writer: Some[Writer]):
        if self.kind == Self.GATE:
            writer.write("Gate")
        elif self.kind == Self.PART:
            writer.write("Part(", self.part, ")")
        else:
            writer.write("AuditCounter")


struct Scope(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """What one edit locks."""

    var mask: UInt8
    """The parts it writes, one bit each (bit `Part.index`), so in `Part`'s order and each at most once."""
    var audited: Bool
    """Whether it writes audit lines, numbered by the audit counter."""
    var wait: Wait
    """How it asks for the gate, when one of its parts is `Part.decided`."""

    comptime DESIRED = Scope(1, False, Wait.OPERATOR)
    """A change of the desired state alone, which writes no audit line (CI's set)."""
    comptime OPS = Scope(2, True, Wait.OPERATOR)
    """A change of the operations state, with its audit lines."""
    comptime DESIRED_AND_OPS = Scope(3, True, Wait.OPERATOR)
    """A change of the desired and the operations state together, with its audit lines: a force, a group's set, a host
    group's or a repository's change."""
    comptime ACCOUNTS = Scope(4, False, Wait.OPERATOR)
    """A change of the users and API tokens."""
    comptime LAYOUT = Scope(8, False, Wait.OPERATOR)
    """A change of the layout."""
    comptime VERDICTS = Scope(16, False, Wait.BEAT)
    """A heartbeat's acknowledgement or count of verdicts: never waits for the gate."""
    comptime DECIDE = Scope(19, True, Wait.BEAT)
    """A heartbeat's decision (docs/design/coordinator-multi-instance.md, section 5.2): every part a decision reads and may
    write, with its audit lines, under the gate it never waits for. The layout is read by no decision and written by
    none."""
    comptime AUDIT = Scope(0, True, Wait.OPERATOR)
    """An audit line that changes no state (the console's)."""
    comptime WHOLE = Scope(31, True, Wait.OPERATOR)
    """A commit of any parts made without a store's edit (`Backend.commit`): it holds every part."""

    def __init__(out self, mask: UInt8, audited: Bool, wait: Wait):
        self.mask = mask
        self.audited = audited
        self.wait = wait

    def parts(self) -> List[Part]:
        """The parts it writes, in `Part`'s order."""
        var out = List[Part]()
        for part in all_parts():
            if (self.mask >> UInt8(part.index)) & 1 == 1:
                out.append(part)
        return out^

    def gated(self) -> Bool:
        """Whether it takes the gate."""
        for part in self.parts():
            if part.decided():
                return True
        return False

    def locks(self) -> List[Lock]:
        """The locks it takes, in the order it takes them."""
        var out = List[Lock]()
        if self.gated():
            out.append(Lock.gate())
        for part in self.parts():
            out.append(Lock.of_part(part))
        if self.audited:
            out.append(Lock.audit_counter())
        return out^

    def __eq__(self, other: Self) -> Bool:
        return self.mask == other.mask and self.audited == other.audited and self.wait == other.wait

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Scope(parts: ", len(self.parts()), ", audited: ", self.audited, ", wait: ", self.wait, ")")


def all_scopes() -> List[Scope]:
    """`Scope::ALL`: every scope an edit is begun with, what the lock order is checked over."""
    var out = List[Scope]()
    out.append(Scope.DESIRED)
    out.append(Scope.OPS)
    out.append(Scope.DESIRED_AND_OPS)
    out.append(Scope.ACCOUNTS)
    out.append(Scope.LAYOUT)
    out.append(Scope.VERDICTS)
    out.append(Scope.DECIDE)
    out.append(Scope.AUDIT)
    out.append(Scope.WHOLE)
    return out^


# =============================================================================
# Facts, Fresh.
# =============================================================================


comptime Facts = OrderedMap[UInt64]
"""The facts generation of each host that has one, by host id."""


struct OpsFresh(Copyable, Movable):
    """The operations state with its ring of changes, and the hosts' facts generations: what `Fresh.ops` holds."""

    var state: OpsState
    var facts: Facts

    def __init__(out self, var state: OpsState, var facts: Facts):
        self.state = state^
        self.facts = facts^


struct Fresh(Copyable, Movable):
    """The parts an edit or a reload read afresh: each one this coordinator's copy was older than."""

    var desired: Optional[DesiredHeld]
    var ops: Optional[OpsFresh]
    var accounts: Optional[Accounts]
    var layout: Optional[Layout]
    var verdicts: Optional[VerdictsHeld]

    def __init__(out self):
        """Nothing read afresh (`Fresh::default()`)."""
        self.desired = Optional[DesiredHeld]()
        self.ops = Optional[OpsFresh]()
        self.accounts = Optional[Accounts]()
        self.layout = Optional[Layout]()
        self.verdicts = Optional[VerdictsHeld]()


# =============================================================================
# Edit.
# =============================================================================


trait OpenEdit(Movable, Deinitable):
    """The transaction an edit holds, which the Postgres store implements (`postgres::Open`, `decide::Joined`)."""

    def taken(mut self, part: Part):
        """Notes that the caller took `part` into memory, as read afresh in this transaction."""
        ...

    def commit(var self, change: Commit) raises BackendError:
        """Commits `change` in the transaction."""
        ...


trait PassingCommit:
    """The backend's own commit, which an edit that holds no transaction commits through."""

    def commit(mut self, change: Commit) raises BackendError:
        ...


struct NoTxn(OpenEdit):
    """The transaction of a backend that has none (the fake): it holds nothing, so it is never made by `Edit.holding`; it
    is the type `Edit` is generic over there."""

    def __init__(out self):
        pass

    def taken(mut self, part: Part):
        pass

    def commit(var self, change: Commit) raises BackendError:
        pass


struct Edit[O: OpenEdit](Movable):
    """An edit begun (`Backend.begin`), until it is committed or dropped. Dropped without a commit, it changes nothing: its
    transaction, if it has one, is rolled back."""

    var _fresh: Fresh
    var _next_seq: Optional[UInt64]
    var _open: List[Self.O]
    """Zero or one: the transaction the edit holds."""
    var _joined: List[Self.O]
    """Zero or one: the heartbeat's decision this edit is made in, when its thread holds one."""

    def __init__(out self):
        """`Edit::default()`."""
        self._fresh = Fresh()
        self._next_seq = Optional[UInt64]()
        self._open = List[Self.O]()
        self._joined = List[Self.O]()

    @staticmethod
    def passing() -> Self:
        """An edit over a backend that one process owns: it holds nothing, reads nothing afresh, and its commit is the
        backend's."""
        return Self()

    @staticmethod
    def holding(var open: Self.O, var fresh: Fresh, next_seq: Optional[UInt64]) -> Self:
        """An edit holding the transaction `open`, with what it read afresh and the number of its first audit line, if it
        writes any."""
        var edit = Self()
        edit._fresh = fresh^
        edit._next_seq = next_seq
        edit._open.append(open^)
        return edit^

    @staticmethod
    def joined(var joined: Self.O, next_seq: Optional[UInt64]) -> Self:
        """An edit made in the heartbeat's decision `joined`, its first audit line numbered `next_seq`: it holds the
        decision's locks and reads nothing afresh."""
        var edit = Self()
        edit._next_seq = next_seq
        edit._joined.append(joined^)
        return edit^

    def holds(self) -> Bool:
        """Whether it holds a transaction: while it does, the store makes no other write."""
        return len(self._open) > 0 or len(self._joined) > 0

    def next_seq(self) -> Optional[UInt64]:
        """The number its first audit line takes: none over a backend that numbers no lines itself."""
        return self._next_seq

    def _taken(mut self, part: Part):
        """Tells the held transaction (not the decision's) that `part` was taken."""
        if len(self._open) > 0:
            self._open[0].taken(part)

    def take_desired(mut self) -> Optional[DesiredHeld]:
        """The desired state read afresh, for the caller's memory."""
        if not self._fresh.desired:
            return Optional[DesiredHeld]()
        var taken = self._fresh.desired.take()
        self._taken(Part.DESIRED)
        return Optional[DesiredHeld](taken^)

    def take_ops(mut self) -> Optional[OpsFresh]:
        """The operations state and the facts generations read afresh, for the caller's memory."""
        if not self._fresh.ops:
            return Optional[OpsFresh]()
        var taken = self._fresh.ops.take()
        self._taken(Part.OPS)
        return Optional[OpsFresh](taken^)

    def take_accounts(mut self) -> Optional[Accounts]:
        """The accounts read afresh, for the caller's memory."""
        if not self._fresh.accounts:
            return Optional[Accounts]()
        var taken = self._fresh.accounts.take()
        self._taken(Part.ACCOUNTS)
        return Optional[Accounts](taken^)

    def take_layout(mut self) -> Optional[Layout]:
        """The layout read afresh, for the caller's memory."""
        if not self._fresh.layout:
            return Optional[Layout]()
        var taken = self._fresh.layout.take()
        self._taken(Part.LAYOUT)
        return Optional[Layout](taken^)

    def take_verdicts(mut self) -> Optional[VerdictsHeld]:
        """The verdicts read afresh, for the caller's memory."""
        if not self._fresh.verdicts:
            return Optional[VerdictsHeld]()
        var taken = self._fresh.verdicts.take()
        self._taken(Part.VERDICTS)
        return Optional[VerdictsHeld](taken^)

    def commit_or[P: PassingCommit](var self, change: Commit, mut passing: P) raises BackendError:
        """Commits `change`, whose audit lines are numbered from `next_seq` when it has one: in the edit's transaction when
        it holds one, and otherwise by `passing`, the backend's own commit."""
        if len(self._open) > 0:
            var open = self._open.pop()
            open^.commit(change)
        elif len(self._joined) > 0:
            var joined = self._joined.pop()
            joined^.commit(change)
        else:
            passing.commit(change)
