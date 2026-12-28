# =============================================================================
# backend.mojo -- where the coordinator's state is durable: the Backend, what it loads, its health and CI's spent ids.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/mod.rs (docs/design/coordinator-storage.md, section 4.1) without
# the files backend, `commit_across` and `in_turn` (Decision D5 of docs/design/mojo-hostkeeper.md): `Loaded`, `Health`,
# the `Backend` trait with every method, the `default_*` function of each method the Rust trait gives a body, and `Spent`,
# the spent token ids over a backend. `Commit` (with `Owned` and `Landing`) is commit.mojo's and `Part`, `Scope`, `Edit` and
# `Fresh` are edit.mojo's: this file names them for the trait.
#
# Differences from the Rust. Mojo has no trait objects and no default methods: a backend is a type that implements the
# whole trait, and each Rust default is a free function it calls (`default_health()`, ...). The two transactions a backend
# may hold are the trait's associated types: `Txn` (an edit's, `OpenEdit`) and `Deciding` (a decision's, `OpenDecision`); a
# backend with none names `NoTxn` and `NoDecision`. `audit_each`'s `&mut dyn FnMut(Logged)` is a `LoggedVisitor`. The
# `Shared` handle (`Arc<dyn Backend>`) is an `ArcPointer` of the backend's type, which `Spent` holds. `Loaded.spent` is a
# list of `SpentId`.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_oidc.spent import Clock, SpentEntry, SpentError, SpentJtis

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import Logged, Query
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.commit import Commit, Landing
from hostkeeper_coordinator_store.decision import NoDecision, OpenDecision, Opened, StageClaim
from hostkeeper_coordinator_store.desired import Held as DesiredHeld, SeqMap
from hostkeeper_coordinator_store.edit import Edit, Facts, Fresh, OpenEdit, Part, Scope
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld

# =============================================================================
# Health, SpentId, Loaded.
# =============================================================================


struct Health(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """Whether a backend takes writes (docs/design/coordinator-storage.md, section 5)."""

    var index: Int

    comptime UP = Health(0)
    """It takes writes."""
    comptime LOST = Health(1)
    """Its link is lost: every write is refused at once until it is made again. The coordinator orders nothing meanwhile."""

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def write_to(self, mut writer: Some[Writer]):
        writer.write("Up" if self.index == 0 else "Lost")


@fieldwise_init
struct SpentId(Copyable, Equatable, Movable, Writable):
    """A spent token id with the second until which it is refused: an element of `Loaded.spent`."""

    var jti: String
    var until: UInt64

    def __eq__(self, other: Self) -> Bool:
        return self.jti == other.jti and self.until == other.until

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)

    def write_to(self, mut writer: Some[Writer]):
        writer.write("(", self.jti, ", ", self.until, ")")


struct Loaded(Copyable, Equatable, Movable):
    """Everything a backend holds, as `Backend.load` reads it."""

    var desired: DesiredHeld
    """The desired state of every service, and the registry of each."""
    var ops: OpsState
    """The operations state."""
    var verdicts: VerdictsHeld
    """The verdicts."""
    var accounts: Accounts
    """The operator's users and API tokens."""
    var layout: Layout
    """The lab's layout."""
    var spent: List[SpentId]
    """The spent ids of CI's tokens, each with the second until which it is refused."""
    var facts: Optional[Facts]
    """The hosts' facts generations, over a backend that keeps them."""

    def __init__(out self):
        """Nothing held (`Loaded::default()`)."""
        self.desired = DesiredHeld()
        self.ops = OpsState()
        self.verdicts = VerdictsHeld()
        self.accounts = Accounts()
        self.layout = Layout()
        self.spent = List[SpentId]()
        self.facts = Optional[Facts]()

    def alike(var self) -> Self:
        """The same, without the queue's numbers a database keeps beside the desired state (`set_seq`, a database's alone):
        what every backend holds alike."""
        self.desired.seqs = SeqMap()
        return self^

    def __eq__(self, other: Self) -> Bool:
        if (not self.facts) != (not other.facts):
            return False
        if self.facts and self.facts.value() != other.facts.value():
            return False
        return (
            self.desired == other.desired
            and self.ops == other.ops
            and self.verdicts == other.verdicts
            and self.accounts == other.accounts
            and self.layout == other.layout
            and self.spent == other.spent
        )

    def __ne__(self, other: Self) -> Bool:
        return not (self == other)


