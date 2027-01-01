# =============================================================================
# test_baseline_store.mojo -- the contract every store of the hosts' capacity baselines keeps (run on the memory store here and on the
# table in test_baseline_rows.mojo), and the document a baseline is kept as (baseline.mojo).
# =============================================================================
#
# Ports crates/hostkeeper-coordinator/src/baseline_store_tests.rs: `the_memory_store_keeps_the_contract`. No clock is read.
#
# Not ported: the file store's tests of baseline_files_tests.rs, and `config_state_baseline_tests.rs` and `backup_baseline_tests.rs`
# (the file form of the baselines; Decision D5).
#
# New (the Rust leaves the document to serde, and tests it through the file and the table): `a_baseline_is_written_as_a_document_with_sorted_keys`
# (the document is the bytes `serde_json::json!(baseline).to_string()` writes), `a_document_reads_back_and_a_key_it_lacks_reads_as_its_default`
# (a document of an earlier or a later release), `a_document_that_is_not_a_baseline_is_refused`,
# `a_copy_of_the_memory_store_is_the_same_store`, `a_broken_store_with_nothing_set_is_a_memory_store`.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_coordinator_store._json import JsonError

from hostkeeper_coordinator_alerts.baseline import Capacity, Disk, HostBaseline, Nic, Open, Slot
from hostkeeper_coordinator_alerts.baseline_store import MemoryBaselines
from hostkeeper_coordinator_alerts.testing_baseline import Broken, OnMemory, baseline, conformance, two_open


comptime U64_MAX: UInt64 = 18446744073709551615
comptime U32_MAX: UInt32 = 4294967295


# Proves: the memory store keeps the contract every store of the baselines keeps: a baseline is read back field for field, a host's
# key is compared byte by byte (`host-a` and `host-A` are two hosts), `all` lists them in that order, a put replaces the row of its host
# alone, and a store started again holds the same.
# Catches: a store that loses a field, compares keys by a language's collation, or puts a host over another.
def test_the_memory_store_keeps_the_contract() raises:
    var subject = OnMemory()
    conformance(subject)


# Proves: a store that fails only what it is told to keeps the rest: with no failure set it writes and reads like the memory store.
# Catches: a test store that fails what it was not told to, which would make a failure test prove nothing.
def test_a_broken_store_with_nothing_set_is_a_memory_store() raises:
    var store = Broken()
    store.put("host-a", baseline(1))
    assert_true(store.get("host-a").value() == baseline(1))
    assert_equal(len(store.all()), 1)


# Proves: a copy of the memory store is the same store: what one puts the other reads.
# Catches: a copy that holds its own baselines, so that a coordinator and its test see two.
def test_a_copy_of_the_memory_store_is_the_same_store() raises:
    var store = MemoryBaselines()
    var other = store.copy()
    store.put("host-a", baseline(1))
    assert_true(other.get("host-a").value() == baseline(1))
    other.put("host-a", baseline(2))
    assert_true(store.get("host-a").value() == baseline(2))
    assert_equal(len(store.all()), 1)


def _full() raises -> HostBaseline:
    var high = Capacity()
    high.mem_total_kib = 100
    high.memory_devices.append(Slot("DIMM D1", 2))
    high.cpus_present = 4
    high.disks.append(Disk("sda", 5, 6))
    high.nics.append(Nic("eno1", 1000))
    var out = HostBaseline()
    out.installed_memory_bytes = 274877906944
    out.memory_modules = 16
    out.confirmed = True
    out.high = high^
    out.boot_id = 'b"1'
    out.boot_first_unix = 7
    out.open.append(Open("memory", "memory", "baseline:x"))
    return out^


