# =============================================================================
# test_ops_platform.mojo -- the platform of an inventory record, through the ops store and the ops state's JSON.
# =============================================================================
#
# Ports, against the fake backend, the cases of crates/hostkeeper-coordinator/src/ops_platform_tests.rs that do not read or write
# the halts file: `records_with_no_platform_write_the_ops_file_as_before_and_no_halts_file`,
# `a_platform_is_written_to_the_halts_file_only_and_reads_back`, `an_ops_file_written_before_the_field_reads_unchanged`,
# `removing_a_record_drops_its_platform_on_the_next_write`, `the_release_before_reads_the_files_written_with_platforms` and
# `this_release_reads_the_files_the_release_before_wrote`.
#
# Differences from the Rust tests. The Rust platform lives in the halts file beside the ops file, and the tests read the two files
# byte for byte; the files backend is not ported (Decision D5). What carries over: the ops state's JSON is the one the release
# before reads (the platform is `#[serde(skip)]` there, as in `InventoryRecord.to_json`), the golden text is the compact form
# `to_json` writes in place of the file's pretty form, and the platform is kept by the store with its record (the fake keeps the
# state whole; the Postgres store keeps it in its own column, test_pg_rows.mojo and test_state_ops.mojo). The release before's reader
# (`previous::reads`, strict about keys) is the strict `OpsState.from_json`, which refuses a `platform` key.
# Not ported, with the reason: `a_platform_whose_record_is_not_in_the_ops_file_is_dropped`,
# `a_platform_this_release_cannot_read_is_passed_over_and_counted` and `the_halts_file_spells_each_linux_platform_as_its_name`
# are about the halts file's `platforms` map, its join to the ops file's records and the records it passes over and counts: the
# files backend. The names of the platforms in the Postgres column are test_state_ops.mojo's (`platform_name`).
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_config.platform import Platform

from hostkeeper_coordinator_store._json import parse_document, write_text
from hostkeeper_coordinator_store.audit import AuditEntry
from hostkeeper_coordinator_store.fake import Fake
from hostkeeper_coordinator_store.inventory import InventoryRecord, RecordUse
from hostkeeper_coordinator_store.ops_state import OpsState
from hostkeeper_coordinator_store.ops_store import OpsStore, Write, ops_on_fake

def _golden() -> String:
    """The text a record of `db-1` with no platform gives, byte for byte."""
    return String(
        '{"schema":1,"hosts":{},"excluded":[],"services":{},"audit":[],"inventory":[{"host_id":"db-1","role":"storage",'
        '"data_macs":["0c:c4:7a:00:00:01"],"by":"operator","at_unix":1800000000}]}'
    )


def _record(host: String, mac: String, platform: Optional[Platform]) -> InventoryRecord:
    """A record of `host` stating `platform`."""
    var macs = List[String]()
    macs.append(mac.copy())
    return InventoryRecord(
        host,
        String("storage"),
        String(),
        macs^,
        String(),
        String(),
        String(),
        String("operator"),
        1_800_000_000,
        0,
        Optional[RecordUse](),
        platform,
    )


def _holding(var records: List[InventoryRecord]) -> OpsState:
    """A state holding `records`."""
    var state = OpsState()
    state.inventory = records^
    return state^


def _two() -> OpsState:
    """`db-1` on arm64, `db-2` with none stated."""
    var records = List[InventoryRecord]()
    records.append(_record("db-1", "0c:c4:7a:00:00:01", Optional[Platform](Platform.LINUX_ARM64)))
    records.append(_record("db-2", "0c:c4:7a:00:00:02", Optional[Platform]()))
    return _holding(records^)


def _hosts(state: OpsState) -> String:
    var out = List[String]()
    for record in state.inventory:
        out.append(record.host_id.copy())
    return String(",").join(out)


# Proves: records with no platform give the ops state's JSON the golden text byte for byte, and reading it back gives the same
# records with no platform.
# Catches: a farm that states no platform given a key it did not have before.
def test_records_with_no_platform_write_the_ops_file_as_before_and_no_halts_file() raises:
    var records = List[InventoryRecord]()
    records.append(_record("db-1", "0c:c4:7a:00:00:01", Optional[Platform]()))
    var state = _holding(records^)
    assert_equal(write_text(state.to_json()), _golden())
    var back = OpsState.from_json(parse_document(_golden()))
    assert_true(back == state)
    assert_false(back.inventory[0].platform)


