# =============================================================================
# test_edit.mojo -- the parts, the scopes and the locks an edit takes, and the edit's handle.
# =============================================================================
#
# Ports `lock_order_has_no_cycle` (crates/hostkeeper-coordinator/src/store/postgres/tests/edits.rs: the part that
# needs no database, the plan of every scope) and the checks of `a_backend_one_process_owns_has_no_part_to_read_again`
# (store_tests.rs) on an edit that holds nothing. The rest of edit.rs (`Edit::take_*`, `holding`, `joined`, `commit_or`) has
# no Rust test of its own besides the Postgres ones; here a transaction that records what it is told stands for the
# Postgres one.
# =============================================================================

from std.memory import ArcPointer
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.accounts import Accounts
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.desired import Held as DesiredHeld
from hostkeeper_coordinator_store.edit import (
    Edit,
    Facts,
    Fresh,
    Lock,
    NoTxn,
    OpenEdit,
    OpsFresh,
    Part,
    PassingCommit,
    Scope,
    Wait,
    all_parts,
    all_scopes,
)
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.layout import Layout
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.verdicts import Held as VerdictsHeld


struct _Log(Movable):
    """What a recording transaction was told, shared with the test."""

    var taken: List[Part]
    var committed: Int
    var passed: Int

    def __init__(out self):
        self.taken = List[Part]()
        self.committed = 0
        self.passed = 0


struct _Txn(OpenEdit):
    """A transaction that records the parts taken and the commit, and refuses it when told to."""

    var log: ArcPointer[_Log]
    var refuse: Bool

    def __init__(out self, var log: ArcPointer[_Log], refuse: Bool):
        self.log = log^
        self.refuse = refuse

    def taken(mut self, part: Part):
        self.log[].taken.append(part)

    def commit(var self, change: Commit) raises BackendError:
        self.log[].committed += 1
        if self.refuse:
            raise BackendError.spent()


struct _Passing(PassingCommit):
    var log: ArcPointer[_Log]

    def __init__(out self, var log: ArcPointer[_Log]):
        self.log = log^

    def commit(mut self, change: Commit) raises BackendError:
        self.log[].passed += 1


def _out_of_order(plan: List[Lock]) -> Bool:
    """Whether two neighbouring locks of `plan` are not in the one global order."""
    for i in range(len(plan) - 1):
        if not (plan[i] < plan[i + 1]):
            return True
    return False


def _everything() -> Fresh:
    """A `Fresh` that holds every part."""
    var fresh = Fresh()
    fresh.desired = Optional[DesiredHeld](DesiredHeld())
    var facts = Facts()
    _ = facts.insert("host-1", 3)
    fresh.ops = Optional[OpsFresh](OpsFresh(OpsState(), facts^))
    fresh.accounts = Optional[Accounts](Accounts())
    fresh.layout = Optional[Layout](Layout())
    fresh.verdicts = Optional[VerdictsHeld](VerdictsHeld())
    return fresh^


# Proves: the parts are five, in the order desired, ops, accounts, layout, verdicts; each is named as its row of
# `state_versions`; a rollout decision reads every part but the accounts.
# Catches: a part renamed (its rows are read by name), or an order changed (every transaction takes the rows in it).
def test_the_parts_are_named_as_their_rows_and_decided_but_the_accounts() raises:
    var names = List[String]()
    for part in all_parts():
        names.append(String(part.name()))
    assert_equal(String(",").join(names), "desired,ops,accounts,layout,verdicts")
    assert_equal(String(Part.OPS), "Part::ops")
    assert_true(Part.DESIRED.decided() and Part.OPS.decided() and Part.LAYOUT.decided() and Part.VERDICTS.decided())
    assert_false(Part.ACCOUNTS.decided())
    assert_true(Part.DESIRED < Part.OPS and Part.OPS < Part.ACCOUNTS and Part.LAYOUT < Part.VERDICTS)
    assert_true(Part.DESIRED != Part.OPS and Part.DESIRED == Part(0))


