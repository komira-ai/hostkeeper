# =============================================================================
# test_remove_tombstone.mojo -- `PlacedRecord.remove_tombstone`, how a finished uninstall drops its mark.
# =============================================================================
#
# New in the Mojo port; the Rust daemon drops the tombstone with `placed.uninstalling.remove(service)` on the public map of the record
# (crates/hostkeeper-daemon/src/uninstall.rs), and the Mojo record is an owned value with methods (see test_store_save.mojo), so the
# removal is a method of its own. Each test holds one rule of it: what it answers, what it leaves in the record, and what a save
# then writes. No fixture file is read.
#
# Tests (both new): remove_tombstone_takes_out_that_service_alone, a_save_after_remove_tombstone_writes_what_is_left.
# Not ported: nothing.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.rig import World, json_member
from hostkeeper_placed.store import InstalledEntry, PlacedRecord, Store, Tombstone

comptime STATE = "/var/lib/hostkeeper"


# Proves removing a service's tombstone answers whether it had one, takes out that service's tombstone alone (the others keep their
# fields and their order, and the installed entries are untouched), and answers false the second time and for a service that never
# had one, leaving the record as it was. Catches a removal that drops a neighbour or the installed entry, that answers true for a
# tombstone that is not there, or that leaves the tombstone in place.
def test_remove_tombstone_takes_out_that_service_alone() raises:
    var record = PlacedRecord()
    record.put_installed("web", InstalledEntry.new("apt"))
    record.put_tombstone("a", Tombstone(True, False))
    record.put_tombstone("b", Tombstone(False, True))
    record.put_tombstone("c", Tombstone())
    assert_true(record.remove_tombstone("b"))
    assert_false(Bool(record.tombstone("b")))
    assert_equal(len(record.tombstone_services()), 2)
    assert_equal(record.tombstone_services()[0], "a")
    assert_equal(record.tombstone_services()[1], "c")
    assert_true(record.tombstone("a").value() == Tombstone(True, False))
    assert_true(record.tombstone("c").value() == Tombstone())
    assert_equal(record.installer_of("web").value(), "apt")

    var kept = record.copy()
    assert_false(record.remove_tombstone("b"))
    assert_false(record.remove_tombstone("nobody"))
    assert_false(record.remove_tombstone("web"))
    assert_true(record == kept)


# Proves a record saved after its last tombstone was removed writes `uninstalling` as `{}` and reads back equal, with its installed
# entry, and that one tombstone removed from two is the one gone from the file. Catches a removal that is only in memory (the key
# stays in the written map), or that corrupts the keys so a saved record does not load back equal.
def test_a_save_after_remove_tombstone_writes_what_is_left() raises:
    var world = World.new(test_tmpdir(), "remove_tombstone_save")
    var record = PlacedRecord()
    record.put_installed("web", InstalledEntry.new("apt"))
    record.put_tombstone("a", Tombstone(True, False))
    record.put_tombstone("b", Tombstone())
    var store = Store[FaultFs](world.fs, STATE)

    assert_true(record.remove_tombstone("a"))
    var placer = world.placer()
    var lock = placer.lock()
    store.save(record, lock)
    assert_equal(json_member(world.placed_text().value(), "uninstalling"), "{\"b\":{}}")
    assert_true(store.load() == record)

    assert_true(record.remove_tombstone("b"))
    store.save(record, lock)
    assert_equal(json_member(world.placed_text().value(), "uninstalling"), "{}")
    assert_equal(json_member(world.placed_text().value(), "installed"), '{"web":{"installer":"apt"}}')
    var loaded = store.load()
    assert_true(loaded == record)
    assert_equal(len(loaded.tombstone_services()), 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