# Proves: a baseline is written as the document `serde_json::json!(baseline).to_string()` writes: compact, every object's keys sorted by
# their bytes at every level, numbers as digits, a quote escaped; a baseline of nothing is the document of empty lists and zeros.
# Catches: keys in the order of the fields (the rows would differ from the ones a Rust coordinator writes, and a coordinator that puts
# an unchanged baseline would rewrite them), and a number written as text.
def test_a_baseline_is_written_as_a_document_with_sorted_keys() raises:
    assert_equal(
        _full().to_json(),
        '{"boot_first_unix":7,"boot_id":"b\\"1","confirmed":true,'
        '"high":{"cpus_present":4,"disks":[{"name":"sda","serial_digest":6,"size_bytes":5}],"mem_total_kib":100,'
        '"memory_devices":[{"locator":"DIMM D1","size_bytes":2}],"nics":[{"name":"eno1","speed_mbps":1000}]},'
        '"installed_memory_bytes":274877906944,'
        '"last":{"cpus_present":0,"disks":[],"mem_total_kib":0,"memory_devices":[],"nics":[]},'
        '"memory_modules":16,"open":[{"component":"memory","event_id":"baseline:x","finding":"memory"}]}',
    )
    assert_equal(
        HostBaseline().to_json(),
        '{"boot_first_unix":0,"boot_id":"","confirmed":false,'
        '"high":{"cpus_present":0,"disks":[],"mem_total_kib":0,"memory_devices":[],"nics":[]},'
        '"installed_memory_bytes":0,'
        '"last":{"cpus_present":0,"disks":[],"mem_total_kib":0,"memory_devices":[],"nics":[]},'
        '"memory_modules":0,"open":[]}',
    )


# Proves: a document reads back as the baseline it was written from; a document with a key missing reads as the default of it (an
# earlier release's), and one with a key this release does not know reads without it (a later release's); a number of the largest
# `u64` and `u32` is read whole.
# Catches: a document of another release refused (B8), a missing key that fails the read, and a number read through a float.
def test_a_document_reads_back_and_a_key_it_lacks_reads_as_its_default() raises:
    var full = _full()
    assert_true(HostBaseline.from_json(full.to_json()) == full)
    assert_true(HostBaseline.from_json(HostBaseline().to_json()) == HostBaseline())
    assert_true(HostBaseline.from_json("{}") == HostBaseline())
    var some = HostBaseline.from_json('{"boot_id": "b1", "later": 1, "high": {"mem_total_kib": 5, "extra": []}}')
    var want = HostBaseline()
    want.boot_id = "b1"
    want.high.mem_total_kib = 5
    assert_true(some == want)
    var edge = HostBaseline.from_json(
        '{"installed_memory_bytes":18446744073709551615,"memory_modules":4294967295,'
        '"high":{"cpus_present":4294967295,"nics":[{"name":"n","speed_mbps":4294967295}]}}'
    )
    assert_equal(edge.installed_memory_bytes, U64_MAX)
    assert_equal(edge.memory_modules, U32_MAX)
    assert_equal(edge.high.cpus_present, U32_MAX)
    assert_equal(edge.high.nics[0].speed_mbps, U32_MAX)


def _refused(text: String) raises -> Bool:
    try:
        _ = HostBaseline.from_json(text)
    except _:
        return True
    return False


# Proves: a document that is not JSON, not an object, or one whose field has the wrong kind (a text for a number, a negative or a
# number past the type, `null`, a list of the wrong things) is refused, and so is a key named twice.
# Catches: a damaged row read as a baseline of defaults, which the next judging would write over.
def test_a_document_that_is_not_a_baseline_is_refused() raises:
    assert_true(_refused("not json"))
    assert_true(_refused(""))
    assert_true(_refused('"text"'))
    assert_true(_refused("5"))
    assert_true(_refused('{"confirmed": "yes"}'))
    assert_true(_refused('{"boot_id": 5}'))
    assert_true(_refused('{"boot_first_unix": -1}'))
    assert_true(_refused('{"memory_modules": 4294967296}'))
    assert_true(_refused('{"installed_memory_bytes": null}'))
    assert_true(_refused('{"open": {}}'))
    assert_true(_refused('{"open": [5]}'))
    assert_true(_refused('{"high": {"disks": "sda"}}'))
    assert_true(_refused('{"high": {"memory_devices": [{"size_bytes": "big"}]}}'))
    assert_true(_refused('{"high": {"nics": [{"speed_mbps": 1.5}]}}'))
    assert_true(_refused('{"boot_id": "a", "boot_id": "b"}'))
    assert_true(two_open().to_json().byte_length() > 0)


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
