# =============================================================================
# test_json_helpers.mojo -- the readers and the writers the record modules share
# read and write JSON as serde does: its refusal words, its member order, what
# its skip attributes leave out.
# =============================================================================
#
# The port of the tests of hostkeeper_wire's private `_json_read.mojo` helpers
# (tests of `struct_object`, `member`, `deny_unknown`, `variant_name` and the
# u64 and u32 readers in test_heartbeat.mojo, test_unit_variants.mojo and
# test_struct_arrays.mojo of that package), and tests of the writers, which have
# no counterpart there. The expected texts are serde's, without the line and
# column. A document that is not JSON is komira's text, not serde_json's.
# =============================================================================

from json import JsonValue
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store._json import (
    JsonError,
    ObjectWriter,
    bool_or,
    deny_unknown,
    expect_object,
    field_names,
    invalid_type,
    json_array,
    json_bool,
    json_string,
    json_strings,
    json_u32,
    json_u64,
    kind_words,
    member,
    opt_bool,
    opt_string,
    opt_u32,
    opt_u64,
    parse_document,
    present,
    read_array,
    read_bool,
    read_string,
    read_string_list,
    read_u32,
    read_u64,
    req_bool,
    req_string,
    req_u32,
    req_u64,
    required,
    string_or,
    struct_object,
    u32_or,
    u64_or,
    unknown_variant,
    variant_name,
    write_text,
)


def _doc(text: String) raises -> JsonValue:
    """The JSON of `text`; a test's own documents are all JSON."""
    return parse_document(text)


def _refusal_of_u64(text: String) raises -> String:
    """The refusal of reading `text` as a u64; the test fails when it is read."""
    try:
        _ = read_u64(_doc(text))
    except e:
        return String(e)
    raise Error("read as a u64: " + text)


def _refusal_of_u32(text: String) raises -> String:
    """The refusal of reading `text` as a u32; the test fails when it is read."""
    try:
        _ = read_u32(_doc(text))
    except e:
        return String(e)
    raise Error("read as a u32: " + text)


def _refusal_of_member(text: String, key: String, strict: Bool) raises -> String:
    """The refusal of `member(doc, key, strict)`."""
    try:
        _ = member(_doc(text), key, strict)
    except e:
        return String(e)
    raise Error("read: " + text)


# Proves a document that is not JSON is refused with a JsonError and a JSON one is read. Catches a parse error escaping
# as the untyped error.
def test_a_document_that_is_not_json_is_a_json_error() raises:
    var refused = False
    try:
        _ = parse_document("{")
    except e:
        refused = True
        assert_true(e.text.startswith("JsonError:"))
    assert_true(refused)
    assert_true(_doc("[1]").is_array())


# Proves serde's words for what a value is: null, booleans, integers, floats, strings (in `{:?}`), sequences and maps.
# Catches a wrong noun, or a string written without its quotes.
def test_what_a_value_is_in_serdes_words() raises:
    assert_equal(kind_words(_doc("null")), "null")
    assert_equal(kind_words(_doc("true")), "boolean `true`")
    assert_equal(kind_words(_doc("false")), "boolean `false`")
    assert_equal(kind_words(_doc("5")), "integer `5`")
    assert_equal(kind_words(_doc("-5")), "integer `-5`")
    assert_equal(kind_words(_doc("1.5")), "floating point `1.5`")
    assert_equal(kind_words(_doc('"a\\n"')), 'string "a\\n"')
    assert_equal(kind_words(_doc("[]")), "sequence")
    assert_equal(kind_words(_doc("{}")), "map")
    assert_equal(String(invalid_type(_doc("7"), "a string")), "invalid type: integer `7`, expected a string")


# Proves expect_object accepts an object and refuses anything else with serde's invalid type. Catches an array taken as
# an object.
def test_an_object_is_expected() raises:
    expect_object(_doc("{}"), "struct Row")
    var refused = False
    try:
        expect_object(_doc("[]"), "struct Row")
    except e:
        refused = True
        assert_equal(String(e), "invalid type: sequence, expected struct Row")
    assert_true(refused)


