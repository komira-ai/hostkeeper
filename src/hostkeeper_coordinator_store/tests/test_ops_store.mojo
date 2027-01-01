# =============================================================================
# test_ops_store.mojo -- the ops store: the order a change reaches memory and the backend, the ring and its numbering.
# =============================================================================
#
# Ports the cases of crates/hostkeeper-coordinator/src/ops_tests.rs that do not need a file:
# `a_raising_change_is_in_memory_before_it_is_written_and_stays_when_the_write_fails`,
# `a_clearing_change_is_written_before_it_is_in_memory_and_does_not_happen_when_the_write_fails`,
# `both_orders_end_with_the_change_in_memory_and_one_write`,
# `the_ring_keeps_the_last_64_and_numbers_continue_after_a_restart`, `a_volatile_store_keeps_changes_in_memory_only` and
# `a_refused_edit_leaves_the_state_the_ring_and_the_file_untouched`; with them the numbering, the clock, the facts'
# generations and the rival-writer hook of ops.rs, ops_edit.rs and ops_hooks.rs, which the Rust crate tests through its
# other test files.
#
# Differences from the Rust tests. (1) The Rust change takes a closure that edits the state; Mojo has the open/land pair
# (`OpsStore.open_change`, edit `OpenChange.state`, `land`; `abandon` is the refusal of `try_change`). (2) The Rust `spy`
# writer notes how many exclusions memory held at the moment storage was asked to write; the fake has no such observer for the
# state (`Fake.watch_file` watches a file, which `test_ops_pending` uses), so the order is proven by what each order leaves
# when the commit is refused: a memory-first change stands in memory, pending, and a storage-first one leaves the old state
# and no entry. (3) The Rust ones that open a file are `an_empty_backend_is_the_empty_state_and_opening_commits_nothing` and
# `a_store_opened_on_a_backend_reads_the_state_it_holds` here (a store opened on the fake, which holds what was committed).
# Not ported, with the reason: `the_file_reads_and_writes_every_field_of_the_schema`, `an_empty_state_writes_the_schema_with_every_table`,
# `an_unknown_key_anywhere_refuses_to_start`, `a_newer_schema_refuses_to_start_and_leaves_the_file`,
# `a_path_that_cannot_be_read_is_an_io_error`, `a_partial_temporary_file_is_never_read_as_the_store`,
# `the_file_is_owner_only_and_a_link_at_the_temporary_name_is_not_followed` and
# `a_write_that_cannot_happen_leaves_the_old_file_and_state` read or write the ops file and its halts file: the files backend
# (Decision D5). The ops state's JSON (every field, unknown keys, the schema, the shape of the empty state) is held by
# test_types_ops_state.mojo and test_state_ops.mojo; `OpsStore::parse` is the files backend's.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store.audit import AUDIT_RING, AuditEntry
from hostkeeper_coordinator_store.backend import Backend
from hostkeeper_coordinator_store.commit import Commit
from hostkeeper_coordinator_store.conformance_data import lines, rich_ops
from hostkeeper_coordinator_store.edit import Facts
from hostkeeper_coordinator_store.errors import OpsError
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.ops_state import Exclusion, OpsState, ServiceOps
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake, volatile_ops
from hostkeeper_coordinator_store.unix_clock import UnixClock

comptime AT: UInt64 = 1_800_000_000


def _entry(action: String) -> AuditEntry:
    return AuditEntry.new("operator", action)


def _exclude(mut state: OpsState, node: String):
    """One exclusion of `node` from kbf."""
    state.excluded.append(Exclusion(String("kbf"), node, String("disk replaced")))


def _make[
    B: Backend
](store: OpsStore[B], write: Write, action: String, node: String) raises OpsError -> AuditEntry:
    """A change of `action` that excludes `node`, in the order `write` says."""
    var open = store.open_change(write)
    _exclude(open.state, node)
    return store.land(open^, _entry(action))


def _include[B: Backend](store: OpsStore[B]) raises OpsError -> AuditEntry:
    """A change of nothing but its entry, storage first."""
    var open = store.open_change(Write.BEFORE_MEMORY)
    return store.land(open^, _entry("include"))


def _refused_with[B: Backend](store: OpsStore[B], write: Write, node: String) -> UInt8:
    """The kind of the error a change is refused with; 255 when it was made."""
    try:
        _ = _make(store, write, "exclude", node)
    except why:
        return why.kind
    return 255


