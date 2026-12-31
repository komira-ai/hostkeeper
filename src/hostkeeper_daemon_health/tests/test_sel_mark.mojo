# =============================================================================
# test_sel_mark.mojo -- the SEL source's mark in the state file: its JSON text byte for byte as `serde_json` writes it, its
# reading as `#[serde(default)]` reads it, and the ordered maps it holds.
# =============================================================================
#
# New in the Mojo port (the Rust derives `Serialize` and `Deserialize` for `SelMark` and `Bucket` and keeps their maps in
# `BTreeMap`s; the Mojo writes the JSON and reads it by hand, and keeps the maps as sorted lists): every field at its place
# in the text, the escapes of a string, a mark read back equal to the one written, every default, every wrong shape read as no
# mark, and the order of the maps.
# Not ported: none (the Rust has no test of the mark's JSON apart from the reader's).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_daemon_health.sel_mark import Bucket, SelMark, json_string


def _bucket() -> Bucket:
    var bucket = Bucket()
    bucket.hour = 1_795_599_600
    bucket.erased = 1_795_000_000
    bucket.first_id = 0x0017
    bucket.count = 3
    bucket.time_unix = 1_795_600_860
    bucket.component = 4
    bucket.code = "memory_corrected"
    bucket.subject = "DIMM D1"
    bucket.counted = "corrected ECC errors"
    bucket.raw = "0019 | 11/25/2026 | 10:01:00"
    return bucket^


def _mark() -> SelMark:
    var mark = SelMark()
    mark.sel_read = True
    mark.entries = 4
    mark.added = 1_790_000_001
    mark.erased = 1_790_000_000
    mark.last_id = Optional[UInt16](0x01A5)
    mark.open_insert("20.0:62:6f:1", "sel:0014@1790000000")
    mark.open_insert("20.0:30:01:7", "sel:0011@1790000000")
    mark.corrected_insert("memory_corrected|DIMM D1", _bucket())
    mark.missing = "bmc_missing@1795700120"
    return mark^


def _kept(text: String) -> Bool:
    return Bool(SelMark.parse(text))


# Proves a string is written as `serde_json` writes it: quotes and backslashes escaped, the five short escapes as such, every
# other control character as `\u00xx` in lower case, and everything else (UTF-8 too) as it is. Catches a control character written
# raw, which a reader of the file would refuse, or text changed on the way through the state file.
def test_a_string_is_written_as_serde_writes_it() raises:
    assert_equal(json_string(""), '""')
    assert_equal(json_string("plain"), '"plain"')
    assert_equal(json_string('a"b\\c'), '"a\\"b\\\\c"')
    assert_equal(json_string("\n\r\t"), '"\\n\\r\\t"')
    assert_equal(json_string("\u0008\u000c"), '"\\b\\f"')
    assert_equal(json_string("\u0001\u001f"), '"\\u0001\\u001f"')
    assert_equal(json_string("\u000b"), '"\\u000b"')
    assert_equal(json_string("caf\u00e9 \u2014 DEL\u007f"), '"caf\u00e9 \u2014 DEL\u007f"')


# Proves a bucket is written with its ten fields in the order of the struct. Catches a field renamed, left out or moved, which an
# older daemon reading the file would read as another.
def test_a_bucket_is_written_field_by_field_in_order() raises:
    assert_equal(
        _bucket().to_json(),
        '{"hour":1795599600,"erased":1795000000,"first_id":23,"count":3,"time_unix":1795600860,"component":4,'
        + '"code":"memory_corrected","subject":"DIMM D1","counted":"corrected ECC errors",'
        + '"raw":"0019 | 11/25/2026 | 10:01:00"}',
    )


