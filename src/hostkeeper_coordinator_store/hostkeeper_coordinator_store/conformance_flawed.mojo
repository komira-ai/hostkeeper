# =============================================================================
# conformance_flawed.mojo -- the fake, wrong in one way each, for the suite's own test.
# =============================================================================
#
# The port of `Flaw` and `Flawed` of crates/hostkeeper-coordinator/src/store/conformance_tests.rs: a backend that is the
# fake except for one flaw, and that is its own `Subject` (a restart is a handle on the same fake). The suite's own test
# (tests/test_conformance_selftest.mojo) runs the suite on each and finds that the clause that names the flaw fails, and no
# other.
# =============================================================================

from std.memory import ArcPointer

from hostkeeper_coordinator_store.audit import Logged, Query
from hostkeeper_coordinator_store.backend import (
    Backend,
    Health,
    Loaded,
    LoggedVisitor,
    default_begin,
    default_claim_stage,
    default_decide,
    default_epoch,
    default_keep_beat,
    default_keeps_write_records,
    default_reload,
    default_revive,
    default_stale,
    default_take_landings,
)
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.commit import Commit, Landing
from hostkeeper_coordinator_store.conformance import Subject, SubjectFactory
from hostkeeper_coordinator_store.conformance_data import Found, users_only
from hostkeeper_coordinator_store.decision import NoDecision, Opened, StageClaim
from hostkeeper_coordinator_store.edit import Edit, Fresh, NoTxn, Part, Scope
from hostkeeper_coordinator_store.errors_accounts import AccountsError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.ops_state import Exclusion
from hostkeeper_coordinator_store.releases import Books


struct Flaw(Copyable, Equatable, ImplicitlyCopyable, Movable, Writable):
    """The ways `Flawed` is wrong."""

    var index: Int

    comptime WRITES_HALF = Flaw(0)
    """A failing commit of the desired state and more writes the desired state."""
    comptime KEEPS_FAILED = Flaw(1)
    """A failing commit of the verdicts or the accounts writes them."""
    comptime DROPS_TOKENS = Flaw(2)
    """A load gives no API token back."""
    comptime DROPS_ORDER = Flaw(3)
    """A load gives the exclusions back in the other order."""
    comptime DROPS_RELEASES = Flaw(4)
    """A load gives no release back."""
    comptime FORGETS_NUMBERS = Flaw(5)
    """It says it holds no audit line."""
    comptime IGNORES_NEWEST = Flaw(6)
    """A page asked for the newest lines answers the oldest."""
    comptime FORGETS_SPENDS = Flaw(7)
    """A spend records nothing."""

    def __init__(out self, index: Int):
        self.index = index

    def __eq__(self, other: Self) -> Bool:
        return self.index == other.index

    def __ne__(self, other: Self) -> Bool:
        return self.index != other.index

    def name(self) -> String:
        """The flaw's name, as the Rust `{:?}` writes it."""
        if self.index == 0:
            return "WritesHalf"
        if self.index == 1:
            return "KeepsFailed"
        if self.index == 2:
            return "DropsTokens"
        if self.index == 3:
            return "DropsOrder"
        if self.index == 4:
            return "DropsReleases"
        if self.index == 5:
            return "ForgetsNumbers"
        if self.index == 6:
            return "IgnoresNewest"
        return "ForgetsSpends"

    def clause(self) -> String:
        """The one clause whose fault this is."""
        if self.index == 0:
            return "all_or_nothing"
        if self.index == 1:
            return "failed_keeps"
        if self.index >= 2 and self.index <= 4:
            return "load_gives_back"
        if self.index == 5:
            return "numbering_continues"
        if self.index == 6:
            return "audit_pages"
        return "spent_until_past"

    def write_to(self, mut writer: Some[Writer]):
        writer.write(self.name())


def all_flaws() -> List[Flaw]:
    """Every flaw, in the order of the Rust test's table."""
    var out = List[Flaw]()
    out.append(Flaw.WRITES_HALF)
    out.append(Flaw.DROPS_ORDER)
    out.append(Flaw.DROPS_RELEASES)
    out.append(Flaw.DROPS_TOKENS)
    out.append(Flaw.KEEPS_FAILED)
    out.append(Flaw.FORGETS_NUMBERS)
    out.append(Flaw.IGNORES_NEWEST)
    out.append(Flaw.FORGETS_SPENDS)
    return out^


