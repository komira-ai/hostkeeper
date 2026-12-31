# =============================================================================
# test_ops_edit.mojo -- a change as an edit of its backend: the rows read afresh, the numbers an edit takes, and a change staged with
# the desired state.
# =============================================================================
#
# ops_edit.rs and desired_edit.rs have no Rust unit test of their own over the fake: the crate tests them through the Postgres store
# (store/postgres/tests/edits.rs and numbers.rs) and through the force and repository tests of the service. These are the tests of
# the same behaviour over the fake, which answers an edit that holds a transaction when told to (`Fake.hold_edits`) and a begin that
# fails when told to (`Fake.refuse_begin`): `a_change_in_an_edit_that_holds_reads_the_rows_afresh_and_takes_the_edits_number`,
# `a_memory_first_change_in_an_edit_that_holds_is_committed_through_it`,
# `what_is_pending_is_committed_in_an_edit_of_its_own_before_a_storage_first_change_whose_edit_holds`,
# `a_change_whose_edit_cannot_be_begun_is_refused_or_stays_pending_by_its_order`,
# `a_refresh_reads_the_part_again_unless_a_change_is_pending`,
# `a_change_staged_with_the_desired_state_commits_both_in_one_commit`,
# `a_staged_change_that_is_not_committed_changes_neither_state` and
# `a_change_staged_on_a_desired_state_older_than_the_rows_is_refused_and_memory_takes_the_rows`.
# Not ported: the Postgres store's lock order and its numbering transaction (test_edit.mojo and test_pg_edits.mojo hold them).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll
from hostkeeper_coordinator_store.edit import Facts, Fresh, OpsFresh
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake
from hostkeeper_coordinator_store.registry import Registry


def _exclude(mut state: OpsState, node: String):
    state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))


def _one(var entry: AuditEntry) -> List[AuditEntry]:
    """The entries of a change that makes one."""
    var entries = List[AuditEntry]()
    entries.append(entry^)
    return entries^


def _make(store: OpsStore[Fake], write: Write, node: String) raises OpsError -> AuditEntry:
    """A change that excludes `node`, in the order `write` says."""
    var open = store.open_change(write)
    _exclude(open.state, node)
    return store.land(open^, AuditEntry.new("operator", "exclude"))


def _nodes(state: OpsState) -> String:
    var out = List[String]()
    for excluded in state.excluded:
        out.append(excluded.node_id.copy())
    return String(",").join(out)


def _seqs(state: OpsState) -> String:
    var out = List[String]()
    for entry in state.audit:
        out.append(String(entry.seq))
    return String(",").join(out)


def _rows(node: String, newest: UInt64) -> OpsState:
    """The operations state another coordinator committed: `node` excluded, one change in the ring numbered `newest`."""
    var state = OpsState()
    _exclude(state, node)
    var entry = AuditEntry.new("operator", "exclude")
    entry.seq = newest
    state.audit.append(entry^)
    return state^


def _fresh_ops(node: String, newest: UInt64, generation: UInt64) -> Fresh:
    """The rows an edit read afresh: the operations state of `_rows` and the facts generation of `node`."""
    var facts = Facts()
    _ = facts.insert(node, generation)
    var fresh = Fresh()
    fresh.ops = Optional[OpsFresh](OpsFresh(_rows(node, newest), facts^))
    return fresh^


def _desired(version: String) raises -> Desired:
    return Desired.parse(String('{"version":"') + version + '","min_up":{"storage":1,"frontend":1}}')


def _kind(store: OpsStore[Fake], write: Write, node: String) -> UInt8:
    """The kind of the error a change is refused with; 255 when it is made."""
    try:
        _ = _make(store, write, node)
    except why:
        return why.kind
    return 255


# Proves: a change made in an edit that holds a transaction (the Postgres store's) is made on the rows the edit read afresh, which
# memory takes, numbers its entry from the edit's number, commits through the edit, and takes the facts' generations of the rows.
# Catches: a change decided on a copy older than the rows (a halt cleared over another coordinator's), a number taken from memory
# where the database's counter says another, and a commit that goes round the edit's transaction.
def test_a_change_in_an_edit_that_holds_reads_the_rows_afresh_and_takes_the_edits_number() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.hold_edits(_fresh_ops("n7", 40, 5), Optional[UInt64](41))
    var open = store.open_change(Write.BEFORE_MEMORY)
    assert_equal(_nodes(open.state), "n7")
    _exclude(open.state, "n1")
    var done = store.land(open^, AuditEntry.new("operator", "exclude"))
    assert_equal(done.seq, 41)
    assert_equal(_nodes(store.state()), "n7,n1")
    assert_equal(_seqs(store.state()), "40,41")
    assert_equal(_nodes(fake.ops()), "n7,n1")
    assert_equal(fake.commits(), 1)
    assert_equal(len(fake.audit()), 1)
    assert_equal(fake.audit()[0].seq, 41)
    assert_equal(store.facts_generation("n7"), 5)


