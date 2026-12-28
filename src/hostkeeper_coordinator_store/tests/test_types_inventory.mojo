# =============================================================================
# test_types_inventory.mojo -- the serde form of inventory.rs and inventory_window.rs: InventoryRecord and RecordUse.
# =============================================================================
#
# Ports the assertions of `a_record_with_a_window_is_written_and_read_back` (the name of the test around the ops file's
# `inventory` array) in crates/hostkeeper-coordinator/src/inventory_window_tests.rs: a record with no window is written
# without `approve_until_unix` and `used`, a record with both is written with them in field order, both read back, and a
# record with an unknown member (`window`) or a use with an unknown member (`by`) is refused. And the written form of
# `inventory_tests.rs` (`{"host_id":"db-1","data_macs":[...],"by":"operator","at_unix":...}`: role, host group, BMC MAC,
# serial and notes left out when empty). The platform is `#[serde(skip)]`: the tests assert it is neither written nor read.
# Not ported, because they test logic that is not ported: the matching, the window state and the operator calls (the rest
# of inventory_tests.rs, inventory_window_tests.rs, inventory_update_tests.rs, inventory_platform_tests.rs,
# inventory_memory_tests.rs, host_inventory_tests.rs).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse


def _refusal(text: String) raises -> String:
    try:
        _ = InventoryRecord.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _use_refusal(text: String) raises -> String:
    try:
        _ = RecordUse.from_json(parse_document(text))
    except e:
        return String(e)
    return String("read")


def _record(host: String, mac: String) -> InventoryRecord:
    var macs = List[String]()
    macs.append(mac)
    return InventoryRecord(
        host, String(), String(), macs^, String(), String(), String(), "operator", 1_800_000_000, 0,
        Optional[RecordUse](), Optional[Platform](),
    )


# Proves a record that names a host and a MAC only is written with `host_id`, `data_macs`, `by` and `at_unix` and nothing
# else, and reads back equal. Catches an empty text or a zero window written, which the release before refuses.
def test_a_plain_record_is_written_without_what_it_leaves_out() raises:
    var record = _record("db-1", "0c:c4:7a:00:00:02")
    var text = write_text(record.to_json())
    assert_equal(text, '{"host_id":"db-1","data_macs":["0c:c4:7a:00:00:02"],"by":"operator","at_unix":1800000000}')
    assert_equal(InventoryRecord.from_json(parse_document(text)), record)


# Proves a record with a role, a group, a BMC MAC, a serial, notes, a window and a use is written with every field in
# declaration order and reads back equal, and a record with only a window written has the use none. Catches a field
# dropped or moved in the write.
def test_a_full_record_round_trips_in_field_order() raises:
    var macs = List[String]()
    macs.append("0c:c4:7a:00:00:03")
    macs.append("0c:c4:7a:00:00:04")
    var record = InventoryRecord(
        "db-2", "storage", "lab", macs^, "0c:c4:7a:00:00:09", "S1", "rack 4", "operator", 1_800_000_000, 1_800_000_060,
        Optional[RecordUse](RecordUse(String("c") * 64, 1_800_000_001)), Optional[Platform](),
    )
    var text = write_text(record.to_json())
    assert_equal(
        text,
        '{"host_id":"db-2","role":"storage","host_group":"lab","data_macs":["0c:c4:7a:00:00:03","0c:c4:7a:00:00:04"],'
        + '"bmc_mac":"0c:c4:7a:00:00:09","serial":"S1","notes":"rack 4","by":"operator","at_unix":1800000000,'
        + '"approve_until_unix":1800000060,"used":{"request_id":"' + String("c") * 64 + '","at_unix":1800000001}}',
    )
    assert_equal(InventoryRecord.from_json(parse_document(text)), record)
    assert_true(record != _record("db-2", "x"))
    assert_true(
        String(record).startswith('InventoryRecord { host_id: "db-2", role: "storage", host_group: "lab", data_macs: ["0c:')
    )
    var windowed = _record("db-3", "m")
    windowed.approve_until_unix = 5
    assert_equal(
        write_text(windowed.to_json()),
        '{"host_id":"db-3","data_macs":["m"],"by":"operator","at_unix":1800000000,"approve_until_unix":5}',
    )
    assert_false(Bool(InventoryRecord.from_json(parse_document(write_text(windowed.to_json()))).used))


