# =============================================================================
# fake.mojo -- the in-memory Backend: a durable copy of what was committed, kept in memory.
# =============================================================================
#
# The port of crates/hostkeeper-coordinator/src/store/fake.rs. It is what a coordinator built without files keeps its
# state in, and the backend of the in-process tests, which tell it which commits to refuse (`Fake.refuse`) in place of a
# file system that fails. Copies of a `Fake` share the copy it keeps: a store opened again over a copy is a coordinator
# started again on what the first one committed (the Rust `Clone` of an `Arc<Mutex<Durable>>`).
#
# Differences from the Rust. (1) The Rust `refuse` takes a closure that is asked of every commit (`FnMut(&Commit) ->
# Option<BackendError>`); Mojo has no closure that a struct can keep, so `refuse` takes the error every commit is
# refused with (`fail` is `refuse(store_failure())`), and the two closures the operations store's tests give are switches
# of their own: `refuse_lines` (a commit that carries an audit line is refused), and `watch_file` (the text of a file is
# kept at every commit attempt: the pending-marker test of the operations store reads the marker that way). Two more
# switches serve the tests of an edit: `refuse_reads` (a read that fails), `refuse_begin` (a begin that fails) and `hold_edits` (a begin that answers an edit
# that holds a transaction, `FakeTxn`, and has read the rows it is given afresh), which the Postgres store does and the
# fake otherwise never does. (2) `seed_komira` (a registry entry for the tests of the repositories' sets)
# is not ported: nothing but those sets' tests calls it. (3) The Rust `Mutex` is komira's `SpinMutex` behind an
# `ArcPointer`, unlocked on every path. (4) The `cfg(test)` switches (`refuse`, `health`) are always compiled, as Mojo
# has no such configuration.
# =============================================================================

from std.memory import ArcPointer

from sync import SpinMutex

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AuditLine, Logged, Query
from hostkeeper_coordinator_store.backend import (
    Backend,
    Health,
    Loaded,
    LoggedVisitor,
    SpentId,
    default_begin,
    default_claim_stage,
    default_decide,
    default_epoch,
    default_keep_beat,
    default_reload,
    default_revive,
    default_stale,
)
from hostkeeper_coordinator_store.beat import HostBeat
from hostkeeper_coordinator_store.commit import Commit, Landing
from hostkeeper_coordinator_store.decision import NoDecision, Opened, StageClaim
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Edit, Fresh, OpenEdit, Part, Scope
from hostkeeper_coordinator_store.errors import IoError, OpsError, StoreError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ordered import OrderedMap
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


def store_failure() -> BackendError:
    """The error of a store that cannot write: what a full disk or a lost database answers, refused `store_failed`."""
    return BackendError.of_ops(
        OpsError.io(StoreError.io(String("fake"), IoError.other(String("the fake refuses this commit"))))
    )


def audit_failure() -> BackendError:
    """The error of a commit whose audit line cannot be kept, refused `audit_unavailable`."""
    return BackendError.of_ops(
        OpsError.audit_unavailable(IoError.other(String("the fake refuses this commit's audit")))
    )


struct _HeldEdits(Copyable, Movable):
    """What `Fake.hold_edits` was given: the rows an edit read afresh, and the number of its first audit line."""

    var fresh: Fresh
    var next_seq: Optional[UInt64]

    def __init__(out self, var fresh: Fresh, next_seq: Optional[UInt64]):
        self.fresh = fresh^
        self.next_seq = next_seq


