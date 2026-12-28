# =============================================================================
# test_store_save.mojo -- how placed.json is written: the order and atomicity of a save, the step
# and path an error names, the lock a save asks for, and what a save refuses before it writes.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/store.rs (placed_json_write_is_temp_fsync_rename,
# a_failed_write_of_a_save_names_its_step_and_path, a_save_into_a_missing_directory_is_an_io_error,
# a_saved_record_has_the_schema_one_shape, the_tombstone_round_trip,
# the_store_names_its_file_and_a_record_its_installers, a_save_is_made_under_the_lock_of_placer_lock,
# a_save_under_the_lock_of_another_state_directory_is_refused) and of
# crates/hostkeeper-placed/tests/save_rules.rs.
#
# A record is an owned value with methods, not a struct of public maps: `put_installed`, `put_tombstone`,
# `installed_entry`, `tombstone` (see the api notes of the step). No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import mkdir_p, remove_tree
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.fs import Fs
from hostkeeper_placed.rig import World, expect_list, json_member, lines, there
from hostkeeper_placed.store import InstalledEntry, PlacedRecord, SCHEMA, Store, TEMPORARY_FILE, Tombstone

comptime PLACED = "/var/lib/hostkeeper/placed.json"
comptime TMP = "/var/lib/hostkeeper/.hk~placed.json~tmp"
comptime STATE = "/var/lib/hostkeeper"


def _entry(version: String) -> InstalledEntry:
    """The entry of a service `web` installed from the repository package `web` at `version`."""
    var entry = InstalledEntry.new("apt")
    entry.package = Optional[String]("web")
    entry.version = Optional[String](version)
    entry.repository = Optional[String]("main")
    return entry^


def _web(version: String) -> PlacedRecord:
    """A record of the one installed service `web`."""
    var record = PlacedRecord()
    record.put_installed("web", _entry(version))
    return record^


def _good() -> PlacedRecord:
    """The record of save_rules.rs: the service `x` installed by apt."""
    var record = PlacedRecord()
    record.put_installed("x", InstalledEntry.new("apt"))
    return record^


def _save_in[F: Fs](world: World, fs: F, dir: String, record: PlacedRecord) raises PlacedError:
    """Saves `record` into the state directory `dir` through `fs`, holding the lock of the world's placed.json for the call,
    as `Store.save()` asks."""
    var lock = world.placer().lock()
    Store[F](fs, dir).save(record, lock)


def _save_err[F: Fs](world: World, fs: F, dir: String, record: PlacedRecord) -> Optional[PlacedError]:
    """The error a save fails with; none when it saves."""
    try:
        _save_in(world, fs, dir, record)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _io_parts(error: Optional[PlacedError]) raises -> String:
    """`<op>|<path>` of an Io error; anything else fails the test."""
    assert_true(Bool(error))
    assert_equal(error.value().kind, PlacedError.IO)
    return error.value().op + "|" + error.value().path


def test_placed_json_write_is_temp_fsync_rename() raises:
    """Proves a save is the temporary file, its fsync, the rename and the fsync of the directory, in that order, and that
    a failure of any write before the rename leaves the old bytes. Catches a save that writes placed.json in place, or in
    another order, or a crash before the rename that changes the old record."""
    var world = World.new(test_tmpdir(), "store_order")
    _save_in(world, world.fs, STATE, PlacedRecord())
    var old = world.placed_text()
    assert_true(Bool(old))
    world.log.clear()

    var new = _web("1.0.0-1")
    _save_in(world, world.fs, STATE, new)
    expect_list(
        world.writes_text(),
        lines(
            'Write("' + TMP + '")',
            'SyncFile("' + TMP + '")',
            'Rename { from: "' + TMP + '", to: "' + PLACED + '" }',
            'SyncDir("' + STATE + '")',
        ),
    )
    assert_true(world.record() == new)
    assert_false(there(world.host(TMP)), "the temporary file was renamed")
    assert_equal(TMP, STATE + "/" + TEMPORARY_FILE)

    # A failure at any write before the rename leaves the old bytes.
    for n in range(1, 4):
        var other = World.new(test_tmpdir(), "store_crash_" + String(n))
        _save_in(other, other.fs, STATE, PlacedRecord())
        var before = other.placed_text()
        var failing = other.failing_at(UInt64(n))
        assert_true(Bool(_save_err(other, failing, STATE, new)), "write " + String(n) + " fails")
        assert_equal(other.placed_text().value(), before.value())


