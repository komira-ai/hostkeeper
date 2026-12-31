# =============================================================================
# test_json_fields.mojo -- the field readers of a serde derive.
# =============================================================================
#
# New in the Mojo port: Rust reads a record with `#[derive(Deserialize)]`;
# komira's `json` has no typed reader, so `_json.req_*` and `_json.opt_*` read
# the members of a parsed object as a derive would, with serde's messages (the
# crate's own tests only look at the first words of them). Each reader is held
# here to the serde behaviour the crate's records rely on: required and optional
# members, the wrong type, a number out of range.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_steps._json import (
    JsonShape,
    expect_object,
    opt_array,
    opt_bool,
    opt_i32,
    opt_object,
    opt_string,
    opt_u32,
    opt_u64,
    parse,
    req_array,
    req_bool,
    req_i32,
    req_object,
    req_string,
    req_u32,
    req_u64,
)


def _says(which: String, text: String, key: String) raises -> String:
    """The message the reader `which` fails with on the member `key` of the object `text`; raises when it reads."""
    var obj = parse(text)
    try:
        if which == "req_string":
            _ = req_string(obj, key)
        elif which == "opt_string":
            _ = opt_string(obj, key)
        elif which == "req_bool":
            _ = req_bool(obj, key)
        elif which == "opt_bool":
            _ = opt_bool(obj, key)
        elif which == "req_u64":
            _ = req_u64(obj, key)
        elif which == "opt_u64":
            _ = opt_u64(obj, key)
        elif which == "req_u32":
            _ = req_u32(obj, key)
        elif which == "opt_u32":
            _ = opt_u32(obj, key)
        elif which == "req_i32":
            _ = req_i32(obj, key)
        elif which == "opt_i32":
            _ = opt_i32(obj, key)
        elif which == "req_object":
            _ = req_object(obj, key, "struct Progress")
        elif which == "opt_object":
            _ = opt_object(obj, key, "struct Progress")
        elif which == "req_array":
            _ = req_array(obj, key)
        else:
            _ = opt_array(obj, key)
    except e:
        return String(e)
    raise Error("taken: " + which + " read " + text)


# Proves text that is not JSON is refused with komira's message (serde_json's
# differs), and a value that is no object is refused where a struct is read,
# with serde's words. Catches a parse that accepts a truncated record.
def test_text_that_is_not_json_and_a_value_that_is_not_an_object_are_refused() raises:
    var message = String()
    try:
        _ = parse('{"a":')
    except e:
        message = String(e)
    assert_true(message.startswith("JsonError: "), message)
    var shape = String()
    try:
        expect_object(parse("[1]"), "struct Stamp")
    except e:
        shape = String(e)
    assert_equal(shape, "invalid type: sequence, expected struct Stamp")
    expect_object(parse("{}"), "struct Stamp")
    assert_equal(JsonShape("x"), JsonShape("x"))
    assert_true(JsonShape("x") != JsonShape("y"))
    assert_equal(String(JsonShape.syntax("why")), "why")


# Proves a required member that is absent is `missing field` with its name, for
# every reader; and a member that is null where one is required is the wrong
# type, not a missing one. Catches a required member read as none.
def test_a_required_member_that_is_absent_is_a_missing_field() raises:
    for read in ["req_string", "req_bool", "req_u64", "req_u32", "req_i32", "req_object", "req_array"]:
        assert_equal(_says(read, '{"other":1}', "service"), "missing field `service`", read)
    assert_equal(_says("req_string", '{"service":null}', "service"), "invalid type: null, expected a string")
    assert_equal(_says("req_u64", '{"n":null}', "n"), "invalid type: null, expected u64")


# Proves a string member reads as it is, and any other kind of value is
# `invalid type` naming what it is and `expected a string`: a number, a float, a
# boolean, a sequence, a map, null. Catches a string read from a number.
def test_a_string_member_is_a_string_and_nothing_else() raises:
    var obj = parse('{"s":"a\\"b","n":3}')
    assert_equal(req_string(obj, "s"), 'a"b')
    assert_equal(opt_string(obj, "s").value(), 'a"b')
    assert_equal(_says("req_string", '{"s":3}', "s"), "invalid type: integer `3`, expected a string")
    assert_equal(_says("req_string", '{"s":-3}', "s"), "invalid type: integer `-3`, expected a string")
    assert_equal(_says("req_string", '{"s":1.5}', "s"), "invalid type: floating point `1.5`, expected a string")
    assert_equal(_says("req_string", '{"s":true}', "s"), "invalid type: boolean `true`, expected a string")
    assert_equal(_says("req_string", '{"s":false}', "s"), "invalid type: boolean `false`, expected a string")
    assert_equal(_says("req_string", '{"s":[]}', "s"), "invalid type: sequence, expected a string")
    assert_equal(_says("req_string", '{"s":{}}', "s"), "invalid type: map, expected a string")
    assert_equal(_says("opt_string", '{"s":3}', "s"), "invalid type: integer `3`, expected a string")