struct _Durable(Movable):
    """What was committed, and what a test switched."""

    var mutex: SpinMutex
    var desired: DesiredHeld
    var ops: OpsState
    var verdicts: VerdictsHeld
    var accounts: Accounts
    var layout: Layout
    var audit: List[AuditLine]
    var spent: OrderedMap[UInt64]
    var commits: UInt64
    var keeps_records: Bool
    """Whether it keeps write records, as the Postgres store does: never outside the tests."""
    var refusal: Optional[BackendError]
    """The error every commit is refused with, once a test set one."""
    var health: Optional[Health]
    """The health a test set (`Fake.set_health`); up otherwise."""
    var line_refusal: Optional[BackendError]
    """The error a commit that carries an audit line is refused with (`Fake.refuse_lines`)."""
    var ops_refusal: Optional[BackendError]
    """The error a commit that carries an operations state is refused with (`Fake.refuse_ops`)."""
    var desired_refusal: Optional[BackendError]
    """The error a commit that carries a desired state is refused with (`Fake.refuse_desired`)."""
    var accounts_refusal: Optional[BackendError]
    """The error a commit that carries accounts is refused with (`Fake.refuse_accounts`)."""
    var begin_refusal: Optional[BackendError]
    """The error every begin fails with (`Fake.refuse_begin`)."""
    var read_refusal: Optional[BackendError]
    """The error every read fails with (`Fake.refuse_reads`)."""
    var claims: Int
    """What a claim of a plan's stage answers: 0 the claim is won, 1 it is lost to another coordinator, 2 it is refused with
    `claim_refusal` (`Fake.lose_claims`, `Fake.refuse_claims`)."""
    var claim_refusal: Optional[BackendError]
    """The error a claim of a stage is refused with."""
    var watching: Optional[String]
    """The file whose text is kept at every commit attempt (`Fake.watch_file`)."""
    var watched: List[String]
    """The texts kept, one for each commit attempt."""
    var held: Optional[_HeldEdits]
    """What an edit that holds a transaction has read afresh (`Fake.hold_edits`)."""
    var landings: List[Landing]
    """The commits of unknown outcome a test has had the fake settle (`Fake.settle`), until `take_landings` hands them out."""
    var stale_parts: List[Int]
    """The parts (`Part.index`) another coordinator is said to have changed (`Fake.mark_stale`), until `reload` reads each."""
    var reloaded_parts: List[Int]
    """The parts (`Part.index`) `reload` has been asked for, in order (`Fake.refreshed`)."""

    def __init__(out self):
        self.mutex = SpinMutex()
        self.desired = DesiredHeld()
        self.ops = OpsState()
        self.verdicts = VerdictsHeld()
        self.accounts = Accounts()
        self.layout = Layout()
        self.audit = List[AuditLine]()
        self.spent = OrderedMap[UInt64]()
        self.commits = 0
        self.keeps_records = False
        self.refusal = Optional[BackendError]()
        self.health = Optional[Health]()
        self.line_refusal = Optional[BackendError]()
        self.ops_refusal = Optional[BackendError]()
        self.desired_refusal = Optional[BackendError]()
        self.accounts_refusal = Optional[BackendError]()
        self.begin_refusal = Optional[BackendError]()
        self.read_refusal = Optional[BackendError]()
        self.claims = 0
        self.claim_refusal = Optional[BackendError]()
        self.watching = Optional[String]()
        self.watched = List[String]()
        self.held = Optional[_HeldEdits]()
        self.landings = List[Landing]()
        self.stale_parts = List[Int]()
        self.reloaded_parts = List[Int]()


def _text_at(path: String) -> String:
    """The text of the file at `path`; empty when it cannot be read."""
    try:
        with open(path, "r") as file:
            return file.read()
    except:
        return String()