struct _Switch(Movable):
    var on: Bool

    def __init__(out self):
        self.on = False


struct Flawed(Backend, Copyable, Subject):
    """The fake, wrong in one way. It is the subject of the suite too: a restart is a handle on the same fake."""

    comptime Txn = NoTxn
    comptime Deciding = NoDecision
    comptime Store = Self

    var inner: Fake
    var flaw: Flaw
    var _failing: ArcPointer[_Switch]

    def __init__(out self, flaw: Flaw):
        self.inner = Fake()
        self.flaw = flaw
        self._failing = ArcPointer[_Switch](_Switch())

    # ---- the Subject -----------------------------------------------------------------------------

    def live(self) raises Found -> Self.Store:
        return self.copy()

    def restarted(self) raises Found -> Self.Store:
        return self.copy()

    def failing(self, on: Bool) raises Found:
        self._failing[].on = on

    # ---- the Backend -----------------------------------------------------------------------------

    def load(self) raises BackendError -> Loaded:
        var loaded = self.inner.load()
        if self.flaw == Flaw.DROPS_ORDER:
            var flipped = List[Exclusion]()
            for i in range(len(loaded.ops.excluded)):
                flipped.append(loaded.ops.excluded[len(loaded.ops.excluded) - 1 - i].copy())
            loaded.ops.excluded = flipped^
        if self.flaw == Flaw.DROPS_RELEASES:
            loaded.desired.releases = Books()
        if self.flaw == Flaw.DROPS_TOKENS:
            try:
                loaded.accounts = users_only(loaded.accounts)
            except found:
                raise BackendError.of_accounts(AccountsError.invalid(String("fake"), found.text))
        return loaded^

    def commit(self, change: Commit) raises BackendError:
        if not self._failing[].on:
            self.inner.commit(change)
            return
        var kept = Optional[Commit]()
        if self.flaw == Flaw.WRITES_HALF and change.desired:
            var half = Commit()
            half.desired = change.desired.copy()
            kept = Optional[Commit](half^)
        elif self.flaw == Flaw.KEEPS_FAILED:
            var some = Commit()
            some.verdicts = change.verdicts.copy()
            some.accounts = change.accounts.copy()
            kept = Optional[Commit](some^)
        if kept:
            self.inner.commit(kept.value())
        raise store_failure()

    def audit_page(self, query: Query) raises BackendError -> List[Logged]:
        var newest = query.newest and self.flaw != Flaw.IGNORES_NEWEST
        return self.inner.audit_page(Query(query.since_seq, query.limit, newest, query.filter.copy()))

    def audit_each[V: LoggedVisitor](self, mut visit: V) raises BackendError:
        self.inner.audit_each(visit)

    def last_seq(self) -> UInt64:
        if self.flaw == Flaw.FORGETS_NUMBERS:
            return 0
        return self.inner.last_seq()

    def audit_pruned_before(self) raises BackendError -> Optional[UInt64]:
        return self.inner.audit_pruned_before()

    def spend(self, jti: String, until_unix: UInt64, now_unix: UInt64) raises BackendError:
        if self.flaw == Flaw.FORGETS_SPENDS:
            return
        self.inner.spend(jti, until_unix, now_unix)

    def health(self) -> Health:
        return self.inner.health()

    def revive(self):
        default_revive()

    def take_landings(self) -> List[Landing]:
        return default_take_landings()

    def epoch(self) -> Optional[UInt64]:
        return default_epoch()

    def keeps_write_records(self) -> Bool:
        return default_keeps_write_records()

    def begin(self, scope: Scope) raises BackendError -> Edit[Self.Txn]:
        return default_begin[Self.Txn](scope)

    def stale(self) -> List[Part]:
        return default_stale()

    def reload(self, part: Part) raises BackendError -> Fresh:
        return default_reload(part)

    def keep_beat(self, beat: HostBeat):
        default_keep_beat(beat)

    def decide(self) raises BackendError -> Opened[Self.Deciding]:
        return default_decide[Self.Deciding]()

    def claim_stage(self, claim: StageClaim) raises BackendError -> Bool:
        return default_claim_stage(claim)


struct FlawedFactory(SubjectFactory):
    """Makes a `Flawed` of one flaw for each clause."""

    comptime Made = Flawed

    var flaw: Flaw

    def __init__(out self, flaw: Flaw):
        self.flaw = flaw

    def make(self, clause: String) raises Found -> Self.Made:
        return Flawed(self.flaw)
