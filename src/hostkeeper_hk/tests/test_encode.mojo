# =============================================================================
# test_encode.mojo -- a flag's text as JSON, and the small grammars.
# =============================================================================
#
# The values the gateway reads, from the text of a flag, field kind by field
# kind (encode.rs's tests), and the grammars of call.rs: the gateway's error
# body, a reason token, the percent-encoding of the audience, the hold's
# seconds.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_hk.call import is_reason, percent, refusal, total_secs
from hostkeeper_hk.command import EnumValue, Field, FieldKind, Input, Label
from hostkeeper_hk.encode import encode, is_number, json_string, seconds
from hostkeeper_hk.home import os_error
from hostkeeper_hk.table import is_hold, json_name, value_name, shape
from hostkeeper_hk.text import bytes_of, one_line


def _field(kind: FieldKind, name: String = "f") -> Field:
    return Field(name, name, kind, "", Label.SINGULAR, Input.FLAG, False, List[EnumValue](), "")


def test_integers_are_written_as_proto3_json_writes_them() raises:
    # Proves: 32-bit integers are numbers and 64-bit ones strings, leading
    # zeros dropped, `-0` as `0`, each type's bounds taken, for every
    # integer kind. Catches a 64-bit value that a JSON reader would round,
    # or a bound off by one.
    var cases = List[Tuple[FieldKind, String, String]]()
    cases.append((FieldKind.INT32, "-2147483648", "-2147483648"))
    cases.append((FieldKind.SINT32, "2147483647", "2147483647"))
    cases.append((FieldKind.SFIXED32, "-0", "0"))
    cases.append((FieldKind.UINT32, "0004294967295", "4294967295"))
    cases.append((FieldKind.FIXED32, "000", "0"))
    cases.append((FieldKind.INT64, "-9223372036854775808", '"-9223372036854775808"'))
    cases.append((FieldKind.SINT64, "9223372036854775807", '"9223372036854775807"'))
    cases.append((FieldKind.SFIXED64, "-07", '"-7"'))
    cases.append((FieldKind.UINT64, "18446744073709551615", '"18446744073709551615"'))
    cases.append((FieldKind.FIXED64, "1", '"1"'))
    cases.append((FieldKind.BYTES, "2", '"2"'))
    cases.append((FieldKind.MESSAGE, "3", '"3"'))
    for case in cases:
        assert_equal(encode(_field(case[0]), case[1]), case[2], case[1])


def test_strings_bools_enums_and_numbers() raises:
    # Proves: a string is quoted with `"` and `\` escaped and controls as
    # `\u00xx`, other bytes as they are; a bool is `true` or `false`; an
    # enum is its value's full name; a float is quoted, NaN and the
    # infinities included. Catches a string that ends its JSON early.
    assert_equal(encode(_field(FieldKind.STRING), 'a"b\\c\x01\x1fé'), '"a\\"b\\\\c\\u0001\\u001fé"')
    assert_equal(encode(_field(FieldKind.BOOL), "false"), "false")
    var values = List[EnumValue]()
    values.append(EnumValue("fast", "FAST", 2))
    var e = Field("speed", "speed", FieldKind.ENUM, "x.Speed", Label.SINGULAR, Input.FLAG, False, values^, "")
    assert_equal(encode(e, "fast"), '"FAST"')
    var numbers: List[String] = ["NaN", "Infinity", "-Infinity", "1", "-1.", ".5", "1.5e-3", "2E+10", "0.0"]
    for n in numbers:
        assert_equal(encode(_field(FieldKind.DOUBLE), n), '"' + n + '"', n)
        assert_true(is_number(n) or n.endswith("Infinity") or n == "NaN", n)
    var not_numbers: List[String] = ["", "-", "e1", "1e+", "1.e", "--1", "1 ", "+1", ".e1"]
    for n in not_numbers:
        assert_false(is_number(n), n)