def _commit_in(durable: ArcPointer[_Durable], change: Commit) raises BackendError:
    """One commit of the fake's: what `Fake.commit` and the commit of an edit that holds (`FakeTxn`) both do."""
    durable[].mutex.lock()
    if durable[].watching:
        durable[].watched.append(_text_at(durable[].watching.value()))
    if durable[].refusal:
        var why = durable[].refusal.value().copy()
        durable[].mutex.unlock()
        raise why^
    if durable[].line_refusal and len(change.audit) > 0:
        var why = durable[].line_refusal.value().copy()
        durable[].mutex.unlock()
        raise why^
    if durable[].ops_refusal and change.ops:
        var why = durable[].ops_refusal.value().copy()
        durable[].mutex.unlock()
        raise why^
    if durable[].desired_refusal and change.desired:
        var why = durable[].desired_refusal.value().copy()
        durable[].mutex.unlock()
        raise why^
    if durable[].accounts_refusal and change.accounts:
        var why = durable[].accounts_refusal.value().copy()
        durable[].mutex.unlock()
        raise why^
    if change.desired:
        durable[].desired = change.desired.value().after.copy()
    if change.ops:
        durable[].ops = change.ops.value().after.copy()
    if change.verdicts:
        durable[].verdicts = change.verdicts.value().after.copy()
    if change.accounts:
        durable[].accounts = change.accounts.value().after.copy()
    if change.layout:
        durable[].layout = change.layout.value().after.copy()
    for line in change.audit:
        durable[].audit.append(line.copy())
    durable[].commits += 1
    durable[].mutex.unlock()


struct FakeTxn(OpenEdit):
    """The transaction of an edit the fake was told to hold (`Fake.hold_edits`): it holds nothing, and its commit is the
    fake's own."""

    var _durable: ArcPointer[_Durable]

    def __init__(out self, var durable: ArcPointer[_Durable]):
        self._durable = durable^

    def taken(mut self, part: Part):
        pass

    def commit(var self, change: Commit) raises BackendError:
        _commit_in(self._durable, change)


