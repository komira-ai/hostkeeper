# =============================================================================
# test_capacity_keeper.mojo -- the capacity in the keeper's heartbeats: read at each heartbeat, and within the health's bound.
# =============================================================================
#
# The port of two tests of crates/hostkeeper-daemon/tests/capacity.rs: heartbeats_carry_the_capacity_and_the_devices_read_then and
# records_and_capacity_at_their_bounds_fit_the_health_bound. The file's other tests are in test_capacity.mojo,
# test_capacity_devices.mojo and test_capacity_smbios.mojo.
#
# Changes from the Rust: `check_health` is `within_bounds` of `testing_core`; the keeper is the `HealthKeeper[NotesLog, Says]` of
# `testing_core`, its probe never asked; the memory devices, the disks and the interfaces are compared by their counts, as the Rust
# test does.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/capacity/workstation.tree` from
# //crates/hostkeeper-daemon:tests/fixtures/capacity.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_true

from hostkeeper_proto.host_health import HardwareEvent, SourceStatus
from hostkeeper_steps._sys import join, mkdir_p, read_text
from hostkeeper_steps.fakes import Notes

from hostkeeper_daemon_health.capacity import (
    BLOCK_DIR,
    CPU_ONLINE,
    CPU_PRESENT,
    MEMINFO,
    NET_DIR,
    SMBIOS_ENTRIES,
    SMT_CONTROL,
)
from hostkeeper_daemon_health.health_bounds import MAX_EVENTS
from hostkeeper_daemon_health.link_seam import HostHealthSource
from hostkeeper_daemon_health.testing_core import (
    Keeper,
    NOW,
    boot,
    encoded_len,
    full_event,
    ids,
    padded,
    put_bytes,
    put_text,
    repeat,
    start,
    within_bounds,
    yes,
)
from hostkeeper_daemon_health.testing_core_capacity import dimm, incident_dimms, plant, show_state, smbios, type17
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime WORKSTATION = "fixtures/capacity/workstation.tree"
"""The workstation's capacity files, as recorded."""


def _keeper(state: String, root: Optional[String]) -> Keeper:
    return start(state, boot(repeat("b", 64)), yes(), Notes()).reading_capacity(root)


# Proves each heartbeat's health carries the host's capacity as read then, with the SMBIOS source state and the memory devices in every
# heartbeat, D1 reported empty in the heartbeat after it empties; a keeper reading no capacity sends none. Catches a capacity read once
# at the start, so a module lost later is never reported, or the devices left out of later heartbeats while the coordinator may never
# have had them.
def test_heartbeats_carry_the_capacity_and_the_devices_read_then() raises:
    var state = Scratch.new("capacity-keeper-state")
    var host = Scratch.new("capacity-keeper-host")
    plant(host.path, read_text(WORKSTATION))
    incident_dimms(host.path, List[String]())
    var keeper = _keeper(state.path, Optional[String](host.path))
    for _ in range(20):
        var health = keeper.health()
        assert_equal(health.baseline.value().mem_total_kib, UInt64(129217144))
        assert_equal(len(health.sources), 1)
        assert_equal(show_state(health.sources[0]), show_state(smbios(SourceStatus.SOURCE_STATUS_OK, "")))
        assert_equal(len(health.baseline.value().memory_devices), 16)
    put_text(join(host.path, MEMINFO), "MemTotal:       129000000 kB\n")
    assert_equal(
        keeper.health().baseline.value().mem_total_kib, UInt64(129000000), "each heartbeat reads the capacity again"
    )
    var d1: List[String] = ["DIMM D1"]
    incident_dimms(host.path, d1)
    var changed = keeper.health()
    assert_equal(changed.baseline.value().memory_devices[12].locator, "DIMM D1")
    assert_equal(changed.baseline.value().memory_devices[12].size_bytes, UInt64(0))
    assert_equal(len(keeper.health().baseline.value().memory_devices), 16)

    var none_state = Scratch.new("capacity-keeper-none")
    var none = _keeper(none_state.path, Optional[String]()).health()
    assert_true(not Bool(none.baseline))
    assert_equal(len(none.sources), 0)
    _ = state^
    _ = host^
    _ = none_state^


# Proves six records at their bounds and the capacity of a host at every list's bound keep the health within 4096 bytes: the memory
# devices go first, then the latest records, which come in the next heartbeat once the first are written, and the source state is
# kept; once the records are all written the devices are back. Catches a health over its bound refused by the coordinator, the records
# lost when they do not fit, or the devices gone for good once dropped.
def test_records_and_capacity_at_their_bounds_fit_the_health_bound() raises:
    var state = Scratch.new("capacity-fit-state")
    var host = Scratch.new("capacity-fit-host")
    var root = host.path
    for instance in range(32):
        var raw = type17(UInt16(instance), 0x7FFF, 0x00100000, padded(String(instance), 32, "L"), "B")
        put_bytes(join(root, String(SMBIOS_ENTRIES) + "/17-" + String(instance) + "/raw"), raw)
    for n in range(16):
        var name = padded(String(n), 32, "d")
        mkdir_p(join(join(join(root, BLOCK_DIR), name), "device"))
        put_text(join(root, String(BLOCK_DIR) + "/" + name + "/size"), "999999999999\n")
        put_text(join(root, String(BLOCK_DIR) + "/" + name + "/serial"), "S" + String(n))
    for n in range(8):
        var name = padded(String(n), 16, "e")
        mkdir_p(join(join(join(root, NET_DIR), name), "device"))
        put_text(join(root, String(NET_DIR) + "/" + name + "/carrier"), "1")
        put_text(join(root, String(NET_DIR) + "/" + name + "/speed"), "400000")
    put_text(join(root, MEMINFO), "MemTotal: 4294967296 kB\n")
    put_text(join(root, CPU_PRESENT), "0-511\n")
    put_text(join(root, CPU_ONLINE), "0-511\n")
    put_text(join(root, SMT_CONTROL), "notimplemented\n")
    var keeper = _keeper(state.path, Optional[String](root))
    var alone = keeper.health()
    within_bounds(alone)
    assert_equal(len(alone.baseline.value().memory_devices), 32)

    var records = List[HardwareEvent]()
    for n in range(1, 9):
        records.append(full_event(UInt64(n)))
    _ = keeper.record("sel", "", records, 1795662000)
    var crowded = keeper.health()
    within_bounds(crowded)
    assert_true(encoded_len(crowded) <= 4096)
    assert_equal(len(crowded.baseline.value().memory_devices), 0)
    assert_equal(len(crowded.baseline.value().disks), 16)
    assert_equal(len(crowded.baseline.value().nics), 8)
    assert_equal(len(crowded.sources), 1)
    assert_equal(show_state(crowded.sources[0]), show_state(smbios(SourceStatus.SOURCE_STATUS_OK, "")))
    var sent = len(crowded.events)
    assert_true(sent > 0 and sent < MAX_EVENTS, "fewer records, not none")
    for i in range(sent):
        assert_equal(crowded.events[i].time_unix, UInt64(i + 1))

    keeper.written(ids(crowded))
    var next = keeper.health()
    assert_equal(next.events[0].time_unix, UInt64(sent + 1))
    assert_equal(len(next.baseline.value().memory_devices), 0)
    keeper.written(ids(next))
    var empty = keeper.health()
    assert_equal(len(empty.events), 0)
    assert_equal(len(empty.baseline.value().memory_devices), 32)
    assert_equal(len(empty.sources), 1)
    _ = state^
    _ = host^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
