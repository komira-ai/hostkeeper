# =============================================================================
# test_look_plist.mojo -- the plist port of a Mac's maintenance collectors: the dictionary of an XML and of a binary property list,
# a file that is not there, and each reason a file that is there gives none, over a scratch directory.
# =============================================================================
#
# The port of crates/hostkeeper-daemon/src/maintenance_plist_tests.rs (seven tests). Files read, staged by the BUCK `test_data` of
# this file: `fixtures/maintenance/plist/{version.xml,version.binary,array.xml}.plist` from
# //crates/hostkeeper-daemon:tests/fixtures/maintenance.
#
# Deviations from the Rust: the dictionary is komira's `PlistValue` (a dictionary equals another whatever the order of its keys,
# as the Rust `Dictionary` does); the reason of a read that fails is the `IoError` text of `hostkeeper_steps._sys`, which is the
# operating system's text with its number, as the Rust `io::Error`.
#
# Tests:
#   test_an_xml_and_a_binary_property_list_give_the_same_dictionary  -- both forms of one list give the one dictionary, whole.
#       Catches a binary list read as another dictionary than its XML form.
#   test_a_file_that_is_not_there_gives_none  -- no file is none, not an error. Catches a missing file reported as a failure,
#       which would fail a look on a Mac that has no such preference file.
#   test_bytes_that_are_not_a_property_list_give_a_reason_without_a_byte_of_them  -- the reason names the path alone. Catches a
#       byte of the file in a reason.
#   test_a_property_list_whose_top_is_an_array_is_not_a_dictionary  -- an array on top is `<path> is not a dictionary`. Catches an
#       array read as a dictionary with no keys.
#   test_a_file_over_the_bound_is_refused_and_one_of_exactly_the_bound_is_read  -- one byte over is refused, exactly the bound is
#       read. Catches an unbounded read, and a bound off by one.
#   test_a_directory_at_the_path_cannot_be_read  -- a directory is a read failure naming the path and the system's reason.
#       Catches a directory read as an empty list.
#   test_a_path_under_a_file_cannot_be_opened  -- a file in place of a directory fails naming the path and the reason. Catches a
#       path under a file read as absent.
#   test_a_key_is_on_by_one_rule  -- a boolean when true, an integer when not 0 (also one above the signed range), any other
#       value whenever it is there, and a key a dictionary lacks is none. Catches an off key read as on, or the reverse.
#   test_the_keys_and_elements_of_a_value_are_read_or_none  -- a dictionary's keys, an array's element, and none for another
#       kind or a place past the end. Catches a failure of the value's own accessors raised to a collector.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from plist import PlistKind, PlistValue

from hostkeeper_steps._sys import IoError, join, mkdir_p

from hostkeeper_daemon_maintenance.collect_root import HostRoot
from hostkeeper_daemon_maintenance.look_plist import (
    MAX_PLIST_BYTES,
    HostPlists,
    Plists,
    dict_get,
    element_of,
    is_on,
    keys_of,
)
from hostkeeper_daemon_maintenance.testing_look import scratch
from hostkeeper_daemon_maintenance.testing_mac import fixture_bytes, fixture_text, put_bytes
from hostkeeper_daemon_maintenance.texts import split_once

comptime PATH = "/Library/Managed Preferences/example.plist"


def _host_with(name: String, bytes: List[UInt8]) raises IoError -> HostPlists:
    """A host whose file `PATH` holds `bytes`."""
    var root = scratch(name)
    put_bytes(root, PATH, bytes)
    return HostPlists(HostRoot.at(root))


def _expected() raises -> PlistValue:
    """The dictionary the fixtures hold."""
    var dictionary = PlistValue(PlistKind.DICTIONARY)
    dictionary.insert("CFBundleShortVersionString", PlistValue(string="27.2"))
    dictionary.insert("Enabled", PlistValue(boolean=True))
    dictionary.insert("Count", PlistValue(integer=3))
    var names = PlistValue(PlistKind.ARRAY)
    names.append(PlistValue(string="Deferrals"))
    names.append(PlistValue(string="CatalogURL"))
    dictionary.insert("Names", names^)
    return dictionary^


def _text_bytes(text: String) -> List[UInt8]:
    var bytes = List[UInt8]()
    for b in text.as_bytes():
        bytes.append(b)
    return bytes^


def _xml_of_size(size: Int) raises -> List[UInt8]:
    """An XML property list of exactly `size` bytes: the fixture with spaces before its last tags."""
    var text = fixture_text("plist/version.xml.plist")
    var parts = split_once(text, "</dict>").value()
    var pad = size - text.byte_length()
    var out = parts[0] + String(" ") * pad + "</dict>" + parts[1]
    return _text_bytes(out)


def _failure[P: Plists](plists: P, path: String) raises -> String:
    """The reason a file that is there gives no dictionary."""
    try:
        _ = plists.dictionary(path)
    except e:
        return e.copy()
    raise Error("a dictionary was read, a failure was expected")


