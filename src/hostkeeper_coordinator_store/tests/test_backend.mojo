# =============================================================================
# test_backend.mojo -- the Backend's provided methods, the commit's shape, what a backend loads and CI's spent ids over it.
# =============================================================================
#
# Ports, from crates/hostkeeper-coordinator/src/store/store_tests.rs, `spent_ids_over_a_backend_commit_each_spend` (without
# its Files half: the files backend is not ported, Decision D5) and `a_backend_one_process_owns_has_no_part_to_read_again`
# (for the one backend that needs no fake of the store, a small in-memory one of this file that takes the provided methods
# as they are). `Commit.desired_alone`, `Loaded.alike` and `Landing` are tested here as the Rust tests them through the
# stores (store_tests.rs, postgres/tests): the differences are that those need the stores and the Postgres store, and these
# do not.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from sync import SpinMutex

from hostkeeper_oidc.spent import Clock, SpentError, SpentJtis

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.audit import AuditLine, Detail, Filter, Logged, Query
from hostkeeper_coordinator_store.backend import (
    Backend,
    Health,
    Loaded,
    LoggedVisitor,
    Spent,
    SpentId,
    default_begin,
    default_claim_stage,
    default_decide,
    default_epoch,
    default_health,
    default_keep_beat,
    default_keeps_write_records,
    default_reload,
    default_revive,
    default_stale,
    default_take_landings,
)
from hostkeeper_coordinator_store.beat import HostBeat, ServiceSaid
from hostkeeper_coordinator_store.commit import Commit, Landing, Owned, Pair
from hostkeeper_coordinator_store.decision import NoDecision, Opened, StageClaim
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import Edit, Facts, Fresh, NoTxn, Part, Scope, all_parts
from hostkeeper_coordinator_store.errors import JtiError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


struct _Cell(Movable):
    var mutex: SpinMutex
    var spent: List[SpentId]
    var logged: List[Logged]
    var asked_at: UInt64
    var broken: Bool

    def __init__(out self):
        self.mutex = SpinMutex()
        self.spent = List[SpentId]()
        self.logged = List[Logged]()
        self.asked_at = 0
        self.broken = False


struct _Mem(Backend):
    """A backend that keeps in memory what a test needs, and takes every provided method as it is."""

    comptime Txn = NoTxn
    comptime Deciding = NoDecision

    var cell: ArcPointer[_Cell]

    def __init__(out self):
        self.cell = ArcPointer[_Cell](_Cell())

    def load(self) raises BackendError -> Loaded:
        var loaded = Loaded()
        loaded.spent = self.cell[].spent.copy()
        return loaded^

    def commit(self, change: Commit) raises BackendError:
        for line in change.audit:
            self.cell[].logged.append(line.copy().into_logged())

    def audit_page(self, query: Query) raises BackendError -> List[Logged]:
        return self.cell[].logged.copy()

    def audit_each[V: LoggedVisitor](self, mut visit: V) raises BackendError:
        for one in self.cell[].logged:
            visit.visit(one.copy())

    def last_seq(self) -> UInt64:
        return UInt64(len(self.cell[].logged))

    def audit_pruned_before(self) raises BackendError -> Optional[UInt64]:
        return Optional[UInt64]()

    def spend(self, jti: String, until_unix: UInt64, now_unix: UInt64) raises BackendError:
        self.cell[].asked_at = now_unix
        if self.cell[].broken:
            raise BackendError.of_jti(JtiError.malformed(String("spent"), 1))
        for one in self.cell[].spent:
            if one.jti == jti and one.until > now_unix:
                raise BackendError.spent()
        self.cell[].spent.append(SpentId(jti.copy(), until_unix))

    def health(self) -> Health:
        return default_health()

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


struct _Clock(Clock):
    var now: UInt64

    def __init__(out self, now: UInt64):
        self.now = now

    def now_unix(self) -> UInt64:
        return self.now


struct _Count(LoggedVisitor):
    var seqs: List[UInt64]

    def __init__(out self):
        self.seqs = List[UInt64]()

    def visit(mut self, var line: Logged):
        self.seqs.append(line.entry.seq)


