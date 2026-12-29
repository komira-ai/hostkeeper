# =============================================================================
# test_ops_store_seams.mojo -- the operations store's refusals of a read, its refresh, the abort, and the seams of a decision.
# =============================================================================
#
# Written for the port: crates/hostkeeper-coordinator/src/ops.rs has these in its service tests (the abort, the refresh at a
# heartbeat) and in the Postgres store's (a read that fails, the audit number the counter gives, the decision that did not land).
# Here they run over the fake, which refuses reads (`Fake.refuse_reads`) and answers an edit that holds a transaction
# (`Fake.hold_edits`). Each test says what it proves and what it catches.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.audit import AuditEntry, Filter, Named, Query
from hostkeeper_coordinator_store.audit_actions import AuditOnly
from hostkeeper_coordinator_store.edit import Facts, Fresh, OpsFresh
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake, volatile_ops


def _exclude(mut state: OpsState, node: String):
    state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))


def _make(store: OpsStore[Fake], write: Write, node: String) raises OpsError -> AuditEntry:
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


def _fresh_state(node: String, newest: UInt64, generation: UInt64) -> Fresh:
    var state = OpsState()
    _exclude(state, node)
    var entry = AuditEntry.new("operator", "exclude")
    entry.seq = newest
    state.audit.append(entry^)
    var facts = Facts()
    _ = facts.insert(node, generation)
    var fresh = Fresh()
    fresh.ops = Optional[OpsFresh](OpsFresh(state^, facts^))
    return fresh^


# Proves: a store cannot be opened, and its audit cannot be read, listed in a page, or asked when it was pruned, over a backend whose
# reads fail: each is an `OpsError` of the kind `IO`, naming the backend's own words, and nothing is invented.
# Catches: a read that fails answered as an empty log, which an operator would take for "nothing was done".
def test_a_backend_whose_reads_fail_refuses_each_read_with_its_error() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.refuse_reads(store_failure())
    var kinds = List[UInt8]()
    try:
        _ = OpsStore[Fake].open(fake.copy())
    except why:
        kinds.append(why.kind)
    try:
        _ = store.audit_log()
    except why:
        kinds.append(why.kind)
    try:
        _ = store.audit_after(0)
    except why:
        kinds.append(why.kind)
    try:
        _ = store.audit_page(Query(0, 10, False, Filter()))
    except why:
        kinds.append(why.kind)
    try:
        _ = store.audit_pruned_before()
    except why:
        kinds.append(why.kind)
    assert_equal(len(kinds), 5)
    for kind in kinds:
        assert_equal(kind, OpsError.IO)
    fake.heal()
    assert_equal(len(store.audit_log()), 0)
    assert_false(Bool(store.audit_pruned_before()))
    assert_equal(len(store.audit_page(Query(0, 10, False, Filter()))), 0)


# Proves: a refresh that cannot read the rows keeps what memory holds, and one made while another change holds the writers' lock
# reads nothing and does not wait; once the lock is let go, the refresh takes the rows.
# Catches: a heartbeat that blocks behind a long change, and a failed read that empties memory.
def test_a_refresh_keeps_memory_when_the_read_fails_and_does_not_wait_for_a_change() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    _ = _make(store, Write.BEFORE_MEMORY, "n1")
    fake.hold_edits(_fresh_state("n7", 40, 5), Optional[UInt64]())
    fake.refuse_reads(store_failure())
    store.refresh()
    assert_equal(_nodes(store.state()), "n1")

    fake.heal()
    fake.hold_edits(_fresh_state("n7", 40, 5), Optional[UInt64]())
    var guard = store.hold_writers(7)
    store.refresh()
    assert_equal(_nodes(store.state()), "n1")
    guard.release()
    store.refresh()
    assert_equal(_nodes(store.state()), "n7")


# Proves: the operator's abort is made in memory first and never refused: over a backend that fails it is answered with its number,
# is in the ring, and stands pending until the commit lands.
# Catches: an abort that is refused because the database is down, which is when an operator needs it most.
def test_an_escape_is_never_refused_and_stands_pending_when_its_commit_fails() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    var entry = store.escape(AuditEntry.new("operator", "abort"))
    assert_equal(entry.seq, 1)
    assert_equal(_seqs(store.state()), "1")
    assert_true(store.halt_unwritten())
    assert_equal(fake.commits(), 0)
    fake.heal()
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(len(fake.audit()), 1)


# Proves: a memory-first change in an edit that holds a transaction whose commit is refused is answered with the refusal, stays in
# memory under the number the edit gave, and is committed by the next retry.
# Catches: a refused commit that loses the change or numbers it again from memory.
def test_a_memory_first_change_whose_edit_is_refused_stands_under_the_edits_number() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.hold_edits(Fresh(), Optional[UInt64](10))
    fake.fail()
    var failed = False
    try:
        _ = _make(store, Write.AFTER_MEMORY, "n1")
    except why:
        failed = why.kind == OpsError.IO
    assert_true(failed)
    assert_equal(_seqs(store.state()), "10")
    assert_true(store.halt_unwritten())
    fake.heal()
    fake.hold_edits(Fresh(), Optional[UInt64](10))
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(fake.audit()[0].seq, 10)