def _seqs(entries: List[AuditEntry]) -> String:
    var out = List[String]()
    for entry in entries:
        out.append(String(entry.seq))
    return String(",").join(out)


def _range(first: Int, last: Int) -> String:
    var out = List[String]()
    for n in range(first, last + 1):
        out.append(String(n))
    return String(",").join(out)


# Catches: a raising change (a halt) dropped when the write fails: it stays raised in memory, with its audit entry, while the
# call reports the failure, and it is pending (the next write carries it); the backend holds nothing of it.
def test_a_raising_change_is_in_memory_before_it_is_written_and_stays_when_the_write_fails() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    assert_equal(_refused_with(store, Write.AFTER_MEMORY, "n1"), OpsError.IO)
    assert_equal(len(store.state().excluded), 1)
    assert_equal(len(store.state().audit), 1)
    assert_true(store.halt_unwritten())
    assert_equal(fake.commits(), 0)
    assert_equal(len(fake.ops().excluded), 0)
    assert_equal(len(fake.audit()), 0)


# Catches: a clearing change entering memory before the backend holds it, or surviving a failed write: a failed write leaves
# the old state and no audit entry in memory, nothing pending, and the backend as it was.
def test_a_clearing_change_is_written_before_it_is_in_memory_and_does_not_happen_when_the_write_fails() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    fake.fail()
    assert_equal(_refused_with(store, Write.BEFORE_MEMORY, "n1"), OpsError.IO)
    assert_true(store.state().is_empty())
    assert_false(store.halt_unwritten())
    assert_equal(fake.commits(), 0)
    assert_true(fake.ops().is_empty())


# Both orders, when the write succeeds: the change is in memory afterwards, the backend was written exactly once with the
# state that is now in memory and the entry's line, and nothing is pending.
def test_both_orders_end_with_the_change_in_memory_and_one_write() raises:
    var orders = List[Write]()
    orders.append(Write.AFTER_MEMORY)
    orders.append(Write.HALT)
    orders.append(Write.BEFORE_MEMORY)
    for write in orders:
        var fake = Fake()
        var store = ops_on_fake(fake, OpsState())
        _ = _make(store, write, "exclude", "n1")
        assert_equal(len(store.state().excluded), 1, String(write))
        assert_equal(fake.commits(), 1, String(write))
        assert_true(fake.ops() == store.state(), String(write))
        assert_equal(len(fake.audit()), 1, String(write))
        assert_false(store.halt_unwritten(), String(write))


# Catches: a ring that grows without bound or is numbered from its length: after more changes than the ring holds it keeps
# the last 64, numbers continue one by one, and a store opened again on the backend continues from its last number.
def test_the_ring_keeps_the_last_64_and_numbers_continue_after_a_restart() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    for n in range(1, 71):
        var done = _include(store)
        assert_equal(done.seq, UInt64(n))
    assert_equal(len(store.state().audit), AUDIT_RING)
    assert_equal(_seqs(store.state().audit), _range(7, 70))
    var again = OpsStore[Fake].open(fake.copy())
    assert_equal(_seqs(again.state().audit), _range(7, 70))
    var next = _include(again)
    assert_equal(next.seq, 71)
    assert_equal(again.state().audit[0].seq, 8)


# A store that keeps nothing still applies and numbers changes.
def test_a_volatile_store_keeps_changes_in_memory_only() raises:
    var store = volatile_ops()
    var done = _make(store, Write.BEFORE_MEMORY, "exclude", "n1")
    assert_equal(done.seq, 1)
    assert_equal(len(store.state().excluded), 1)


# Proves: a refused edit does nothing. With a backend behind the store, an edit that is abandoned leaves the state, the ring
# and its numbering, the backend's state and its number of commits as they were (the next accepted change is numbered as if the
# refusal never was), and nothing is pending. This holds with either order of writing.
def test_a_refused_edit_leaves_the_state_the_ring_and_the_file_untouched() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    _ = _make(store, Write.BEFORE_MEMORY, "exclude", "n1")
    var state = store.state()
    var held = fake.ops()
    var commits = fake.commits()
    var orders = List[Write]()
    orders.append(Write.BEFORE_MEMORY)
    orders.append(Write.AFTER_MEMORY)
    for write in orders:
        var open = store.open_change(write)
        _exclude(open.state, "n2")
        store.abandon(open^)
        assert_true(store.state() == state, String(write))
        assert_true(fake.ops() == held, String(write))
        assert_equal(fake.commits(), commits, String(write))
        assert_false(store.halt_unwritten(), String(write))
    var next = _make(store, Write.BEFORE_MEMORY, "exclude", "n3")
    assert_equal(next.seq, 2)


