# =============================================================================
# test_installed.mojo -- the `installed` key and the tombstone fields of placed.json, read across a
# release boundary in both directions (AGENTS.md B8).
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/installed.rs (the_previous_reader_keeps_installed,
# a_record_without_the_key_reads_and_writes_as_before, an_installed_entry_keeps_the_keys_of_a_newer_writer,
# a_bad_service_key_is_refused_and_any_installer_name_is_kept, installer_of_reads_the_recorded_installer,
# a_repository_entry_crosses_the_release_boundary_in_both_directions,
# a_macos_pkg_entry_crosses_the_release_boundary_in_both_directions) and of crates/hostkeeper-placed/tests/tombstone.rs
# (placed_json_with_a_tombstone_is_read_by_the_previous_release_reader).
#
# The previous release's reader is a serde type in Rust (`PreviousRecord`: its schema, a `paths` map it writes empty when
# absent, its tombstones and entries as maps, and every other key kept). Here it is `_previous_rewrite`: the record
# read as JSON, a `paths` member of `{}` added when there is none, and written compact: what that type reads and writes.
# `PreviousEntry` (an entry that knows no `created_dirs`) is the identity on an entry, since it keeps every key it does
# not know. No fixture file is read.
# =============================================================================

from json import JsonValue, parse_json_value
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.rig import World, canonical_json, expect_list, json_member, lines, put
from hostkeeper_placed.store import InstalledEntry, PlacedRecord, Tombstone

comptime PLACED = "/var/lib/hostkeeper/placed.json"


def _save(world: World, record: PlacedRecord) raises PlacedError:
    var lock = world.placer().lock()
    world.placer().store().save(record, lock)


def _save_err(world: World, record: PlacedRecord) -> Optional[PlacedError]:
    try:
        _save(world, record)
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _previous_rewrite(written: String) raises -> String:
    """What the release before these keys writes after it reads `written`: every key kept, and its `paths` written empty
    when the record has none."""
    var value = parse_json_value(written)
    if not value.has("paths"):
        value.set_member("paths", JsonValue.empty_object())
    return value.serialize()


def test_the_previous_reader_keeps_installed() raises:
    """Proves a record with `installed` and no `paths` key is read by the previous reader, which writes it back with
    `installed` as it was and `paths` empty, and this release reads that back as saved. Catches an `installed` key the
    previous release drops or refuses."""
    var world = World.new(test_tmpdir(), "installed_previous")
    var record = PlacedRecord()
    record.put_installed("web", InstalledEntry.new("apt"))
    _save(world, record)
    var written = world.placed_text().value()
    assert_equal(json_member(written, "installed"), '{"web":{"installer":"apt"}}')

    var rewritten = _previous_rewrite(written)
    # The previous reader owns a `paths` key this release no longer writes: it writes it empty.
    assert_equal(json_member(rewritten, "installed"), json_member(written, "installed"))
    assert_equal(json_member(rewritten, "paths"), "{}")
    put(world.host(PLACED), rewritten)
    var read = world.record()
    assert_true(read.installed_entry("web").value() == record.installed_entry("web").value())
    expect_list(read.tombstone_services(), List[String]())


def test_a_record_without_the_key_reads_and_writes_as_before() raises:
    """Proves a record the previous release wrote has no `installed` key and reads as an empty map, and a record with none
    is written without it. Catches an `installed: {}` written into a record that has no entry."""
    var world = World.new(test_tmpdir(), "installed_absent")
    var fixture = '{"schema":1,"paths":{},"uninstalling":{"x":{}}}'
    put(world.host(PLACED), fixture)
    var read = world.record()
    assert_equal(len(read.installed_services()), 0)
    _save(world, read)
    var written = world.placed_text().value()
    assert_equal(canonical_json(written), canonical_json(fixture))
    assert_false('"installed"' in written)


def test_an_installed_entry_keeps_the_keys_of_a_newer_writer() raises:
    """Proves a key a newer writer put in an installed entry is kept on rewrite. Catches an entry type that drops what it does
    not know."""
    var world = World.new(test_tmpdir(), "installed_extra")
    put(world.host(PLACED), '{"schema":1,"installed":{"web":{"installer":"apt","n":3}}}')
    _save(world, world.record())
    assert_equal(
        json_member(json_member(world.placed_text().value(), "installed"), "web"),
        '{"installer":"apt","n":3}',
    )


def test_a_bad_service_key_is_refused_and_any_installer_name_is_kept() raises:
    """Proves a service key that is no service name is Corrupt on save and on load, and an installer name a newer writer
    used, whatever its spelling, is kept as written. Catches a validation of the installer's name, which would make the
    record of a newer writer unreadable."""
    var world = World.new(test_tmpdir(), "installed_invalid")
    var long = String()
    for _ in range(33):
        long += "a"
    var installers = lines("", "Apt", "a_pt", "a pt", long)
    for i in range(len(installers)):
        var record = PlacedRecord()
        record.put_installed("web", InstalledEntry.new(installers[i]))
        _save(world, record)
        assert_equal(world.record().installer_of("web").value(), installers[i])

    var bad = PlacedRecord()
    bad.put_installed("bad name", InstalledEntry.new("apt"))
    var refused = _save_err(world, bad)
    assert_true(Bool(refused))
    assert_equal(refused.value().kind, PlacedError.CORRUPT)
    put(world.host(PLACED), '{"schema":1,"installed":{"bad name":{"installer":"apt"}}}')
    var failed = Optional[PlacedError]()
    try:
        _ = world.placer().store().load()
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.CORRUPT)