# Proves a mark is written with its fields in the order of the struct, its open conditions and its hours in the order of their keys
# whatever the order they were opened in, a last id that is none as `null`, and the empty mark as the shortest text. Catches a field
# renamed, left out or moved, or maps written in the order they were filled.
def test_a_mark_is_written_field_by_field_in_order() raises:
    assert_equal(
        _mark().to_json(),
        '{"sel_read":true,"entries":4,"added":1790000001,"erased":1790000000,"last_id":421,'
        + '"open":{"20.0:30:01:7":"sel:0011@1790000000","20.0:62:6f:1":"sel:0014@1790000000"},'
        + '"corrected":{"memory_corrected|DIMM D1":'
        + _bucket().to_json()
        + '},"missing":"bmc_missing@1795700120"}',
    )
    assert_equal(
        SelMark().to_json(),
        '{"sel_read":false,"entries":0,"added":0,"erased":0,"last_id":null,"open":{},"corrected":{},"missing":""}',
    )


# Proves a mark written is read back equal, and equal marks stay equal while each field that differs makes them differ. Catches a
# field the reading drops or reads into another, which the next read would take as a SEL changed.
def test_a_mark_written_is_read_back_equal() raises:
    var mark = _mark()
    var back = SelMark.parse(mark.to_json())
    assert_true(Bool(back))
    assert_true(back.value() == mark)
    assert_false(back.value() != mark)
    assert_equal(back.value().to_json(), mark.to_json())
    assert_true(SelMark.parse(SelMark().to_json()).value() == SelMark())

    var other = _mark()
    other.sel_read = False
    assert_true(other != mark)
    other = _mark()
    other.entries = 5
    assert_true(other != mark)
    other = _mark()
    other.added = 1
    assert_true(other != mark)
    other = _mark()
    other.erased = 1
    assert_true(other != mark)
    other = _mark()
    other.missing = ""
    assert_true(other != mark)
    other = _mark()
    other.last_id = Optional[UInt16]()
    assert_true(other != mark)
    other = _mark()
    other.last_id = Optional[UInt16](0x01A6)
    assert_true(other != mark)
    other = _mark()
    _ = other.open_remove("20.0:62:6f:1")
    assert_true(other != mark)
    other = _mark()
    other.open_insert("20.0:62:6f:1", "sel:0015@1790000000")
    assert_true(other != mark)
    other = _mark()
    other.corrected_insert("memory_corrected|DIMM D2", _bucket())
    assert_true(other != mark)
    other = _mark()
    var changed = _bucket()
    changed.count = 4
    other.corrected_insert("memory_corrected|DIMM D1", changed^)
    assert_true(other != mark)
    other = _mark()
    var one = _bucket()
    other.corrected_insert("memory_corrected|DIMM D1", one^)
    assert_true(other == mark)
    for field in range(10):
        var b = _bucket()
        if field == 0:
            b.hour = 0
        elif field == 1:
            b.erased = 0
        elif field == 2:
            b.first_id = 0
        elif field == 3:
            b.count = 0
        elif field == 4:
            b.time_unix = 0
        elif field == 5:
            b.component = 0
        elif field == 6:
            b.code = ""
        elif field == 7:
            b.subject = ""
        elif field == 8:
            b.counted = ""
        else:
            b.raw = ""
        assert_true(b != _bucket(), String(field))
        assert_true(b == b.copy())


# Proves a mark with every field missing is the default mark, and a bucket with every field missing is the default bucket, as
# `#[serde(default)]` reads them, and a member the reader does not know is passed over. Catches a mark written by an older daemon
# (with fewer fields) read as no mark, which would read the whole SEL again.
def test_missing_fields_are_the_defaults_and_unknown_ones_are_passed_over() raises:
    assert_true(SelMark.parse("{}").value() == SelMark())
    assert_true(SelMark.parse('{"later":[1,2]}').value() == SelMark())
    var mark = SelMark.parse('{"corrected":{"k":{}},"last_id":7,"sel_read":true}').value().copy()
    assert_true(mark.sel_read)
    assert_true(mark.last_id == Optional[UInt16](7))
    assert_equal(len(mark.corrected), 1)
    assert_true(mark.corrected[0] == Bucket())
    var open = SelMark.parse('{"open":{"b":"2","a":"1"},"last_id":null}').value().copy()
    assert_equal(open.open_keys[0], "a")
    assert_equal(open.open_ids[1], "2")
    assert_false(Bool(open.last_id))
    var bucket = SelMark.parse('{"corrected":{"k":{"component":-3,"count":9}}}').value().copy()
    assert_equal(bucket.corrected[0].component, -3)
    assert_equal(bucket.corrected[0].count, UInt64(9))


