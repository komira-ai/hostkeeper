# =============================================================================
# test_inventory_matching.mojo -- how a request's claims match the inventory's records.
# =============================================================================
#
# Ports the two matching tests of crates/hostkeeper-coordinator/src/inventory_tests.rs
# (`a_request_matches_one_record_none_or_several_and_is_never_guessed` and
# `a_field_absent_from_the_record_does_not_constrain_the_match`) and the two pure tests of
# crates/hostkeeper-coordinator/src/inventory_window_tests.rs (`a_record_matches_exactly_only_what_the_coordinator_approves_by`
# and `marking_a_record_used_leaves_a_used_or_missing_record_alone`). The index test is in test_host_inventory.mojo.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_coordinator_store.inventory import InventoryRecord

from hostkeeper_coordinator_groups.claims import Claims
from hostkeeper_coordinator_groups.inventory_match import InventoryMatch, mark_used, match_claims, matches_exactly, record_matches
from hostkeeper_coordinator_groups.testing_inventory import linux, record, strs


def _matched(claims: Claims, records: List[InventoryRecord]) -> String:
    """The host id of the one record `claims` match, or `-` for none and `?` for several."""
    var found = match_claims(claims, records)
    if found.kind == InventoryMatch.MATCHED:
        return records[found.at].host_id.copy()
    if found.kind == InventoryMatch.UNMATCHED:
        return String("-")
    return String("?")


def _mac(serial: String, addresses: List[String]) -> Claims:
    var claims = linux(addresses.copy(), "")
    claims.mac_serial = serial.copy()
    return claims^


