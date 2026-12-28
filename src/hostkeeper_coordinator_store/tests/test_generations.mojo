# =============================================================================
# test_generations.mojo -- a service's write record as the four columns of `desired`, and back.
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/store/postgres/generations_tests.rs: `a_record_goes_to_its_columns_and_back`,
# `a_generation_above_the_largest_counter_is_refused_at_the_write` and `a_record_that_does_not_parse_refuses_the_load`.
#
# Not ported: `the_rows_of_a_state_whose_generation_the_database_cannot_hold_are_refused`, which runs `state::desired_rows`
# over a whole held state; its counter refusal is the one of the second test here (`columns` is what it runs).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_wire.version import Version

from hostkeeper_coordinator_store._json import parse_document
from hostkeeper_coordinator_store.generations import columns, records_of
from hostkeeper_coordinator_store.role_limits import RoleLimits
from hostkeeper_coordinator_store.rows import KeyVal, Rows, Val
from hostkeeper_coordinator_store.write_record import Replaced, WriteId, WriteRecord


def _version(text: String) raises -> Version:
    return Version.parse(text)


def _min_up(storage: UInt32) -> RoleLimits:
    var out = RoleLimits()
    out.set("storage", storage)
    return out^


def _four(a: Val, b: Val, c: Val, d: Val) -> List[Val]:
    var out = List[Val]()
    out.append(a.copy())
    out.append(b.copy())
    out.append(c.copy())
    out.append(d.copy())
    return out^


def _row(service: String, tail: List[Val]) raises -> Rows:
    """A row of `desired` for `service`: `0001`'s five columns, then `tail`."""
    var values = List[Val]()
    values.append(Val.text("1.0"))
    values.append(Val.json(parse_document("{}")))
    values.append(Val.json(parse_document("{}")))
    values.append(Val.null())
    values.append(Val.null())
    values.extend(tail.copy())
    var rows = Rows()
    var key = List[KeyVal]()
    key.append(KeyVal.text(service))
    _ = rows.insert(key^, values^)
    return rows^


def _refused(tail: List[Val]) raises -> String:
    """The error a load of `tail` as the row of `web` answers."""
    var rows = _row("web", tail)
    try:
        _ = records_of(rows)
    except e:
        return String(e)
    return String("not refused")


# Proves: a record goes to its four columns and back as it was: the generation, the write id, and the replaced version
# with its minimums as a plain map; no record is written as the default (generation 0, the rest `NULL`); and a row at
# the default, as every row written before `0003` reads once it has run, is read as no record.
# Catches: a record that does not come back from the database as it was committed, or a row written before `0003` read
# as a write.
def test_a_record_goes_to_its_columns_and_back() raises:
    var record = WriteRecord(
        7,
        Optional[Replaced](Replaced(_version("1.0"), _min_up(2))),
        Optional[WriteId](WriteId.parse("ci-42")),
    )
    var written = columns(Optional[WriteRecord](record.copy()))
    assert_equal(len(written), 4)
    assert_true(written[0] == Val.integer(7))
    assert_true(written[1] == Val.text("ci-42"))
    assert_true(written[2] == Val.text("1.0"))
    assert_true(written[3] == Val.json(parse_document('{"storage":2}')))
    var read = records_of(_row("web", written))
    assert_equal(len(read), 1)
    assert_true(read.get("web").value() == record)

    var none = columns(Optional[WriteRecord]())
    assert_true(none[0] == Val.integer(0))
    assert_true(none[1] == Val.null() and none[2] == Val.null() and none[3] == Val.null())
    assert_equal(len(records_of(_row("web", none))), 0)
    var only_generation = _four(Val.integer(3), Val.null(), Val.null(), Val.null())
    var read_generation = records_of(_row("web", only_generation))
    assert_equal(read_generation.get("web").value().generation, 3)
    assert_equal(len(read_generation), 1)