# Proves a struct reads from an object as it is, from an array as its fields in order (a name ending in `?` has a
# default), and refuses what serde refuses: too few elements, too many (by the reader), another value. Catches an
# array read in another order, a default demanded, or a long array accepted.
def test_a_struct_reads_from_an_object_or_an_array() raises:
    var fields = String("a b c?")
    var object = struct_object(_doc('{"a":1}'), "struct S", fields, True)
    assert_equal(object.num_members(), 1)
    var full = struct_object(_doc("[1,2,3]"), "struct S", fields, True)
    assert_equal(full.num_members(), 3)
    assert_equal(full.key_at(2), "c")
    var short = struct_object(_doc("[1,2]"), "struct S", fields, True)
    assert_equal(short.num_members(), 2)
    var cases = List[String]()
    cases.append("[1]")
    cases.append("[1,2,3,4]")
    cases.append("3")
    var expected = List[String]()
    expected.append("invalid length 1, expected struct S with 3 elements")
    expected.append("trailing characters")
    expected.append("invalid type: integer `3`, expected struct S")
    for i in range(len(cases)):
        var refused = False
        try:
            _ = struct_object(_doc(cases[i]), "struct S", fields, True)
        except e:
            refused = True
            assert_equal(String(e), expected[i])
        assert_true(refused)
    var loose = False
    try:
        _ = struct_object(_doc("[1,2,3,4]"), "struct S", fields, False)
    except e:
        loose = True
        assert_equal(String(e), "invalid length 4, expected fewer elements in array")
    assert_true(loose)


# Proves a member named twice is refused when the read is strict and is its last value when it is not, and a missing one
# is none. Catches the first value kept, or a duplicate accepted under a strict read.
def test_a_member_named_twice_is_refused_only_when_strict() raises:
    assert_equal(_refusal_of_member('{"a":1,"a":2}', "a", True), "duplicate field `a`")
    var last = member(_doc('{"a":1,"a":2}'), "a", False)
    assert_equal(read_u64(last.value()), UInt64(2))
    assert_false(Bool(member(_doc('{"b":1}'), "a", True)))
    assert_equal(read_u64(member(_doc('{"b":1,"a":5}'), "a", True).value()), UInt64(5))


# Proves present leaves none an absent or null member, and required refuses an absent one with serde's words (a null is
# a value to it). Catches a null read as a value of an Option, or a missing field not named.
def test_present_and_required() raises:
    assert_false(Bool(present(_doc("{}"), "a", True)))
    assert_false(Bool(present(_doc('{"a":null}'), "a", True)))
    assert_true(Bool(present(_doc('{"a":1}'), "a", True)))
    assert_true(required(_doc('{"a":null}'), "a", True).is_null())
    var refused = False
    try:
        _ = required(_doc("{}"), "a", True)
    except e:
        refused = True
        assert_equal(String(e), "missing field `a`")
    assert_true(refused)


# Proves unknown fields are refused with serde's list of what the type knows: one name, two, three or more, and none.
# Catches a wrong joiner or a known field refused.
def test_an_unknown_field_is_refused_with_the_names_the_type_knows() raises:
    var texts = List[String]()
    texts.append("a")
    texts.append("a b")
    texts.append("a b c")
    texts.append("")
    var words = List[String]()
    words.append("unknown field `x`, expected `a`")
    words.append("unknown field `x`, expected `a` or `b`")
    words.append("unknown field `x`, expected one of `a`, `b`, `c`")
    words.append("unknown field `x`, expected there are no fields")
    for i in range(len(texts)):
        var allowed = List[String]()
        if texts[i].byte_length() > 0:
            allowed = field_names(texts[i])
        var refused = False
        try:
            deny_unknown(_doc('{"x":1}'), allowed)
        except e:
            refused = True
            assert_equal(String(e), words[i])
        assert_true(refused)
    deny_unknown(_doc('{"a":1,"b":2}'), field_names("a b"))


# Proves an unknown variant is refused with the names of the variants, in serde's words. Catches the list of names
# written differently from a field list.
def test_an_unknown_variant_is_refused() raises:
    var names = field_names("healthy unhealthy")
    assert_equal(String(unknown_variant("x", names)), "unknown variant `x`, expected `healthy` or `unhealthy`")


# Proves a unit variant reads from a string or from an object of one member whose value is null, and nothing else.
# Catches an object with a value, with two members, with none, or a number taken as a name.
def test_a_unit_variant_reads_as_serde_json_reads_it() raises:
    assert_equal(variant_name(_doc('"healthy"')), "healthy")
    assert_equal(variant_name(_doc('{"healthy":null}')), "healthy")
    var cases = List[String]()
    cases.append('{"a":null,"b":null}')
    cases.append("{}")
    cases.append('{"a":1}')
    cases.append("3")
    var expected = List[String]()
    expected.append("invalid value: map, expected map with a single key")
    expected.append("invalid value: map, expected map with a single key")
    expected.append("invalid type: integer `1`, expected unit")
    expected.append("invalid type: integer `3`, expected a string")
    for i in range(len(cases)):
        var refused = False
        try:
            _ = variant_name(_doc(cases[i]))
        except e:
            refused = True
            assert_equal(String(e), expected[i])
        assert_true(refused)


