# A struct read from a JSON array, as serde's derived readers read one: the
# elements are the fields in their declared order. The accepted and refused
# arrays of the wire, both ways, are in the shared fixture (test_wire_fixtures);
# these tests hold the rest: what a short or a long array is refused with, and
# that a value that is neither an object nor an array is still refused by type.

from std.testing import assert_equal, assert_false, assert_true

from json import JsonValue, parse_json_value

from hostkeeper_wire.reply import Reply
from hostkeeper_wire.version import Version
from hostkeeper_wire.wire import Heartbeat
from hostkeeper_wire.wire_report import LocalHalt, StepDeferrals, StepRun


def _json(text: String) raises -> JsonValue:
    return parse_json_value(text)


def _refusal_step(document: String, strict: Bool) raises -> String:
    var value = _json(document)
    try:
        _ = StepRun.from_json(value, strict)
    except e:
        return e.text.copy()
    raise Error("read as a step: " + document)


def test_an_array_is_read_as_the_fields_in_their_declared_order() raises:
    # The elements fill the fields in the order of the Rust struct, so an array
    # reads to the value the object of the same fields reads to. Catches the
    # fields taken in another order, or an array refused as no object.
    var from_array = StepRun.from_json(_json('["verify",2,{"count":1}]'))
    var from_object = StepRun.from_json(_json('{"name":"verify","attempt":2,"deferrals":{"count":1}}'))
    assert_true(from_array == from_object)
    assert_equal(from_array.attempt, UInt32(2))
    assert_equal(from_array.deferrals.value().count, UInt32(1))
    var beat = Heartbeat.parse_json('["linux-arm64","1.0","healthy"]')
    assert_equal(
        beat.write(), '{"platform":"linux-arm64","version":"1.0","health":"healthy","last_update":null,"updating":null}'
    )


def test_a_short_array_leaves_the_fields_with_a_default_at_it() raises:
    # A field past the last element is its default when the Rust field has
    # one (`#[serde(default)]`). Catches a short array refused although every
    # field it leaves out has a default.
    var deferrals = StepDeferrals.from_json(_json("[3]"))
    assert_equal(deferrals.count, UInt32(3))
    assert_false(deferrals.reason.__bool__())
    assert_false(deferrals.detail.__bool__())
    assert_false(deferrals.since_unix.__bool__())
    var halt = LocalHalt.from_json(_json("[null,7]"))
    assert_equal(halt.generation, UInt64(7))
    assert_false(halt.reason.__bool__())
    assert_false(halt.age_secs.__bool__())


def test_a_short_array_is_refused_for_a_field_without_a_default_even_an_option() raises:
    # An `Option` field that has no `#[serde(default)]` is none when an object
    # leaves it out, but an array must still hold it: serde refuses the short
    # sequence. Catches an `Option` taken as defaulted in an array.
    assert_true(Reply.parse_json('{"reply":"nothing"}') == Reply.nothing())
    assert_true(Reply.parse_json('["nothing",null]') == Reply.nothing())
    assert_true(Reply.parse_json('["update","2.0"]') == Reply.update(Version.parse("2.0")))
    var refused = String()
    try:
        _ = Reply.parse_json('["nothing"]')
    except e:
        refused = e.text.copy()
    assert_equal(refused, "invalid length 1, expected struct RawReply with 2 elements")
    assert_equal(_refusal_step("[]", True), "invalid length 0, expected struct StepRun with 3 elements")


def test_an_element_past_the_last_field_is_refused() raises:
    # serde_json refuses an element past the last field: `trailing characters`
    # when it reads the document, and `invalid length` when it reads a
    # `serde_json::Value` (a value read leniently). Catches an extra element
    # ignored, or refused with the other reader's text.
    assert_equal(_refusal_step('["verify",1,null,0]', True), "trailing characters")
    assert_equal(_refusal_step('["verify",1,null,0]', False), "invalid length 4, expected fewer elements in array")


def test_a_value_that_is_neither_an_object_nor_an_array_is_refused_by_type() raises:
    # Catches the array form taken for every value that is no object.
    assert_equal(_refusal_step("7", True), "invalid type: integer `7`, expected struct StepRun")
    assert_equal(_refusal_step('"verify"', True), 'invalid type: string "verify", expected struct StepRun')
    assert_equal(_refusal_step("null", True), "invalid type: null, expected struct StepRun")


def main() raises:
    test_a_short_array_is_refused_for_a_field_without_a_default_even_an_option()
    test_a_short_array_leaves_the_fields_with_a_default_at_it()
    test_a_value_that_is_neither_an_object_nor_an_array_is_refused_by_type()
    test_an_array_is_read_as_the_fields_in_their_declared_order()
    test_an_element_past_the_last_field_is_refused()
    print("test_struct_arrays: PASS")
