# =============================================================================
# test_shapes.mojo -- the shapes of placed.json that are refused, with the message of each, and the values of the record's
# types: their equality, their lookups and the keys of another writer.
# =============================================================================
#
# New in the Mojo port: the Rust crate reads the record with a serde derive, whose refusals the Rust tests only count; here
# the derive is written out, so each refusal is held with its text (serde's, without the line and column it appends). No
# fixture file is read.
# =============================================================================

from json import JsonValue
from runtime_paths import test_tmpdir
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_placed.archive import ArchiveKind, ArchivePath, TakenAway, TakenLink
from hostkeeper_placed.error import PlacedError
from hostkeeper_placed.rig import World, bytes_of, expect_list, lines, put
from hostkeeper_placed.store import InstalledEntry, PlacedRecord, Tombstone

comptime PLACED = "/var/lib/hostkeeper/placed.json"


def _why(text: String, name: String) raises -> String:
    """The `why` of the Corrupt error a load of `text` fails with."""
    var world = World.new(test_tmpdir(), "shapes_" + name)
    put(world.host(PLACED), text)
    var failed = Optional[PlacedError]()
    try:
        _ = world.placer().store().load()
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed), text)
    assert_equal(failed.value().kind, PlacedError.CORRUPT, text)
    assert_equal(failed.value().path, PLACED, text)
    return failed.value().why.copy()


def test_a_record_of_the_wrong_shape_is_refused_with_serdes_message() raises:
    """Proves each field a record reads has its type refused with the text serde writes: what the value is (null, a boolean, an
    integer, a floating point number, a string, a sequence, a map) and what was wanted. Catches a value of the wrong type read
    as the right one, or a refusal that does not say what was found."""
    var texts = lines(
        "[]",
        "{}",
        '{"schema":"1"}',
        '{"schema":-1}',
        '{"schema":1.5}',
        '{"schema":99999999999999999999}',
        '{"schema":true}',
        '{"schema":null}',
        '{"schema":{}}',
        '{"schema":1,"uninstalling":null}',
        '{"schema":1,"uninstalling":{"x":[]}}',
        '{"schema":1,"uninstalling":{"x":{"hook_done":1}}}',
        '{"schema":1,"uninstalling":{"x":{"halted":null}}}',
        '{"schema":1,"installed":5}',
        '{"schema":1,"installed":{"x":3}}',
        '{"schema":1,"installed":{"x":{"installer":null}}}',
        '{"schema":1,"installed":{"x":{"installer":true}}}',
        '{"schema":1,"installed":{"x":{"installer":{}}}}',
        '{"schema":1,"installed":{"x":{"installer":"a","package":3}}}',
        '{"schema":1,"installed":{"x":{"installer":"a","links":"no"}}}',
        '{"schema":1,"installed":{"x":{"installer":"a","links":[1.5]}}}',
        '{"schema":1,"installed":{"x":{"installer":"a","created_dirs":[[]]}}}',
        '{"schema":1,"installed":{"x":{"installer":"a","pending":"yes"}}}',
    )
    var whys = lines(
        "invalid type: sequence, expected struct PlacedRecord",
        "missing field `schema`",
        'invalid type: string "1", expected u64',
        "invalid value: integer `-1`, expected u64",
        "invalid type: floating point `1.5`, expected u64",
        "invalid type: floating point `99999999999999999999.0`, expected u64",
        "invalid type: boolean `true`, expected u64",
        "invalid type: null, expected u64",
        "invalid type: map, expected u64",
        "invalid type: null, expected a map",
        "invalid type: sequence, expected struct Tombstone",
        "invalid type: integer `1`, expected a boolean",
        "invalid type: null, expected a boolean",
        "invalid type: integer `5`, expected a map",
        "invalid type: integer `3`, expected struct InstalledEntry",
        "invalid type: null, expected a string",
        "invalid type: boolean `true`, expected a string",
        "invalid type: map, expected a string",
        "invalid type: integer `3`, expected a string",
        'invalid type: string "no", expected a sequence',
        "invalid type: floating point `1.5`, expected a string",
        "invalid type: sequence, expected a string",
        'invalid type: string "yes", expected a boolean',
    )
    for i in range(len(texts)):
        assert_equal(_why(texts[i], String(i)), whys[i], texts[i])