# Proves an XML property list and a binary one with the same content give the same dictionary, whole. Catches a binary list read as
# another dictionary than its XML form.
def test_an_xml_and_a_binary_property_list_give_the_same_dictionary() raises:
    var xml = _host_with("look_plist_xml", fixture_bytes("plist/version.xml.plist"))
    var binary = _host_with("look_plist_binary", fixture_bytes("plist/version.binary.plist"))
    var from_xml = xml.dictionary(PATH)
    var from_binary = binary.dictionary(PATH)
    assert_true(Bool(from_xml) and from_xml.value() == _expected())
    assert_true(Bool(from_binary) and from_binary.value() == _expected())


# Proves a file that is not there is `None`, not an error. Catches a missing file reported as a failure, which would fail a look on
# a Mac that has no such preference file.
def test_a_file_that_is_not_there_gives_none() raises:
    var plists = HostPlists(HostRoot.at(scratch("look_plist_absent")))
    assert_true(not plists.dictionary(PATH))


# Proves bytes that are not a property list give the reason naming the path alone, with no byte of the file in it. Catches a byte of
# the file in a reason.
def test_bytes_that_are_not_a_property_list_give_a_reason_without_a_byte_of_them() raises:
    var plists = _host_with("look_plist_garbage", _text_bytes("this is not a property list\n"))
    assert_equal(_failure(plists, PATH), PATH + " is not a property list")


# Proves a property list whose top is an array is not a dictionary. Catches an array read as a dictionary with no keys.
def test_a_property_list_whose_top_is_an_array_is_not_a_dictionary() raises:
    var plists = _host_with("look_plist_array", fixture_bytes("plist/array.xml.plist"))
    assert_equal(_failure(plists, PATH), PATH + " is not a dictionary")


# Proves a file one byte over the bound is refused as too large, and one of exactly the bound that is a property list is read.
# Catches an unbounded read, and a bound off by one.
def test_a_file_over_the_bound_is_refused_and_one_of_exactly_the_bound_is_read() raises:
    var over = _host_with("look_plist_over", List[UInt8](length=MAX_PLIST_BYTES + 1, fill=32))
    assert_equal(_failure(over, PATH), PATH + " is larger than 1048576 bytes")
    var exact = _host_with("look_plist_exact", _xml_of_size(MAX_PLIST_BYTES))
    var found = exact.dictionary(PATH)
    assert_true(Bool(found) and found.value() == _expected())


# Proves a directory at the path is a read failure naming the path and the operating system's reason. Catches a directory read as
# an empty list.
def test_a_directory_at_the_path_cannot_be_read() raises:
    var root = scratch("look_plist_directory")
    mkdir_p(join(root, "Library/Managed Preferences/example.plist"))
    var plists = HostPlists(HostRoot.at(root))
    assert_equal(_failure(plists, PATH), PATH + " could not be read: " + IoError.os(21).message)


# Proves a file whose parent is a file cannot be opened, and the reason names the path and the operating system's reason. Catches
# a path under a file read as a file that is not there.
def test_a_path_under_a_file_cannot_be_opened() raises:
    var plists = _host_with("look_plist_under_file", List[UInt8]())
    var under = String(PATH) + "/inner.plist"
    assert_equal(_failure(plists, under), under + " could not be read: " + IoError.os(20).message)


# Proves a key is on by one rule: a boolean when true, an integer when not 0 (an integer above the signed range too), any other
# value (a string, a real, a dictionary, an array) whenever the key is there; and a key the dictionary lacks is none. Catches an off
# key read as on, a zero read as on, or a huge integer read as off.
def test_a_key_is_on_by_one_rule() raises:
    var dictionary = PlistValue(PlistKind.DICTIONARY)
    dictionary.insert("yes", PlistValue(boolean=True))
    dictionary.insert("no", PlistValue(boolean=False))
    dictionary.insert("zero", PlistValue(integer=0))
    dictionary.insert("one", PlistValue(integer=1))
    dictionary.insert("minus", PlistValue(integer=-1))
    dictionary.insert("huge", PlistValue(unsigned=UInt64.max))
    dictionary.insert("text", PlistValue(string=""))
    dictionary.insert("real", PlistValue(real=0.0))
    dictionary.insert("nested", PlistValue(PlistKind.ARRAY))
    var names = ["yes", "no", "zero", "one", "minus", "huge", "text", "real", "nested"]
    var on = [True, False, False, True, True, True, True, True, True]
    for i in range(len(names)):
        var value = dict_get(dictionary, names[i])
        assert_true(Bool(value), names[i])
        assert_equal(is_on(value.value()), on[i], names[i])
    assert_true(not dict_get(dictionary, "missing"))
    assert_true(not dict_get(PlistValue(string="a"), "yes"))


# Proves the keys of a dictionary are read in order, an element of an array by its place, and a value of another kind or a place
# past the end gives none. Catches a failure of the value's own accessors raised to a collector.
def test_the_keys_and_elements_of_a_value_are_read_or_none() raises:
    var dictionary = PlistValue(PlistKind.DICTIONARY)
    dictionary.insert("b", PlistValue(boolean=True))
    dictionary.insert("a", PlistValue(boolean=False))
    assert_equal(keys_of(dictionary), [String("b"), String("a")])
    assert_equal(len(keys_of(PlistValue(string="x"))), 0)
    var array = PlistValue(PlistKind.ARRAY)
    array.append(PlistValue(string="first"))
    assert_equal(element_of(array, 0).value().as_string(), "first")
    assert_true(not element_of(array, 1))
    assert_true(not element_of(dictionary, 0))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