# Proves strings and booleans read from their own kind and are refused as another with serde's words. Catches a number
# read as a string or null as false.
def test_a_string_and_a_bool_read_only_their_own_kind() raises:
    assert_equal(read_string(_doc('"a"')), "a")
    assert_true(read_bool(_doc("true")))
    assert_false(read_bool(_doc("false")))
    var refused = False
    try:
        _ = read_string(_doc("1"))
    except e:
        refused = True
        assert_equal(String(e), "invalid type: integer `1`, expected a string")
    assert_true(refused)
    refused = False
    try:
        _ = read_bool(_doc("null"))
    except e:
        refused = True
        assert_equal(String(e), "invalid type: null, expected a boolean")
    assert_true(refused)


# Proves a u64 is digits alone and at most 2^64-1, and every other number is refused in serde's words: a negative as an
# invalid value, a fraction, an exponent and a number past the type as a float, others as invalid type. Catches a
# fraction truncated, a negative wrapped, or a string read as a number.
def test_a_u64_is_digits_alone_and_at_most_the_type_holds() raises:
    assert_equal(read_u64(_doc("0")), UInt64(0))
    assert_equal(read_u64(_doc("18446744073709551615")), UInt64.max)
    assert_equal(_refusal_of_u64("-1"), "invalid value: integer `-1`, expected u64")
    assert_equal(_refusal_of_u64("1.0"), "invalid type: floating point `1.0`, expected u64")
    assert_equal(_refusal_of_u64("1e3"), "invalid type: floating point `1e3`, expected u64")
    assert_equal(_refusal_of_u64("18446744073709551616"), "invalid type: floating point `18446744073709551616`, expected u64")
    assert_equal(_refusal_of_u64('"1"'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal_of_u64("null"), "invalid type: null, expected u64")


# Proves a u32 is a u64 of at most 2^32-1 and its refusals say u32. Catches the limit of the wide type, or a refusal
# that names u64.
def test_a_u32_is_at_most_the_type_holds() raises:
    assert_equal(read_u32(_doc("4294967295")), UInt32.max)
    assert_equal(_refusal_of_u32("4294967296"), "invalid value: integer `4294967296`, expected u32")
    assert_equal(_refusal_of_u32("-1"), "invalid value: integer `-1`, expected u32")
    assert_equal(_refusal_of_u32("1.5"), "invalid type: floating point `1.5`, expected u32")


# Proves an array reads to its elements, and a list of strings only when every element is one. Catches an object read as
# a sequence or one bad element let through.
def test_an_array_reads_to_its_elements() raises:
    assert_equal(len(read_array(_doc("[1,2]"))), 2)
    var strings = read_string_list(_doc('["a","b"]'))
    assert_equal(len(strings), 2)
    assert_equal(strings[1], "b")
    var refused = False
    try:
        _ = read_array(_doc("{}"))
    except e:
        refused = True
        assert_equal(String(e), "invalid type: map, expected a sequence")
    assert_true(refused)
    refused = False
    try:
        _ = read_string_list(_doc('["a",1]'))
    except e:
        refused = True
        assert_equal(String(e), "invalid type: integer `1`, expected a string")
    assert_true(refused)


# Proves the field readers: a required one refuses an absent field and a wrong kind, an Option one is none for absent
# and null, and a defaulted one is its default only when absent (null is no value of it). Catches a null taken as the
# default, or a default used for a wrong kind.
def test_the_field_readers() raises:
    var doc = _doc('{"s":"x","n":5,"m":6,"b":true,"nul":null}')
    assert_equal(req_string(doc, "s", True), "x")
    assert_equal(req_u64(doc, "n", True), UInt64(5))
    assert_equal(req_u32(doc, "m", True), UInt32(6))
    assert_true(req_bool(doc, "b", True))
    assert_equal(opt_string(doc, "s", True).value(), "x")
    assert_equal(opt_u64(doc, "n", True).value(), UInt64(5))
    assert_equal(opt_u32(doc, "m", True).value(), UInt32(6))
    assert_true(opt_bool(doc, "b", True).value())
    assert_false(Bool(opt_string(doc, "nul", True)))
    assert_false(Bool(opt_u64(doc, "gone", True)))
    assert_false(Bool(opt_u32(doc, "nul", True)))
    assert_false(Bool(opt_bool(doc, "gone", True)))
    assert_equal(string_or(doc, "s", "d", True), "x")
    assert_equal(string_or(doc, "gone", "d", True), "d")
    assert_equal(u64_or(doc, "n", 9, True), UInt64(5))
    assert_equal(u64_or(doc, "gone", 9, True), UInt64(9))
    assert_equal(u32_or(doc, "m", 9, True), UInt32(6))
    assert_equal(u32_or(doc, "gone", 9, True), UInt32(9))
    assert_true(bool_or(doc, "b", False, True))
    assert_true(bool_or(doc, "gone", True, True))
    var refused = False
    try:
        _ = req_u64(doc, "gone", True)
    except e:
        refused = True
        assert_equal(String(e), "missing field `gone`")
    assert_true(refused)
    refused = False
    try:
        _ = u64_or(doc, "nul", 9, True)
    except e:
        refused = True
        assert_equal(String(e), "invalid type: null, expected u64")
    assert_true(refused)
    refused = False
    try:
        _ = opt_u64(doc, "s", True)
    except e:
        refused = True
        assert_equal(String(e), 'invalid type: string "x", expected u64')
    assert_true(refused)


# Proves a struct's members are written in the order they are put, as serde writes a struct in declaration order, and a
# map's in the order of its keys' bytes whatever the order they are put in, a key put twice as its last value. Catches
# alphabetical order for a struct, insertion order for a map, or a duplicate member.
def test_members_are_written_in_serdes_order() raises:
    var s = ObjectWriter(False)
    s.put_string("z", "1")
    s.put_u64("a", 2)
    s.put_bool("m", True)
    assert_equal(write_text(s^.build()), '{"z":"1","a":2,"m":true}')
    var m = ObjectWriter(True)
    m.put_u32("b", 2)
    m.put_u32("a", 1)
    m.put_u32("B", 0)
    m.put_u32("c", 3)
    m.put_u32("a", 9)
    m.put_u32("ab", 5)
    assert_equal(write_text(m^.build()), '{"B":0,"a":9,"ab":5,"b":2,"c":3}')
    assert_equal(write_text(ObjectWriter(True).build()), "{}")


# Proves the skip attributes: put_some leaves out none, put_nullable writes null for none, put_unless_empty leaves out
# an empty array and an empty object and writes a non-empty one or a scalar. Catches a null where serde writes nothing, or
# the reverse.
def test_the_skip_attributes() raises:
    var w = ObjectWriter(False)
    w.put_some("a", Optional[JsonValue]())
    w.put_some("b", Optional[JsonValue](json_u64(1)))
    w.put_nullable("c", Optional[JsonValue]())
    w.put_nullable("d", Optional[JsonValue](json_string("x")))
    w.put_unless_empty("e", json_array(List[JsonValue]()))
    w.put_unless_empty("f", ObjectWriter(True).build())
    w.put_unless_empty("g", json_strings(List[String]()))
    var items = List[String]()
    items.append("p")
    w.put_unless_empty("h", json_strings(items))
    var inner = ObjectWriter(True)
    inner.put_bool("k", False)
    w.put_unless_empty("i", inner^.build())
    w.put_unless_empty("j", json_u32(0))
    w.put_strings("l", items)
    assert_equal(write_text(w^.build()), '{"b":1,"c":null,"d":"x","h":["p"],"i":{"k":false},"j":0,"l":["p"]}')


# Proves the values write as serde_json writes them: the escapes of a string, the digits of the numbers, a nested array
# in order, and that a written document reads back to the same text. Catches an escape different from serde_json's.
def test_values_write_as_serde_json_writes_them() raises:
    assert_equal(write_text(json_string("a\"b\\c\nd\te\rf" + chr(8) + chr(12) + chr(1))), '"a\\"b\\\\c\\nd\\te\\rf\\b\\f\\u0001"')
    assert_equal(write_text(json_string(chr(0xE9))), String('"') + chr(0xE9) + '"')
    assert_equal(write_text(json_u64(UInt64.max)), "18446744073709551615")
    assert_equal(write_text(json_u32(UInt32.max)), "4294967295")
    assert_equal(write_text(json_bool(False)), "false")
    var items = List[JsonValue]()
    items.append(json_u64(2))
    items.append(json_string("b"))
    items.append(json_bool(True))
    var text = write_text(json_array(items^))
    assert_equal(text, '[2,"b",true]')
    assert_equal(write_text(_doc(text)), text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
