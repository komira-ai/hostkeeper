# =============================================================================
# test_enrollment_ops.mojo -- the enrollment's ops port over the coordinator's operations store, on the store package's in-memory backend.
# =============================================================================
#
# The port of the tests of the enrollment's use of `OpsStore` (`write_entry`, `record_auto_approval`) in crates/hostkeeper-coordinator/src/enrollment, over the
# `Fake` backend in place of the Rust file system that fails.
#
# Differences from the Rust tests, stated:
#   * The audit and the used mark are two changes here (enrollment_ops.mojo says why), so the tests of them are separate.
#   * Two stores over one `Fake` do not see each other's commits in memory (a begin of the fake reads nothing afresh), so the sharing between a `CoreOps` and the
#     store of the api is a property of the Postgres backend and is not tested here; copies of one `CoreOps` are.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_enrollment.ops import OpsError
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, ops_on_fake
from hostkeeper_coordinator_store.unix_clock import UnixClock
from hostkeeper_config.platform import Platform
from hostkeeper_enrollment.names import KeyHash
from hostkeeper_enrollment.testing import host_id

from hostkeeper_coordinator.enrollment_ops import CoreOps, core_ops


def _record(host: String) -> InventoryRecord:
    """A storage record of `host`, free."""
    var macs = List[String]()
    macs.append("aa:bb:cc:dd:ee:01")
    return InventoryRecord(
        host, "storage", "", macs^, "", "", "", "operator", 1000, 0, Optional[RecordUse](), Optional[Platform]()
    )


def _request(text: String) -> KeyHash:
    """The id of a request of a key named `text`."""
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    return KeyHash.of_spki(Span(bytes))


def _rig(records: List[InventoryRecord]) -> CoreOps[Fake]:
    """The port over a store that holds `records` as its inventory, its lines stamped by a clock the port sets."""
    var state = OpsState()
    state.inventory = records.copy()
    var stamp = UnixClock.fixed(0)
    var store = ops_on_fake(Fake.holding(state.copy()), state.copy()).with_unix(stamp.copy())
    return CoreOps[Fake](store^, stamp)


def _rig_on(fake: Fake, stamp: UnixClock) -> CoreOps[Fake]:
    var store = ops_on_fake(fake, OpsState()).with_unix(stamp.copy())
    return CoreOps[Fake](store^, stamp)


# Proves: an entry written through the port comes back numbered from 1, the next from 2, and `audited` reads them back in order with their actions; each line the
# backend committed carries the time the entry was written at, not the clock's own.
# Catches: an entry stamped by a clock that the enrollment does not control, and entries read back out of order.
def test_an_entry_is_numbered_stamped_with_the_time_given_and_read_back_in_order() raises:
    var fake = Fake()
    var ops = _rig_on(fake, UnixClock.fixed(7))
    var first = ops.audit(AuditEntry.new("coordinator", "enroll_requested"), 1234)
    var second = ops.audit(AuditEntry.new("alice", "enroll_approve"), 1300)
    assert_equal(first.seq, 1)
    assert_equal(second.seq, 2)
    var read = ops.audited()
    assert_equal(len(read), 2)
    assert_equal(read[0].action, "enroll_requested")
    assert_equal(read[0].by, "coordinator")
    assert_equal(read[1].action, "enroll_approve")
    assert_equal(read[1].by, "alice")
    var lines = fake.audit()
    assert_equal(len(lines), 2)
    assert_equal(lines[0].at_unix, 1234)
    assert_equal(lines[1].at_unix, 1300)


# Proves: the fields of an entry (the node and the reason) reach the backend's audit and come back from `audited`.
# Catches: a port that writes only the action and the name.
def test_the_node_and_the_reason_of_an_entry_are_kept() raises:
    var fake = Fake()
    var ops = _rig_on(fake, UnixClock.fixed(0))
    var entry = AuditEntry.new("coordinator", "request_expired")
    entry.node_id = Optional[String]("s1")
    entry.reason = Optional[String]("no operator approved it")
    _ = ops.audit(entry, 5)
    var read = ops.audited()
    assert_equal(len(read), 1)
    assert_equal(read[0].node_id.value(), "s1")
    assert_equal(read[0].reason.value(), "no operator approved it")


# Proves: copies of a port are one port: an entry written through a copy is read through the original, and is numbered after the entries of both.
# Catches: a copy that holds a store of its own, which the enrollment's copies (the rpc and the operator service) would each fill separately.
def test_copies_of_a_port_write_to_one_store() raises:
    var fake = Fake()
    var ops = _rig_on(fake, UnixClock.fixed(0))
    var other = ops.copy()
    _ = ops.audit(AuditEntry.new("coordinator", "a"), 1)
    var second = other.audit(AuditEntry.new("coordinator", "b"), 2)
    assert_equal(second.seq, 2)
    assert_equal(len(ops.audited()), 2)
    assert_equal(len(other.audited()), 2)


# Proves: a commit the backend refuses raises an `OpsError` whose text is the store's words, writes nothing, and the next entry after the backend heals is
# numbered 1.
# Catches: a failed entry that takes a number or is kept in memory, and an error the enrollment cannot log.
def test_a_refused_entry_raises_writes_nothing_and_takes_no_number() raises:
    var fake = Fake()
    var ops = _rig_on(fake, UnixClock.fixed(0))
    fake.fail()
    var raised = False
    try:
        _ = ops.audit(AuditEntry.new("coordinator", "a"), 1)
    except why:
        raised = True
        assert_true(why.text != "")
    assert_true(raised)
    assert_equal(len(ops.audited()), 0)
    fake.heal()
    var landed = ops.audit(AuditEntry.new("coordinator", "a"), 2)
    assert_equal(landed.seq, 1)