# Proves: a memory-first change made while nothing is pending is made in an edit too, on the rows as they are: it is numbered by the
# edit, committed through it, and nothing is pending after it.
# Catches: a halt made on a copy older than the rows, and a halt left pending for a commit that went through.
def test_a_memory_first_change_in_an_edit_that_holds_is_committed_through_it() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.hold_edits(_fresh_ops("n7", 40, 5), Optional[UInt64](41))
    var open = store.open_change(Write.HALT)
    assert_equal(_nodes(open.state), "n7")
    _exclude(open.state, "n1")
    var done = store.land(open^, AuditEntry.new("coordinator", "halt"))
    assert_equal(done.seq, 41)
    assert_equal(_nodes(fake.ops()), "n7,n1")
    assert_equal(fake.commits(), 1)
    assert_false(store.halt_unwritten())


# Proves: a change pending in memory is committed, in an edit of its own, before a storage-first change whose edit holds a
# transaction begins, so that no change lands ahead of an earlier one; the pending change keeps its number and the change after it
# takes the next.
# Catches: a clearing change committed over a halt that is not written, and a pending change numbered again.
def test_what_is_pending_is_committed_in_an_edit_of_its_own_before_a_storage_first_change_whose_edit_holds() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    assert_equal(_kind(store, Write.AFTER_MEMORY, "n1"), OpsError.IO)
    assert_true(store.halt_unwritten())
    fake.heal()
    fake.hold_edits(Fresh(), Optional[UInt64]())
    var done = _make(store, Write.BEFORE_MEMORY, "n3")
    assert_equal(done.seq, 2)
    assert_equal(fake.commits(), 2)
    assert_equal(fake.audit()[0].seq, 1)
    assert_equal(fake.audit()[1].seq, 2)
    assert_equal(_nodes(fake.ops()), "n1,n3")
    assert_false(store.halt_unwritten())


# Proves: a storage-first change whose edit cannot be begun is refused and changes nothing, and the lock it took is let go (the next
# change is made); a memory-first change whose edit cannot be begun is made in memory all the same, answers the failure, and stays
# pending until a retry can commit it.
# Catches: a clearing change made without its edit, a lock left held by a refusal, and a halt dropped because the database was
# busy.
def test_a_change_whose_edit_cannot_be_begun_is_refused_or_stays_pending_by_its_order() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.refuse_begin(store_failure())
    assert_equal(_kind(store, Write.BEFORE_MEMORY, "n1"), OpsError.IO)
    assert_true(store.state().is_empty())
    assert_false(store.halt_unwritten())

    assert_equal(_kind(store, Write.AFTER_MEMORY, "n2"), OpsError.IO)
    assert_equal(_nodes(store.state()), "n2")
    assert_true(store.halt_unwritten())
    assert_equal(fake.commits(), 0)

    fake.heal()
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(_nodes(fake.ops()), "n2")
    var next = _make(store, Write.BEFORE_MEMORY, "n3")
    assert_equal(next.seq, 2)


# Proves: a store reads its part again when the backend's rows moved on, and keeps its memory while a change is pending (the
# change's commit reads it again), so a pending halt is not replaced by rows that do not hold it.
# Catches: a halt lost from memory by a refresh, and a store that never takes another coordinator's change.
def test_a_refresh_reads_the_part_again_unless_a_change_is_pending() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.hold_edits(_fresh_ops("n7", 40, 5), Optional[UInt64]())
    store.refresh()
    assert_equal(_nodes(store.state()), "n7")
    assert_equal(store.facts_generation("n7"), 5)

    fake.release_edits()
    fake.fail()
    assert_equal(_kind(store, Write.AFTER_MEMORY, "n1"), OpsError.IO)
    fake.hold_edits(_fresh_ops("n8", 50, 6), Optional[UInt64]())
    store.refresh()
    assert_equal(_nodes(store.state()), "n7,n1")
    assert_equal(store.facts_generation("n8"), 0)