# =============================================================================
# The Backend.
# =============================================================================


trait LoggedVisitor:
    """What `Backend.audit_each` calls with each audit line held (the Rust `&mut dyn FnMut(Logged)`)."""

    def visit(mut self, var line: Logged):
        ...


trait Backend(Movable, Deinitable):
    """Where the coordinator's state is durable. Every method is the implementor's own; the Rust trait's provided methods
    are the `default_*` functions of this file, which an implementor calls."""

    comptime Txn: OpenEdit
    """The transaction `begin` holds (`NoTxn` for a backend with none)."""
    comptime Deciding: OpenDecision
    """The transaction `decide` holds (`NoDecision` for a backend with none)."""

    def load(self) raises BackendError -> Loaded:
        """Everything, read once at start. Raises when what is held cannot be read, or holds what this build refuses."""
        ...

    def commit(self, change: Commit) raises BackendError:
        """One change, durable when this returns, or not at all."""
        ...

    def audit_page(self, query: Query) raises BackendError -> List[Logged]:
        """The page of the audit log `query` asks for, oldest first. Raises when the audit log cannot be read."""
        ...

    def audit_each[V: LoggedVisitor](self, mut visit: V) raises BackendError:
        """Visits every audit line held, in the order it was committed. Raises when the audit log cannot be read."""
        ...

    def last_seq(self) -> UInt64:
        """The number of the newest audit line held: 0 when none is."""
        ...

    def audit_pruned_before(self) raises BackendError -> Optional[UInt64]:
        """The time of the oldest audit line still held when older ones were deleted by a retention; none when none was."""
        ...

    def spend(self, jti: String, until_unix: UInt64, now_unix: UInt64) raises BackendError:
        """Records that CI's token id `jti` is spent until `until_unix`, durably, dropping the ids already past at `now_unix`.
        Raises `BackendError.SPENT` when the id is spent and not yet past; any other, when it is not recorded."""
        ...

    def health(self) -> Health:
        """Whether the backend takes writes now (`default_health`)."""
        ...

    def revive(self):
        """Asks a backend whose link is lost to make it again, without waiting for it: called at every heartbeat
        (`default_revive`)."""
        ...

    def take_landings(self) -> List[Landing]:
        """What the commits of unknown outcome turned out to be, once its link is back, in their order, each taken once
        (`default_take_landings`)."""
        ...

    def epoch(self) -> Optional[UInt64]:
        """The epoch this coordinator holds the store at, for a store that has one (`default_epoch`)."""
        ...

    def keeps_write_records(self) -> Bool:
        """Whether the backend keeps each service's write record: its generation, the last write's id and the state the
        last change of version replaced (`default_keeps_write_records`)."""
        ...

    def begin(self, scope: Scope) raises BackendError -> Edit[Self.Txn]:
        """Begins one edit of `scope`: over a backend other coordinators write, the transaction that holds its locks, with
        every part of it this coordinator's copy is older than read afresh. A store begins it under its writers' lock and
        takes what it read into memory before it makes its change. Raises when the edit cannot be made now (the store is
        lost, the gate was not free in time, or a heartbeat found it held); nothing is held (`default_begin`)."""
        ...

    def stale(self) -> List[Part]:
        """The parts whose rows moved on since this coordinator's copy of them was read: what it reads again before it
        answers a request (`default_stale`)."""
        ...

    def reload(self, part: Part) raises BackendError -> Fresh:
        """`part` read again, rows and version in one snapshot, when this coordinator's copy of it is older than the rows:
        called under the writers' lock of the store that holds the part, which takes it into memory at once. Raises when it
        cannot be read now; the copy serves meanwhile (`default_reload`)."""
        ...

    def keep_beat(self, beat: HostBeat):
        """Keeps `beat`, a heartbeat this coordinator answers, in the fleet's rows of a backend other coordinators share
        (`default_keep_beat`)."""
        ...

    def decide(self) raises BackendError -> Opened[Self.Deciding]:
        """Opens a heartbeat's decision: over a backend other coordinators share, a transaction that holds the gate and the
        decision's parts and has read them and the fleet's rows afresh; `Opened.alone()` over a backend one process owns
        (`default_decide`)."""
        ...

    def claim_stage(self, claim: StageClaim) raises BackendError -> Bool:
        """Claims the stage of `claim` in the decision this thread holds (section 5.3, "Advance a stage"): true when the
        plan's row was where the decision read it and now stands at the new stage, false when another decision moved it
        first. True outside a decision and over a backend one process owns (`default_claim_stage`)."""
        ...


