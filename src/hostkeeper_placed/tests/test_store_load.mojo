# =============================================================================
# test_store_load.mojo -- how placed.json is read: the keys of another writer kept, the records that
# are refused and left as they are, and the rules the known fields are held to.
# =============================================================================
#
# The port of crates/hostkeeper-placed/tests/store.rs (placed_json_preserves_keys_it_does_not_know,
# the_placed_paths_of_an_earlier_release_are_never_read, a_corrupt_placed_json_is_an_error_and_is_not_rewritten,
# a_record_of_the_wrong_shape_is_corrupt, a_placed_json_of_a_newer_schema_is_refused_and_left_as_it_is,
# a_missing_placed_json_loads_as_the_empty_record, a_record_with_only_a_schema_loads_with_empty_maps,
# a_placed_json_that_is_a_directory_is_an_io_error,
# a_record_that_breaks_the_rules_of_its_fields_is_corrupt_and_left_as_it_is,
# a_record_whose_fields_are_in_their_grammars_loads).
#
# Rust's `serde_json::Value` comparison is `canonical_json` of the rig (objects compared by their members,
# whatever their order). The `why` of a Corrupt error is the library's own text for a text that is not JSON (komira's
# `json`, not serde_json's): those tests assert it is not empty, as the Rust ones do. No fixture file is read.
# =============================================================================

from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed._sys import mkdir
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.fakes import FaultFs
from hostkeeper_placed.rig import World, canonical_json, expect_list, put, lines
from hostkeeper_placed.store import PlacedRecord, SCHEMA, Store

comptime PLACED = "/var/lib/hostkeeper/placed.json"
comptime STATE = "/var/lib/hostkeeper"

def _original() -> String:
    """The record of the Rust test: every kind of key this release does not know."""
    return (
        '{"schema":1,"future_top":{"a":[1,2,3]},'
        + '"paths":{"/etc/x.conf":{"service":"x","version":"1.0.0","kind":"file","state":"placed",'
        + '"link_target":"/var/lib/hostkeeper/packages/x/current/files/x.conf","future_entry":"kept"}},'
        + '"reload_pending":true,"uninstalling":{"y":{"future_tombstone":7}},'
        + '"installed":{"web":{"installer":"apt","future_installed":[1]}}}'
    )


def _write_placed(world: World, text: String) raises:
    put(world.host(PLACED), text)


def _load_err(world: World) -> Optional[PlacedError]:
    """The error a load of the world's placed.json fails with; none when it loads."""
    try:
        _ = world.placer().store().load()
    except e:
        return Optional[PlacedError](e.copy())
    return None


def _resave(world: World, record: PlacedRecord) raises:
    """Saves `record` into the world's state directory under the lock."""
    var lock = world.placer().lock()
    world.placer().store().save(record, lock)


def test_placed_json_preserves_keys_it_does_not_know() raises:
    """Proves the keys of a newer writer at the top level, in an installed entry and in a tombstone, and the `paths` and
    `reload_pending` keys of an earlier release, are written back as they were. Catches a record type that drops them when
    the record is written again, which a rollback to the earlier release needs (AGENTS.md B8)."""
    var world = World.new(test_tmpdir(), "load_unknown")
    _write_placed(world, _original())
    var record = world.placer().store().load()
    _resave(world, record)
    assert_equal(canonical_json(world.placed_text().value()), canonical_json(_original()))


def test_the_placed_paths_of_an_earlier_release_are_never_read() raises:
    """Proves whatever shape the `paths` key has, even one the earlier release would refuse, the record loads and the key is
    written back as it was. Catches a record that reads the `paths` of an earlier release as something it must parse."""
    var world = World.new(test_tmpdir(), "load_old_paths")
    var shapes = lines("[]", '{"/a":{"service":"x"}}', '"text"')
    for i in range(len(shapes)):
        var original = '{"schema":1,"paths":' + shapes[i] + ',"uninstalling":{}}'
        _write_placed(world, original)
        var record = world.placer().store().load()
        assert_equal(len(record.installed_services()), 0)
        assert_equal(len(record.tombstone_services()), 0)
        _resave(world, record)
        assert_equal(canonical_json(world.placed_text().value()), canonical_json(original), shapes[i])


