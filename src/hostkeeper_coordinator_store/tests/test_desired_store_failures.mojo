# =============================================================================
# test_desired_store_failures.mojo -- the desired-state store over a backend that refuses, and over rows read afresh.
# =============================================================================
#
# Written for the port, beside test_desired_store.mojo: the Rust store's own cases (`a_state_that_cannot_be_written_is_not_set`)
# are ported there; these are the failures the Postgres store makes the store meet: a read that fails, an edit that cannot be begun,
# a write refused in the words a caller shows an operator, a directory that could not be synced, and an edit that read the rows
# afresh. Each test says what it proves and what it catches.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.desired import Desired, Held as DesiredHeld
from hostkeeper_coordinator_store.desired_store import DesiredStore, KeepAll
from hostkeeper_coordinator_store.edit import Fresh
from hostkeeper_coordinator_store.errors import IoError, StoreError
from hostkeeper_coordinator_store.errors_backend import BackendError
from hostkeeper_coordinator_store.fake import Fake, store_failure
from hostkeeper_coordinator_store.registry import Digest
from hostkeeper_coordinator_store.releases import Release as Kept
from hostkeeper_coordinator_store.write_record import WriteAsk, WriteError, WriteId


def _desired(version: String) raises -> Desired:
    return Desired.parse(String('{"version":"') + version + '","min_up":{"storage":1,"frontend":1}}')


# Proves: a store cannot be opened on a backend whose read fails: the refusal is the store's error with the backend's words.
# Catches: a store opened empty over a database it could not read, which would then write its empty state over the real one.
def test_a_store_is_not_opened_on_a_backend_that_cannot_be_read() raises:
    var fake = Fake()
    fake.refuse_reads(store_failure())
    var kind = UInt8(255)
    var text = String()
    try:
        _ = DesiredStore[Fake].open(fake.copy())
    except why:
        kind = why.kind
        text = String(why)
    assert_equal(kind, StoreError.IO)
    assert_equal(text, "fake: the fake refuses this commit")


# Proves: a write whose edit cannot be begun is refused with the backend's error and changes nothing, and the lock it took is let go.
# Catches: a state set in memory that no database holds, and a lock left held by the refusal.
def test_a_write_whose_edit_cannot_be_begun_is_refused_and_changes_nothing() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    fake.refuse_begin(store_failure())
    var kind = UInt8(255)
    var desired = _desired("1.0")
    try:
        store.set(String("kbf"), desired^)
    except why:
        kind = why.kind
    assert_equal(kind, StoreError.IO)
    assert_false(Bool(store.get("kbf")))
    fake.heal()
    store.set(String("kbf"), _desired("2.0"))
    assert_equal(store.get("kbf").value().version.as_str(), "2.0")


# Proves: a write refused by the store as it is told to a caller who asked for a generation is the refusal of the kind `STORE` of `WriteError`,
# in the words of the store's own error, and changes nothing.
# Catches: a refusal that a caller reads as a generation conflict, and a state kept after it.
def test_a_write_refused_by_the_backend_is_the_stores_error_in_its_own_words() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    fake.fail()
    var kind = UInt8(255)
    var text = String()
    var desired = _desired("1.0")
    var ask = WriteAsk(Optional[UInt64](), Optional[WriteId]())
    try:
        _ = store.record_as(String("kbf"), desired^, KeepAll(), ask, Optional[Kept]())
    except why:
        kind = why.kind
        text = String(why)
    assert_equal(kind, WriteError.STORE)
    assert_equal(text, "fake: the fake refuses this commit")
    assert_false(Bool(store.get("kbf")))
    assert_true(WriteError.of_store(StoreError.io(String("p"), IoError.other(String("x")))) != WriteError.unrecorded())


# Proves: a write that is refused because the directory could not be synced after the file was written has landed, so memory
# takes it, and the refusal is still raised for the caller to say so.
# Catches: a state that is in the file and not in memory, which the next write would then overwrite.
def test_a_write_whose_directory_could_not_be_synced_is_in_memory_and_still_refused() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    fake.refuse(BackendError.of_desired(StoreError.not_synced(String("d"), IoError.other(String("no sync")))))
    var kind = UInt8(255)
    var desired = _desired("1.0")
    try:
        store.set(String("kbf"), desired^)
    except why:
        kind = why.kind
    assert_equal(kind, StoreError.NOT_SYNCED)
    assert_equal(store.get("kbf").value().version.as_str(), "1.0")


# Proves: a release kept beside a version is kept in the service's book under it and read back by service and version, and the
# versions kept are listed for the services' state and for the others asked about.
# Catches: a release lost when the version is set, so a force could not name what it forces.
def test_a_release_kept_with_a_write_is_read_back_by_its_version() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    var release = Kept.new(parse_document("{}"), Optional[Digest]())
    var desired = _desired("1.0")
    var ask = WriteAsk(Optional[UInt64](), Optional[WriteId]())
    _ = store.record_as(String("kbf"), desired^, KeepAll(), ask, Optional[Kept](release^))
    assert_true(Bool(store.release("kbf", "1.0")))
    assert_false(Bool(store.release("kbf", "2.0")))
    assert_false(Bool(store.release("other", "1.0")))
    assert_true(KeepAll().keeps(Version.parse("1.0")))


# Proves: an edit that read the desired rows afresh is the state a write is made on: the rows another coordinator wrote are in
# memory after the write, beside this one's.
# Catches: a write made on a copy older than the rows, which would erase the other coordinator's service.
def test_a_write_is_made_on_the_rows_the_edit_read_afresh() raises:
    var fake = Fake()
    var store = DesiredStore[Fake].open(fake.copy())
    var rival = DesiredHeld()
    _ = rival.desired.insert(String("other"), _desired("9.0"))
    var fresh = Fresh()
    fresh.desired = Optional[DesiredHeld](rival^)
    fake.hold_edits(fresh^, Optional[UInt64]())
    store.set(String("kbf"), _desired("1.0"))
    assert_equal(store.get("other").value().version.as_str(), "9.0")
    assert_equal(store.get("kbf").value().version.as_str(), "1.0")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