# Proves an optional member that is absent or null is none, a present one is
# read, and a present one of the wrong type is an error, for every optional
# reader. Catches an optional member that fails when it is null.
def test_an_optional_member_is_none_when_absent_or_null() raises:
    var obj = parse('{"n":null,"s":"x","b":true,"u":7,"w":7,"i":-7,"o":{"k":1},"a":[1]}')
    assert_false(Bool(opt_string(obj, "absent")))
    assert_false(Bool(opt_string(obj, "n")))
    assert_equal(opt_string(obj, "s").value(), "x")
    assert_false(Bool(opt_bool(obj, "absent")))
    assert_false(Bool(opt_bool(obj, "n")))
    assert_true(opt_bool(obj, "b").value())
    assert_false(Bool(opt_u64(obj, "absent")))
    assert_false(Bool(opt_u64(obj, "n")))
    assert_equal(opt_u64(obj, "u").value(), UInt64(7))
    assert_false(Bool(opt_u32(obj, "absent")))
    assert_false(Bool(opt_u32(obj, "n")))
    assert_equal(opt_u32(obj, "w").value(), UInt32(7))
    assert_false(Bool(opt_i32(obj, "absent")))
    assert_false(Bool(opt_i32(obj, "n")))
    assert_equal(opt_i32(obj, "i").value(), Int32(-7))
    assert_false(Bool(opt_object(obj, "absent", "struct Progress")))
    assert_false(Bool(opt_object(obj, "n", "struct Progress")))
    assert_equal(opt_object(obj, "o", "struct Progress").value().serialize(), '{"k":1}')
    assert_false(Bool(opt_array(obj, "absent")))
    assert_false(Bool(opt_array(obj, "n")))
    assert_equal(opt_array(obj, "a").value().serialize(), "[1]")
    assert_equal(_says("opt_bool", '{"b":"yes"}', "b"), 'invalid type: string "yes", expected a boolean')
    assert_equal(_says("opt_u64", '{"u":"7"}', "u"), 'invalid type: string "7", expected u64')
    assert_equal(_says("opt_u32", '{"u":true}', "u"), "invalid type: boolean `true`, expected u32")
    assert_equal(_says("opt_i32", '{"u":[]}', "u"), "invalid type: sequence, expected i32")
    assert_equal(_says("opt_object", '{"o":[]}', "o"), "invalid type: sequence, expected struct Progress")
    assert_equal(_says("opt_array", '{"a":{}}', "a"), "invalid type: map, expected a sequence")


# Proves a boolean member reads as it is and a string for it is the wrong type.
# Catches a boolean read from text.
def test_a_boolean_member_is_a_boolean() raises:
    var obj = parse('{"t":true,"f":false}')
    assert_true(req_bool(obj, "t"))
    assert_false(req_bool(obj, "f"))
    assert_equal(_says("req_bool", '{"t":"true"}', "t"), 'invalid type: string "true", expected a boolean')


# Proves an unsigned member reads at its largest, and that a negative number, a
# fraction, an exponent, a string and a number past 64 bits are each refused as
# serde_json refuses them: a negative is an `invalid value`, a fraction or one
# past 64 bits a floating point number. Catches a u64 that wraps or takes a float.
def test_a_u64_member_is_a_whole_number_in_range() raises:
    var obj = parse('{"zero":0,"max":18446744073709551615}')
    assert_equal(req_u64(obj, "zero"), UInt64(0))
    assert_equal(req_u64(obj, "max"), UInt64.max)
    assert_equal(_says("req_u64", '{"n":-1}', "n"), "invalid value: integer `-1`, expected u64")
    assert_equal(_says("req_u64", '{"n":1.5}', "n"), "invalid type: floating point `1.5`, expected u64")
    assert_equal(_says("req_u64", '{"n":1e3}', "n"), "invalid type: floating point `1e3`, expected u64")
    assert_equal(
        _says("req_u64", '{"n":18446744073709551616}', "n"),
        "invalid type: floating point `18446744073709551616.0`, expected u64",
    )


# Proves a u32 member reads at its largest and a number above it is an `invalid
# value` naming u32, as is a negative one. Catches a u32 truncated from 64 bits.
def test_a_u32_member_is_in_range() raises:
    var obj = parse('{"max":4294967295}')
    assert_equal(req_u32(obj, "max"), UInt32(4294967295))
    assert_equal(_says("req_u32", '{"n":4294967296}', "n"), "invalid value: integer `4294967296`, expected u32")
    assert_equal(_says("req_u32", '{"n":-1}', "n"), "invalid value: integer `-1`, expected u32")
    assert_equal(_says("req_u32", '{"n":0.5}', "n"), "invalid type: floating point `0.5`, expected u32")


# Proves an i32 member reads at both ends and a number outside is an `invalid
# value` naming i32; a fraction and a number past 64 bits are floating point
# numbers. Catches an i32 truncated from 64 bits.
def test_an_i32_member_is_in_range() raises:
    var obj = parse('{"lo":-2147483648,"hi":2147483647,"zero":0}')
    assert_equal(req_i32(obj, "lo"), Int32(-2147483648))
    assert_equal(req_i32(obj, "hi"), Int32(2147483647))
    assert_equal(req_i32(obj, "zero"), Int32(0))
    assert_equal(_says("req_i32", '{"n":2147483648}', "n"), "invalid value: integer `2147483648`, expected i32")
    assert_equal(_says("req_i32", '{"n":-2147483649}', "n"), "invalid value: integer `-2147483649`, expected i32")
    assert_equal(_says("req_i32", '{"n":2.5}', "n"), "invalid type: floating point `2.5`, expected i32")
    assert_equal(
        _says("req_i32", '{"n":9223372036854775808}', "n"),
        "invalid type: floating point `9223372036854775808.0`, expected i32",
    )


# Proves an object member and an array member read whole (as the value to read
# on), and one of the other kind is `invalid type` naming what was expected.
# Catches an object read from an array.
def test_an_object_member_and_an_array_member_are_read_whole() raises:
    var obj = parse('{"o":{"a":1},"a":[1,2]}')
    assert_equal(req_object(obj, "o", "struct Progress").serialize(), '{"a":1}')
    assert_equal(req_array(obj, "a").serialize(), "[1,2]")
    assert_equal(_says("req_object", '{"o":[1]}', "o"), "invalid type: sequence, expected struct Progress")
    assert_equal(_says("req_array", '{"a":{"x":1}}', "a"), "invalid type: map, expected a sequence")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