struct Fake(Backend, Copyable):
    """The in-memory backend. A copy shares what the original holds, so a copy is the fake started again."""

    comptime Txn = FakeTxn
    comptime Deciding = NoDecision

    var _durable: ArcPointer[_Durable]

    def __init__(out self):
        """A fake that holds nothing."""
        self._durable = ArcPointer[_Durable](_Durable())

    @staticmethod
    def holding(var ops: OpsState) -> Self:
        """A fake that holds `ops` as committed."""
        var fake = Self()
        fake._durable[].ops = ops^
        return fake^

    @staticmethod
    def holding_desired(var held: DesiredHeld) -> Self:
        """A fake that holds `held` as the committed desired state."""
        var fake = Self()
        fake._durable[].desired = held^
        return fake^

    @staticmethod
    def keeping_records() -> Self:
        """A fake that holds nothing and keeps write records (`Backend.keeps_write_records`), as the Postgres store does."""
        var fake = Self()
        fake._durable[].keeps_records = True
        return fake^

    # ---- what a test switches and reads ----------------------------------------------------------

    def refuse(self, var why: BackendError):
        """From now on, every commit is refused with `why`, and nothing of it is kept."""
        self._durable[].mutex.lock()
        self._durable[].refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def fail(self):
        """From now on, every commit is refused as a store that cannot write (`store_failure`)."""
        self.refuse(store_failure())

    def refuse_lines(self, var why: BackendError):
        """From now on, a commit that carries at least one audit line is refused with `why`, and nothing of it is kept; a
        commit with none is taken."""
        self._durable[].mutex.lock()
        self._durable[].line_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def refuse_ops(self, var why: BackendError):
        """From now on, a commit that carries an operations state is refused with `why`, and nothing of it is kept; a commit
        with none is taken (an ops store that cannot be written while the desired state can)."""
        self._durable[].mutex.lock()
        self._durable[].ops_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def refuse_desired(self, var why: BackendError):
        """From now on, a commit that carries a desired state is refused with `why`, and nothing of it is kept; a commit with
        none is taken (a desired state that cannot be written while the operations state can)."""
        self._durable[].mutex.lock()
        self._durable[].desired_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def refuse_accounts(self, var why: BackendError):
        """From now on, a commit that carries accounts is refused with `why`, and nothing of it is kept; a commit with none is
        taken (accounts that cannot be written while the audit line can: the test `test_a_commit_that_carries_accounts_is_refused_by_refuse_accounts`)."""
        self._durable[].mutex.lock()
        self._durable[].accounts_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def refuse_begin(self, var why: BackendError):
        """From now on, `begin` raises `why`; commits are unaffected."""
        self._durable[].mutex.lock()
        self._durable[].begin_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def refuse_reads(self, var why: BackendError):
        """From now on, `load`, `reload`, `audit_page`, `audit_each` and `audit_pruned_before` raise `why`; commits and begins are
        unaffected."""
        self._durable[].mutex.lock()
        self._durable[].read_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def lose_claims(self):
        """From now on, a claim of a plan's stage is lost: another coordinator entered the stage first."""
        self._durable[].mutex.lock()
        self._durable[].claims = 1
        self._durable[].mutex.unlock()

    def refuse_claims(self, var why: BackendError):
        """From now on, a claim of a plan's stage raises `why`."""
        self._durable[].mutex.lock()
        self._durable[].claims = 2
        self._durable[].claim_refusal = Optional[BackendError](why^)
        self._durable[].mutex.unlock()

    def _read_refused(self) raises BackendError:
        self._durable[].mutex.lock()
        if self._durable[].read_refusal:
            var why = self._durable[].read_refusal.value().copy()
            self._durable[].mutex.unlock()
            raise why^
        self._durable[].mutex.unlock()

    def heal(self):
        """From now on, every commit is taken again, every begin is made and every read is answered."""
        self._durable[].mutex.lock()
        self._durable[].refusal = Optional[BackendError]()
        self._durable[].line_refusal = Optional[BackendError]()
        self._durable[].ops_refusal = Optional[BackendError]()
        self._durable[].desired_refusal = Optional[BackendError]()
        self._durable[].accounts_refusal = Optional[BackendError]()
        self._durable[].begin_refusal = Optional[BackendError]()
        self._durable[].read_refusal = Optional[BackendError]()
        self._durable[].claims = 0
        self._durable[].claim_refusal = Optional[BackendError]()
        self._durable[].mutex.unlock()

    def watch_file(self, path: String):
        """From now on, at every commit attempt (before it is refused or taken) the fake reads the file at `path` (its
        text, or none when it cannot be read) and keeps what it read."""
        self._durable[].mutex.lock()
        self._durable[].watching = Optional[String](path.copy())
        self._durable[].mutex.unlock()

    def watched(self) -> List[String]:
        """The texts `watch_file` kept, one for each commit attempt, oldest first."""
        self._durable[].mutex.lock()
        var out = self._durable[].watched.copy()
        self._durable[].mutex.unlock()
        return out^

    def hold_edits(self, var fresh: Fresh, next_seq: Optional[UInt64]):
        """From now on, `begin` answers an edit that holds a transaction (`FakeTxn`) with `fresh` read afresh and `next_seq`
        for its first audit line, whatever the scope, and `reload` answers `fresh`."""
        self._durable[].mutex.lock()
        self._durable[].held = Optional[_HeldEdits](_HeldEdits(fresh^, next_seq))
        self._durable[].mutex.unlock()

    def release_edits(self):
        """From now on, `begin` answers an edit that holds nothing again."""
        self._durable[].mutex.lock()
        self._durable[].held = Optional[_HeldEdits]()
        self._durable[].mutex.unlock()

    def set_health(self, health: Health):
        """From now on, the fake answers `health` as its health, as a store whose link is lost does; it still takes commits."""
        self._durable[].mutex.lock()
        self._durable[].health = Optional[Health](health)
        self._durable[].mutex.unlock()

    def commits(self) -> UInt64:
        """How many commits were taken (a spend counts as one)."""
        self._durable[].mutex.lock()
        var n = self._durable[].commits
        self._durable[].mutex.unlock()
        return n

    def ops(self) -> OpsState:
        """The operations state committed."""
        self._durable[].mutex.lock()
        var out = self._durable[].ops.copy()
        self._durable[].mutex.unlock()
        return out^

    def desired(self) -> DesiredHeld:
        """The desired state committed."""
        self._durable[].mutex.lock()
        var out = self._durable[].desired.copy()
        self._durable[].mutex.unlock()
        return out^

    def verdicts(self) -> VerdictsHeld:
        """The verdicts committed."""
        self._durable[].mutex.lock()
        var out = self._durable[].verdicts.copy()
        self._durable[].mutex.unlock()
        return out^

    def accounts(self) -> Accounts:
        """The accounts committed."""
        self._durable[].mutex.lock()
        var out = self._durable[].accounts.copy()
        self._durable[].mutex.unlock()
        return out^

    def layout(self) -> Layout:
        """The layout committed."""
        self._durable[].mutex.lock()
        var out = self._durable[].layout.copy()
        self._durable[].mutex.unlock()
        return out^

    def audit(self) -> List[AuditLine]:
        """Every audit line committed, in order."""
        self._durable[].mutex.lock()
        var out = self._durable[].audit.copy()
        self._durable[].mutex.unlock()
        return out^

    # ---- the Backend -----------------------------------------------------------------------------

    def load(self) raises BackendError -> Loaded:
        self._read_refused()
        self._durable[].mutex.lock()
        var loaded = Loaded()
        loaded.desired = self._durable[].desired.copy()
        loaded.ops = self._durable[].ops.copy()
        loaded.verdicts = self._durable[].verdicts.copy()
        loaded.accounts = self._durable[].accounts.copy()
        loaded.layout = self._durable[].layout.copy()
        for i in range(len(self._durable[].spent)):
            loaded.spent.append(SpentId(self._durable[].spent.key_at(i), self._durable[].spent.value_at(i)))
        self._durable[].mutex.unlock()
        return loaded^

    def commit(self, change: Commit) raises BackendError:
        _commit_in(self._durable, change)

    def audit_page(self, query: Query) raises BackendError -> List[Logged]:
        self._read_refused()
        self._durable[].mutex.lock()
        var page = List[Logged]()
        for line in self._durable[].audit:
            var logged = line.copy().into_logged()
            if logged.entry.seq > query.since_seq and query.filter.keeps(logged.entry):
                page.append(logged^)
        self._durable[].mutex.unlock()
        var limit = query.limit
        if limit < 1:
            limit = 1
        var out = List[Logged]()
        if query.newest:
            var skip = len(page) - limit
            if skip < 0:
                skip = 0
            for i in range(skip, len(page)):
                out.append(page[i].copy())
        else:
            for i in range(min(limit, len(page))):
                out.append(page[i].copy())
        return out^

    def audit_each[V: LoggedVisitor](self, mut visit: V) raises BackendError:
        self._read_refused()
        var lines = self.audit()
        for line in lines:
            visit.visit(line.copy().into_logged())

    def last_seq(self) -> UInt64:
        self._durable[].mutex.lock()
        var n = len(self._durable[].audit)
        var seq = UInt64(0)
        if n > 0:
            seq = self._durable[].audit[n - 1].seq
        self._durable[].mutex.unlock()
        return seq

    def audit_pruned_before(self) raises BackendError -> Optional[UInt64]:
        self._read_refused()
        return Optional[UInt64]()

    def spend(self, jti: String, until_unix: UInt64, now_unix: UInt64) raises BackendError:
        self._durable[].mutex.lock()
        var kept = OrderedMap[UInt64]()
        for i in range(len(self._durable[].spent)):
            if self._durable[].spent.value_at(i) > now_unix:
                _ = kept.insert(self._durable[].spent.key_at(i), self._durable[].spent.value_at(i))
        self._durable[].spent = kept^
        if self._durable[].spent.contains(jti):
            self._durable[].mutex.unlock()
            raise BackendError.spent()
        _ = self._durable[].spent.insert(jti, until_unix)
        self._durable[].commits += 1
        self._durable[].mutex.unlock()

    def keeps_write_records(self) -> Bool:
        self._durable[].mutex.lock()
        var keeps = self._durable[].keeps_records
        self._durable[].mutex.unlock()
        return keeps

    def settle(self, var landing: Landing):
        """Has the fake settle a commit of unknown outcome as `landing` says: the next `take_landings` hands it out."""
        self._durable[].mutex.lock()
        self._durable[].landings.append(landing^)
        self._durable[].mutex.unlock()

    def health(self) -> Health:
        self._durable[].mutex.lock()
        var set = self._durable[].health.copy()
        self._durable[].mutex.unlock()
        if set:
            return set.value()
        return Health.UP

    def revive(self):
        default_revive()

    def take_landings(self) -> List[Landing]:
        self._durable[].mutex.lock()
        var out = self._durable[].landings.copy()
        self._durable[].landings = List[Landing]()
        self._durable[].mutex.unlock()
        return out^

    def epoch(self) -> Optional[UInt64]:
        return default_epoch()

    def begin(self, scope: Scope) raises BackendError -> Edit[Self.Txn]:
        self._durable[].mutex.lock()
        if self._durable[].begin_refusal:
            var why = self._durable[].begin_refusal.value().copy()
            self._durable[].mutex.unlock()
            raise why^
        var held = self._durable[].held.copy()
        self._durable[].mutex.unlock()
        if held:
            return Edit[Self.Txn].holding(
                FakeTxn(self._durable.copy()), held.value().fresh.copy(), held.value().next_seq
            )
        return default_begin[Self.Txn](scope)

    def stale(self) -> List[Part]:
        self._durable[].mutex.lock()
        var out = default_stale()
        for index in self._durable[].stale_parts:
            out.append(Part(index))
        self._durable[].mutex.unlock()
        return out^

    def mark_stale(self, part_name: String):
        """From now on, `stale` names the part called `part_name` (`DESIRED`, `OPS`, `ACCOUNTS`, `LAYOUT` or `VERDICTS`) until `reload`
        reads it, as another coordinator's commit makes a part of this one's copy older than its rows. A name that is none is ignored."""
        for index in range(5):
            if String(Part(index).name()).upper() == part_name.upper():
                self._durable[].mutex.lock()
                self._durable[].stale_parts.append(index)
                self._durable[].mutex.unlock()

    def refreshed(self, part_name: String) -> Bool:
        """Whether `reload` has been asked for the part called `part_name` since the fake was made."""
        var found = False
        self._durable[].mutex.lock()
        for index in self._durable[].reloaded_parts:
            if String(Part(index).name()).upper() == part_name.upper():
                found = True
        self._durable[].mutex.unlock()
        return found

    def reload(self, part: Part) raises BackendError -> Fresh:
        self._durable[].mutex.lock()
        self._durable[].reloaded_parts.append(part.index)
        var kept = List[Int]()
        for index in self._durable[].stale_parts:
            if index != part.index:
                kept.append(index)
        self._durable[].stale_parts = kept^
        self._durable[].mutex.unlock()
        self._read_refused()
        self._durable[].mutex.lock()
        var held = self._durable[].held.copy()
        self._durable[].mutex.unlock()
        if held:
            return held.value().fresh.copy()
        return default_reload(part)

    def keep_beat(self, beat: HostBeat):
        default_keep_beat(beat)

    def decide(self) raises BackendError -> Opened[Self.Deciding]:
        return default_decide[Self.Deciding]()

    def claim_stage(self, claim: StageClaim) raises BackendError -> Bool:
        self._durable[].mutex.lock()
        var mode = self._durable[].claims
        var why = self._durable[].claim_refusal.copy()
        self._durable[].mutex.unlock()
        if mode == 2 and why:
            raise why.take()
        if mode == 1:
            return False
        return default_claim_stage(claim)