# Proves: a change staged with the desired state is committed in one commit with it: the state, the desired state, the operations
# entries and their lines land together, memory takes both parts, and the staged writers' lock is let go.
# Catches: a force whose desired state lands without its entries (or the reverse), and a desired state in memory before the commit.
def test_a_change_staged_with_the_desired_state_commits_both_in_one_commit() raises:
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var desired = DesiredStore[Fake].over(fake.copy(), DesiredHeld())
    var staged = desired.stage(String("kbf"), _desired("2.0"), KeepAll())
    assert_false(desired.get("kbf"), "not in memory before the commit")
    var open = ops.open_change_staged(staged^)
    _exclude(open.state, "n1")
    var entries = List[AuditEntry]()
    entries.append(AuditEntry.new("operator", "force"))
    entries.append(AuditEntry.new("operator", "unmark_bad"))
    var done = ops.land_staged(open^, entries^)
    assert_equal(len(done), 2)
    assert_equal(done[1].seq, 2)
    assert_equal(fake.commits(), 1)
    assert_equal(len(fake.audit()), 2)
    assert_equal(_nodes(fake.ops()), "n1")
    assert_equal(fake.desired().desired.get("kbf").value().version.as_str(), "2.0")
    assert_equal(desired.get("kbf").value().version.as_str(), "2.0")
    assert_equal(_nodes(ops.state()), "n1")
    desired.set("kbf", _desired("3.0"))
    assert_equal(desired.get("kbf").value().version.as_str(), "3.0")


# Proves: a staged change whose commit is refused changes neither state, in memory or in the backend, and lets go of both locks (a
# change made after it is made); a staged change that is abandoned does the same.
# Catches: a desired state taken into memory for a change that did not commit, and a lock held by a change that failed.
def test_a_staged_change_that_is_not_committed_changes_neither_state() raises:
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var desired = DesiredStore[Fake].over(fake.copy(), DesiredHeld())
    desired.set("kbf", _desired("1.0"))
    var commits = fake.commits()

    var staged = desired.stage(String("kbf"), _desired("2.0"), KeepAll())
    var open = ops.open_change_staged(staged^)
    _exclude(open.state, "n1")
    fake.fail()
    var kind = UInt8(255)
    try:
        _ = ops.land_staged(open^, _one(AuditEntry.new("operator", "force")))
    except why:
        kind = why.kind
    assert_equal(kind, OpsError.IO)
    assert_equal(desired.get("kbf").value().version.as_str(), "1.0")
    assert_true(ops.state().is_empty())
    assert_equal(fake.commits(), commits)

    fake.heal()
    staged = desired.stage(String("kbf"), _desired("2.0"), KeepAll())
    open = ops.open_change_staged(staged^)
    ops.abandon(open^)
    assert_equal(desired.get("kbf").value().version.as_str(), "1.0")
    assert_true(ops.state().is_empty())
    assert_equal(_make(ops, Write.BEFORE_MEMORY, "n2").seq, 1)


# Proves: a change staged on a desired state older than the rows the edit read is refused `DesiredChanged`: memory takes the rows (the
# desired state and the operations state the edit read), nothing is committed, the locks are let go, and the change made again on the
# rows is made.
# Catches: a force decided on a version another coordinator has since replaced, committed over it.
def test_a_change_staged_on_a_desired_state_older_than_the_rows_is_refused_and_memory_takes_the_rows() raises:
    var fake = Fake()
    var ops = ops_on_fake(fake, OpsState())
    var desired = DesiredStore[Fake].over(fake.copy(), DesiredHeld())
    desired.set("kbf", _desired("1.0"))
    var commits = fake.commits()

    var rows = DesiredHeld()
    rows.insert(String("kbf"), _desired("5.0"), Registry())
    var fresh = _fresh_ops("n7", 40, 5)
    fresh.desired = Optional[DesiredHeld](rows^)
    fake.hold_edits(fresh^, Optional[UInt64]())
    var staged = desired.stage(String("kbf"), _desired("2.0"), KeepAll())
    var kind = UInt8(255)
    try:
        _ = ops.open_change_staged(staged^)
    except why:
        kind = why.kind
    assert_equal(kind, OpsError.DESIRED_CHANGED)
    assert_equal(desired.get("kbf").value().version.as_str(), "5.0")
    assert_equal(_nodes(ops.state()), "n7")
    assert_equal(fake.commits(), commits)

    fake.release_edits()
    staged = desired.stage(String("kbf"), _desired("6.0"), KeepAll())
    var open = ops.open_change_staged(staged^)
    var done = ops.land_staged(open^, _one(AuditEntry.new("operator", "force")))
    assert_equal(len(done), 1)
    assert_equal(desired.get("kbf").value().version.as_str(), "6.0")
    assert_equal(fake.desired().desired.get("kbf").value().version.as_str(), "6.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