# Proves: every scope an edit is begun with takes its locks in the one global order (the gate, then the parts' rows in the
# order desired, ops, accounts, layout, verdicts, then the audit counter), each at most once; the scopes of a part a decision
# reads take the gate first and the accounts' does not; an edit that writes audit lines takes the counter last and one that
# writes none takes no counter. The check finds a plan that takes a part's row before the gate, or the counter before a part's
# row.
# Catches: an edit that takes the gate after its part's row, or the counter before a part's row, either of which two
# coordinators can deadlock on, and a heartbeat's or an operator's edit of a decision's input that does not take the gate.
def test_lock_order_has_no_cycle() raises:
    var scopes = all_scopes()
    assert_equal(len(scopes), 9)
    for scope in scopes:
        var plan = scope.locks()
        assert_false(_out_of_order(plan), String(scope))
        assert_equal(len(plan) > 0 and plan[0] == Lock.gate(), scope.gated())
        assert_equal(len(plan) > 0 and plan[len(plan) - 1] == Lock.audit_counter(), scope.audited)
    var two = Scope.DESIRED_AND_OPS.locks()
    assert_equal(len(two), 4)
    assert_true(two[0] == Lock.gate() and two[1] == Lock.of_part(Part.DESIRED))
    assert_true(two[2] == Lock.of_part(Part.OPS) and two[3] == Lock.audit_counter())
    var accounts = Scope.ACCOUNTS.locks()
    assert_true(len(accounts) == 1 and accounts[0] == Lock.of_part(Part.ACCOUNTS))
    var audit = Scope.AUDIT.locks()
    assert_true(len(audit) == 1 and audit[0] == Lock.audit_counter())
    assert_true(Scope.VERDICTS.gated() and Scope.LAYOUT.gated() and not Scope.ACCOUNTS.gated())
    var wrong = List[Lock]()
    wrong.append(Lock.of_part(Part.OPS))
    wrong.append(Lock.gate())
    assert_true(_out_of_order(wrong))
    var counter_first = List[Lock]()
    counter_first.append(Lock.audit_counter())
    counter_first.append(Lock.of_part(Part.DESIRED))
    assert_true(_out_of_order(counter_first))


# Proves: a scope names the parts it writes in `Part`'s order, and how it asks for the gate: a heartbeat's scopes (verdicts
# and the decision) never wait, every other waits; the whole commit holds every part; the decision holds neither the accounts
# nor the layout.
# Catches: a heartbeat that queues for the gate, a decision that locks the layout, and a whole commit that misses a part.
def test_a_scope_names_its_parts_in_order_and_how_it_asks_for_the_gate() raises:
    assert_equal(len(Scope.WHOLE.parts()), 5)
    var decide = Scope.DECIDE.parts()
    assert_equal(len(decide), 3)
    assert_true(decide[0] == Part.DESIRED and decide[1] == Part.OPS and decide[2] == Part.VERDICTS)
    assert_equal(len(Scope.AUDIT.parts()), 0)
    assert_false(Scope.AUDIT.gated())
    assert_true(Scope.VERDICTS.wait == Wait.BEAT and Scope.DECIDE.wait == Wait.BEAT)
    for scope in all_scopes():
        if not (scope == Scope.VERDICTS or scope == Scope.DECIDE):
            assert_true(scope.wait == Wait.OPERATOR)
    assert_true(Scope.OPS != Scope.DESIRED and Scope.OPS == Scope.OPS)
    assert_equal(String(Scope.OPS), "Scope(parts: 1, audited: True, wait: Operator)")
    assert_equal(String(Wait.BEAT), "Beat")
    assert_equal(String(Lock.gate()), "Gate")
    assert_equal(String(Lock.of_part(Part.LAYOUT)), "Part(Part::layout)")
    assert_equal(String(Lock.audit_counter()), "AuditCounter")
    assert_true(Lock.gate() != Lock.audit_counter())