def test_a_corrupt_placed_json_is_an_error_and_is_not_rewritten() raises:
    """Proves a truncated placed.json is Corrupt naming the file with a reason, and its bytes stay. Catches a truncated record
    that loads as an empty one, is rewritten, or names the wrong file."""
    var world = World.new(test_tmpdir(), "load_corrupt")
    var truncated = '{"schema": 1, "installed": {"web": {"installer": '
    _write_placed(world, truncated)
    var failed = _load_err(world)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.CORRUPT)
    assert_equal(failed.value().path, PLACED)
    assert_true(failed.value().why.byte_length() > 0)
    assert_equal(world.placed_text().value(), truncated)
    assert_equal(len(world.writes_text()), 0)


def test_a_record_of_the_wrong_shape_is_corrupt() raises:
    """Proves a record of the right syntax and the wrong shape (no schema, a schema that is not a number, tombstones that are
    not a map, an entry with no installer or with one that is not text) is Corrupt naming placed.json, and left as it is.
    Catches a wrong shape accepted or defaulted."""
    var texts = lines(
        "{}",
        "[]",
        '{"schema": "1"}',
        '{"schema": 1, "uninstalling": []}',
        '{"schema": 1, "installed": {"x": {}}}',
        '{"schema": 1, "installed": {"x": {"installer": 1}}}',
    )
    for i in range(len(texts)):
        var world = World.new(test_tmpdir(), "load_shape_" + String(i))
        _write_placed(world, texts[i])
        var failed = _load_err(world)
        assert_true(Bool(failed), texts[i])
        assert_equal(failed.value().kind, PlacedError.CORRUPT, texts[i])
        assert_equal(failed.value().path, PLACED, texts[i])
        assert_equal(world.placed_text().value(), texts[i])


def test_a_placed_json_of_a_newer_schema_is_refused_and_left_as_it_is() raises:
    """Proves a record of schema 2 is NewerSchema with the exact text and the reason `link_failed`, nothing is written and
    the bytes stay. Catches a newer record read as schema 1, downgraded on write, or refused with another error."""
    var world = World.new(test_tmpdir(), "load_newer")
    var text = '{"schema": 2, "uninstalling": {}, "from_the_future": true}'
    _write_placed(world, text)
    var failed = _load_err(world)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.NEWER_SCHEMA)
    assert_equal(failed.value().path, PLACED)
    assert_equal(failed.value().schema, UInt64(2))
    assert_equal(
        String(failed.value()),
        "/var/lib/hostkeeper/placed.json has schema 2; this daemon reads schema 1 and leaves it as it is",
    )
    assert_equal(failed.value().reason(), "link_failed")
    assert_equal(len(world.writes_text()), 0)
    assert_equal(world.placed_text().value(), text)


def test_a_missing_placed_json_loads_as_the_empty_record() raises:
    """Proves a missing placed.json, or a missing state directory, is the empty record of schema 1 and a load creates
    nothing. Catches a missing file that is an error, or a load that creates the file."""
    var world = World.new(test_tmpdir(), "load_absent")
    var record = world.placer().store().load()
    assert_true(record == PlacedRecord())
    assert_equal(record.schema, SCHEMA)
    assert_equal(record.schema, UInt64(1))
    assert_equal(len(record.installed_services()), 0)
    assert_equal(len(record.tombstone_services()), 0)
    assert_false(Bool(world.placed_text()))

    var elsewhere = Store[FaultFs](world.fs, "/no/such/dir").load()
    assert_true(elsewhere == PlacedRecord())


def test_a_record_with_only_a_schema_loads_with_empty_maps() raises:
    """Proves `installed` and `uninstalling` are not required keys. Catches a record of only a schema that is refused."""
    var world = World.new(test_tmpdir(), "load_minimal")
    _write_placed(world, '{"schema": 1}')
    assert_true(world.placer().store().load() == PlacedRecord())


