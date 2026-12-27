# =============================================================================
# test_types_write_record.mojo -- WriteId, Replaced and WriteRecord: the data the store keeps of a service's writes.
# =============================================================================
#
# Ports the Rust test `a_write_id_is_one_to_128_visible_ascii_characters` of
# crates/hostkeeper-coordinator/src/write_record_tests.rs. Skipped, as tests of logic that is not ported
# (`WriteRecord::after`, `WriteAsk`, `WriteError`, and the stores they run over):
# `a_write_raises_the_generation_and_keeps_its_own_id`, `a_precondition_admits_only_the_generation_now`,
# `an_accepted_write_raises_the_generation_even_for_an_identical_set`,
# `a_stale_if_generation_is_refused_generation_conflict_and_changes_nothing` and
# `the_file_store_keeps_no_record_and_refuses_what_needs_one`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.write_record import MAX_WRITE_ID, BadWriteId, Replaced, WriteId, WriteRecord


def _rep(text: String, n: Int) -> String:
    var out = String()
    for _ in range(n):
        out += text
    return out^


def _id(text: String) raises -> WriteId:
    return WriteId.parse(text)


def _taken(text: String) -> Bool:
    try:
        _ = WriteId.parse(text)
        return True
    except:
        return False


def _replaced(version: String, storage: UInt32) raises -> Replaced:
    var min_up = RoleLimits()
    min_up.set("storage", storage)
    return Replaced(Version.parse(version), min_up^)


# Proves a write id is 1 to 128 visible ASCII characters, `!` to `~`: one character and 128 are taken, and the empty
# id, 129 characters, a space, a tab, a DEL and a character beyond ASCII are each refused with the text that says the
# rule. Catches a write id the record could not give back as sent (a space or a control character in a log line, a
# multi-byte character), or one of any length.
def test_a_write_id_is_one_to_128_visible_ascii_characters() raises:
    assert_equal(MAX_WRITE_ID, 128)
    var taken = List[String]()
    taken.append("a")
    taken.append("!~")
    taken.append("build-42/attempt.1")
    taken.append(_rep("x", MAX_WRITE_ID))
    for i in range(len(taken)):
        assert_equal(_id(taken[i]).as_str(), taken[i])
        assert_equal(String(_id(taken[i])), taken[i])
    var refused = List[String]()
    refused.append("")
    refused.append(_rep("x", MAX_WRITE_ID + 1))
    refused.append("a b")
    refused.append("a\tb")
    refused.append("a" + chr(127))
    refused.append("é")
    for i in range(len(refused)):
        var failed = False
        try:
            _ = WriteId.parse(refused[i])
        except e:
            failed = True
            assert_equal(String(e), "a write id is 1 to 128 visible ASCII characters")
            assert_true(e == BadWriteId())
            assert_false(e != BadWriteId())
        assert_true(failed)
    assert_false(_taken(" "))
    assert_true(_taken("~"))
    assert_true(_id("w1") == _id("w1"))
    assert_true(_id("w1") != _id("w2"))


# Proves the record of a service never written is generation 0 with nothing else, and that two records are equal only
# when the generation, the replaced version and minimums and the write id are all equal. Catches an equality that
# ignores the replaced minimums or the write id, which would let a lost write pass as landed.
def test_a_record_equals_another_only_when_every_part_is_equal() raises:
    var none = WriteRecord()
    assert_equal(none.generation, UInt64(0))
    assert_false(Bool(none.replaced))
    assert_false(Bool(none.write_id))
    assert_true(none == WriteRecord())
    assert_true(none != WriteRecord(1, Optional[Replaced](), Optional[WriteId]()))
    var full = WriteRecord(3, Optional[Replaced](_replaced("1.0", 3)), Optional[WriteId](_id("w3")))
    assert_true(full == WriteRecord(3, Optional[Replaced](_replaced("1.0", 3)), Optional[WriteId](_id("w3"))))
    assert_true(full != WriteRecord(4, Optional[Replaced](_replaced("1.0", 3)), Optional[WriteId](_id("w3"))))
    assert_true(full != WriteRecord(3, Optional[Replaced](_replaced("1.0", 2)), Optional[WriteId](_id("w3"))))
    assert_true(full != WriteRecord(3, Optional[Replaced](_replaced("2.0", 3)), Optional[WriteId](_id("w3"))))
    assert_true(full != WriteRecord(3, Optional[Replaced](), Optional[WriteId](_id("w3"))))
    assert_true(full != WriteRecord(3, Optional[Replaced](_replaced("1.0", 3)), Optional[WriteId](_id("w4"))))
    assert_true(full != WriteRecord(3, Optional[Replaced](_replaced("1.0", 3)), Optional[WriteId]()))
    assert_true(WriteRecord(3, Optional[Replaced](), Optional[WriteId]()) != full)


# Proves the replaced state holds the version and the minimums as they were, read back from the JSON column, and compares
# on both. Catches minimums stored as another map than the column's.
def test_a_replaced_state_holds_its_version_and_minimums() raises:
    var min_up = RoleLimits.from_json(parse_document('{"storage":3,"frontend":0}'))
    var replaced = Replaced(Version.parse("1.0"), min_up^)
    assert_equal(replaced.version.as_str(), "1.0")
    assert_equal(replaced.min_up.min_up_of("storage"), UInt32(3))
    assert_true(replaced != _replaced("1.0", 3))
    assert_true(_replaced("1.0", 3) == _replaced("1.0", 3))


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