# Proves text that is not JSON, JSON that is not an object, and every member of the wrong type or past its type's range is no mark.
# Catches a corrupt mark kept as one, or one that stops the reader rather than being read as none.
def test_a_mark_of_a_wrong_shape_is_no_mark() raises:
    var wrong: List[String] = [
        "",
        "{not json",
        "[]",
        "7",
        "null",
        '{"sel_read":1}',
        '{"entries":-1}',
        '{"entries":65536}',
        '{"entries":1.5}',
        '{"entries":"4"}',
        '{"added":4294967296}',
        '{"erased":99999999999999999999999}',
        '{"last_id":"7"}',
        '{"last_id":70000}',
        '{"open":[]}',
        '{"open":{"a":1}}',
        '{"corrected":7}',
        '{"corrected":{"k":7}}',
        '{"corrected":{"k":{"hour":-1}}}',
        '{"corrected":{"k":{"hour":"1"}}}',
        '{"corrected":{"k":{"first_id":65536}}}',
        '{"corrected":{"k":{"component":2147483648}}}',
        '{"corrected":{"k":{"component":-2147483649}}}',
        '{"corrected":{"k":{"component":99999999999999999999999}}}',
        '{"corrected":{"k":{"component":"x"}}}',
        '{"corrected":{"k":{"component":1.5}}}',
        '{"corrected":{"k":{"code":7}}}',
        '{"missing":7}',
    ]
    for i in range(len(wrong)):
        assert_false(_kept(wrong[i]), wrong[i])
    assert_true(_kept('{"entries":65535,"added":4294967295}'))
    assert_true(_kept('{"corrected":{"k":{"component":2147483647}}}'))
    assert_true(_kept('{"corrected":{"k":{"component":-2147483648}}}'))


# Proves the open conditions and the hours are kept in the order of their keys, a key opened again replaces its value, a condition
# closed gives the assertion it was opened by (none when not open), the first by key is forgotten at the bound, and an hour taken
# out is gone. Catches a map that is not ordered as a `BTreeMap` is, which would change the mark's text and the first forgotten.
def test_the_maps_are_ordered_by_key() raises:
    var mark = SelMark()
    mark.open_insert("b", "2")
    mark.open_insert("c", "3")
    mark.open_insert("a", "1")
    mark.open_insert("ab", "12")
    mark.open_insert("b", "22")
    assert_equal(len(mark.open_keys), 4)
    assert_equal(mark.open_keys[0], "a")
    assert_equal(mark.open_keys[1], "ab")
    assert_equal(mark.open_keys[2], "b")
    assert_equal(mark.open_keys[3], "c")
    assert_equal(mark.open_ids[2], "22")
    assert_equal(mark.open_index("c"), 3)
    assert_equal(mark.open_index("z"), -1)
    assert_equal(mark.open_remove("ab").value(), "12")
    assert_false(Bool(mark.open_remove("ab")))
    mark.open_pop_first()
    assert_equal(mark.open_keys[0], "b")
    assert_equal(len(mark.open_ids), 2)

    var hours = SelMark()
    hours.corrected_insert("y", _bucket())
    var first = _bucket()
    first.count = 1
    hours.corrected_insert("x", first^)
    var again = _bucket()
    again.count = 8
    hours.corrected_insert("y", again^)
    assert_equal(len(hours.corrected), 2)
    assert_equal(hours.corrected_keys[0], "x")
    assert_equal(hours.corrected[0].count, UInt64(1))
    assert_equal(hours.corrected[1].count, UInt64(8))
    assert_equal(hours.corrected_index("y"), 1)
    assert_equal(hours.corrected_index("w"), -1)
    assert_equal(hours.corrected_take("x").value().count, UInt64(1))
    assert_false(Bool(hours.corrected_take("x")))
    assert_equal(len(hours.corrected_keys), 1)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