# Catches: a store opened on a backend that holds nothing taken for an error, or one that commits at open: the state is the
# empty state, nothing was committed, and the first change is the first commit.
def test_an_empty_backend_is_the_empty_state_and_opening_commits_nothing() raises:
    var fake = Fake()
    var store = OpsStore[Fake].open(fake.copy())
    assert_true(store.state() == OpsState())
    assert_true(store.state().is_empty())
    assert_equal(fake.commits(), 0)
    _ = _make(store, Write.BEFORE_MEMORY, "exclude", "n1")
    assert_equal(fake.commits(), 1)
    assert_false(store.state().is_empty())


# Pins: a store opened on a backend that holds a state reads it whole, and the next change keeps every part of it and
# continues the ring from the newest number (there is no audit line in the backend, so the ring's is the one to go on from).
# Catches: a part of the state lost on its way through the store, or a change numbered from 1 over a ring that holds numbers.
def test_a_store_opened_on_a_backend_reads_the_state_it_holds() raises:
    var held = rich_ops()
    var newest = held.audit[len(held.audit) - 1].seq
    var fake = Fake.holding(held.copy())
    var store = OpsStore[Fake].open(fake.copy())
    assert_true(store.state() == held)
    var done = _include(store)
    assert_equal(done.seq, newest + 1)
    var after = fake.ops()
    assert_true(after.hosts == held.hosts)
    assert_true(after.services == held.services)
    assert_true(after.inventory == held.inventory)
    assert_true(after.host_groups == held.host_groups)
    assert_equal(after.audit[len(after.audit) - 1].seq, newest + 1)


# Proves: a change is numbered one past the newest number in memory or in the backend, whichever is higher, and its entries
# are numbered in order.
# Catches: a number taken twice, which a restart over a backend whose ring is shorter than its audit would produce.
def test_a_change_is_numbered_one_past_the_newest_number_in_memory_or_in_storage() raises:
    var fake = Fake()
    var change = Commit()
    change.audit = lines(1, 5)
    fake.commit(change)
    var store = ops_on_fake(fake, OpsState())
    assert_equal(_include(store).seq, 6)

    var ringed = OpsState()
    ringed.audit.append(AuditEntry.new("operator", "include"))
    ringed.audit[0].seq = 9
    var other = ops_on_fake(fake, ringed^)
    assert_equal(_include(other).seq, 10)


# Proves: a change of several entries is numbered in order, put on the ring in order and committed once, with one audit line
# for each.
# Catches: a force whose entries are committed one by one (a crash between them leaves half of it), or numbered out of order.
def test_a_change_of_several_entries_is_numbered_in_order_and_committed_once() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var open = store.open_change(Write.BEFORE_MEMORY)
    _exclude(open.state, "n1")
    var entries = List[AuditEntry]()
    entries.append(_entry("force"))
    entries.append(_entry("unmark_bad"))
    entries.append(_entry("clear_halt"))
    var done = store.land_many(open^, entries^)
    assert_equal(_seqs(done), "1,2,3")
    assert_equal(_seqs(store.state().audit), "1,2,3")
    assert_equal(fake.commits(), 1)
    assert_equal(len(fake.audit()), 3)
    assert_equal(fake.audit()[2].action, "clear_halt")


# Proves: the audit lines are stamped by the clock of the store, which can be moved.
# Catches: a line stamped by the wall clock where a test (or a coordinator that is given a clock) says another time.
def test_an_entry_is_stamped_by_the_clock_of_the_store() raises:
    var fake = Fake()
    var clock = UnixClock.fixed(AT)
    var store = ops_on_fake(fake, OpsState()).with_unix(clock.copy())
    assert_equal(store.unix_now(), AT)
    _ = _include(store)
    clock.set(AT + 5)
    assert_equal(store.unix_now(), AT + 5)
    _ = _include(store)
    assert_equal(fake.audit()[0].at_unix, AT)
    assert_equal(fake.audit()[1].at_unix, AT + 5)


