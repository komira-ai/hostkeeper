# =============================================================================
# test_verdict_store.mojo -- the verdicts the coordinator acknowledged and counted, in memory over a backend.
# =============================================================================
#
# Ports verdict_file_tests.rs, the tests of `VerdictFile` over a backend: no_file_is_no_verdict,
# a_recorded_verdict_is_in_the_file_and_read_back (what the backend holds after a record, as the rows it keeps),
# a_change_that_is_not_written_is_not_kept, a_record_that_changes_nothing_writes_nothing, the_last_verdict_heard_stands,
# a_counted_set_replaces_its_services_and_an_empty_service_leaves_the_file, a_volatile_store_keeps_its_verdicts_in_memory and
# superseding_a_service_with_no_verdict_changes_nothing; and, written for the port, what a decision reads of the rows and what a
# refresh reads (the rows moved on, nothing read afresh, the rows that cannot be read). Not ported:
# the_file_is_beside_the_state_file and a_file_that_cannot_be_read_stops_the_start (the files backend, D5; the text of the file
# is test_types_verdicts.mojo's) and an_ack_is_the_same_in_the_proto (the acks of a heartbeat are the fleet's:
# test_verdict_acks.mojo of hostkeeper_coordinator_fleet).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire import HostId, OrderId, Outcome, UpdateResult, Version

from hostkeeper_coordinator_store.edit import Fresh
from hostkeeper_coordinator_store.errors import VerdictsError
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.verdicts import Counted, Held, Kept
from hostkeeper_coordinator_store.verdict_store import (
    Heard,
    ServiceCounted,
    VerdictFile,
    volatile_verdicts,
)


def _id(text: String) raises -> HostId:
    return HostId.parse(text)


def _report(target: String, outcome: Outcome, order: String = "", order_try: Int = 0) raises -> UpdateResult:
    """A verdict about `target` that ends try `order_try` of `order`, or names no order."""
    var out = UpdateResult(Version.parse(target), outcome)
    if order:
        out.order_id = OrderId.parse(order)
        out.order_try = Optional[UInt64](UInt64(order_try))
    return out^


def _failed(order: String, attempt: Int) raises -> UpdateResult:
    return _report("2.0", Outcome.FAILED, order, attempt)


def _heard(service: String, var last: Optional[UpdateResult]) -> List[Heard]:
    var out = List[Heard]()
    out.append(Heard(service.copy(), last^))
    return out^


def _counted(service: String, id: HostId, var report: UpdateResult) -> List[ServiceCounted]:
    var verdicts = List[Counted]()
    verdicts.append(Counted(id.copy(), report^))
    var out = List[ServiceCounted]()
    out.append(ServiceCounted(service.copy(), verdicts^))
    return out^


def _record_kind(file: VerdictFile[Fake], host: HostId, heard: List[Heard], counted: List[ServiceCounted]) -> Int:
    """The kind of the error a record raises, or -1 when it raises none."""
    try:
        file.record(host, heard, counted)
    except why:
        return Int(why.kind)
    return -1


def _file(fake: Fake) -> VerdictFile[Fake]:
    return VerdictFile[Fake].over(fake.copy(), Held())


# Proves: a store over a backend that holds no verdict holds none and has written nothing.
# Catches: a coordinator that cannot start before its first verdict, or that makes up verdicts.
def test_no_file_is_no_verdict() raises:
    """A store that holds nothing has no standing and no counted verdict."""
    var fake = Fake()
    var file = _file(fake)
    assert_false(Bool(file.standing("kbf", _id("d1"))))
    assert_equal(len(file.counted()), 0)
    assert_equal(fake.commits(), UInt64(0))


# Proves: a recorded verdict is committed to the backend, as the service's standing verdict for the host and as a counted
# verdict, and a store opened on what the backend holds reads both back.
# Catches: a verdict lost or changed on its way to the backend.
def test_a_recorded_verdict_is_in_the_file_and_read_back() raises:
    """A record is committed and read back."""
    var fake = Fake()
    var file = _file(fake)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 2))), _counted("kbf", _id("d1"), _failed("o-1", 2)))
    var held = fake.verdicts()
    assert_equal(len(held.services), 1)
    var kept = held.services.get("kbf").value().copy()
    assert_equal(kept.standing.get("d1").value() == _failed("o-1", 2), True)
    assert_equal(len(kept.counted), 1)
    assert_equal(kept.counted[0].node_id.as_str(), "d1")
    var again = VerdictFile[Fake].over(fake.copy(), held^)
    assert_true(again.standing("kbf", _id("d1")).value() == _failed("o-1", 2))
    var counted = again.counted()
    assert_equal(len(counted), 1)
    assert_equal(counted[0].service, "kbf")
    assert_equal(counted[0].node_id.as_str(), "d1")
    assert_true(counted[0].report == _failed("o-1", 2))


