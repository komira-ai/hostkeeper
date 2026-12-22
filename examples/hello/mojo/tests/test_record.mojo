# =============================================================================
# hello tests: the record (port of the tests of examples/hello/src/record.rs).
# =============================================================================
#
# One file per key, written whole; a slot key read back as its slot, and
# refused when it holds something else; the slot markers; and the lock: a
# second open of a held record is refused until the first lets go.
# =============================================================================

from runtime_paths import test_tmpdir
from std.os.path import exists
from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hello.fakes import AsRoot
from hello.record import Record, Slot


def _dir(name: String) raises -> String:
    return test_tmpdir() + "/" + name + "/record"


def _open(name: String) raises -> Record:
    var stat = AsRoot()
    return Record.open(_dir(name), stat)


def test_a_key_is_written_read_and_removed() raises:
    var record = _open("keys")
    assert_false(Bool(record.get("next")))
    record.set_slot("next", Slot.B)
    assert_equal(record.get("next").value(), "b")
    assert_true(record.slot("next").value() == Slot.B)
    record.set("prepared", "")
    assert_true(record.has("prepared"))
    record.remove("prepared")
    assert_false(record.has("prepared"))
    # Removing what is not there is no failure.
    record.remove("prepared")


def test_a_slot_key_holding_something_else_is_refused() raises:
    var record = _open("garbage")
    record.set("active", "c\n")
    try:
        _ = record.slot("active")
    except e:
        assert_equal(
            e.said.detail.value(), 'the record key active holds "c", not a slot'
        )
        return
    raise Error("the key was read as a slot")


def test_the_slots_and_their_markers() raises:
    assert_true(Slot.A.other() == Slot.B)
    assert_true(Slot.B.other() == Slot.A)
    var record = _open("markers")
    record.mark(Slot.A)
    var slots = record.dir + "/slots"
    assert_true(exists(slots + "/a"))
    var refused = String()
    try:
        record.remove_slots()
    except e:
        assert_equal(String(e.said.class_.as_str()), "environment")
        refused = e.said.detail.value()
    assert_true(refused.startswith("cannot remove " + slots + ": "))
    assert_true(exists(slots + "/a"))
    record.unmark(Slot.A)
    record.unmark(Slot.A)
    record.remove_slots()
    assert_false(exists(slots))
    record.remove_slots()


def test_a_held_record_is_refused_until_it_is_let_go() raises:
    var first = _open("lock")
    var dir = _dir("lock")
    var stat = AsRoot()
    var refused = String()
    try:
        _ = Record.open(dir, stat)
    except e:
        refused = e.said.detail.value()
    assert_equal(refused, "another step holds the record")
    _ = first^
    _ = _open("lock")


def test_a_record_that_cannot_be_made_is_an_environment_failure() raises:
    var file = test_tmpdir() + "/not-a-dir"
    with open(file, "w") as f:
        f.write("")
    var stat = AsRoot()
    try:
        _ = Record.open(file + "/record", stat)
    except e:
        assert_equal(String(e.said.class_.as_str()), "environment")
        assert_true(
            e.said.detail.value().startswith("cannot open the record directory " + file + "/record: ")
        )
        return
    raise Error("a record was made under a file")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