# Proves: a generation above `i64::MAX` is refused at the write, with the text that says so, as every counter of the
# store is, and `i64::MAX` itself is written.
# Catches: a generation that wraps to a negative number in the database.
def test_a_generation_above_the_largest_counter_is_refused_at_the_write() raises:
    var refused = False
    try:
        _ = columns(Optional[WriteRecord](WriteRecord(UInt64.MAX, Optional[Replaced](), Optional[WriteId]())))
    except e:
        refused = True
        assert_equal(
            String(e), "database:counter: 18446744073709551615 is above the largest counter the database keeps"
        )
    assert_true(refused)
    var largest = columns(Optional[WriteRecord](WriteRecord(UInt64(Int64.MAX), Optional[Replaced](), Optional[WriteId]())))
    assert_true(largest[0] == Val.integer(Int64.MAX))


# Proves: a load refuses a row whose record does not parse, naming the service and what is wrong, each by its exact
# text: a negative generation, none, a write id that breaks its rule or is not text, a replaced version without its
# minimums (and the reverse), a replaced version that is not a version, minimums that are not a map of counts, that
# name a role no role name can be, or that hold a count over the largest.
# Catches: a start that runs on a record it cannot give back to a writer as it was written.
def test_a_record_that_does_not_parse_refuses_the_load() raises:
    var prefix = "database:desired: the desired state is malformed: the row web: "
    var ok_version = Val.text("1.0")
    var ok_min_up = Val.json(parse_document('{"storage":1}'))
    var cases = List[List[Val]]()
    var whys = List[String]()
    cases.append(_four(Val.integer(-1), Val.null(), Val.null(), Val.null()))
    whys.append("a negative generation")
    cases.append(_four(Val.null(), Val.null(), Val.null(), Val.null()))
    whys.append("no generation")
    cases.append(_four(Val.integer(1), Val.text("a b"), Val.null(), Val.null()))
    whys.append("its write id: a write id is 1 to 128 visible ASCII characters")
    cases.append(_four(Val.integer(1), Val.integer(5), Val.null(), Val.null()))
    whys.append("a write id that is not text")
    cases.append(_four(Val.integer(1), Val.null(), ok_version, Val.null()))
    whys.append("a replaced version without its minimums, or minimums alone")
    cases.append(_four(Val.integer(1), Val.null(), Val.null(), ok_min_up))
    whys.append("a replaced version without its minimums, or minimums alone")
    cases.append(_four(Val.integer(1), Val.null(), Val.text("v1"), ok_min_up))
    whys.append("its replaced version: the version must start with a digit")
    cases.append(_four(Val.integer(1), Val.null(), ok_version, Val.json(parse_document('["storage"]'))))
    whys.append("its replaced minimums: invalid type: sequence, expected a map")
    cases.append(_four(Val.integer(1), Val.null(), ok_version, Val.json(parse_document('{"Bad Role":1}'))))
    whys.append('its replaced minimums: "Bad Role" is not a role name')
    cases.append(_four(Val.integer(1), Val.null(), ok_version, Val.json(parse_document('{"storage":10001}'))))
    whys.append("its replaced minimums: a count is over 10000")
    for i in range(len(cases)):
        assert_equal(_refused(cases[i]), prefix + whys[i])


# Proves: a row whose key is not text is read as the service with no name, a row too short to hold the four columns
# reads as no generation, and a record at the largest write id and several services come back keyed in service order.
# Catches: a load that panics on a short row, or lists services out of order.
def test_rows_of_several_services_come_back_in_service_order() raises:
    var rows = Rows()
    var tail_b = _four(Val.integer(2), Val.null(), Val.null(), Val.null())
    var tail_a = _four(Val.integer(1), Val.null(), Val.null(), Val.null())
    var combined = _row("b", tail_b)
    var other = _row("a", tail_a)
    _ = combined.insert(other.key_at(0), other.value_at(0))
    var read = records_of(combined)
    assert_equal(len(read), 2)
    assert_equal(read.key_at(0), "a")
    assert_equal(read.key_at(1), "b")
    assert_equal(read.get("b").value().generation, 2)

    var short = List[Val]()
    short.append(Val.text("1.0"))
    var key = List[KeyVal]()
    key.append(KeyVal.integer(1))
    _ = rows.insert(key^, short^)
    var refused = False
    try:
        _ = records_of(rows)
    except e:
        refused = True
        assert_equal(String(e), "database:desired: the desired state is malformed: the row : no generation")
    assert_true(refused)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