def test_installer_of_reads_the_recorded_installer() raises:
    """Proves the installer of a service is the one recorded and none for a service without an entry. Catches an installer
    invented for a service with none."""
    var record = PlacedRecord()
    assert_false(Bool(record.installer_of("web")))
    record.put_installed("web", InstalledEntry.new("apt"))
    assert_equal(record.installer_of("web").value(), "apt")
    assert_false(Bool(record.installer_of("api")))


def test_a_repository_entry_crosses_the_release_boundary_in_both_directions() raises:
    """Proves a repository package's entry with every key it can hold is written under those keys, read by the previous
    reader, which writes it back as it was, and read back by this release as saved; an entry of the installer alone is written
    without the other keys. Catches a key written under another name, written when empty, or lost on the previous
    release's rewrite."""
    var world = World.new(test_tmpdir(), "installed_package")
    var entry = InstalledEntry.new("apt")
    entry.package = Optional[String]("web")
    entry.version = Optional[String]("1:1.4.0-1")
    entry.repository = Optional[String]("main")
    entry.add_link("/etc/systemd/system/multi-user.target.wants/web.service")
    entry.pending = True
    var record = PlacedRecord()
    record.put_installed("web", entry^)
    record.put_installed("api", InstalledEntry.new("apt"))
    _save(world, record)
    var written = world.placed_text().value()
    assert_equal(
        json_member(written, "installed"),
        '{"api":{"installer":"apt"},"web":{"installer":"apt","links":["/etc/systemd/system/multi-user.target.wants/web.service"],'
        + '"package":"web","pending":true,"repository":"main","version":"1:1.4.0-1"}}',
    )

    put(world.host(PLACED), _previous_rewrite(written))
    var read = world.record()
    assert_true(read.installed_entry("web").value() == record.installed_entry("web").value())
    assert_true(read.installed_entry("api").value() == record.installed_entry("api").value())


def test_a_macos_pkg_entry_crosses_the_release_boundary_in_both_directions() raises:
    """Proves `created_dirs` of a macos-pkg entry is written under that key and only when set, kept when the release before
    the key rewrites the entry, and read back by this release as saved, and an entry that release wrote, which has no such
    key, reads as one that created no directory. Catches a key written under another name, written when empty, or lost."""
    var world = World.new(test_tmpdir(), "installed_macos_pkg")
    var entry = InstalledEntry.new("macos-pkg")
    entry.package = Optional[String]("dev.hostkeeper.hello")
    entry.version = Optional[String]("1.2.3")
    entry.add_created_dir("/Library/Application Support/hello")
    entry.add_created_dir("/Library/Application Support/hello/bin")
    var record = PlacedRecord()
    record.put_installed("hello", entry^)
    _save(world, record)
    var written = world.placed_text().value()
    var saved = (
        '{"created_dirs":["/Library/Application Support/hello","/Library/Application Support/hello/bin"],'
        + '"installer":"macos-pkg","package":"dev.hostkeeper.hello","version":"1.2.3"}'
    )
    assert_equal(json_member(written, "installed"), '{"hello":' + saved + "}")

    # The release before the key keeps it, whatever it writes around it.
    put(world.host(PLACED), _previous_rewrite(written))
    assert_true(world.record().installed_entry("hello").value() == record.installed_entry("hello").value())

    # An entry that release wrote has no `created_dirs`: this release reads none.
    put(
        world.host(PLACED),
        '{"schema":1,"installed":{"hello":{"installer":"macos-pkg","package":"dev.hostkeeper.hello","version":"1.2.2","pending":true}}}',
    )
    var older = world.record().installed_entry("hello").value().copy()
    expect_list(older.created_dirs, List[String]())
    assert_true(older.pending)
    assert_equal(older.version.value(), "1.2.2")


def test_placed_json_with_a_tombstone_is_read_by_the_previous_release_reader() raises:
    """Proves tombstones with `hook_done` and `halted` written by this release are read by the previous reader as tombstones,
    kept when it rewrites the record, and read back as written, and a tombstone the previous release wrote (`{}`) reads as an
    uninstall that has not run its hook and is not halted and is written back as `{}`. Catches a tombstone field that a reader
    of the release before refuses, drops, or that this release misreads."""
    var world = World.new(test_tmpdir(), "tombstone_previous_reader")
    var record = PlacedRecord()
    record.put_tombstone("web", Tombstone(True, False))
    record.put_tombstone("api", Tombstone(False, True))
    record.put_tombstone("db", Tombstone())
    _save(world, record)
    var written = world.placed_text().value()
    assert_equal(
        json_member(written, "uninstalling"),
        '{"api":{"halted":true},"db":{},"web":{"hook_done":true}}',
    )

    # The previous release reads every tombstone and writes the record back with every key.
    var rewritten = _previous_rewrite(written)
    assert_equal(json_member(rewritten, "uninstalling"), json_member(written, "uninstalling"))
    assert_equal(json_member(rewritten, "paths"), "{}")
    put(world.host(PLACED), rewritten)
    var read = world.record()
    expect_list(read.tombstone_services(), lines("api", "db", "web"))
    assert_true(read.tombstone("web").value() == Tombstone(True, False))
    assert_true(read.tombstone("api").value() == Tombstone(False, True))
    assert_true(read.tombstone("db").value() == Tombstone())

    # What the previous release wrote, read by this one.
    put(world.host(PLACED), '{"schema":1,"paths":{},"uninstalling":{"x":{}}}')
    var older = world.record()
    assert_true(older.tombstone("x").value() == Tombstone(False, False))
    _save(world, older)
    assert_equal(json_member(world.placed_text().value(), "uninstalling"), '{"x":{}}')


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