def _line(seq: UInt64) -> AuditLine:
    return AuditLine(seq, 1700000000 + seq, String("alice"), String("halt"), Detail())


def _check_one_process_owns[B: Backend](backend: B) raises:
    """What a backend that one process owns says through the trait, as the provided methods give it."""
    assert_true(backend.health() == Health.UP)
    backend.revive()
    assert_equal(len(backend.take_landings()), 0)
    assert_false(backend.epoch())
    assert_false(backend.keeps_write_records())
    assert_equal(len(backend.stale()), 0)
    backend.keep_beat(HostBeat(String("h"), String("storage"), List[UInt8](), 0, List[ServiceSaid]()))
    var edit = backend.begin(Scope.OPS)
    assert_false(edit.holds())
    assert_false(edit.next_seq())
    assert_false(edit.take_ops())
    for part in all_parts():
        var fresh = backend.reload(part)
        assert_false(fresh.desired or fresh.ops or fresh.verdicts or fresh.accounts or fresh.layout)
    var opened = backend.decide()
    assert_true(opened.kind == Opened[B.Deciding].ALONE)
    assert_true(backend.claim_stage(StageClaim(Optional[String](), String("web"), String("1.0"), Optional[UInt64](), 1)))


# Proves: a backend one process owns has no part to read again: it is up, has no epoch, keeps no write record, no landing and
# no stale part, begins an edit that holds nothing and numbers nothing, reloads nothing for any part, opens a decision alone,
# keeps no beat, and claims every stage.
# Catches: a store over memory that a request makes read its part again, or whose edits take numbers of their own over the
# ones the store makes.
def test_a_backend_one_process_owns_has_no_part_to_read_again() raises:
    _check_one_process_owns(_Mem())
    assert_equal(String(Health.UP), "Up")
    assert_equal(String(Health.LOST), "Lost")
    assert_true(Health.UP != Health.LOST)


# Proves: CI's spent ids over a backend give back what was loaded and commit each spend by the clock, a replay refused as the
# `AlreadyExists` of the verifier and any other failure of the backend as the id not recorded.
# Catches: a spend that does not reach the backend, a clock that is not the one given, or a replay or a failed write taken.
def test_spent_ids_over_a_backend_commit_each_spend() raises:
    var backend = ArcPointer[_Mem](_Mem())
    var loaded = List[SpentId]()
    loaded.append(SpentId(String("old"), 90))
    var spent = Spent[_Mem, _Clock](backend.copy(), loaded^, _Clock(50))
    var held = spent.load()
    assert_equal(len(held), 1)
    assert_equal(held[0].jti, "old")
    assert_equal(held[0].until, 90)
    spent.record(String("j1"), 100)
    assert_equal(backend[].cell[].asked_at, 50)
    var replay = False
    try:
        spent.record(String("j1"), 100)
    except e:
        replay = e.kind == SpentError.ALREADY_EXISTS
    assert_true(replay)
    var seen = backend[].load()
    assert_true(len(seen.spent) == 1 and seen.spent[0] == SpentId(String("j1"), 100))

    backend[].cell[].broken = True
    var unavailable = False
    try:
        spent.record(String("j2"), 100)
    except e:
        unavailable = e.kind == SpentError.UNAVAILABLE
    assert_true(unavailable)
    assert_equal(len(backend[].load().spent), 1)


# Proves: the audit lines a backend holds are visited in the order they were committed, through the visitor.
# Catches: a visitor called out of order or with a line missing.
def test_audit_each_visits_every_line_in_order() raises:
    var backend = _Mem()
    var change = Commit()
    change.audit.append(_line(1))
    change.audit.append(_line(2))
    backend.commit(change)
    var count = _Count()
    backend.audit_each(count)
    assert_equal(len(count.seqs), 2)
    assert_true(count.seqs[0] == 1 and count.seqs[1] == 2)
    assert_equal(backend.last_seq(), 2)
    var page = backend.audit_page(Query(0, 10, False, Filter()))
    assert_equal(len(page), 2)
    assert_false(backend.audit_pruned_before())


