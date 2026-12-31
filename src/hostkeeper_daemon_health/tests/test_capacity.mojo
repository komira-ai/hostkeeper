# =============================================================================
# test_capacity.mojo -- a Linux host's capacity: a recorded workstation, the incident host's DIMMs, a removed disk, the CPU and
# memory readers, a kdump boot.
# =============================================================================
#
# The port of five tests of crates/hostkeeper-daemon/tests/capacity.rs: a_recorded_workstation_reports_its_memory_cpus_physical_disks_and_nics,
# the_incident_host_reports_every_dimm_then_d1_empty_and_16_gib_less, a_removed_disk_is_absent_from_the_next_boot,
# cpu_lists_mem_total_and_smt_read_as_zero_when_absent_or_malformed and a_kdump_boot_reports_no_capacity. The file's other tests are in
# test_capacity_devices.mojo (the disk and interface filters, the serials and the bounds), test_capacity_smbios.mojo (the decoder of a
# type 17 entry, the table) and test_capacity_keeper.mojo (the capacity in the keeper's heartbeats).
#
# Changes from the Rust: a list of devices, disks or interfaces is compared as the text `show_*` of `testing_core_capacity` renders
# (the generated messages have no equality); the recorded tree is laid out by `plant`, from the fixture the BUCK `test_data` stages.
#
# Files read, staged by the BUCK `test_data` of this file: `fixtures/capacity/workstation.tree` from
# //crates/hostkeeper-daemon:tests/fixtures/capacity.
# =============================================================================

from std.testing import TestSuite, assert_equal, assert_false, assert_true

from hostkeeper_proto.host_health import SourceStatus
from hostkeeper_steps._sys import join, read_text, unlink

from hostkeeper_daemon_health.capacity import (
    BLOCK_DIR,
    CPU_ONLINE,
    CPU_PRESENT,
    MEMINFO,
    PROC_CMDLINE,
    PROC_VMCORE,
    SMT_CONTROL,
    Capacity,
    parse_cpu_list,
    parse_mem_total,
    read,
)
from hostkeeper_daemon_health.capacity_text import lines
from hostkeeper_daemon_health.testing_core import put_text
from hostkeeper_daemon_health.testing_core_capacity import (
    GIB,
    dimm,
    incident_dimms,
    plant,
    show_devices,
    show_disks,
    show_nics,
    show_state,
    smbios,
)
from hostkeeper_daemon_health.testing_scratch import Scratch

comptime WORKSTATION = "fixtures/capacity/workstation.tree"
"""The workstation's capacity files, as recorded."""

comptime INCIDENT_BEFORE_KIB: UInt64 = 268320876
"""The incident host's `MemTotal` before the fault (docs/design/host-health-alerts.md section 1), KiB."""
comptime INCIDENT_AFTER_KIB: UInt64 = 251543660
"""And after it."""


def _workstation(name: String) raises -> Scratch:
    var dir = Scratch.new(name)
    plant(dir.path, read_text(WORKSTATION))
    return dir^


def _read(root: String) raises -> Capacity:
    var found = read(root)
    if not found:
        raise Error("a kdump boot: no capacity")
    return found.take()


def _workstation_disks() -> String:
    return "nvme0n1=" + String(UInt64(12502446768) * 512) + "/6819836585078478694,nvme1n1=" + String(
        UInt64(3907029168) * 512
    ) + "/11619775814950299074"


# Proves the recorded workstation reports its `MemTotal`, its 28 CPUs and SMT, its two NVMe disks with their sizes and serial digests,
# and its wired and wireless NICs (the wireless one with no carrier at speed 0); its loop devices, container bridge, veth and loopback
# are not reported, and with no SMBIOS entries the source is `unsupported`. Catches a loop device or a virtual interface counted as
# hardware (churn read as a lost disk or NIC), a disk's size read in KiB rather than sectors, or a serial sent in the clear.
def test_a_recorded_workstation_reports_its_memory_cpus_physical_disks_and_nics() raises:
    var dir = _workstation("capacity-workstation")
    var capacity = _read(dir.path)
    assert_equal(capacity.baseline.mem_total_kib, UInt64(129217144))
    assert_equal(len(capacity.baseline.memory_devices), 0)
    assert_equal(capacity.baseline.cpus_present, UInt32(28))
    assert_equal(capacity.baseline.cpus_online, UInt32(28))
    assert_equal(capacity.baseline.smt, "on")
    assert_equal(show_disks(capacity.baseline.disks), _workstation_disks())
    assert_equal(show_nics(capacity.baseline.nics), "eno1=1000,wlp0s20f3=0")
    assert_equal(
        show_state(capacity.smbios),
        show_state(smbios(SourceStatus.SOURCE_STATUS_UNSUPPORTED, "/sys/firmware/dmi/entries is absent")),
    )
    _ = dir^