# Proves: when the backend refuses the write the record raises the backend's error, nothing is in memory and nothing in the
# backend; the same record once the backend takes writes lands in both.
# Catches: memory ahead of the backend, so an answer could acknowledge a verdict a crash would lose.
def test_a_change_that_is_not_written_is_not_kept() raises:
    """A refused write changes nothing."""
    var fake = Fake()
    var file = _file(fake)
    fake.refuse(store_failure())
    var kind = _record_kind(file, _id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    assert_equal(kind, Int(VerdictsError.IO))
    assert_false(Bool(file.standing("kbf", _id("d1"))))
    assert_equal(len(fake.verdicts().services), 0)
    fake.heal()
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    assert_true(file.standing("kbf", _id("d1")).value() == _failed("o-1", 1))
    assert_true(fake.verdicts().services.get("kbf").value().standing.get("d1").value() == _failed("o-1", 1))


# Proves: the same verdict and the same counted set again write nothing, so they succeed with every write refused, and a
# heartbeat that says nothing of a service keeps the service's standing verdict; a counted set that differs in its host, its
# report or its length is a change.
# Catches: a write at every heartbeat, or a record that changes nothing failing because the backend does.
def test_a_record_that_changes_nothing_writes_nothing() raises:
    """A record that changes nothing commits nothing."""
    var fake = Fake()
    var file = _file(fake)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), _counted("kbf", _id("d1"), _failed("o-1", 1)))
    var before = fake.commits()
    fake.refuse(store_failure())
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), _counted("kbf", _id("d1"), _failed("o-1", 1)))
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult]()), List[ServiceCounted]())
    file.record(_id("d2"), _heard("kbf", Optional[UpdateResult]()), List[ServiceCounted]())
    assert_equal(fake.commits(), before)
    assert_true(file.standing("kbf", _id("d1")).value() == _failed("o-1", 1))
    var differs = List[List[ServiceCounted]]()
    differs.append(_counted("kbf", _id("d2"), _failed("o-1", 1)))
    differs.append(_counted("kbf", _id("d1"), _failed("o-1", 2)))
    var empty = List[ServiceCounted]()
    empty.append(ServiceCounted(String("kbf"), List[Counted]()))
    differs.append(empty^)
    for i in range(len(differs)):
        assert_equal(_record_kind(file, _id("d1"), List[Heard](), differs[i]), Int(VerdictsError.IO))


# Proves: the verdict heard last replaces the standing one; one with no order id or no try ends it; a verdict flagged as
# standing for nothing (a clear_record's, a force's) is skipped; another host's or service's verdict is its own.
# Catches: a verdict heard standing after the next one is heard, or one that cannot be acknowledged standing for a host.
def test_the_last_verdict_heard_stands() raises:
    """The last verdict heard stands."""
    var file = _file(Fake())
    var first = List[Heard]()
    first.append(Heard(String("kbf"), Optional[UpdateResult](_failed("o-1", 1))))
    first.append(Heard(String("other"), Optional[UpdateResult](_failed("o-7", 1))))
    file.record(_id("d1"), first^, List[ServiceCounted]())
    file.record(_id("d2"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    var succeeded = _report("2.0", Outcome.SUCCEEDED, "o-2", 1)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](succeeded.copy())), List[ServiceCounted]())
    assert_true(file.standing("kbf", _id("d1")).value() == succeeded)
    assert_true(file.standing("kbf", _id("d2")).value() == _failed("o-1", 1))
    assert_true(file.standing("other", _id("d1")).value() == _failed("o-7", 1))
    var no_try = _failed("o-3", 1)
    no_try.order_try = Optional[UInt64]()
    var no_id = _report("2.0", Outcome.FAILED)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](no_try^)), List[ServiceCounted]())
    file.record(_id("d2"), _heard("kbf", Optional[UpdateResult](no_id^)), List[ServiceCounted]())
    assert_false(Bool(file.standing("kbf", _id("d1"))))
    assert_false(Bool(file.standing("kbf", _id("d2"))))
    assert_true(file.standing("other", _id("d1")).value() == _failed("o-7", 1))
    var flagged = List[Heard]()
    flagged.append(Heard(String("kbf"), Optional[UpdateResult](_failed("repair-4", 1)), True))
    file.record(_id("d3"), flagged^, List[ServiceCounted]())
    assert_false(Bool(file.standing("kbf", _id("d3"))))