# Proves: a commit changes nothing but the desired state when it holds no operations state, verdicts, accounts, layout or audit
# line, whether or not it holds the desired state; each of the others, alone, makes it more.
# Catches: a commit with an audit line, or with one other part, taken for the desired state's alone, which would be put back
# half way by the files and lost by the rest.
def test_a_commit_is_the_desired_state_alone_only_when_it_holds_nothing_else() raises:
    var alone = Commit()
    assert_true(alone.desired_alone())
    alone.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), DesiredHeld()))
    assert_true(alone.desired_alone())

    var ops = Commit()
    ops.ops = Optional[Pair[OpsState]](Pair[OpsState](OpsState(), OpsState()))
    assert_false(ops.desired_alone())
    var verdicts = Commit()
    verdicts.verdicts = Optional[Pair[VerdictsHeld]](Pair[VerdictsHeld](VerdictsHeld(), VerdictsHeld()))
    assert_false(verdicts.desired_alone())
    var accounts = Commit()
    accounts.accounts = Optional[Pair[Accounts]](Pair[Accounts](Accounts(), Accounts()))
    assert_false(accounts.desired_alone())
    var layout = Commit()
    layout.layout = Optional[Pair[Layout]](Pair[Layout](Layout(), Layout()))
    assert_false(layout.desired_alone())
    var audited = Commit()
    audited.audit.append(_line(1))
    assert_false(audited.desired_alone())


# Proves: what a backend loads compares on every part, the spent ids and the facts (none and some are not equal), and `alike`
# drops the queue's numbers a database keeps beside the desired state and nothing else.
# Catches: two loads reported equal that differ in one part, and an `alike` that keeps the numbers of the database or drops
# more.
def test_what_is_loaded_compares_on_every_part_and_alike_drops_the_queue_numbers() raises:
    var base = Loaded()
    assert_true(base == Loaded() and base == base.copy())
    var spent = Loaded()
    spent.spent.append(SpentId(String("j"), 5))
    assert_true(spent != Loaded())
    assert_equal(String(spent.spent[0]), "(j, 5)")
    var facts = Loaded()
    facts.facts = Optional[Facts](Facts())
    assert_true(facts != Loaded())
    assert_true(facts == facts.copy())
    var other = facts.copy()
    var more = Facts()
    _ = more.insert(String("h"), 1)
    other.facts = Optional[Facts](more^)
    assert_true(facts != other)
    var numbered = Loaded()
    _ = numbered.desired.seqs.insert(Optional[String](), String("web"), 4)
    assert_true(numbered != Loaded())
    assert_true(numbered.copy().alike() == Loaded())


# Proves: a landing gives the audit lines of its change only when it landed; a landing that did not, or whose change is not
# known, gives none; a change `Owned` is a copy of every part of the commit.
# Catches: the audit lines of a commit that did not land taken into the ring, or the lines of a landed one lost.
def test_a_landing_gives_the_lines_of_a_change_that_landed() raises:
    var change = Commit()
    change.audit.append(_line(3))
    change.desired = Optional[Pair[DesiredHeld]](Pair[DesiredHeld](DesiredHeld(), DesiredHeld()))
    var landed = Landing(String("tx1"), True, Optional[Owned](Owned(change)))
    var lines = landed.lines()
    assert_equal(len(lines), 1)
    assert_equal(lines[0].seq, 3)
    assert_true(landed.landed_change().value().desired)
    assert_false(landed.landed_change().value().ops)
    assert_equal(landed.id, "tx1")
    var lost = Landing(String("tx2"), False, Optional[Owned](Owned(change)))
    assert_equal(len(lost.lines()), 0)
    assert_false(lost.landed_change())
    var unknown = Landing(String("tx3"), True, Optional[Owned]())
    assert_equal(len(unknown.lines()), 0)
    assert_false(unknown.landed_change())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