# Proves the platform is never written and never read: a record that has one is written as one without, a document that
# names a `platform` is refused as an unknown member, and a record read back has none. Catches a platform that leaks into
# the JSON (the ops file in the release before refuses a key it does not know).
def test_the_platform_is_not_part_of_the_json() raises:
    var record = _record("db-1", "m")
    record.platform = Optional[Platform](Platform.LINUX_ARM64)
    var text = write_text(record.to_json())
    assert_equal(text, write_text(_record("db-1", "m").to_json()))
    var read = InventoryRecord.from_json(parse_document(text))
    assert_false(Bool(read.platform))
    assert_true(read != record)
    assert_true(
        _refusal('{"host_id":"h","by":"o","at_unix":1,"platform":"linux-arm64"}').startswith("unknown field `platform`")
    )


# Proves a record with an unknown member (`window`), or one whose use has an unknown member (`by`), is refused with every
# field listed, as `deny_unknown_fields` does. Catches a record that skips an unknown key.
def test_an_unknown_member_of_a_record_or_a_use_is_refused() raises:
    var ok = String('"host_id":"db-3","data_macs":["m"],"by":"o","at_unix":1')
    assert_equal(_refusal("{" + ok + "}"), "read")
    assert_equal(
        _refusal("{" + ok + ',"window":1}'),
        "unknown field `window`, expected one of `host_id`, `role`, `host_group`, `data_macs`, `bmc_mac`, `serial`,"
        " `notes`, `by`, `at_unix`, `approve_until_unix`, `used`",
    )
    assert_equal(
        _refusal("{" + ok + ',"used":{"request_id":"x","at_unix":1,"by":"y"}}'),
        "unknown field `by`, expected `request_id` or `at_unix`",
    )
    assert_equal(_use_refusal('{"request_id":"x","at_unix":1}'), "read")
    assert_equal(_use_refusal('{"request_id":"x"}'), "missing field `at_unix`")
    assert_equal(_use_refusal('{"at_unix":1}'), "missing field `request_id`")
    assert_equal(String(RecordUse("r", 2)), 'RecordUse { request_id: "r", at_unix: 2 }')
    assert_true(RecordUse("r", 2) != RecordUse("r", 3))


# Proves the required fields are named when missing, in declaration order, a wrong type is refused in serde's words, a
# null `used` is none, and a record is also read from its array form. Catches a missing host id read as empty.
def test_a_record_that_is_not_one_is_refused() raises:
    assert_equal(_refusal("{}"), "missing field `host_id`")
    assert_equal(_refusal('{"host_id":"h"}'), "missing field `by`")
    assert_equal(_refusal('{"host_id":"h","by":"o"}'), "missing field `at_unix`")
    assert_equal(_refusal('{"host_id":"h","by":"o","at_unix":"1"}'), 'invalid type: string "1", expected u64')
    assert_equal(_refusal('{"host_id":"h","by":"o","at_unix":1,"role":null}'), "invalid type: null, expected a string")
    assert_equal(
        _refusal('{"host_id":"h","by":"o","at_unix":1,"data_macs":"m"}'), 'invalid type: string "m", expected a sequence'
    )
    assert_equal(_refusal('{"host_id":"h","by":"o","at_unix":1,"used":null}'), "read")
    assert_equal(_refusal('{"host_id":"h","host_id":"i","by":"o","at_unix":1}'), "duplicate field `host_id`")
    assert_equal(_refusal('["h",null]'), "invalid length 2, expected struct InventoryRecord with 11 elements")
    assert_equal(_refusal("false"), "invalid type: boolean `false`, expected struct InventoryRecord")


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