# Proves: an edit over a backend one process owns holds nothing, numbers no audit line, reads nothing afresh, and commits
# through the backend's own commit.
# Catches: a store over memory that a request makes read its part again, or whose edits take numbers of their own over the
# ones the store makes, or a commit that is lost.
def test_an_edit_over_a_backend_one_process_owns_reads_nothing_and_commits_through_the_backend() raises:
    var log = ArcPointer[_Log](_Log())
    var edit = Edit[_Txn].passing()
    assert_false(edit.holds())
    assert_false(edit.next_seq())
    assert_false(edit.take_desired())
    assert_false(edit.take_ops())
    assert_false(edit.take_accounts())
    assert_false(edit.take_layout())
    assert_false(edit.take_verdicts())
    var passing = _Passing(log.copy())
    edit^.commit_or(Commit(), passing)
    assert_equal(log[].passed, 1)
    assert_equal(log[].committed, 0)
    var none = Edit[NoTxn].passing()
    assert_false(none.holds())


# Proves: an edit that holds a transaction gives each part it read afresh once, tells the transaction which part was taken (so
# its version is the rows'), keeps the number of its first audit line, and commits in the transaction, never through the
# backend; a refused commit is the transaction's error.
# Catches: a part taken twice, a taken part the transaction is not told of (its copy would keep the old version and be read
# again at once), a commit made twice or through the wrong way, and a refusal swallowed.
def test_an_edit_that_holds_a_transaction_hands_over_each_part_once_and_commits_in_it() raises:
    var log = ArcPointer[_Log](_Log())
    var edit = Edit[_Txn].holding(_Txn(log.copy(), False), _everything(), Optional[UInt64](7))
    assert_true(edit.holds())
    assert_equal(edit.next_seq().value(), 7)
    assert_true(edit.take_desired())
    assert_false(edit.take_desired())
    var ops = edit.take_ops()
    assert_true(ops)
    assert_equal(ops.value().facts.get("host-1").value(), 3)
    assert_false(edit.take_ops())
    assert_true(edit.take_accounts())
    assert_true(edit.take_layout())
    assert_true(edit.take_verdicts())
    assert_false(edit.take_verdicts())
    var told = log[].taken.copy()
    assert_equal(len(told), 5)
    assert_true(told[0] == Part.DESIRED and told[1] == Part.OPS and told[2] == Part.ACCOUNTS)
    assert_true(told[3] == Part.LAYOUT and told[4] == Part.VERDICTS)
    var passing = _Passing(log.copy())
    edit^.commit_or(Commit(), passing)
    assert_equal(log[].committed, 1)
    assert_equal(log[].passed, 0)

    var refused = False
    var again = Edit[_Txn].holding(_Txn(log.copy(), True), Fresh(), Optional[UInt64]())
    assert_false(again.next_seq())
    try:
        again^.commit_or(Commit(), passing)
    except e:
        refused = True
        assert_equal(String(e), "the token id is spent")
    assert_true(refused)
    assert_equal(log[].committed, 2)
    assert_equal(log[].passed, 0)


# Proves: an edit made in a heartbeat's decision holds its locks, reads nothing afresh, takes no part (the decision tells its
# own transaction), numbers its first audit line, and commits in the decision.
# Catches: an edit in a decision that reads parts again under the decision's snapshot, or commits on its own.
def test_an_edit_made_in_a_decision_holds_its_locks_and_commits_in_the_decision() raises:
    var log = ArcPointer[_Log](_Log())
    var edit = Edit[_Txn].joined(_Txn(log.copy(), False), Optional[UInt64](41))
    assert_true(edit.holds())
    assert_equal(edit.next_seq().value(), 41)
    assert_false(edit.take_desired())
    assert_equal(len(log[].taken), 0)
    var passing = _Passing(log.copy())
    edit^.commit_or(Commit(), passing)
    assert_equal(log[].committed, 1)
    assert_equal(log[].passed, 0)
    var untouched = Edit[NoTxn]()
    assert_false(untouched.holds())
    # The transaction of a backend with none commits nothing.
    var none_txn = NoTxn()
    none_txn.taken(Part.OPS)
    none_txn^.commit(Commit())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