def test_a_record_that_is_not_json_or_not_utf8_is_corrupt() raises:
    """Proves text that is not JSON, an empty file and bytes that are not UTF-8 are Corrupt naming placed.json, with a reason.
    Catches an empty or a binary record read as the empty one."""
    assert_true(_why("", "empty").byte_length() > 0)
    assert_true(_why("{", "open").byte_length() > 0)
    var world = World.new(test_tmpdir(), "shapes_binary")
    var bytes = List[UInt8]()
    bytes.append(UInt8(0x7B))
    bytes.append(UInt8(0xFF))
    bytes.append(UInt8(0x7D))
    world.fs.write(PLACED, bytes)
    var failed = Optional[PlacedError]()
    try:
        _ = world.placer().store().load()
    except e:
        failed = Optional[PlacedError](e.copy())
    assert_true(Bool(failed))
    assert_equal(failed.value().kind, PlacedError.CORRUPT)


def test_a_newer_schema_is_only_a_whole_number_above_one() raises:
    """Proves a schema 2 or a very large whole number is NewerSchema whatever else the record holds, and a schema that is a
    negative number or a fraction is not (it is a record of the wrong shape). Catches a schema read as a number it is not."""
    var world = World.new(test_tmpdir(), "shapes_newer")
    for text in lines('{"schema":2,"installed":5}', '{"schema":18446744073709551615}'):
        put(world.host(PLACED), text)
        var failed = Optional[PlacedError]()
        try:
            _ = world.placer().store().load()
        except e:
            failed = Optional[PlacedError](e.copy())
        assert_true(Bool(failed), text)
        assert_equal(failed.value().kind, PlacedError.NEWER_SCHEMA, text)
    put(world.host(PLACED), '{"schema":18446744073709551615}')
    var big = Optional[PlacedError]()
    try:
        _ = world.placer().store().load()
    except e:
        big = Optional[PlacedError](e.copy())
    assert_equal(big.value().schema, UInt64(18446744073709551615))
    assert_true(String(big.value()).startswith("/var/lib/hostkeeper/placed.json has schema 18446744073709551615;"))


def test_what_a_derive_defaults_and_what_it_keeps_is_read_as_serde_does() raises:
    """Proves an optional text that is null is none, the last of a repeated key wins, a repeated link is one, the keys of
    another writer are kept with their values' objects sorted, and a key the derive knows is never among them. Catches a null
    kept as a key, a repeated key kept twice, and a known key listed as another writer's."""
    var world = World.new(test_tmpdir(), "shapes_defaults")
    put(
        world.host(PLACED),
        '{"schema":1,"x":{"b":1,"a":{"z":1,"y":[{"d":1,"c":2}]}},"x":{"k":{"n":2,"m":1}},'
        + '"installed":{"w":{"installer":"apt","package":null,"links":["/b","/a","/b"],"version":"1"}}}',
    )
    var record = world.placer().store().load()
    var entry = record.installed_entry("w").value().copy()
    assert_false(Bool(entry.package))
    expect_list(entry.links, lines("/a", "/b"))
    expect_list(record.extra_keys(), lines("x"))
    assert_equal(record.extra_json("x").value(), '{"k":{"m":1,"n":2}}')
    assert_false(Bool(record.extra_json("installed")))
    assert_false(Bool(record.extra_value("nothing")))
    assert_equal(record.extra_value("x").value().serialize(), '{"k":{"m":1,"n":2}}')


def test_the_keys_of_another_writer_are_set_replaced_and_kept_in_order() raises:
    """Proves `set_extra` puts a key in its place among the others, replaces the value of one that is there, and sorts the
    objects inside the value, and a record with other keys is not equal to one without. Catches keys kept in the order they
    were set."""
    var record = PlacedRecord()
    record.set_extra("m", JsonValue.from_string("one"))
    record.set_extra("a", JsonValue.from_u64(UInt64(1)))
    record.set_extra("z", JsonValue.from_bool(False))
    expect_list(record.extra_keys(), lines("a", "m", "z"))
    record.set_extra("m", JsonValue.from_string("two"))
    expect_list(record.extra_keys(), lines("a", "m", "z"))
    assert_equal(record.extra_json("m").value(), '"two"')
    var object = JsonValue.empty_object()
    object.set_member("b", JsonValue.null())
    object.set_member("a", JsonValue.empty_array())
    record.set_extra("o", object)
    assert_equal(record.extra_json("o").value(), '{"a":[],"b":null}')
    assert_true(record != PlacedRecord())
    var same = record.copy()
    assert_true(same == record)
    same.set_extra("a", JsonValue.from_u64(UInt64(2)))
    assert_true(same != record)