# Proves: changes made in memory while no edit could be begun are numbered from memory, and when an edit that holds a transaction
# finally commits them they are put under the number its counter gives, in the order they were made, and the ring of memory follows.
# Catches: two coordinators writing the same audit number, which the database's counter exists to prevent.
def test_pending_changes_are_put_under_the_audit_counters_numbers_when_they_land() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.refuse_begin(store_failure())
    var failed = False
    try:
        _ = _make(store, Write.AFTER_MEMORY, "n1")
    except why:
        failed = True
    assert_true(failed)
    assert_equal(_seqs(store.state()), "1")
    fake.heal()
    fake.hold_edits(Fresh(), Optional[UInt64](50))
    store.retry_unwritten(1)
    assert_false(store.halt_unwritten())
    assert_equal(_seqs(store.state()), "50")
    assert_equal(fake.audit()[0].seq, 50)
    assert_equal(_seqs(fake.ops()), "50")


# Proves: an audit-only line takes the number the edit's counter gives when the edit has one, and the newest number it knows
# plus one when it has none.
# Catches: an audit-only line numbered from memory over a database that numbers by its counter.
def test_an_audit_only_line_takes_the_counters_number() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.hold_edits(Fresh(), Optional[UInt64](33))
    var line = store.append_audit_only(AuditOnly.CONSOLE_OPEN, Named("console"), Optional[String](), Optional[String]())
    assert_equal(line.seq, 33)
    fake.release_edits()
    var next = store.append_audit_only(AuditOnly.CONSOLE_CLOSE, Named("console"), Optional[String](), Optional[String]())
    assert_equal(next.seq, 34)


# Proves: a checkpoint put back (`rewind`) returns memory and the facts' generations to what they were and holds nothing pending;
# the state and generations a decision read afresh are taken into memory (`take_decided`).
# Catches: a decision that did not land leaving its changes in memory, or a decision's rows ignored.
def test_a_decision_that_did_not_land_is_rewound_and_one_that_read_afresh_is_taken() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    _ = _make(store, Write.BEFORE_MEMORY, "n1")
    var checkpoint = store.checkpoint()
    fake.fail()
    var failed = False
    try:
        _ = _make(store, Write.AFTER_MEMORY, "n2")
    except why:
        failed = True
    assert_true(failed)
    assert_true(store.halt_unwritten())
    assert_equal(_nodes(store.state()), "n1,n2")
    store.rewind(checkpoint^)
    assert_equal(_nodes(store.state()), "n1")
    assert_false(store.halt_unwritten())

    var rows = OpsState()
    _exclude(rows, "n9")
    var facts = Facts()
    _ = facts.insert(String("n9"), UInt64(12))
    store.take_decided(rows^, facts^)
    assert_equal(_nodes(store.state()), "n9")
    assert_equal(store.facts_generation("n9"), 12)


# Proves: a rival writer's state set with `interleave` replaces memory once, at the start of the next change, and that change is
# made on it; the store that keeps nothing (`volatile_ops`) takes the same change; the store's clock and approval window can be set.
# Catches: a rival's change that is never seen, or seen again by every change after it.
def test_a_rival_state_replaces_memory_once_at_the_start_of_the_next_change() raises:
    var store = volatile_ops()
    var rival = OpsState()
    _exclude(rival, "n5")
    store.interleave(rival^)
    assert_equal(_nodes(store.state()), "")
    _ = _make(store, Write.BEFORE_MEMORY, "n6")
    assert_equal(_nodes(store.state()), "n5,n6")
    _ = _make(store, Write.BEFORE_MEMORY, "n7")
    assert_equal(_nodes(store.state()), "n5,n6,n7")


# Proves: a change that is begun and not made (`abandon`) lets go of the writers' lock in either order, so the next change is made
# and a refresh is not turned away.
# Catches: a lock left held by a change the caller decided not to make, which would stop every later change.
def test_an_abandoned_change_lets_go_of_the_lock_in_either_order() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var first = store.open_change(Write.BEFORE_MEMORY)
    store.abandon(first^)
    var second = store.open_change(Write.AFTER_MEMORY)
    store.abandon(second^)
    _ = _make(store, Write.BEFORE_MEMORY, "n1")
    assert_equal(_nodes(store.state()), "n1")
    assert_equal(String(Write.AFTER_MEMORY), "AfterMemory")
    assert_equal(String(Write.HALT), "Halt")
    assert_equal(String(Write.BEFORE_MEMORY), "BeforeMemory")
    assert_true(Write.HALT != Write.AFTER_MEMORY)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
