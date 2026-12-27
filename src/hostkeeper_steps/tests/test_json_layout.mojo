# =============================================================================
# test_json_layout.mojo -- the pretty layout of serde_json's `to_vec_pretty`.
# =============================================================================
#
# New in the Mojo port: the Rust crate writes its step record with serde_json
# and has no test of the layout apart from its fixtures; komira's `json` has no
# pretty writer, so `_json.to_pretty` is held here to serde's bytes: by the
# layout written out, and by the step records the Rust crate wrote at tag
# v0.0.64 (crates/hostkeeper-steps/tests/fixtures/kbf-v0.0.64, staged under
# `golden/kbf`), which read and written again come back byte for byte.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from json import parse_json_value

from hostkeeper_steps._json import parse, to_pretty, to_pretty_text
from hostkeeper_steps._sys import read_file, read_text


def _pretty_of(text: String) raises -> String:
    """`text` read as JSON and written again as `to_string_pretty` writes it."""
    return to_pretty_text(parse_json_value(text))


# Proves the layout of nested objects and arrays: two spaces a level, a colon
# and one space, a comma at the end of every line but the last of a container,
# the closing bracket on a line of its own at the level of its opener, no line
# feed at the end. Catches a layout that differs from serde's in indent, spacing
# or commas.
def test_nested_containers_are_laid_out_as_serde_lays_them_out() raises:
    var got = _pretty_of('{"a":1,"b":{"c":[1,2,{"d":null}],"e":"x"},"f":[[true],[]]}')
    var want = '''{
  "a": 1,
  "b": {
    "c": [
      1,
      2,
      {
        "d": null
      }
    ],
    "e": "x"
  },
  "f": [
    [
      true
    ],
    []
  ]
}'''
    assert_equal(got, want)


# Proves an empty object and an empty array are `{}` and `[]` on the line of
# their key, at the top and below, and a value that is no container is just its
# text. Catches an empty container written across two lines.
def test_empty_containers_and_scalars_are_one_token() raises:
    assert_equal(_pretty_of("{}"), "{}")
    assert_equal(_pretty_of("[]"), "[]")
    assert_equal(_pretty_of('{"o":{},"a":[]}'), '{\n  "o": {},\n  "a": []\n}')
    assert_equal(_pretty_of("null"), "null")
    assert_equal(_pretty_of("true"), "true")
    assert_equal(_pretty_of("-12"), "-12")
    assert_equal(_pretty_of('"x"'), '"x"')
    assert_equal(_pretty_of("[1, 2]"), "[\n  1,\n  2\n]")


# Proves a string is escaped as serde writes it: the quote, the backslash, line
# feed, carriage return, tab, backspace and form feed as two characters, any
# other control as `\u00xx` in lower case, and everything else (a slash, DEL, a
# character outside ASCII) as it is; keys are escaped the same way. Catches an
# escape serde does not make, and one it does.
def test_strings_are_escaped_as_serde_escapes_them() raises:
    var text = '{"k\\"":"a\\"b\\\\c\\n\\r\\t\\b\\f\\u0001\\u001f/\\u007fé"}'
    var want = '{\n  "k\\"": "a\\"b\\\\c\\n\\r\\t\\b\\f\\u0001\\u001f/' + chr(0x7F) + 'é"\n}'
    assert_equal(_pretty_of(text), want)


# Proves members come out in the order they were set, not sorted, and that
# numbers are kept as written (a 64-bit number whole, a fraction and an exponent
# as they were). Catches a writer that sorts keys or rounds a number.
def test_members_keep_their_order_and_numbers_their_text() raises:
    var got = _pretty_of('{"z":18446744073709551615,"a":-9223372036854775808,"m":1.5,"e":1e3}')
    var want = '{\n  "z": 18446744073709551615,\n  "a": -9223372036854775808,\n  "m": 1.5,\n  "e": 1e3\n}'
    assert_equal(got, want)


# Proves the bytes and the text are one writer: to_pretty gives the bytes of
# to_pretty_text, with no line feed at the end. Catches a trailing newline.
def test_the_bytes_are_the_text_without_a_line_feed() raises:
    var value = parse('{"a":[1]}')
    var bytes = to_pretty(value)
    var text = to_pretty_text(value)
    assert_equal(len(bytes), text.byte_length())
    assert_equal(Int(bytes[len(bytes) - 1]), 0x7D)
    assert_equal(String(unsafe_from_utf8=Span(bytes)), text)


# Proves each step record the Rust crate wrote at tag v0.0.64, read and written
# again, is the same bytes: pretty-printed with two spaces, nested objects and a
# null, a record of a newer schema with a field of its own, a record whose
# `reason` is absent (unknown-field.json is written by hand on one line, so it is
# not one the Rust crate wrote). Catches any difference from serde_json in the layout of a
# record the Rust releases already wrote.
def test_the_records_the_rust_crate_wrote_are_written_again_byte_for_byte() raises:
    for name in ["pending", "running", "done", "finished", "reason-absent", "newer-schema"]:
        var path = "golden/kbf/" + name + ".json"
        var wrote = read_text(path)
        assert_true(wrote.byte_length() > 0, path)
        assert_equal(_pretty_of(wrote), wrote, path)
        assert_equal(len(to_pretty(parse(wrote))), len(read_file(path)), path)


# Proves the compact form is komira's `serialize`, and it writes the record kbf's
# CI pinned, one line, no spaces, byte for byte. Catches a compact writer that
# adds a space or reorders members.
def test_the_pinned_compact_record_is_written_again_byte_for_byte() raises:
    var wrote = read_text("golden/kbf/kbf-ci-pinned.json")
    assert_equal(parse(wrote).serialize(), wrote)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