def test_a_placed_json_that_is_a_directory_is_an_io_error() raises:
    """Proves a placed.json that is a directory is an Io error of the read naming the file. Catches a directory treated as
    absent (the empty record) rather than as a failed read."""
    var world = World.new(test_tmpdir(), "load_dir")
    mkdir(world.host(PLACED))
    var failed = _load_err(world)
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.IO)
    assert_equal(failed.value().op, "read")
    assert_equal(failed.value().path, PLACED)


def test_a_record_that_breaks_the_rules_of_its_fields_is_corrupt_and_left_as_it_is() raises:
    """Proves a wrong schema, an installed service and a tombstone that are not service names are Corrupt naming placed.json
    and the rule, and the file is not touched. Catches a load that trusts the known fields of a record that parsed."""
    var texts = lines(
        '{"schema":0}',
        '{"schema":1,"installed":{"a/b":{"installer":"apt"}}}',
        '{"schema":1,"installed":{"":{"installer":"apt"}}}',
        '{"schema":1,"uninstalling":{"a/b":{}}}',
    )
    var fragments = lines(
        "its schema is 0",
        'the installed service "a/b" is not a service name',
        'the installed service "" is not a service name',
        'the tombstone "a/b" is not a service name',
    )
    for i in range(len(texts)):
        var world = World.new(test_tmpdir(), "load_semantic_" + String(i))
        _write_placed(world, texts[i])
        var failed = _load_err(world)
        assert_true(Bool(failed), texts[i])
        assert_equal(failed.value().kind, PlacedError.CORRUPT, texts[i])
        assert_equal(failed.value().path, PLACED, texts[i])
        assert_true(fragments[i] in failed.value().why, failed.value().why)
        assert_equal(world.placed_text().value(), texts[i])
        assert_equal(len(world.writes_text()), 0)


def test_a_record_whose_fields_are_in_their_grammars_loads() raises:
    """Proves a service with `_` and `-` installed, and a tombstone for another, load. Catches a validation that refuses a
    good record."""
    var world = World.new(test_tmpdir(), "load_semantic_ok")
    _write_placed(
        world,
        '{"schema":1,"installed":{"my_svc-2":{"installer":"apt","version":"1.0.0-rc.1+build_5"}},"uninstalling":{"old-one":{}}}',
    )
    var record = world.placer().store().load()
    assert_equal(record.installer_of("my_svc-2").value(), "apt")
    assert_true(Bool(record.tombstone("old-one")))


def test_the_unknown_keys_are_written_in_the_byte_order_of_their_names() raises:
    """Proves the keys of another writer come back sorted by name, after the known fields, whatever order they were read in
    (serde_json's map is ordered by key). Catches extras written in the order they were read, which would make a record
    written twice differ in its bytes."""
    var world = World.new(test_tmpdir(), "load_extra_order")
    _write_placed(world, '{"zeta":1,"schema":1,"alpha":2,"uninstalling":{"y":{"zz":1,"aa":2}},"mid":3}')
    _resave(world, world.placer().store().load())
    assert_equal(
        world.placed_text().value(),
        '{\n  "schema": 1,\n  "uninstalling": {\n    "y": {\n      "aa": 2,\n      "zz": 1\n    }\n  },\n'
        + '  "alpha": 2,\n  "mid": 3,\n  "zeta": 1\n}\n',
    )


def test_the_extra_keys_of_a_record_are_listed_and_read_as_json_text() raises:
    """Proves `extra_keys` lists the keys of another writer in the byte order of their names and `extra_json` gives the
    compact text of a value, none for a key that is not there. Catches an accessor that lists a known key or loses a value."""
    var world = World.new(test_tmpdir(), "load_extra_access")
    _write_placed(world, '{"schema":1,"b":{"x":[1,2]},"a":"text","installed":{"w":{"installer":"apt","n":3}}}')
    var record = world.placer().store().load()
    expect_list(record.extra_keys(), lines("a", "b"))
    assert_equal(record.extra_json("a").value(), '"text"')
    assert_equal(record.extra_json("b").value(), '{"x":[1,2]}')
    assert_false(Bool(record.extra_json("schema")))
    var entry = record.installed_entry("w").value().copy()
    expect_list(entry.extra_keys(), lines("n"))
    assert_equal(entry.extra_json("n").value(), "3")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