def test_a_failed_write_of_a_save_names_its_step_and_path() raises:
    """Proves each write of a save that fails is an Io error naming its own step and path (write, fsync and rename name the
    temporary file, the last fsync the directory), and that the record is on disk when only the directory fsync failed.
    Catches an error that names the wrong step or path, and a failed directory fsync that is swallowed."""
    var new = _web("1.0.0-1")
    var ops = lines("write", "fsync", "rename", "fsync")
    var paths = lines(TMP, TMP, TMP, STATE)
    for i in range(4):
        var world = World.new(test_tmpdir(), "store_step_" + String(i + 1))
        var failing = world.failing_at(UInt64(i + 1))
        assert_equal(_io_parts(_save_err(world, failing, STATE, new)), ops[i] + "|" + paths[i], "write " + String(i + 1))
    var world = World.new(test_tmpdir(), "store_step_dir")
    var failing = world.failing_at(4)
    assert_true(Bool(_save_err(world, failing, STATE, new)))
    assert_true(world.record() == new)


def test_a_save_into_a_missing_directory_is_an_io_error() raises:
    """Proves a save into a state directory that no longer exists is an Io error of the write of the temporary file. Catches a
    save into a missing directory that reports success or names a wrong path."""
    var world = World.new(test_tmpdir(), "store_missing_dir")
    var lock = world.placer().lock()
    remove_tree(world.host(STATE))
    var failed = Optional[PlacedError]()
    try:
        Store[FaultFs](world.fs, STATE).save(PlacedRecord(), lock)
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_equal(_io_parts(failed), "write|" + TMP)


def test_a_saved_record_has_the_schema_one_shape() raises:
    """Proves a saved file is schema 1 with the key names of the design, ends with a line feed, and writes `installed` only
    when not empty, an entry's optional keys only when set. Catches a saved file whose JSON shape, key names or trailing
    newline differ from the record the design shows."""
    var world = World.new(test_tmpdir(), "store_shape")
    var record = _web("1.0.0-1")
    var web = record.installed_entry("web").value().copy()
    web.add_link("/etc/systemd/system/multi-user.target.wants/web.service")
    record.put_installed("web", web^)
    record.put_installed("lib", InstalledEntry.new("apt"))
    _save_in(world, world.fs, STATE, record)
    var text = world.placed_text().value()
    assert_true(text.endswith("\n"))
    assert_equal(json_member(text, "schema"), "1")
    assert_equal(json_member(text, "uninstalling"), "{}")
    assert_equal(
        json_member(text, "installed"),
        '{"lib":{"installer":"apt"},"web":{"installer":"apt","links":["/etc/systemd/system/multi-user.target.wants/web.service"],'
        + '"package":"web","repository":"main","version":"1.0.0-1"}}',
    )


def test_the_tombstone_round_trip() raises:
    """Proves a tombstone with no field set is written as `{}` and read back equal, with the record around it. Catches a
    tombstone that is lost, or grows keys, on a save and load round trip."""
    var world = World.new(test_tmpdir(), "store_tombstone")
    var record = _web("1.0.0-1")
    record.put_tombstone("x", Tombstone())
    var store = Store[FaultFs](world.fs, STATE)
    _save_in(world, world.fs, STATE, record)
    assert_true(store.load() == record)
    assert_equal(json_member(world.placed_text().value(), "uninstalling"), '{"x":{}}')


def test_the_store_names_its_file_and_a_record_its_installers() raises:
    """Proves `Store.path` is placed.json in the state directory, and a service has the installer its entry spells or none.
    Catches `path` and `installer_of` naming the wrong file or entry."""
    var world = World.new(test_tmpdir(), "store_queries")
    assert_equal(Store[FaultFs](world.fs, STATE).path(), PLACED)
    var record = _web("1.0.0-1")
    assert_equal(record.installer_of("web").value(), "apt")
    assert_false(Bool(record.installer_of("nobody")))
    assert_equal(SCHEMA, UInt64(1))


def test_a_save_is_made_under_the_lock_of_placer_lock() raises:
    """Proves the lock `Placer.lock` returns is the token a save takes, and that with it held a second lock is refused while
    the save still works. Catches a `Store.save()` that needs no lock."""
    var world = World.new(test_tmpdir(), "store_save_lock")
    var placer = world.placer()
    var lock = placer.lock()
    placer.store().save(_web("1.0.0-1"), lock)
    var second = Optional[PlacedError]()
    try:
        _ = placer.lock()
    except e:
        second = Optional[PlacedError](e.copy())
    assert_true(Bool(second))
    assert_equal(second.value().kind, PlacedError.LOCKED)
    assert_equal(world.record().installer_of("web").value(), "apt")
    _ = lock^