def test_the_values_of_the_record_compare_by_what_they_hold() raises:
    """Proves a tombstone, an entry and a record are equal when every field is and differ when one is, each field of an entry
    counting, a lookup of a service that is not there is none, a service put twice is held once, and the services come back
    in the byte order of their names. Catches an equality that ignores a field."""
    assert_true(Tombstone() == Tombstone(False, False))
    assert_true(Tombstone(True, False) != Tombstone(False, False))
    assert_true(Tombstone(False, True) != Tombstone(False, False))

    var base = InstalledEntry.new("apt")
    assert_true(base == InstalledEntry.new("apt"))
    assert_true(base != InstalledEntry.new("deb"))
    var changed = base.copy()
    changed.package = Optional[String]("p")
    assert_true(changed != base)
    changed = base.copy()
    changed.version = Optional[String]("1")
    assert_true(changed != base)
    changed = base.copy()
    changed.repository = Optional[String]("main")
    assert_true(changed != base)
    changed = base.copy()
    changed.add_link("/l")
    assert_true(changed != base)
    changed = base.copy()
    changed.pending = True
    assert_true(changed != base)
    changed = base.copy()
    changed.add_created_dir("/d")
    assert_true(changed != base)

    var record = PlacedRecord()
    assert_false(Bool(record.installed_entry("x")))
    assert_false(Bool(record.tombstone("x")))
    record.put_installed("b", InstalledEntry.new("apt"))
    record.put_installed("a", InstalledEntry.new("apt"))
    record.put_installed("b", InstalledEntry.new("deb"))
    expect_list(record.installed_services(), lines("a", "b"))
    assert_equal(record.installer_of("b").value(), "deb")
    record.put_tombstone("t", Tombstone())
    record.put_tombstone("t", Tombstone(True, True))
    expect_list(record.tombstone_services(), lines("t"))
    assert_true(record.tombstone("t").value() == Tombstone(True, True))
    var other = PlacedRecord()
    other.schema = 2
    assert_true(other != PlacedRecord())


def test_the_values_of_the_archive_compare_by_what_they_hold() raises:
    """Proves a kind, a path, a taken link and a taken-away report are equal when every field is and differ when one is.
    Catches an equality that ignores a field."""
    assert_true(ArchiveKind.UNIT != ArchiveKind.FILE)
    assert_true(ArchiveKind.FILE != ArchiveKind.WANTS_LINK)
    var path = ArchivePath("/a", ArchiveKind.UNIT, Optional[String]("/t"))
    assert_true(path == ArchivePath("/a", ArchiveKind.UNIT, Optional[String]("/t")))
    assert_true(path != ArchivePath("/b", ArchiveKind.UNIT, Optional[String]("/t")))
    assert_true(path != ArchivePath("/a", ArchiveKind.FILE, Optional[String]("/t")))
    assert_true(path != ArchivePath("/a", ArchiveKind.UNIT, None))
    assert_true(TakenLink("/a", "/t") == TakenLink("/a", "/t"))
    assert_true(TakenLink("/a", "/t") != TakenLink("/b", "/t"))
    assert_true(TakenLink("/a", "/t") != TakenLink("/a", "/u"))
    var taken = TakenAway()
    assert_true(taken == TakenAway())
    var removed = TakenAway()
    removed.removed.append("/a")
    assert_true(removed != taken)
    var links = TakenAway()
    links.links.append(TakenLink("/a", "/t"))
    assert_true(links != taken)
    var left = TakenAway()
    left.left_alone.append("/a")
    assert_true(left != taken)
    var units = TakenAway()
    units.units.append("a.service")
    assert_true(units != taken)
    var reloaded = TakenAway()
    reloaded.reloaded = True
    assert_true(reloaded != taken)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