# Proves: `mark_used` marks the free record of the host (true) with the request's id and the time, as the inventory `records` reads it, and the backend holds the
# mark; it marks nothing else: the other record of the inventory stays free.
# Catches: a mark that is made in memory only, one that is made on the wrong record, and one that is lost at a restart (the backend's copy).
def test_mark_used_marks_the_free_record_of_the_host_and_the_backend_holds_it() raises:
    var records = List[InventoryRecord]()
    records.append(_record("s1"))
    records.append(_record("s2"))
    var state = OpsState()
    state.inventory = records.copy()
    var held = Fake.holding(state.copy())
    var stamp = UnixClock.fixed(0)
    var ops = CoreOps[Fake](ops_on_fake(held, state.copy()).with_unix(stamp.copy()), stamp)
    var request = _request("key of s1")
    assert_true(ops.mark_used(host_id("s1"), request, 900))
    var read = ops.records()
    assert_equal(len(read), 2)
    assert_true(Bool(read[0].used))
    assert_equal(read[0].used.value().request_id, request.to_hex())
    assert_equal(read[0].used.value().at_unix, 900)
    assert_false(Bool(read[1].used))
    var stored = held.ops().inventory.copy()
    assert_true(Bool(stored[0].used))
    assert_equal(stored[0].used.value().request_id, request.to_hex())
    assert_false(Bool(stored[1].used))


# Proves: a record that is used already, or that is not in the inventory, is not marked (false): the first mark stays as it was, and no commit is made for the
# call.
# Catches: a second approval that takes over a used record, and a call that writes a commit when it changed nothing.
def test_mark_used_leaves_a_used_or_missing_record_and_commits_nothing() raises:
    var records = List[InventoryRecord]()
    records.append(_record("s1"))
    var state = OpsState()
    state.inventory = records.copy()
    var held = Fake.holding(state.copy())
    var stamp = UnixClock.fixed(0)
    var ops = CoreOps[Fake](ops_on_fake(held, state.copy()).with_unix(stamp.copy()), stamp)
    var first = _request("first")
    assert_true(ops.mark_used(host_id("s1"), first, 10))
    var commits = held.commits()
    assert_false(ops.mark_used(host_id("s1"), _request("second"), 20))
    assert_false(ops.mark_used(host_id("s9"), _request("third"), 30))
    assert_equal(held.commits(), commits)
    var read = ops.records()
    assert_equal(read[0].used.value().request_id, first.to_hex())
    assert_equal(read[0].used.value().at_unix, 10)
    assert_equal(len(ops.audited()), 0)


# Proves: a mark the backend refuses raises and leaves the record free, in memory and in the backend; once the backend heals the same call marks it.
# Catches: a mark that is made in memory before it is written, which a restart would lose and the next approval would not retry.
def test_a_refused_mark_raises_and_leaves_the_record_free() raises:
    var records = List[InventoryRecord]()
    records.append(_record("s1"))
    var state = OpsState()
    state.inventory = records.copy()
    var held = Fake.holding(state.copy())
    var stamp = UnixClock.fixed(0)
    var ops = CoreOps[Fake](ops_on_fake(held, state.copy()).with_unix(stamp.copy()), stamp)
    held.fail()
    var raised = False
    try:
        _ = ops.mark_used(host_id("s1"), _request("k"), 5)
    except why:
        raised = True
        assert_true(why.text != "")
    assert_true(raised)
    assert_false(Bool(ops.records()[0].used))
    assert_false(Bool(held.ops().inventory[0].used))
    held.heal()
    assert_true(ops.mark_used(host_id("s1"), _request("k"), 6))
    assert_true(Bool(ops.records()[0].used))


# Proves: `records` is empty for a store with no inventory and lists the inventory in the order the operator recorded it otherwise.
# Catches: a read of the backend's inventory that sorts or drops records.
def test_records_are_the_inventory_in_its_order() raises:
    var fake = Fake()
    var ops = _rig_on(fake, UnixClock.fixed(0))
    assert_equal(len(ops.records()), 0)
    var records = List[InventoryRecord]()
    records.append(_record("s2"))
    records.append(_record("s1"))
    var listed = _rig(records)
    var read = listed.records()
    assert_equal(len(read), 2)
    assert_equal(read[0].host_id, "s2")
    assert_equal(read[1].host_id, "s1")


# Proves: `core_ops` opens a port over a backend that holds state: it reads the inventory the backend holds, and an entry written through it is committed to that
# backend, stamped with the time the entry was written at.
# Catches: a start that wires the enrollment to a store that does not read or write the database's state.
def test_core_ops_opens_over_the_state_a_backend_holds() raises:
    var records = List[InventoryRecord]()
    records.append(_record("s1"))
    var state = OpsState()
    state.inventory = records^
    var held = Fake.holding(state^)
    var ops = core_ops[Fake](held)
    assert_equal(len(ops.records()), 1)
    assert_equal(ops.records()[0].host_id, "s1")
    _ = ops.audit(AuditEntry.new("coordinator", "enroll_issued"), 4321)
    var lines = held.audit()
    assert_equal(len(lines), 1)
    assert_equal(lines[0].action, "enroll_issued")
    assert_equal(lines[0].at_unix, 4321)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