def test_seconds_and_the_hold() raises:
    # Proves: seconds are 1 to 999999 without a sign or a leading zero, and
    # the deadline of a call is the timeout plus a hold of whole seconds,
    # quoted once at most. Catches a hold that would lengthen the deadline
    # without bound.
    assert_equal(seconds("999999"), 999999)
    assert_equal(seconds("1"), 1)
    assert_equal(seconds("0"), 0)
    assert_equal(seconds("1234567"), 0)
    assert_equal(total_secs(30, "5"), 35)
    assert_equal(total_secs(30, '"5"'), 35)
    assert_equal(total_secs(30, '""5""'), 30)
    assert_equal(total_secs(30, ""), 30)


def test_the_gateways_error_body_and_its_reason() raises:
    # Proves: only `{"code":"<CODE>","reason":"<reason>"}` with a code of
    # upper case letters and `_` is the gateway's refusal, and a reason is a
    # token of `[a-z0-9_]{1,64}`. Catches a body of another shape read as a
    # refusal.
    var found = refusal(bytes_of('{"code":"NOT_FOUND","reason":"no_host"}'))
    assert_true(Bool(found))
    assert_equal(found.value()[0], "NOT_FOUND")
    assert_equal(found.value()[1], "no_host")
    assert_false(Bool(refusal(bytes_of('{"code":"NOT_FOUND","reason":"x"} '))))
    assert_false(Bool(refusal(bytes_of('{"code":"not","reason":"x"}'))))
    assert_false(Bool(refusal(bytes_of('{"code":"A","reason":"}'))))
    assert_true(is_reason("a_0"))
    assert_true(is_reason("a" * 64))
    assert_false(is_reason(""))
    assert_false(is_reason("a" * 65))
    assert_false(is_reason("A"))


def test_names_and_shapes_of_fields() raises:
    # Proves: the JSON name of a field, the percent-encoding of an audience,
    # the hold field (an integer flag named wait_secs), the value names and
    # the shapes of the fields help shows, and one line of a text. Catches
    # a field that help or the body would name otherwise than the Rust `hk`.
    assert_equal(json_name("node_id_x"), "nodeIdX")
    assert_equal(json_name("a__b"), "aB")
    assert_equal(percent("Az09._~-/ é"), "Az09._~-%2F%20%C3%A9")
    assert_true(is_hold(_field(FieldKind.UINT32, "wait_secs")))
    assert_true(is_hold(_field(FieldKind.FIXED64, "wait_secs")))
    assert_false(is_hold(_field(FieldKind.STRING, "wait_secs")))
    assert_false(is_hold(_field(FieldKind.INT32, "wait")))
    assert_equal(value_name(_field(FieldKind.SFIXED64)), "SFIXED64")
    var m = Field("m", "m", FieldKind.MESSAGE, "x.Inner", Label.REPEATED, Input.REQUEST_FILE, False, List[EnumValue](), "")
    assert_equal(shape(m), "repeated x.Inner")
    m.label = Label.OPTIONAL
    m.type_name = ""
    assert_equal(shape(m), "message")
    assert_equal(one_line("  a\tb\n\x0bc \x0c "), "a b c")
    assert_equal(json_string(""), '""')


def test_a_system_calls_error_is_said_as_rust_says_it() raises:
    # Proves: komira's `<call>: <NAME> (errno <n>)` is said as Rust's
    # `io::Error`, `<strerror text> (os error <n>)`, and a text without a
    # whole `(errno <n>)` at its end is left as it is. Catches an error that
    # reads otherwise than the Rust `hk`'s, or a number taken from the
    # middle of a text.
    assert_equal(os_error("lstat('/x'): EACCES (errno 13)"), "Permission denied (os error 13)")
    assert_equal(os_error("mkdirat(AT_FDCWD, '/x'): ENOENT (errno 2)"), "No such file or directory (os error 2)")
    var kept: List[String] = ["", "plain", "(errno )", "x (errno 2", "x (errno a2)", "x errno 2)", "(errno 2) x"]
    for text in kept:
        assert_equal(os_error(text), text, text)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