# Proves: the counted set given for a service replaces that service's alone, and a service with nothing left holds no entry.
# Catches: a counted set kept for a service after it was emptied, or one service's set replacing another's.
def test_a_counted_set_replaces_its_services_and_an_empty_service_leaves_the_file() raises:
    """A counted set replaces its own service's."""
    var fake = Fake()
    var file = _file(fake)
    var both = _counted("kbf", _id("d1"), _failed("o-1", 1))
    both.append(_counted("other", _id("d2"), _failed("o-2", 1))[0].copy())
    file.record(_id("d1"), List[Heard](), both^)
    var emptied = List[ServiceCounted]()
    emptied.append(ServiceCounted(String("kbf"), List[Counted]()))
    file.record(_id("d1"), List[Heard](), emptied^)
    var counted = file.counted()
    assert_equal(len(counted), 1)
    assert_equal(counted[0].service, "other")
    assert_equal(counted[0].node_id.as_str(), "d2")
    var other_emptied = List[ServiceCounted]()
    other_emptied.append(ServiceCounted(String("other"), List[Counted]()))
    file.record(_id("d1"), List[Heard](), other_emptied^)
    assert_equal(len(fake.verdicts().services), 0)


# Proves: a store over a fresh fake backend takes every change in memory.
# Catches: a coordinator without a state file that refuses to answer.
def test_a_volatile_store_keeps_its_verdicts_in_memory() raises:
    """A volatile store keeps what it is given."""
    var file = volatile_verdicts()
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), _counted("kbf", _id("d1"), _failed("o-1", 1)))
    assert_true(file.standing("kbf", _id("d1")).value() == _failed("o-1", 1))
    assert_equal(len(file.counted()), 1)


# Proves: superseding the verdict of a service the store holds none for succeeds and changes nothing; superseding one that
# stands forgets it, and a supersede the backend refuses leaves it standing.
# Catches: a supersede that fails, or makes a verdict up, for a service it never acknowledged; one forgotten in memory only.
def test_superseding_a_service_with_no_verdict_changes_nothing() raises:
    """A supersede forgets what stands and nothing else."""
    var fake = Fake()
    var file = _file(fake)
    file.supersede("web", _id("s1"))
    assert_false(Bool(file.standing("web", _id("s1"))))
    assert_equal(len(file.counted()), 0)
    file.record(_id("s1"), _heard("web", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    fake.refuse(store_failure())
    var refused = False
    try:
        file.supersede("web", _id("s1"))
    except:
        refused = True
    assert_true(refused)
    assert_true(Bool(file.standing("web", _id("s1"))))
    fake.heal()
    file.supersede("web", _id("s1"))
    assert_false(Bool(file.standing("web", _id("s1"))))
    assert_equal(len(fake.verdicts().services), 0)


# Proves: a store takes the verdicts a decision read afresh into memory, and a copy of its memory is what it held; a refresh
# that reads nothing afresh keeps memory as it is.
# Catches: a decision that leaves memory behind the rows it read, a copy that is not a snapshot, and a refresh that empties
# memory when the backend read nothing afresh.
def test_a_decision_takes_verdicts_into_memory_and_a_copy_puts_them_back() raises:
    """take_decided and copy move the whole state."""
    var fake = Fake()
    var file = _file(fake)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    var snapshot = file.copy()
    file.take_decided(Held())
    assert_false(Bool(file.standing("kbf", _id("d1"))))
    file.take_decided(snapshot^)
    assert_true(Bool(file.standing("kbf", _id("d1"))))
    file.refresh()
    assert_true(Bool(file.standing("kbf", _id("d1"))))


# Proves: a refresh over rows another coordinator moved on takes them into memory whole: the verdict they hold stands and the
# one only memory held is gone.
# Catches: a refresh that does not read the backend again, or that merges the rows into memory instead of taking them.
def test_a_refresh_takes_the_verdicts_the_rows_moved_on_to() raises:
    """refresh replaces memory with the verdicts the backend read afresh."""
    var fake = Fake()
    var file = _file(fake)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    var rows = Held()
    var kept = Kept()
    _ = kept.standing.insert("d2", _failed("o-2", 1))
    _ = rows.services.insert("kbf", kept^)
    var fresh = Fresh()
    fresh.verdicts = Optional[Held](rows^)
    fake.hold_edits(fresh^, Optional[UInt64]())
    file.refresh()
    assert_false(Bool(file.standing("kbf", _id("d1"))))
    var standing = file.standing("kbf", _id("d2"))
    assert_true(Bool(standing))
    assert_true(standing.value() == _failed("o-2", 1))


# Proves: a refresh the backend cannot answer keeps memory as it was (the next refresh or change reads the rows again).
# Catches: a refresh that clears memory, or takes in a half-read state, when the read fails.
def test_a_refresh_the_backend_cannot_read_keeps_memory() raises:
    """refresh leaves memory untouched when the backend's read fails."""
    var fake = Fake()
    var file = _file(fake)
    file.record(_id("d1"), _heard("kbf", Optional[UpdateResult](_failed("o-1", 1))), List[ServiceCounted]())
    var fresh = Fresh()
    fresh.verdicts = Optional[Held](Held())
    fake.hold_edits(fresh^, Optional[UInt64]())
    fake.refuse_reads(store_failure())
    file.refresh()
    var standing = file.standing("kbf", _id("d1"))
    assert_true(Bool(standing))
    assert_true(standing.value() == _failed("o-1", 1))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