# Proves: a record with a platform leaves the ops state's JSON the same text as without one, and the store keeps the platform
# with its record: after a change, in what the backend holds, and in a store opened again on it.
# Catches: the platform in the ops state's JSON, where the release before refuses the key, or a platform that the store loses.
def test_a_platform_is_written_to_the_halts_file_only_and_reads_back() raises:
    var records = List[InventoryRecord]()
    records.append(_record("db-1", "0c:c4:7a:00:00:01", Optional[Platform](Platform.LINUX_ARM64)))
    var state = _holding(records^)
    assert_equal(write_text(state.to_json()), _golden())

    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var open = store.open_change(Write.BEFORE_MEMORY)
    open.state.inventory = state.inventory.copy()
    _ = store.land(open^, AuditEntry.new("operator", "record_add"))
    assert_equal(store.state().inventory[0].platform.value().as_str(), "linux-arm64")
    assert_equal(fake.ops().inventory[0].platform.value().as_str(), "linux-arm64")
    var again = OpsStore[Fake].open(fake.copy())
    assert_equal(again.state().inventory[0].platform.value().as_str(), "linux-arm64")


# Proves: an ops state written before the field, with a record, reads with the record unchanged and no platform.
# Catches: a state from before the field refused, or a platform made up for a record.
def test_an_ops_file_written_before_the_field_reads_unchanged() raises:
    var state = OpsState.from_json(parse_document(_golden()))
    assert_equal(len(state.inventory), 1)
    assert_true(state.inventory[0] == _record("db-1", "0c:c4:7a:00:00:01", Optional[Platform]()))


# Proves: when a record is removed its platform goes with it at the next write; when the last one is removed nothing of
# platforms is left; a record added again under the same host id has none (the platform does not join to a later record).
# Catches: a platform left behind that joins to a record added later under the same host id.
def test_removing_a_record_drops_its_platform_on_the_next_write() raises:
    var fake = Fake()
    var store = ops_on_fake(fake, OpsState())
    var two = _two()
    two.inventory[1].platform = Optional[Platform](Platform.LINUX_X86_64)
    var open = store.open_change(Write.BEFORE_MEMORY)
    open.state.inventory = two.inventory.copy()
    _ = store.land(open^, AuditEntry.new("operator", "record_add"))
    assert_equal(_hosts(fake.ops()), "db-1,db-2")

    open = store.open_change(Write.BEFORE_MEMORY)
    _ = open.state.inventory.pop(0)
    _ = store.land(open^, AuditEntry.new("operator", "record_remove"))
    assert_equal(_hosts(fake.ops()), "db-2")
    assert_equal(fake.ops().inventory[0].platform.value().as_str(), "linux-x86_64")

    open = store.open_change(Write.BEFORE_MEMORY)
    open.state.inventory.clear()
    _ = store.land(open^, AuditEntry.new("operator", "record_remove"))
    assert_equal(len(fake.ops().inventory), 0)
    assert_equal(write_text(fake.ops().to_json()).find("inventory").or_else(-1), -1)

    open = store.open_change(Write.BEFORE_MEMORY)
    open.state.inventory.append(_record("db-2", "0c:c4:7a:00:00:02", Optional[Platform]()))
    _ = store.land(open^, AuditEntry.new("operator", "record_add"))
    assert_false(fake.ops().inventory[0].platform)


# Proves: the release before reads the state this release writes with platforms recorded (it refuses a key it does not know,
# and there is none), sees the same records, and the state's JSON is the one the same records give without platforms.
# Catches: a platform written where the release before refuses to start on it (B8: the release before on this release's data).
def test_the_release_before_reads_the_files_written_with_platforms() raises:
    var with_platforms = _two()
    var without = _two()
    without.inventory[0].platform = Optional[Platform]()
    var text = write_text(with_platforms.to_json())
    assert_equal(text, write_text(without.to_json()))
    assert_equal(text.find("platform").or_else(-1), -1)
    var read = OpsState.from_json(parse_document(text))
    assert_equal(_hosts(read), "db-1,db-2")


# Proves: the state the release before wrote (an ops state with records, no platform anywhere) reads in this release, with every
# record reading with no platform.
# Catches: a state from before the field refused or misread (B8: this release on the release before's data).
def test_this_release_reads_the_files_the_release_before_wrote() raises:
    var state = OpsState.from_json(parse_document(_golden()))
    assert_equal(_hosts(state), "db-1")
    for record in state.inventory:
        assert_false(record.platform)
    var fake = Fake.holding(state.copy())
    var store = OpsStore[Fake].open(fake.copy())
    assert_true(store.state() == state)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