# Proves: the marks of a service are its own, and a service with none has the default marks.
# Catches: a service that is given another service's marks, or a lookup that fails for a service nothing was set for.
def test_the_marks_of_a_service_are_its_own_or_the_default() raises:
    var state = OpsState()
    var kbf = ServiceOps()
    kbf.last_good = Optional[Version](Version.parse("1.0"))
    _ = state.services.insert("kbf", kbf^)
    var store = ops_on_fake(Fake(), state^)
    assert_equal(store.marks("kbf").last_good.value().as_str(), "1.0")
    assert_true(store.marks("web") == ServiceOps())


# Proves: a host's facts generation is the audit number of the newest committed change that changes what its facts say
# (`set_labels`, `enroll_approve`, `enroll_replace`, `enrollment.auto_approved`, `host_move`) and names it; any other change
# leaves it, and a host no change raised is at the newest audit number when the store was opened, or at 0 for a store given
# the generations a backend keeps; a change that does not commit raises nothing.
# Catches: a generation raised by a change that does not touch the facts (every host would be sent its facts again), one raised
# before the change is committed, or one that goes back.
def test_a_hosts_facts_generation_is_the_number_of_the_newest_change_that_raised_it() raises:
    var fake = Fake()
    var change = Commit()
    change.audit = lines(1, 3)
    fake.commit(change)
    var store = ops_on_fake(fake, OpsState())
    assert_equal(store.facts_generation("n1"), 3)

    var labels = _entry("set_labels")
    labels.node_id = Optional[String]("n1")
    var open = store.open_change(Write.BEFORE_MEMORY)
    _ = store.land(open^, labels^)
    assert_equal(store.facts_generation("n1"), 4)
    assert_equal(store.facts_generation("n2"), 3)

    var excluded = _entry("exclude")
    excluded.node_id = Optional[String]("n2")
    open = store.open_change(Write.BEFORE_MEMORY)
    _ = store.land(open^, excluded^)
    assert_equal(store.facts_generation("n2"), 3)
    assert_equal(store.facts_generation("n1"), 4)

    fake.fail()
    var failing = _entry("host_move")
    failing.node_id = Optional[String]("n1")
    open = store.open_change(Write.BEFORE_MEMORY)
    var refused = False
    try:
        _ = store.land(open^, failing^)
    except why:
        refused = why.kind == OpsError.IO
    assert_true(refused)
    assert_equal(store.facts_generation("n1"), 4)

    var kept = Facts()
    _ = kept.insert("n7", 11)
    var given = ops_on_fake(Fake(), OpsState()).with_facts(Optional[Facts](kept^))
    assert_equal(given.facts_generation("n7"), 11)
    assert_equal(given.facts_generation("n8"), 0)


# Proves: a change another writer makes between a caller's read and its change (the rival-writer hook) is applied once, at the
# start of the next change, under the writers' lock: the change is made on the state with the rival's change in it, and the
# change after it is not interleaved again.
# Catches: a change decided on a state older than the one it is applied to, and a hook that fires on every change.
def test_a_rivals_change_made_between_a_read_and_a_change_is_in_the_state_the_change_is_made_on() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var rival = OpsState()
    _exclude(rival, "n9")
    store.interleave(rival^)
    var open = store.open_change(Write.BEFORE_MEMORY)
    assert_equal(len(open.state.excluded), 1)
    assert_equal(open.state.excluded[0].node_id, "n9")
    _exclude(open.state, "n1")
    _ = store.land(open^, _entry("exclude"))
    assert_equal(len(fake.ops().excluded), 2)
    assert_equal(fake.ops().excluded[0].node_id, "n9")
    _ = _make(store, Write.BEFORE_MEMORY, "exclude", "n2")
    assert_equal(len(fake.ops().excluded), 3)


# Proves: the audit log lists every line the backend holds, oldest first, the audit-only ones among them, and `audit_after`
# only those numbered past its argument; a backend that deleted none has nothing pruned.
# Catches: a log that reads the ring (64 entries) in place of the audit, or a page that includes the number it was asked after.
def test_the_audit_log_lists_every_line_the_backend_holds() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    for _ in range(AUDIT_RING + 6):
        _ = _include(store)
    assert_equal(len(store.state().audit), AUDIT_RING)
    assert_equal(len(store.audit_log()), AUDIT_RING + 6)
    assert_equal(store.audit_log()[0].seq, 1)
    assert_equal(_seqs(store.audit_after(UInt64(AUDIT_RING + 3))), _range(AUDIT_RING + 4, AUDIT_RING + 6))
    assert_false(store.audit_pruned_before())


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