# Proves: a request matches a record by a data MAC in any spelling, with no BMC claim or the record's own (an unreadable BMC claim
# is no claim, another interface does not stop it); a BMC claim alone, one that contradicts the record, an address that is no MAC
# and no claim at all match nothing; two matching records are ambiguous with both named, sorted; a Mac matches by its serial
# without case, never by MAC, and a record without a serial is not matched by one.
# Catches: a match that guesses.
def test_a_request_matches_one_record_none_or_several_and_is_never_guessed() raises:
    var records = List[InventoryRecord]()
    records.append(record("db-1", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01", ""))
    records.append(record("db-2", strs("0c:c4:7a:00:00:12"), "0c:c4:7a:00:00:11", ""))
    records.append(record("mac-1", List[String](), "", "C02X1"))
    assert_equal(_matched(linux(strs("0C-C4-7A-00-00-02"), "0C:C4:7A:00:00:01"), records), "db-1")
    assert_equal(_matched(linux(strs("02:42:ac:11:00:02", "0c:c4:7a:00:00:02"), ""), records), "db-1")
    assert_equal(_matched(linux(strs("0c:c4:7a:00:00:02"), "not a mac"), records), "db-1")
    var none = List[Claims]()
    none.append(linux(strs("0c:c4:7a:00:00:99"), ""))
    none.append(linux(List[String](), "0c:c4:7a:00:00:01"))
    none.append(linux(strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:11"))
    none.append(linux(strs("80:00:02:08:fe:80:00:00:00:00:00:00:0c:c4:7a:00:00:02"), ""))
    none.append(linux(List[String](), ""))
    for i in range(len(none)):
        assert_equal(_matched(none[i], records), "-", String(i))
    var several = match_claims(linux(strs("0c:c4:7a:00:00:12", "0c:c4:7a:00:00:02"), ""), records)
    assert_equal(several.kind, InventoryMatch.AMBIGUOUS)
    assert_equal(len(several.ids), 2)
    assert_equal(several.ids[0], "db-1")
    assert_equal(several.ids[1], "db-2")
    assert_equal(_matched(_mac("c02x1", List[String]()), records), "mac-1")
    assert_equal(_matched(_mac("C02X9", strs("0c:c4:7a:00:00:02")), records), "-")
    var serial_less = List[InventoryRecord]()
    serial_less.append(record("db-1", strs("0c:c4:7a:00:00:02"), "", ""))
    assert_equal(_matched(_mac("C02X1", List[String]()), serial_less), "-")


# Proves: a record the operator left without a BMC MAC accepts a host that reports one, a record's own BMC MAC refuses another
# BMC, and a record with every field empty matches no host.
# Catches: a record the operator left without a BMC MAC refusing a host that reports one (the claim was compared with the empty
# text), a record's own BMC MAC no longer refusing another BMC, and a record with every field empty matching a host.
def test_a_field_absent_from_the_record_does_not_constrain_the_match() raises:
    var no_bmc = List[InventoryRecord]()
    no_bmc.append(record("db-1", strs("0c:c4:7a:00:00:02"), "", ""))
    assert_equal(_matched(linux(strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01"), no_bmc), "db-1")
    var with_bmc = List[InventoryRecord]()
    with_bmc.append(record("db-1", strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01", ""))
    assert_equal(_matched(linux(strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:11"), with_bmc), "-")
    var empty = List[InventoryRecord]()
    empty.append(record("db-1", List[String](), "", ""))
    var claims = List[Claims]()
    claims.append(linux(strs("0c:c4:7a:00:00:02"), "0c:c4:7a:00:00:01"))
    claims.append(linux(strs("0c:c4:7a:00:00:02"), ""))
    claims.append(linux(List[String](), "0c:c4:7a:00:00:01"))
    claims.append(linux(List[String](), ""))
    claims.append(_mac("C02X1", List[String]()))
    for i in range(len(claims)):
        assert_equal(_matched(claims[i], empty), "-", String(i))


def _window_record(var data: List[String], bmc: String, serial: String) -> InventoryRecord:
    var made = record("db-1", data^, bmc, serial)
    made.role = "storage"
    made.approve_until_unix = 1_800_000_060
    return made^


# Proves: a record matches a request exactly only where the match is what the coordinator approves by: a data MAC among the
# claimed addresses and, when the record holds a BMC MAC, that BMC MAC claimed (a request that claims none matches the record in
# the list but not exactly; one that claims another matches it not at all); a record without a BMC MAC is matched exactly by any
# claim of a BMC MAC; a Mac is matched by its serial, in any case, and its other claims do not decide; and a request that matches
# the record not at all matches it not exactly.
# Catches: an approval by a record whose BMC MAC the request never claimed.
def test_a_record_matches_exactly_only_what_the_coordinator_approves_by() raises:
    var data = "0c:c4:7a:00:00:02"
    var bmc = "0c:c4:7a:00:00:01"
    var held = _window_record(strs(data), bmc, "")
    var plain = _window_record(strs(data), "", "")
    var mac = _window_record(List[String](), bmc, "C02X1")
    var plain_mac = _window_record(List[String](), "", "C02X1")
    # (the data MAC and the BMC MAC) matched and exactly
    var c1 = linux(strs(data), "0C-C4-7A-00-00-01")
    assert_true(record_matches(held, c1))
    assert_true(matches_exactly(held, c1))
    # (the data MAC and no BMC MAC claimed) matched, not exactly
    var c2 = linux(strs(data), "")
    assert_true(record_matches(held, c2))
    assert_false(matches_exactly(held, c2))
    # (the data MAC and another BMC MAC) neither
    var c3 = linux(strs(data), "0c:c4:7a:00:00:99")
    assert_false(record_matches(held, c3))
    assert_false(matches_exactly(held, c3))
    # (a record with no BMC MAC and a BMC MAC claimed; and none claimed) both
    assert_true(record_matches(plain, linux(strs(data), bmc)))
    assert_true(matches_exactly(plain, linux(strs(data), bmc)))
    assert_true(record_matches(plain, linux(strs(data), "")))
    assert_true(matches_exactly(plain, linux(strs(data), "")))
    # (another data MAC) neither
    var c4 = linux(strs("0c:c4:7a:00:00:77"), bmc)
    assert_false(record_matches(held, c4))
    assert_false(matches_exactly(held, c4))
    # (a Mac's serial in another case, its BMC claim not decided) both
    var c5 = _mac("c02x1", List[String]())
    assert_true(record_matches(mac, c5))
    assert_true(matches_exactly(mac, c5))
    # (another Mac serial) neither
    var c6 = _mac("C02X2", List[String]())
    assert_false(record_matches(plain_mac, c6))
    assert_false(matches_exactly(plain_mac, c6))


# Proves: marking a record used marks the first record of the host id that is unused, and nothing when there is none or it is
# used already.
# Catches: a used record marked used again by a later approval, or one that is not there made.
def test_marking_a_record_used_leaves_a_used_or_missing_record_alone() raises:
    var records = List[InventoryRecord]()
    records.append(_window_record(List[String](), "", ""))
    records[0].host_id = "db-1"
    records.append(_window_record(List[String](), "", ""))
    records[1].host_id = "db-2"
    mark_used(records, "db-2", "r1", 1_800_000_001)
    mark_used(records, "db-2", "r2", 1_800_000_002)
    mark_used(records, "db-9", "r3", 1_800_000_003)
    assert_false(Bool(records[0].used))
    assert_equal(records[1].used.value().request_id, "r1")
    assert_equal(records[1].used.value().at_unix, 1_800_000_001)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
