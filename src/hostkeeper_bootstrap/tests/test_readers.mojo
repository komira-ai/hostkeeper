# =============================================================================
# test_readers.mojo -- the reads of a parsed TOML value and of a property list that answer nothing for a value of another kind.
# =============================================================================
#
# New in this port (the Rust reads through serde): `hostkeeper_bootstrap._readers` is the one place that catches an error of komira's `toml`
# and `plist` accessors, so its answers for a value of the wrong kind are pinned here.
# =============================================================================

from plist import PlistKind, PlistValue
from std.testing import TestSuite, assert_equal, assert_false, assert_true
from toml import TomlValue, parse_toml

from hostkeeper_bootstrap._readers import (
    bool_of,
    element,
    int_of,
    key_list,
    member,
    plist_child,
    plist_flag,
    plist_int,
    plist_item,
    plist_keys,
    plist_text,
    text_of,
)


def _document() raises -> TomlValue:
    return parse_toml('name = "x"\ncount = 3\nflag = true\nlist = ["a", "b"]\n[table]\ninner = 1\n'.as_bytes())


# Proves a member, an element, the keys and each scalar of a TOML value are read when the value is of the kind asked for. Catches a
# reader that answers nothing for a value it should have found.
def test_toml_values_of_the_right_kind_are_read() raises:
    var document = _document()
    assert_equal(text_of(member(document, "name").value()).value(), "x")
    assert_equal(int_of(member(document, "count").value()).value(), Int64(3))
    assert_true(bool_of(member(document, "flag").value()).value())
    assert_equal(text_of(element(member(document, "list").value(), 1).value()).value(), "b")
    var keys = key_list(document)
    assert_equal(len(keys), 5)
    assert_equal(keys[0], "name")


# Proves a member that is not there, an element past the end, the keys of a value that is no table and a scalar of another kind are each
# answered with nothing. Catches a reader that raises, or answers a value, for a value of another kind.
def test_toml_values_of_another_kind_answer_nothing() raises:
    var document = _document()
    assert_false(Bool(member(document, "absent")))
    assert_false(Bool(member(member(document, "name").value(), "x")))
    assert_false(Bool(element(member(document, "list").value(), 2)))
    assert_false(Bool(element(document, 0)))
    assert_equal(len(key_list(member(document, "list").value())), 0)
    assert_false(Bool(text_of(member(document, "count").value())))
    assert_false(Bool(int_of(member(document, "name").value())))
    assert_false(Bool(bool_of(member(document, "name").value())))


# Proves the children, items, strings, booleans and integers of a property list are read when the value is of the kind asked for. Catches a
# reader that answers nothing for a value it should have found.
def test_plist_values_of_the_right_kind_are_read() raises:
    var dictionary = PlistValue(PlistKind.DICTIONARY)
    dictionary.insert("s", PlistValue(string="text"))
    dictionary.insert("b", PlistValue(boolean=True))
    dictionary.insert("i", PlistValue(integer=Int64(-4)))
    var array = PlistValue(PlistKind.ARRAY)
    array.append(PlistValue(string="first"))
    dictionary.insert("a", array^)
    assert_equal(len(plist_keys(dictionary)), 4)
    assert_equal(plist_text(plist_child(dictionary, "s").value()).value(), "text")
    assert_true(plist_flag(plist_child(dictionary, "b").value()).value())
    assert_equal(plist_int(plist_child(dictionary, "i").value()).value(), Int64(-4))
    assert_equal(plist_text(plist_item(plist_child(dictionary, "a").value(), 0).value()).value(), "first")


# Proves the keys of a value that is no dictionary, a child it lacks, an item past the end and a scalar of another kind are each answered
# with nothing. Catches a reader that raises, or answers a value, for a value of another kind.
def test_plist_values_of_another_kind_answer_nothing() raises:
    var text = PlistValue(string="text")
    assert_equal(len(plist_keys(text)), 0)
    assert_false(Bool(plist_child(text, "x")))
    assert_false(Bool(plist_item(text, 0)))
    assert_false(Bool(plist_text(PlistValue(boolean=True))))
    assert_false(Bool(plist_flag(text)))
    assert_false(Bool(plist_int(text)))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
