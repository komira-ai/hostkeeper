# =============================================================================
# test_toml_shape.mojo -- the shape checks of the console files' TOML and their serde-shaped refusal texts (toml_shape.mojo).
# =============================================================================
#
# Ports: nothing by name. The Rust crate reads its files with serde's derives (deny_unknown_fields), whose texts the tests of the
# three files pin (crates/hostkeeper-console/src/operators_tests.rs, crates/hostkeeper-console/src/targets_tests.rs and
# crates/hostkeeper-console/src/credential_tests.rs); the checks that produce those texts here are hand-written, so each is
# tested on its own.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import TomlValue

from hostkeeper_console.toml_shape import (
    ShapeError,
    at_of,
    bool_of,
    entries_of,
    first_line,
    get_of,
    invalid_type,
    keys_of,
    missing_field,
    parse_document,
    string_of,
    unknown_field,
)


def _document(text: String) raises ShapeError -> TomlValue:
    return parse_document(text.as_bytes())


def _described(text: String, key: String) raises ShapeError -> String:
    var document = _document(text)
    var value = get_of(document, key)
    return String(invalid_type(value, String("a string")))


# Proves: only the first line of a refusal is kept, whole when it has one line.
# Catches: a refusal that quotes the file's following lines.
def test_a_refusal_keeps_its_first_line() raises:
    assert_equal(first_line("one\ntwo"), "one")
    assert_equal(first_line("one"), "one")
    assert_equal(first_line(""), "")


# Proves: a document that is not UTF-8 is refused with the text serde's reader gives, and one that is not TOML with the first line
# of the parser's refusal, naming nothing of the file.
# Catches: a refusal that prints the file's text, which may hold the credential.
def test_a_document_that_is_not_toml_is_refused_in_a_line() raises:
    var bytes = List[UInt8]()
    bytes.append(0xFF)
    bytes.append(0xFE)
    var not_text = String()
    try:
        _ = parse_document(bytes)
    except e:
        not_text = e.text
    assert_equal(not_text, "stream did not contain valid UTF-8")
    var broken = String()
    try:
        _ = parse_document(String("a = \nb = 1\n").as_bytes())
    except e:
        broken = e.text
    assert_true(len(broken.as_bytes()) > 0)
    assert_false("\n" in broken)


# Proves: an unknown key names the keys the file takes: one, two joined by `or`, and more as `one of` a list; a missing key names
# itself.
# Catches: an unknown-key text that differs from serde's, which operators read in their logs.
def test_the_refusal_of_a_key_lists_what_is_expected() raises:
    var one = List[String]()
    one.append("a")
    assert_equal(String(unknown_field("x", one)), "unknown field `x`, expected `a`")
    var two = one.copy()
    two.append("b")
    assert_equal(String(unknown_field("x", two)), "unknown field `x`, expected `a` or `b`")
    var three = two.copy()
    three.append("c")
    assert_equal(String(unknown_field("x", three)), "unknown field `x`, expected one of `a`, `b`, `c`")
    assert_equal(String(missing_field("name")), "missing field `name`")


# Proves: a value of the wrong type is described as serde describes it: a string quoted, an integer, a boolean, a float, a
# sequence, a map and a datetime, each by its own words.
# Catches: a refusal that names the wrong type of a value, which sends the operator looking at the wrong key.
def test_a_value_of_the_wrong_type_is_described_by_its_type() raises:
    var text = String('s = "x"\ni = 7\nb = true\nf = 1.5\na = [1]\nt = { k = 1 }\nd = 2026-09-27T07:32:00Z\nn = false\n')
    assert_equal(_described(text, "s"), 'invalid type: string "x", expected a string')
    assert_equal(_described(text, "i"), "invalid type: integer `7`, expected a string")
    assert_equal(_described(text, "b"), "invalid type: boolean `true`, expected a string")
    assert_equal(_described(text, "n"), "invalid type: boolean `false`, expected a string")
    assert_equal(_described(text, "f"), "invalid type: floating point `1.5`, expected a string")
    assert_equal(_described(text, "a"), "invalid type: sequence, expected a string")
    assert_equal(_described(text, "t"), "invalid type: map, expected a string")
    assert_equal(_described(text, "d"), "invalid type: datetime, expected a string")


# Proves: the accessors read a string, a boolean, a key, an element and the keys of a table in the file's order, and refuse a value
# of another type, a key the table lacks, an index past the array and the keys of what is no table, each in a line.
# Catches: an accessor that reads a value of another type as this one, or aborts on a missing key.
def test_the_accessors_read_their_type_and_refuse_another() raises:
    var document = _document(String('name = "a"\npower = true\nlist = [1, 2]\n'))
    var keys = keys_of(document)
    assert_equal(len(keys), 3)
    assert_equal(keys[0], "name")
    assert_equal(keys[2], "list")
    assert_equal(string_of(get_of(document, "name")), "a")
    assert_true(bool_of(get_of(document, "power")))
    assert_equal(String(at_of(get_of(document, "list"), 1).as_int()), "2")
    var refusals = List[String]()
    try:
        _ = string_of(get_of(document, "power"))
    except e:
        refusals.append(String(e))
    try:
        _ = bool_of(get_of(document, "name"))
    except e:
        refusals.append(String(e))
    try:
        _ = get_of(document, "absent")
    except e:
        refusals.append(String(e))
    try:
        _ = at_of(get_of(document, "list"), 5)
    except e:
        refusals.append(String(e))
    try:
        _ = keys_of(get_of(document, "name"))
    except e:
        refusals.append(String(e))
    assert_equal(refusals[0], "invalid type: boolean `true`, expected a string")
    assert_equal(refusals[1], 'invalid type: string "a", expected a boolean')
    for i in range(2, 5):
        assert_true(len(refusals[i].as_bytes()) > 0)
        assert_false("\n" in refusals[i])


# Proves: the entries of a document are the tables of its one array, in order, none when the document is empty; a key other than
# the array's, an array's key holding no sequence and an entry that is no table are each refused.
# Catches: a key that is ignored because it is not `operator` or `target`, which would let a misspelled file pass.
def test_the_entries_of_a_document_are_the_tables_of_its_array() raises:
    assert_equal(len(entries_of(_document(String("")), "operator")), 0)
    var two = entries_of(_document(String('[[operator]]\nname = "a"\n[[operator]]\nname = "b"\n')), "operator")
    assert_equal(len(two), 2)
    assert_equal(string_of(get_of(two[1], "name")), "b")
    var refusals = List[String]()
    try:
        _ = entries_of(_document(String("x = 1\n")), "operator")
    except e:
        refusals.append(String(e))
    try:
        _ = entries_of(_document(String("operator = 1\n")), "operator")
    except e:
        refusals.append(String(e))
    try:
        _ = entries_of(_document(String("operator = [1]\n")), "operator")
    except e:
        refusals.append(String(e))
    assert_equal(refusals[0], "unknown field `x`, expected `operator`")
    assert_equal(refusals[1], "invalid type: integer `1`, expected a sequence")
    assert_equal(refusals[2], "invalid type: integer `1`, expected a map")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