# Proves the incident host reports its sixteen 16 GiB DIMMs and `MemTotal` before the fault, and after it `DIMM D1` with size 0 and
# `MemTotal` 16 GiB less, every other slot unchanged. Catches an empty slot left out of the list (so the coordinator cannot name it), a
# size word read as KiB, or the slots out of their table order.
def test_the_incident_host_reports_every_dimm_then_d1_empty_and_16_gib_less() raises:
    var before = Scratch.new("capacity-incident-before")
    put_text(before.join(MEMINFO), "MemTotal:       " + String(INCIDENT_BEFORE_KIB) + " kB\n")
    incident_dimms(before.path, List[String]())
    var after = Scratch.new("capacity-incident-after")
    put_text(after.join(MEMINFO), "MemTotal:       " + String(INCIDENT_AFTER_KIB) + " kB\n")
    var d1: List[String] = ["DIMM D1"]
    incident_dimms(after.path, d1)

    var expected = List[String]()
    var expected_after = List[String]()
    var banks = String("ABCD")
    for bank in banks.as_bytes():
        for slot in range(1, 5):
            var name = "DIMM " + chr(Int(bank)) + String(slot)
            expected.append(name + "=" + String(16 * GIB))
            expected_after.append(name + "=" + String(UInt64(0) if name == "DIMM D1" else 16 * GIB))
    var first = _read(before.path)
    assert_equal(first.baseline.mem_total_kib, INCIDENT_BEFORE_KIB)
    assert_equal(show_devices(first.baseline.memory_devices), ",".join(expected))
    assert_equal(show_state(first.smbios), show_state(smbios(SourceStatus.SOURCE_STATUS_OK, "")))

    var second = _read(after.path)
    assert_equal(second.baseline.mem_total_kib, INCIDENT_AFTER_KIB)
    assert_equal(show_devices(second.baseline.memory_devices), ",".join(expected_after))
    assert_equal((INCIDENT_BEFORE_KIB - INCIDENT_AFTER_KIB) * 1024, 16 * GIB, "the fixture's drop is one module")
    _ = before^
    _ = after^


# Proves a disk removed between two boots is absent from the second boot's report, the other kept with the same serial digest, so the
# coordinator can tell which disk went. Catches a disk list keyed by position, so the remaining disk reads as the removed one.
def test_a_removed_disk_is_absent_from_the_next_boot() raises:
    var dir = _workstation("capacity-disk-removed")
    assert_equal(show_disks(_read(dir.path).baseline.disks), _workstation_disks())
    unlink(join(join(dir.path, BLOCK_DIR), "nvme0n1"))
    assert_equal(
        show_disks(_read(dir.path).baseline.disks),
        "nvme1n1=" + String(UInt64(3907029168) * 512) + "/11619775814950299074",
    )
    _ = dir^


# Proves the CPU lists are counted by their ranges, `MemTotal` is read from its line, and a list, a `meminfo` or an SMT control that is
# malformed or absent gives 0 or nothing. Catches an offline CPU range counted as present, or a malformed list read as a CPU count.
def test_cpu_lists_mem_total_and_smt_read_as_zero_when_absent_or_malformed() raises:
    var lists: List[String] = ["0-27\n", "0-3,8-11", "0", "", "5-2", "0-3,x", "+4", "4294967295", "4294967296"]
    var counts: List[Int] = [28, 8, 1, 0, 0, 0, 1, 1, 0]
    for i in range(len(lists)):
        assert_equal(Int(parse_cpu_list(lists[i])), counts[i], lists[i])
    var rows = lines("a\nb\r\nlast")
    assert_equal(",".join(rows), "a,b,last")
    var infos: List[String] = [
        "MemFree: 1 kB\nMemTotal:  42 kB\n",
        "MemTotal: lots\n",
        "MemTotal:\n",
        "MemFree: 1 kB\n",
        "MemTotal: 7\nMemTotal: 8\n",
        "",
    ]
    var kibs: List[Int] = [42, 0, 0, 0, 7, 0]
    for i in range(len(infos)):
        assert_equal(Int(parse_mem_total(infos[i])), kibs[i], infos[i])

    var dir = Scratch.new("capacity-empty")
    var empty = _read(dir.path).baseline.copy()
    assert_equal(empty.mem_total_kib, UInt64(0))
    assert_equal(len(empty.memory_devices), 0)
    assert_equal(empty.cpus_present, UInt32(0))
    assert_equal(empty.cpus_online, UInt32(0))
    assert_equal(empty.smt, "")
    assert_equal(len(empty.disks), 0)
    assert_equal(len(empty.nics), 0)
    put_text(dir.join(CPU_PRESENT), "0-63\n")
    put_text(dir.join(CPU_ONLINE), "0-31\n")
    put_text(dir.join(SMT_CONTROL), "forceoff\n")
    var baseline = _read(dir.path).baseline.copy()
    assert_equal(baseline.cpus_present, UInt32(64))
    assert_equal(baseline.cpus_online, UInt32(32))
    assert_equal(baseline.smt, "forceoff")
    put_text(dir.join(SMT_CONTROL), "an smt control text past sixteen bytes\n")
    assert_equal(_read(dir.path).baseline.smt, "an smt control t")
    _ = dir^


# Proves a kdump capture kernel (a `/proc/vmcore`, or `elfcorehdr=` on its command line) reports no capacity, and a command line with
# neither does. Catches the capture kernel's small memory sent as the host's, a short boot that is not one.
def test_a_kdump_boot_reports_no_capacity() raises:
    var dir = _workstation("capacity-kdump")
    assert_true(Bool(read(dir.path)))
    put_text(
        dir.join(PROC_CMDLINE),
        "BOOT_IMAGE=/boot/vmlinuz irqpoll nr_cpus=1 elfcorehdr=0x3f000000 reset_devices\n",
    )
    assert_false(Bool(read(dir.path)))
    put_text(dir.join(PROC_CMDLINE), "BOOT_IMAGE=/boot/vmlinuz ro\n")
    put_text(dir.join(PROC_VMCORE), "")
    assert_false(Bool(read(dir.path)))
    _ = dir^


def main() raises:
    TestSuite.discover_tests[__functions_in_module()]().run()