def test_a_save_under_the_lock_of_another_state_directory_is_refused() raises:
    """Proves the lock of the world's state directory does not let a record be written into another state directory: the
    save is ForeignLock naming both, with nothing written. Catches a save under the lock of another record."""
    var world = World.new(test_tmpdir(), "store_foreign_lock")
    var lock = world.placer().lock()
    var other = String("/var/lib/other")
    mkdir_p(world.host(other))
    world.log.clear()
    var failed = Optional[PlacedError]()
    try:
        Store[FaultFs](world.fs, other).save(PlacedRecord(), lock)
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.FOREIGN_LOCK)
    assert_equal(failed.value().lock, world.host("/var/lib/hostkeeper/placed.lock"))
    assert_equal(failed.value().record, "/var/lib/other/placed.json")
    assert_equal(len(world.writes_text()), 0)


def _corrupt_save(record: PlacedRecord, name: String) raises -> String:
    """The `why` of the Corrupt error a save of `record` fails with, after a good record was saved first; the old bytes and
    the log are checked as save_rules.rs checks them."""
    var world = World.new(test_tmpdir(), "save_rules_" + name)
    var placer = world.placer()
    var lock = placer.lock()
    placer.store().save(_good(), lock)
    var old = world.placed_text()
    assert_true(Bool(old))
    world.log.clear()
    var failed = Optional[PlacedError]()
    try:
        placer.store().save(record, lock)
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed), name)
    assert_equal(failed.value().kind, PlacedError.CORRUPT, name)
    assert_equal(failed.value().path, PLACED, name)
    assert_equal(len(world.writes_text()), 0, name)
    assert_equal(world.placed_text().value(), old.value(), name)
    assert_true(world.record() == _good(), name)
    return failed.value().why.copy()


def test_save_refuses_a_record_that_breaks_its_rules_before_writing() raises:
    """Proves a schema that is not 1, an installed service that is not a service name and a tombstone for a non-service are
    each Corrupt naming placed.json and the rule, with nothing written and the old bytes as they were. Catches a save that
    writes a record no load would accept."""
    var schema = _good()
    schema.schema = 0
    assert_true("its schema is 0" in _corrupt_save(schema, "schema"))

    var service = _good()
    service.put_installed("bad name", InstalledEntry.new("apt"))
    assert_true('the installed service "bad name" is not a service name' in _corrupt_save(service, "service"))

    var tombstone = _good()
    tombstone.put_tombstone("a/b", Tombstone())
    assert_true('the tombstone "a/b" is not a service name' in _corrupt_save(tombstone, "tombstone"))


def test_the_links_of_an_entry_are_written_sorted_and_once() raises:
    """Proves `add_link` and `add_created_dir` keep a set: sorted, each once, written as arrays in that order. Catches a set
    written in the order of insertion or with a repeat."""
    var world = World.new(test_tmpdir(), "store_sets")
    var entry = InstalledEntry.new("macos-pkg")
    entry.add_link("/b")
    entry.add_link("/a")
    entry.add_link("/b")
    entry.add_created_dir("/z/y")
    entry.add_created_dir("/z")
    entry.add_created_dir("/z")
    var record = PlacedRecord()
    record.put_installed("hello", entry^)
    _save_in(world, world.fs, STATE, record)
    var written = json_member(world.placed_text().value(), "installed")
    assert_equal(written, '{"hello":{"created_dirs":["/z","/z/y"],"installer":"macos-pkg","links":["/a","/b"]}}')
    var again = world.record().installed_entry("hello").value().copy()
    expect_list(again.links, lines("/a", "/b"))
    expect_list(again.created_dirs, lines("/z", "/z/y"))


def test_a_pending_entry_is_written_with_pending_true_only() raises:
    """Proves `pending` is written only when true. Catches a `pending: false` written into every entry, which an earlier
    reader of the record would keep as an unknown key."""
    var world = World.new(test_tmpdir(), "store_pending")
    var entry = InstalledEntry.new("apt")
    var record = PlacedRecord()
    record.put_installed("a", entry.copy())
    entry.pending = True
    record.put_installed("b", entry^)
    _save_in(world, world.fs, STATE, record)
    assert_equal(
        json_member(world.placed_text().value(), "installed"),
        '{"a":{"installer":"apt"},"b":{"installer":"apt","pending":true}}',
    )


def test_a_tombstone_writes_its_fields_only_when_set() raises:
    """Proves `hook_done` and `halted` are each written only when true, in that order. Catches a tombstone of an uninstall
    that has not run its hook that is not `{}`, as the release before these fields wrote it."""
    var world = World.new(test_tmpdir(), "store_tombstone_fields")
    var record = PlacedRecord()
    record.put_tombstone("a", Tombstone(True, False))
    record.put_tombstone("b", Tombstone(False, True))
    record.put_tombstone("c", Tombstone(True, True))
    record.put_tombstone("d", Tombstone())
    _save_in(world, world.fs, STATE, record)
    assert_equal(
        json_member(world.placed_text().value(), "uninstalling"),
        '{"a":{"hook_done":true},"b":{"halted":true},"c":{"halted":true,"hook_done":true},"d":{}}',
    )


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