# =============================================================================
# What the trait's provided methods do.
# =============================================================================


def default_health() -> Health:
    """`Backend::health`: a store that cannot lose its link to where it is durable is always up."""
    return Health.UP


def default_revive():
    """`Backend::revive`: nothing to make again."""
    pass


def default_take_landings() -> List[Landing]:
    """`Backend::take_landings`: no commit of unknown outcome."""
    return List[Landing]()


def default_epoch() -> Optional[UInt64]:
    """`Backend::epoch`: no epoch."""
    return Optional[UInt64]()


def default_keeps_write_records() -> Bool:
    """`Backend::keeps_write_records`: none kept."""
    return False


def default_begin[T: OpenEdit](scope: Scope) -> Edit[T]:
    """`Backend::begin`: an edit that holds nothing, reads nothing afresh, and commits through the backend's own commit."""
    return Edit[T].passing()


def default_stale() -> List[Part]:
    """`Backend::stale`: no part to read again."""
    return List[Part]()


def default_reload(part: Part) -> Fresh:
    """`Backend::reload`: nothing read afresh."""
    return Fresh()


def default_keep_beat(beat: HostBeat):
    """`Backend::keep_beat`: nothing kept over a backend one process owns."""
    pass


def default_decide[D: OpenDecision]() -> Opened[D]:
    """`Backend::decide`: `Opened.alone()`."""
    return Opened[D].alone()


def default_claim_stage(claim: StageClaim) -> Bool:
    """`Backend::claim_stage`: true."""
    return True


# =============================================================================
# CI's spent token ids over a backend.
# =============================================================================


struct Spent[B: Backend, C: Clock](SpentJtis):
    """CI's spent token ids over a backend: the ids it loaded, and each spend committed to it before the verifier accepts the
    token (`hostkeeper_oidc.spent.SpentJtis`). The backend's own refusal decides a replay: a database another coordinator
    spent the id in refuses it here, though this one's memory never held it."""

    var _backend: ArcPointer[Self.B]
    var _loaded: List[SpentId]
    var _clock: Self.C

    def __init__(out self, var backend: ArcPointer[Self.B], var loaded: List[SpentId], var clock: Self.C):
        """The spent ids `loaded` from `backend`, which records each spend by `clock`'s seconds."""
        self._backend = backend^
        self._loaded = loaded^
        self._clock = clock^

    def load(self) -> List[SpentEntry]:
        var out = List[SpentEntry]()
        for one in self._loaded:
            out.append(SpentEntry(one.jti.copy(), one.until))
        return out^

    def record(mut self, jti: String, until: UInt64) raises SpentError:
        """Spends `jti` until `until` in the backend: `SpentError.ALREADY_EXISTS` for the backend's `SPENT`, and
        `SpentError.UNAVAILABLE` for any other refusal."""
        try:
            self._backend[].spend(jti, until, self._clock.now_unix())
        except why:
            if why.kind == BackendError.SPENT:
                raise SpentError(SpentError.ALREADY_EXISTS)
            raise SpentError(SpentError.UNAVAILABLE)
