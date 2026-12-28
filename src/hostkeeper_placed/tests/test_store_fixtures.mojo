# =============================================================================
# test_store_fixtures.mojo -- the record the Rust crate wrote, read by the Mojo build and written back byte for byte.
# =============================================================================
#
# New in the Mojo port (the step's named test: "a placed.json written by Rust is rewritten with its unknown keys kept",
# AGENTS.md B8). The Rust side is crates/hostkeeper-placed/tests/fixtures.rs: `Store::load` and `Store::save` of the same file,
# which holds that the file is what Rust writes. Here the same file is loaded and saved through `Store`, and the bytes
# saved are the bytes of the file, so a record a Rust daemon wrote is rewritten by a Mojo daemon with every key it kept, and
# the reverse.
#
# Files read, staged from //crates/hostkeeper-placed:tests/fixtures/unknown-keys under golden/unknown-keys:
# golden/unknown-keys/placed.json (the folder's README.md says what it holds).
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import read_text
from hostkeeper_placed.rig import World, canonical_json, expect_list, json_member, lines, put
from hostkeeper_placed.store import PlacedRecord, Store

comptime FIXTURE = "golden/unknown-keys/placed.json"
comptime PLACED = "/var/lib/hostkeeper/placed.json"


def _loaded(world: World) raises -> PlacedRecord:
    """The fixture put in the world's state directory as placed.json, and loaded through its store."""
    put(world.host(PLACED), read_text(FIXTURE))
    return world.placer().store().load()


def _rewritten(world: World, record: PlacedRecord) raises -> String:
    """The bytes of placed.json after the record was saved over the fixture, as text."""
    var lock = world.placer().lock()
    world.placer().store().save(record, lock)
    return world.placed_text().value()


def test_a_placed_json_written_by_rust_is_rewritten_with_its_unknown_keys_kept() raises:
    """Proves the placed.json the Rust crate wrote, with unknown keys at the top level, in an entry and in a tombstone, the
    `paths` and `reload_pending` keys of an earlier release, a pending install, links and created directories, is loaded and
    saved again byte for byte. Catches a record that drops, reorders or reformats a key it keeps, or writes pretty JSON in
    another layout than serde_json's."""
    var world = World.new(test_tmpdir(), "fixture_unknown_keys")
    var record = _loaded(world)
    assert_equal(_rewritten(world, record), read_text(FIXTURE))


def test_the_fixture_is_read_into_the_known_fields() raises:
    """Proves what the fixture holds is read into the known fields: the installers, the pending install with its links, the
    macos-pkg entry's directories, the tombstones, and the keys left over are listed and kept as JSON text. Catches a field
    read under the wrong key, or a key kept that is known."""
    var world = World.new(test_tmpdir(), "fixture_fields")
    var record = _loaded(world)
    assert_equal(record.schema, UInt64(1))
    assert_equal(record.installer_of("web").value(), "apt")
    assert_equal(record.installer_of("hello").value(), "macos-pkg")
    expect_list(record.installed_services(), lines("hello", "web"))

    var web = record.installed_entry("web").value().copy()
    assert_equal(web.package.value(), "web")
    assert_equal(web.version.value(), "1:1.4.0-1")
    assert_equal(web.repository.value(), "main")
    assert_true(web.pending)
    expect_list(
        web.links,
        lines(
            "/etc/systemd/system/multi-user.target.wants/web-a.service",
            "/etc/systemd/system/multi-user.target.wants/web.service",
        ),
    )
    expect_list(web.extra_keys(), lines("future_installed"))
    assert_equal(web.extra_json("future_installed").value(), '[1,2.5,"three",false]')

    var hello = record.installed_entry("hello").value().copy()
    assert_false(hello.pending)
    expect_list(
        hello.created_dirs,
        lines("/Library/Application Support/hello", "/Library/Application Support/hello/bin"),
    )

    expect_list(record.tombstone_services(), lines("gone", "old"))
    var gone = record.tombstone("gone").value().copy()
    assert_false(gone.hook_done)
    assert_false(gone.halted)
    expect_list(gone.extra_keys(), List[String]())
    var old = record.tombstone("old").value().copy()
    assert_true(old.hook_done)
    assert_true(old.halted)
    expect_list(old.extra_keys(), lines("future_tombstone", "note"))
    assert_equal(old.extra_json("future_tombstone").value(), "7")
    assert_equal(old.extra_json("note").value(), "null")

    expect_list(record.extra_keys(), lines("future_top", "paths", "reload_pending"))
    assert_equal(record.extra_json("future_top").value(), '{"a":[1,2,3],"b":{},"c":[]}')
    assert_equal(record.extra_json("reload_pending").value(), "true")


def test_a_fixture_record_changed_and_saved_keeps_what_it_did_not_change() raises:
    """Proves a daemon that changes one entry of the Rust-written record and saves it keeps every other key of the file: the
    unknown keys of the changed entry, the other entries, the tombstones and the top level. Catches a save of a changed entry
    that rebuilds the record from its known fields."""
    var world = World.new(test_tmpdir(), "fixture_changed")
    var record = _loaded(world)
    var web = record.installed_entry("web").value().copy()
    web.pending = False
    web.version = Optional[String]("1:1.5.0-1")
    record.put_installed("web", web^)
    var text = _rewritten(world, record)

    var original = read_text(FIXTURE)
    assert_equal(json_member(text, "future_top"), json_member(original, "future_top"))
    assert_equal(json_member(text, "paths"), json_member(original, "paths"))
    assert_equal(json_member(text, "reload_pending"), "true")
    assert_equal(json_member(text, "uninstalling"), json_member(original, "uninstalling"))
    var installed = json_member(text, "installed")
    assert_equal(json_member(installed, "hello"), json_member(json_member(original, "installed"), "hello"))
    var changed = json_member(installed, "web")
    assert_equal(json_member(changed, "version"), '"1:1.5.0-1"')
    assert_equal(json_member(changed, "future_installed"), '[1,2.5,"three",false]')
    assert_false("pending" in changed)


def test_the_fixture_loaded_twice_is_the_same_record() raises:
    """Proves loading the fixture, saving it and loading what was saved gives an equal record. Catches a round trip that
    changes a value the byte comparison would not name."""
    var world = World.new(test_tmpdir(), "fixture_twice")
    var record = _loaded(world)
    _ = _rewritten(world, record)
    assert_true(world.placer().store().load() == record)
    assert_equal(canonical_json(world.placed_text().value()), canonical_json(read_text(FIXTURE)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
